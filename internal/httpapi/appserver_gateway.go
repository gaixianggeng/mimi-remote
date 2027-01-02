package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"

	"github.com/gaixianggeng/mimi-remote/internal/claudebridge"
	"github.com/gaixianggeng/mimi-remote/internal/projects"
)

const (
	appServerGatewayPath        = "/api/app-server/ws"
	appServerPolicyErrorCode    = -32080
	appServerGatewayWriteWindow = 10 * time.Second
	// 小帧继续使用原有 10 秒保护；历史大帧则按保守下行速率扩展期限。
	// 这样不会拖慢正常链路，只避免 4–5 MiB 页面在弱网即将写完时被主动断开并整页重传。
	appServerGatewayLargeFrameThreshold      = 256 << 10
	appServerGatewayLargeFrameBytesPerSecond = 96 << 10
	appServerGatewayLargeFrameMaxWriteWindow = 75 * time.Second
	appServerGatewayPongGrace                = 20 * time.Second
	// 个人/小团队场景通常只有 1–2 个移动端。保留重连余量，同时限制一个泄漏的 token
	// 无限建立“移动端 WS + 本机 upstream WS”连接，避免耗尽文件描述符和 goroutine。
	appServerGatewayMaxConnections = 8
	appServerGatewayShutdownWait   = 2 * time.Second
	appServerGatewayThreadCacheMax = 2048
	appServerGatewayThreadCacheTTL = 24 * time.Hour
	defaultCodexReasoningEffort    = "xhigh"
	appServerMediaRedactNotifyEnv  = "AGENTD_MEDIA_REDACT_NOTIFICATIONS"

	appServerGatewayThreadTurnsDefaultLimit  = 20
	appServerGatewayThreadTurnsMaxLimit      = 50
	appServerGatewayThreadTurnsFullMaxLimit  = 20
	appServerGatewayThreadListMaxLimit       = 50
	appServerGatewayThreadSearchMaxLimit     = appServerGatewayThreadListMaxLimit
	appServerGatewayThreadSearchTermMaxBytes = 512
	appServerGatewayInitialTurnsMaxLimit     = 5
	appServerGatewayGlobalCursorMax          = 128
)

var (
	errCodexGatewayClosing = errors.New("Codex gateway 正在关闭")
	errCodexGatewayFull    = errors.New("Codex gateway 连接数已达上限")
)

type codexGatewayConnection struct {
	mu       sync.Mutex
	cancel   context.CancelFunc
	client   io.Closer
	upstream io.Closer
	closed   bool
}

func (c *codexGatewayConnection) attachClient(conn *websocket.Conn) bool {
	return c.attach(conn, true)
}

func (c *codexGatewayConnection) attachUpstream(conn *websocket.Conn) bool {
	return c.attach(conn, false)
}

func (c *codexGatewayConnection) attach(conn io.Closer, client bool) bool {
	if c == nil || conn == nil {
		return false
	}
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		_ = conn.Close()
		return false
	}
	if client {
		c.client = conn
	} else {
		c.upstream = conn
	}
	c.mu.Unlock()
	return true
}

func (c *codexGatewayConnection) close() {
	if c == nil {
		return
	}
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return
	}
	c.closed = true
	cancel := c.cancel
	client := c.client
	upstream := c.upstream
	c.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if client != nil {
		_ = client.Close()
	}
	if upstream != nil {
		_ = upstream.Close()
	}
}

var (
	appServerGatewayReadLimit  int64 = 64 << 20
	appServerGatewayPingPeriod       = 45 * time.Second
	// 大帧写入期间当前 reader 会同步等待 client WriteMessage，ping 也会等待同一把写锁。
	// Pong 窗口必须覆盖“一整个 ping 周期 + 最大大帧写入 + 控制帧写入 + 网络余量”，
	// 否则放宽写超时后反而可能被旧的 60 秒读超时提前断开，触发整页重传。
	appServerGatewayPongWait = appServerGatewayPingPeriod +
		appServerGatewayLargeFrameMaxWriteWindow + appServerGatewayWriteWindow +
		appServerGatewayPongGrace
	// iOS 等会话类请求最长 60 秒（longRunningRequestTimeout）。网关的等待必须更长：
	// 客户端仍在等的 thread/start、thread/list 响应要完成裁剪与授权登记；只有过了
	// 这个时长才到的响应才按迟到丢弃（见 prunePendingThreadsLocked）。
	appServerGatewayPendingThreadTTL = 2 * time.Minute
	appServerGatewayPendingThreadMax = 128
	// 在途请求表登记每条转发给上游的请求 id，TTL 同样覆盖客户端的最长等待。
	// 两张表都只在响应到达或连接关闭时释放；满载且已有超时未回的登记时重置连接。
	appServerGatewayPendingClientRequestTTL       = 2 * time.Minute
	appServerGatewayPendingClientRequestMax       = 256
	appServerGatewayPendingServerRequestTTL       = 24 * time.Hour
	appServerGatewayPendingServerRequestMax       = 256
	appServerGatewayPendingHistoryRequestTTL      = 2 * time.Minute
	appServerGatewayPendingHistoryRequestMax      = 256
	appServerGatewayHistoryResponseCapBytes       = 5 << 20
	appServerGatewayHistoryBudgetWindow           = 15 * time.Second
	appServerGatewayHistoryBudgetMaxRequests      = 6
	appServerGatewayHistoryBudgetMaxRequestBytes  = int64(64 << 10)
	appServerGatewayHistoryBudgetMaxResponseBytes = int64(8 << 20)
	// 一页 full 历史最多返回 20 个 turn，每个 turn 仍可各取 6 页 items；同时给
	// thread/items/list 保留线程级上限，防止轮换伪造 turnId 绕过请求保护。
	appServerGatewayHistoryItemsAggregateMaxRequests     = appServerGatewayThreadTurnsFullMaxLimit * appServerGatewayHistoryBudgetMaxRequests
	appServerGatewayHistoryItemsAggregateMaxRequestBytes = appServerGatewayHistoryBudgetMaxRequestBytes
	// 5 Mbps 链路下单次 5 MiB payload 理论约需 8.4 秒；15 秒窗口保留协议和弱网余量。
	// 8 MiB 总预算继续限制同一窗口内的重复大响应，避免放宽单次 cap 后独占链路。
	appServerGatewayHistoryGlobalMaxResponseBytes int64 = 8 << 20
	appServerGatewayHistoryGlobalWindow                 = appServerGatewayHistoryBudgetWindow
)

var appServerAllowedMethods = map[string]struct{}{
	"initialize":              {},
	"initialized":             {},
	"thread/list":             {},
	"thread/search":           {},
	"thread/start":            {},
	"thread/resume":           {},
	"thread/fork":             {},
	"thread/read":             {},
	"thread/readState/update": {},
	"thread/turns/list":       {},
	"thread/items/list":       {},
	"thread/queue/add":        {},
	"thread/queue/list":       {},
	"thread/queue/start":      {},
	"thread/settings/update":  {},
	"thread/name/set":         {},
	"thread/compact/start":    {},
	"thread/unsubscribe":      {},
	"thread/archive":          {},
	"thread/unarchive":        {},
	"thread/goal/get":         {},
	"thread/goal/set":         {},
	"thread/goal/clear":       {},
	"review/start":            {},
	"turn/start":              {},
	"turn/steer":              {},
	"turn/interrupt":          {},
	"model/list":              {},
	"permissionProfile/list":  {},
	"skills/list":             {},
	"plugin/installed":        {},
	"account/rateLimits/read": {},
	"account/usage/read":      {},
}

// appServerAllowedServerRequestMethods 是反向 RPC 的显式能力边界。
// app-server 新增 Server Request 时不能直接落到移动端；只有 iOS 已实现响应协议的方法才能加入这里，
// 未知方法会由 gateway 立即回错，避免上游一直等待一个移动端永远不会发出的响应。
var appServerAllowedServerRequestMethods = map[string]struct{}{
	"applyPatchApproval":                    {},
	"execCommandApproval":                   {},
	"item/commandExecution/requestApproval": {},
	"item/fileChange/requestApproval":       {},
	"item/fileRead/requestApproval":         {},
	"item/permissions/requestApproval":      {},
	"item/tool/requestUserInput":            {},
	"item/tool/call":                        {},
	"mcpServer/elicitation/request":         {},
}

var appServerClaudeAllowedMethods = map[string]struct{}{
	"initialize":        {},
	"initialized":       {},
	"thread/list":       {},
	"thread/start":      {},
	"thread/resume":     {},
	"thread/read":       {},
	"thread/turns/list": {},
	// bridge 按 turn 分页 item；iOS 只在 channel 声明了该方法时才把 summary 首页的
	// 工具过程排进后台补齐，否则会把 summary 当成"内容未加载"。
	"thread/items/list": {},
	// Claude 专用：结束本机别处持有该会话的 claude 进程后同 id 续聊。线程授权同
	// turn/start，但不套只读拒写——被别处持有的会话恰好就是 canAcceptDirectInput=false。
	"thread/takeover":         {},
	claudeHandoffPrepare:      {},
	claudeHandoffFinish:       {},
	"turn/start":              {},
	"turn/steer":              {},
	"turn/interrupt":          {},
	"model/list":              {},
	"account/rateLimits/read": {},
	"skills/list":             {},
	// Claude 专用（SDK 适配器）：输入框 `/` 菜单的命令目录，只读。cwd 同样必须来自授权工作区；
	// 旧 Rust bridge 没有这个方法，channel 只在适配器声明时开放。
	"slashCommand/list": {},
}

type appServerConfigResponse struct {
	ConfigScope  string                   `json:"config_scope,omitempty"`
	GatewayWSURL string                   `json:"gateway_ws_url"`
	Runtime      appServerRuntimeMetadata `json:"runtime"`
	Channels     []appServerChannel       `json:"channels,omitempty"`
	Projects     []projects.Project       `json:"projects"`
	Policy       appServerPolicyMetadata  `json:"policy"`
}

type appServerRuntimeMetadata struct {
	Type               string `json:"type"`
	Transport          string `json:"transport"`
	Managed            bool   `json:"managed"`
	GatewayAvailable   bool   `json:"gateway_available"`
	UpstreamConfigured bool   `json:"upstream_configured"`
	Running            bool   `json:"running"`
	Initialized        bool   `json:"initialized"`
	PendingRequests    int    `json:"pending_requests"`
}

type appServerChannel struct {
	ID               string                     `json:"id"`
	RuntimeID        string                     `json:"runtime_id"`
	Title            string                     `json:"title"`
	Provider         string                     `json:"provider"`
	Type             string                     `json:"type"`
	Protocol         string                     `json:"protocol"`
	Enabled          bool                       `json:"enabled"`
	GatewayWSURL     string                     `json:"gateway_ws_url"`
	GatewayAvailable bool                       `json:"gateway_available"`
	Managed          bool                       `json:"managed"`
	Experimental     bool                       `json:"experimental,omitempty"`
	Lifecycle        string                     `json:"lifecycle,omitempty"`
	Bridge           *appServerBridgeMetadata   `json:"bridge,omitempty"`
	Methods          []string                   `json:"methods,omitempty"`
	Capabilities     appServerChannelCapability `json:"capabilities,omitempty"`
	Policy           appServerChannelPolicy     `json:"policy,omitempty"`
}

type appServerBridgeMetadata struct {
	Name              string `json:"name"`
	Version           string `json:"version,omitempty"`
	MinimumVersion    string `json:"minimum_version,omitempty"`
	CLIVersion        string `json:"cli_version,omitempty"`
	MinimumCLIVersion string `json:"minimum_cli_version,omitempty"`
	Path              string `json:"path,omitempty"`
	Status            string `json:"status"`
	Healthy           bool   `json:"healthy"`
	LastProbeError    string `json:"last_probe_error,omitempty"`
	Fix               string `json:"fix,omitempty"`
}

type appServerChannelCapability struct {
	AppServerOnlyReads          bool `json:"app_server_only_reads_v1,omitempty"`
	DesktopHandoff              bool `json:"desktop_handoff_v1,omitempty"`
	ClaudeHandoff               bool `json:"claude_handoff_v1,omitempty"`
	ReleaseWriterWhenIdle       bool `json:"release_writer_when_idle,omitempty"`
	MemberRead                  bool `json:"member_read,omitempty"`
	IdleTakeover                bool `json:"idle_takeover,omitempty"`
	PreserveThreadPermissions   bool `json:"preserve_thread_permissions,omitempty"`
	Streaming                   bool `json:"streaming"`
	History                     bool `json:"history"`
	ApprovalRequests            bool `json:"approval_requests"`
	FileDiffs                   bool `json:"file_diffs"`
	Goals                       bool `json:"goals"`
	Archive                     bool `json:"archive"`
	Fork                        bool `json:"fork"`
	Rename                      bool `json:"rename"`
	Compact                     bool `json:"compact"`
	Review                      bool `json:"review"`
	RateLimits                  bool `json:"rate_limits"`
	GlobalListPageDispositionV1 bool `json:"global_list_page_disposition_v1,omitempty"`
}

type appServerChannelPolicy struct {
	ApprovalPolicies []string `json:"approval_policies,omitempty"`
	SandboxModes     []string `json:"sandbox_modes,omitempty"`
	NetworkAccess    bool     `json:"network_access"`
	CWDScope         string   `json:"cwd_scope"`
}

type appServerPolicyMetadata struct {
	AllowedMethods []string `json:"allowed_methods"`
	ProjectsSource string   `json:"projects_source"`
}

type appServerGatewayFrame struct {
	ID     *json.RawMessage `json:"id,omitempty"`
	Method string           `json:"method,omitempty"`
	Params json.RawMessage  `json:"params,omitempty"`
	Result json.RawMessage  `json:"result,omitempty"`
	Error  json.RawMessage  `json:"error,omitempty"`
}

type appServerGatewayPolicyError struct {
	id                     *json.RawMessage
	message                string
	data                   map[string]any
	target                 string
	targetSinkGen          uint64
	historyResponseBlocked bool
	historyBudgetRejected  bool
	// resetConnection 表示写回错误后必须关闭连接（broker 连同上游一起关闭）。
	resetConnection bool
}

type appServerGatewayPolicy struct {
	retireHistoryOnce sync.Once
	historyRetired    bool // 由 mu 保护。

	router           *Router
	runtimeID        string
	mu               sync.Mutex
	closed           bool
	agySearchStopped bool

	nextPendingSeq           uint64
	restrictionEvictionEpoch uint64
	currentSinkGen           func() uint64
	nowFunc                  func() time.Time

	pendingThreads        map[string]appServerGatewayPendingThreadRequest
	pendingClientRequests map[string]appServerGatewayPendingClientRequest
	pendingServerRequests map[string]appServerGatewayPendingServerRequest
	submittedOwners       map[string]gatewaySubmittedOwner
	// activeServerTurns 让 Claude 观察者在客户端断开时继承真实运行态，避免把仍在
	// 执行、尚未产生审批的 turn 误判为空闲并提前关闭 bridge 读端。
	activeServerTurns                 map[string]struct{}
	turnOutcomes                      map[string]string
	turnOutcomeOrder                  []string
	pendingHistory                    map[string]appServerGatewayPendingHistoryRequest
	historyBudgets                    map[string]appServerGatewayHistoryBudget
	historyContinuations              map[string]time.Time
	allowedThreads                    map[string]appServerGatewayAllowedThread
	globalListCursors                 map[string]gatewayGlobalListCursor
	beforePendingRemember             func()
	beforeManagedComplete             func()
	onAfterResponseClaim              func()
	onStageAAfterPathProbe            func(attempt int)
	onStageBBeforeFinalCommitLock     func(attempt int)
	onStageBAfterFinalLockBeforeWrite func()
	mimiTaskToolsEnabled              bool
	codexExternalWatcher              *codexExternalActivityWatcher
}

type appServerGatewayPendingThreadRequest struct {
	statusProbe            bool
	readStateIDs           map[string]struct{}
	appServerOnly          bool
	pendingSeq             uint64
	clientSinkGen          uint64
	method                 string
	cwd                    string
	scopeID                string
	responseLimit          int64
	responseLimitSet       bool
	globalDiscovery        bool
	upstreamCursor         string
	agySearch              *agyGlobalListSearch
	threadID               string
	itemsTurnID            string
	historyPageChunks      bool
	requireReadValidation  bool
	expectedReadScopeID    string
	expectedReadCWDMissing bool
	managedWorktreePath    string
	createdAt              time.Time
	// expired 表示已超过网关等待时长，客户端早已放弃。登记保留到响应到达或连接
	// 关闭：迟到的成功响应据此丢弃，同 id 的新请求也据此拒绝，不能因为登记消失
	// 就把未裁剪的响应原样放行。
	expired bool
}

type appServerGatewayPendingClientRequest struct {
	notificationThread string
	notificationClient string
	method             string
	createdAt          time.Time
	// expired 与 pendingThreads 同义：客户端已放弃，但上游仍可能回这个 id，
	// 登记保留，id 不可复用，迟到的成功响应丢弃。
	expired bool
}

type appServerGatewayPendingServerRequest struct {
	identity             [32]byte
	independent          bool
	method               string
	threadID             string
	turnID               string
	itemID               string
	requestedPermissions map[string]any
	dynamicToolClaimKey  string
	createdAt            time.Time
}

type appServerGatewayPendingHistoryRequest struct {
	artifactSinkGen   uint64
	forkHTML          htmlForkPageProof
	method            string
	threadID          string
	cwd               string
	cursor            string
	limit             int64
	sortKey           string
	sortDirection     string
	itemsView         string
	useStateDBOnly    string
	refreshHistory    string
	filterFingerprint string
	// continuationQuery 只用于续页记账：同一条页链必须是同一个列表查询。
	continuationQuery string
	includeTurns      bool
	fingerprint       string
	inflightOwner     string
	// redactOnly 请求（thread/resume）只做图片改写，不记预算、不做 cap 阻断：
	// resume 是发消息前的绑定步骤，被阻断会直接废掉大线程的消息发送。
	redactOnly bool
	createdAt  time.Time
}

type appServerGatewayHistoryBudget struct {
	windowStarted time.Time
	requests      int
	requestBytes  int64
	responseBytes int64
	blockedUntil  time.Time
}

type appServerGatewayValidatedParams struct {
	releaseWriterWhenIdle      bool
	cwd                        string
	hasCWD                     bool
	cwdScope                   gatewayScope
	cwdScopeOK                 bool
	rewroteLocalImagePath      bool
	pendingManagedWorktreePath string
}

// gatewayScope 描述一个 cwd 的授权来源。命中 projects allowlist 时是项目作用域，
// 线程可以在同一项目内的子目录间工作；命中 browse_roots 时是“精确目录”作用域，
// scope id 取该目录 canonical 路径的 workspace hash，线程被绑定到这一个目录，
// turn/start 切到 sibling 目录（如 ~/finance → ~/Documents）会因 scope id 不同被拒。
type gatewayScope struct {
	id       string
	realPath string
	project  projects.Project
	browse   bool
	managed  bool
	missing  bool
}

type rawDirectInputState uint8

const (
	rawDirectInputUnknown rawDirectInputState = iota
	rawDirectInputAllow
	rawDirectInputDeny
)

type gatewayThreadRestrictionFloor struct {
	readOnlyPermanent          bool
	readOnlySubagent           bool
	readOnlyBrowseScope        bool
	explicitDirectInputDenied  bool
	explicitDirectInputVersion uint64
	lastUpdated                time.Time
}

type appServerGatewayAllowedThread struct {
	id                   string
	runtimeID            string
	cwd                  string
	scopeID              string
	canAcceptDirectInput bool
	directInputKnown     bool
	readOnly             bool
	// 区分永久只读来源（子会话 / browse_roots 跨作用域 / 其他非缺失只读）、
	// 独立显式禁写约束与瞬态目录缺失（cwdMissing），确保目录恢复仅解除瞬态缺失。
	readOnlySubagent           bool
	readOnlyBrowseScope        bool
	readOnlyPermanent          bool
	explicitDirectInputDenied  bool
	explicitDirectInputVersion uint64
	pushSeededOnly             bool
	// clearPushSeeded 仅在经作用域校验的 thread/read（或 thread/start / thread/fork）响应中置位，
	// 防止普通 thread/list 或 thread/resume 绕过 thread/read 恢复门禁清除 pushSeededOnly。
	clearPushSeeded   bool
	rawDirectInput    rawDirectInputState
	cwdMissing        bool
	autoTitleEligible bool
	lastSeen          time.Time
}

type appServerGatewayThreadWire struct {
	ID                   string                     `json:"id"`
	ThreadID             string                     `json:"threadId"`
	SessionID            string                     `json:"sessionId"`
	CWD                  string                     `json:"cwd"`
	Path                 string                     `json:"path"`
	ParentThreadID       string                     `json:"parentThreadId"`
	CanAcceptDirectInput *bool                      `json:"canAcceptDirectInput"`
	CWDMissing           *bool                      `json:"cwdMissing"`
	Turns                []appServerGatewayTurnWire `json:"turns"`
}

func (r *Router) appServerConfigHandler(w http.ResponseWriter, req *http.Request) {
	if req.Method != http.MethodGet {
		methodNotAllowed(w)
		return
	}
	response := appServerConfigResponse{
		GatewayWSURL: r.appServerGatewayURL(req),
		Runtime:      r.appServerRuntimeMetadata(),
		Projects:     r.projects.List(),
		Policy: appServerPolicyMetadata{
			AllowedMethods: appServerAllowedMethodList(),
			ProjectsSource: "agentd_allowlist",
		},
	}
	if req.URL.Query().Get("runtime") == appServerRuntimeCodexID && response.Runtime.GatewayAvailable {
		// 只为已可用的首选 Codex 返回局部配置。否则同一次请求就返回完整发现供客户端降级。
		response.ConfigScope = appServerRuntimeCodexID
		response.Channels = []appServerChannel{r.codexAppServerChannel(req, true)}
	} else {
		r.refreshClaudeBridgeProbeForConfig()
		response.Channels = r.appServerChannels(req)
	}
	log.Printf("app-server config response remote=%s host=%s projects=%d transport=%s gateway_available=%t", requestRemoteHost(req), req.Host, len(response.Projects), response.Runtime.Transport, response.Runtime.GatewayAvailable)
	writeJSON(w, http.StatusOK, response)
}

func (r *Router) appServerRuntimeMetadata() appServerRuntimeMetadata {
	upstream, _ := r.appServerUpstreamWebSocketURL()
	meta := appServerRuntimeMetadata{
		Type:               firstNonEmpty(r.cfg.Runtime.Type, "codex_app_server"),
		Transport:          firstNonEmpty(r.cfg.AppServer.Transport, "ssh"),
		Managed:            r.cfg.AppServer.Managed,
		GatewayAvailable:   upstream != "",
		UpstreamConfigured: strings.TrimSpace(r.cfg.AppServer.SSHTarget) != "" || strings.TrimSpace(r.cfg.AppServer.Listen) != "",
	}
	return meta
}

func appServerAllowedMethodList() []string {
	return appServerAllowedMethodListForRuntime("codex")
}

func appServerAllowedMethodListForRuntime(runtimeID string) []string {
	allowed := appServerAllowedMethodsForRuntime(runtimeID)
	methods := make([]string, 0, len(allowed))
	for method := range allowed {
		methods = append(methods, method)
	}
	sort.Strings(methods)
	return methods
}

// appServerAllowedMethodsForRuntime 只认登记表里的 runtime，未登记的一律返回空集合。
// 这里刻意不再回退到 Codex 方法表：回退意味着一个拼错或伪造的 runtime 参数就能拿到
// Codex 的全部写方法，而调用方看不出任何异常。新增 runtime 请登记
// appserver_gateway_runtimes.go 的 appServerRuntimeSpecs。
func appServerAllowedMethodsForRuntime(runtimeID string) map[string]struct{} {
	spec, ok := appServerRuntimeSpecFor(runtimeID)
	if !ok {
		return nil
	}
	return spec.Methods
}

func (r *Router) appServerGatewayURL(req *http.Request) string {
	return r.appServerGatewayURLForRuntime(req, "codex")
}

func (r *Router) appServerGatewayURLForRuntime(req *http.Request, runtimeID string) string {
	scheme := "ws"
	if req.TLS != nil || strings.EqualFold(req.Header.Get("X-Forwarded-Proto"), "https") {
		scheme = "wss"
	}
	host := req.Host
	if strings.TrimSpace(host) == "" {
		host = r.cfg.Listen
	}
	values := url.Values{}
	if runtimeID = normalizeAppServerRuntimeID(runtimeID); runtimeID != "" && runtimeID != "codex" {
		values.Set("runtime", runtimeID)
	}
	return (&url.URL{Scheme: scheme, Host: host, Path: appServerGatewayPath, RawQuery: values.Encode()}).String()
}

func (r *Router) codexAppServerChannel(req *http.Request, gatewayAvailable bool) appServerChannel {
	codexSpec, _ := appServerRuntimeSpecFor(appServerRuntimeCodexID)
	codexSpec.Capabilities.ReleaseWriterWhenIdle = r.supportsCodexIdleRelease()
	codexSpec.Capabilities.AppServerOnlyReads = gatewayAvailable
	codexSpec.Capabilities.DesktopHandoff = gatewayAvailable && r.supportsDesktopHandoff()
	return appServerChannel{
		ID:               codexSpec.ID,
		RuntimeID:        codexSpec.ID,
		Title:            "Codex",
		Provider:         "openai",
		Type:             "codex_app_server",
		Protocol:         "app_server_jsonrpc_ws",
		Enabled:          true,
		GatewayWSURL:     r.appServerGatewayURLForRuntime(req, codexSpec.ID),
		GatewayAvailable: gatewayAvailable,
		Managed:          false,
		Lifecycle:        "shared_ssh",
		Methods:          appServerAllowedMethodListForRuntime(codexSpec.ID),
		Capabilities:     codexSpec.Capabilities,
		Policy:           codexSpec.Policy,
	}
}

func (r *Router) appServerChannels(req *http.Request) []appServerChannel {
	// 方法白名单、能力与权限一律从 runtime 登记表取，channel 只补各自独有的运行态信息。
	var channels []appServerChannel
	if r.cfg.Codex.IsEnabled() {
		codexUpstream, _ := r.appServerUpstreamWebSocketURL()
		channels = append(channels, r.codexAppServerChannel(req, codexUpstream != ""))
	}
	if r.cfg.Claude.Enabled {
		claudeSpec, _ := appServerRuntimeSpecFor(appServerRuntimeClaudeID)
		probe := r.claudeBridgeProbe()
		claudeRateLimitsAvailable := probe.supportsMethod("account/rateLimits/read", claudebridge.IsSupported)
		claudeMethods := appServerAllowedMethodListForRuntime(claudeSpec.ID)
		// 完全访问只在 bridge 支持时声明；登记表给的是可靠基线，
		// 这里按探测结果上调。
		claudeFullAccessAvailable := probe.fullAccessAvailable()
		if probe.Adapter != nil {
			// SDK 适配器按自己的声明裁剪方法，没实现的方法不能出现在客户端菜单里。
			claudeMethods = filterAppServerMethods(claudeMethods, probe.Adapter.Supports)
		}
		if !claudeRateLimitsAvailable {
			claudeMethods = removeAppServerMethod(claudeMethods, "account/rateLimits/read")
		}
		if !probe.supportsMethod("thread/items/list", claudebridge.SupportsThreadItemsList) {
			claudeMethods = removeAppServerMethod(claudeMethods, "thread/items/list")
		}
		if !probe.supportsMethod("slashCommand/list", func(string) bool { return false }) {
			claudeMethods = removeAppServerMethod(claudeMethods, "slashCommand/list")
		}
		if !probe.supportsClaudeSkillsList() {
			claudeMethods = removeAppServerMethod(claudeMethods, "skills/list")
		}
		if !probe.supportsClaudeHandoff() {
			claudeMethods = removeAppServerMethod(claudeMethods, claudeHandoffPrepare)
			claudeMethods = removeAppServerMethod(claudeMethods, claudeHandoffFinish)
		}
		claudeTakeoverAvailable := probe.supportsMethod("thread/takeover", claudebridge.SupportsThreadTakeover)
		if !claudeTakeoverAvailable {
			claudeMethods = removeAppServerMethod(claudeMethods, "thread/takeover")
		}
		// RateLimits 的登记基线是 false，实际是否可用由 bridge 探测决定。
		claudeCapabilities := claudeSpec.Capabilities
		claudeCapabilities.RateLimits = claudeRateLimitsAvailable
		// 手动接管（#482）同样由 bridge 探测决定，登记表只给不依赖探测的基线。
		claudeCapabilities.IdleTakeover = claudeTakeoverAvailable
		claudeCapabilities.ClaudeHandoff = probe.supportsClaudeHandoff()
		// 权限档位同样以登记表为基线，只在 bridge 支持完全访问时上调；显式复制切片，
		// 避免 append 写回登记表的底层数组而影响后续请求。
		claudePolicy := claudeSpec.Policy
		claudePolicy.ApprovalPolicies = append([]string{}, claudePolicy.ApprovalPolicies...)
		claudePolicy.SandboxModes = append([]string{}, claudePolicy.SandboxModes...)
		if claudeFullAccessAvailable {
			claudePolicy.ApprovalPolicies = append(claudePolicy.ApprovalPolicies, "never")
			claudePolicy.SandboxModes = append(claudePolicy.SandboxModes, "danger-full-access")
		}
		channels = append(channels, appServerChannel{
			ID:               claudeSpec.ID,
			RuntimeID:        claudeSpec.ID,
			Title:            "Claude Code",
			Provider:         "anthropic",
			Type:             "claude_code_bridge",
			Protocol:         "app_server_jsonrpc_stdio_v1",
			Enabled:          true,
			GatewayWSURL:     r.appServerGatewayURLForRuntime(req, claudeSpec.ID),
			GatewayAvailable: probe.Healthy,
			Managed:          false,
			Experimental:     claudeSpec.Experimental,
			Lifecycle:        "per_connection",
			Bridge: &appServerBridgeMetadata{
				Name:           probe.bridgeName(),
				Version:        probe.Version,
				MinimumVersion: claudebridge.MinimumVersion,
				Path:           probe.Path,
				Status:         probe.Status,
				Healthy:        probe.Healthy,
				LastProbeError: probe.Error,
				Fix:            claudeBridgeFix(probe),
			},
			Methods:      claudeMethods,
			Capabilities: claudeCapabilities,
			Policy:       claudePolicy,
		})
	}
	if r.cfg.Agy.Enabled {
		channels = append(channels, r.agyChannelConfig(req))
	}
	if r.cfg.Pi.Enabled {
		channels = append(channels, r.piChannelConfig(req))
	}
	if r.cfg.DeepSeek.Enabled {
		// Harness 原生通道不是 app-server runtime，不登记进 appServerRuntimeSpecs，
		// 也不允许落回 /api/app-server/ws。channel 这里只声明三件彼此独立的事实：
		// 用户已启用（Enabled）、本 agentd 认识 native-v1（Protocol）、中继入口存在
		// （GatewayAvailable）。Harness 当前是否健康由移动端实际探测 /api/harness/rpc；
		// 离线不能把协议偷偷切回旧 app-server 路径。
		channels = append(channels, appServerChannel{
			ID:               "deepseek",
			RuntimeID:        "deepseek",
			Title:            "DeepSeek Harness",
			Provider:         "deepseek",
			Type:             "harness_native",
			Protocol:         "harness_native_v1",
			Enabled:          true,
			GatewayWSURL:     r.harnessNativeGatewayURL(req),
			GatewayAvailable: true,
			Managed:          false,
			Lifecycle:        "shared_native_client",
			Methods: []string{
				"session/list", "session/search", "session/modelCatalog", "session/page",
				"session/create", "session/selectModel", "session/prompt", "session/cancel",
				"session/follow", "$events", "$events/result",
			},
			Capabilities: appServerChannelCapability{
				MemberRead:       true,
				Streaming:        true,
				History:          true,
				ApprovalRequests: true,
			},
			Policy: appServerChannelPolicy{
				ApprovalPolicies: []string{"never"},
				SandboxModes:     []string{"danger-full-access"},
				NetworkAccess:    false,
				CWDScope:         "agentd_allowlist",
			},
		})
	}
	return channels
}

func (r *Router) harnessNativeGatewayURL(req *http.Request) string {
	scheme := "ws"
	if req.TLS != nil || strings.EqualFold(req.Header.Get("X-Forwarded-Proto"), "https") {
		scheme = "wss"
	}
	host := req.Host
	if strings.TrimSpace(host) == "" {
		host = r.cfg.Listen
	}
	return (&url.URL{Scheme: scheme, Host: host, Path: "/api/harness/ws"}).String()
}

func removeAppServerMethod(methods []string, removed string) []string {
	filtered := make([]string, 0, len(methods))
	for _, method := range methods {
		if method != removed {
			filtered = append(filtered, method)
		}
	}
	return filtered
}

func filterAppServerMethods(methods []string, keep func(string) bool) []string {
	filtered := make([]string, 0, len(methods))
	for _, method := range methods {
		if keep(method) {
			filtered = append(filtered, method)
		}
	}
	return filtered
}

func (r *Router) appServerGatewayWS(w http.ResponseWriter, req *http.Request) {
	if req.Method != http.MethodGet {
		methodNotAllowed(w)
		return
	}
	if !sameOriginOrNoOrigin(req) {
		writeError(w, http.StatusForbidden, "Origin 不允许访问 app-server gateway")
		return
	}
	runtimeID := normalizeAppServerRuntimeID(req.URL.Query().Get("runtime"))
	switch runtimeID {
	case appServerRuntimeCodexID:
		r.appServerCodexGatewayWS(w, req)
	case appServerRuntimeClaudeID:
		r.appServerClaudeGatewayWS(w, req)
	case appServerRuntimeAgyID:
		r.appServerAgyGatewayWS(w, req)
	case appServerRuntimePiID:
		r.appServerPiGatewayWS(w, req)
	default:
		writeError(w, http.StatusBadRequest, "未知 app-server runtime："+runtimeID)
	}
}

func (r *Router) appServerCodexGatewayWS(w http.ResponseWriter, req *http.Request) {
	if !r.cfg.Codex.IsEnabled() {
		writeError(w, http.StatusServiceUnavailable, "Codex 已在 Mimi 中关闭")
		return
	}
	// 必须先验证外侧请求确实要升级 WebSocket。普通 GET 或畸形握手不能触发本机
	// app-server 拨号，否则一个有效的外侧 token 就能被用来批量消耗 upstream 连接。
	if !websocket.IsWebSocketUpgrade(req) {
		writeError(w, http.StatusBadRequest, "app-server gateway 需要 WebSocket Upgrade")
		return
	}
	gateway, gatewayCtx, err := r.acquireCodexGateway(req.Context())
	if errors.Is(err, errCodexGatewayClosing) {
		writeError(w, http.StatusServiceUnavailable, "Codex gateway 正在关闭")
		return
	}
	if errors.Is(err, errCodexGatewayFull) {
		w.Header().Set("Retry-After", "1")
		writeError(w, http.StatusTooManyRequests, "Codex gateway 连接数已达上限，请稍后重试")
		return
	}
	if err != nil {
		writeError(w, http.StatusServiceUnavailable, "Codex gateway 暂时不可用")
		return
	}
	defer r.releaseCodexGateway(gateway)
	req = req.WithContext(gatewayCtx)

	client, err := r.upgrader.Upgrade(w, req, nil)
	if err != nil {
		log.Printf("app-server gateway ws upgrade failed err=%v", err)
		return
	}
	defer client.Close()
	if !gateway.attachClient(client) {
		return
	}
	defer r.bindHTMLClient(client, req)()

	// 具名会话可能已经有存活的 broker。命中时完全跳过拨号：复用同一条上游连接，
	// 离线期间登记的审批请求 id 才继续有效，重连后可以直接重放。
	brokerKey := ""
	if r.codexGatewayBrokerEnabled() {
		brokerKey = codexGatewayBrokerKey(req)
	}
	if brokerKey != "" && r.serveAttachedCodexGatewayBroker(req, client, brokerKey) {
		return
	}

	// Transport lookup can start an SSH preparation retry. Only a newly
	// upgraded client that needs an upstream connection should trigger it.
	upstreamURL, err := r.appServerUpstreamWebSocketURL()
	if err != nil {
		// 底层错误可能带配置内容；外侧只返回可操作但不泄漏本机信息的固定文案。
		writeCodexGatewayRuntimeError(client, "CODEX_UPSTREAM_UNAVAILABLE", "Codex app-server 上游配置不可用，请在电脑运行 agentd doctor")
		return
	}
	upstreamHeaders, err := r.appServerUpstreamHeaders()
	if err != nil {
		// token file 错误通常含电脑绝对路径，不能回显给移动端。
		writeCodexGatewayRuntimeError(client, "CODEX_UPSTREAM_UNAVAILABLE", "Codex app-server 上游鉴权不可用，请在电脑运行 agentd doctor")
		return
	}
	dialer, err := r.appServerUpstreamDialer(4 * time.Second)
	if err != nil {
		writeCodexGatewayRuntimeError(client, "CODEX_UPSTREAM_UNAVAILABLE", "Codex app-server 上游配置不可用，请在电脑运行 agentd doctor")
		return
	}

	// 正常链路直接建立这一条连接，避免为每个移动端连接额外创建 readiness proxy。
	// 只有首次拨号失败时才进入带 single-flight 的 Socket 探测/bootstrap，然后重试一次。
	// 外侧握手必须先成功，畸形请求和超额连接不能触发任何 SSH 子进程。
	dialUpstream := func() (*websocket.Conn, time.Duration, error) {
		dialStart := time.Now()
		conn, response, dialErr := dialer.DialContext(gatewayCtx, upstreamURL, upstreamHeaders)
		if response != nil && response.Body != nil {
			_ = response.Body.Close()
		}
		return conn, time.Since(dialStart), dialErr
	}
	upstream, dialDuration, err := dialUpstream()
	if err != nil {
		readyCtx, cancelReady := context.WithTimeout(gatewayCtx, 15*time.Second)
		readyErr := r.appServerSSH.EnsureReady(readyCtx)
		cancelReady()
		if readyErr == nil {
			upstream, dialDuration, err = dialUpstream()
		} else {
			err = readyErr
		}
	}
	if err != nil {
		r.monitor.recordGatewayDialFailure(dialDuration, err)
		writeCodexGatewayRuntimeError(client, "CODEX_UPSTREAM_UNAVAILABLE", "Codex app-server 暂时不可用，请稍后重试")
		return
	}
	// broker 接管后上游连接要比这次 HTTP 请求活得更久，不能由 handler 关闭。
	upstreamOwnedByBroker := false
	defer func() {
		if !upstreamOwnedByBroker {
			upstream.Close()
		}
	}()

	log.Printf("app-server gateway connected upstream=%s", sanitizeGatewayURL(upstreamURL))
	defer r.trackConnectedClient(req, appServerRuntimeCodexID)()
	monitor := r.monitor.startGatewayConnection(requestRemoteHost(req), req.Host, sanitizeGatewayURL(upstreamURL), dialDuration)
	if brokerKey != "" && r.serveNewCodexGatewayBroker(req, client, upstream, monitor, brokerKey) {
		upstreamOwnedByBroker = true
		return
	}
	if !gateway.attachUpstream(upstream) {
		return
	}
	r.proxyAppServerGateway(gatewayCtx, client, upstream, monitor)
}

func (r *Router) acquireCodexGateway(parent context.Context) (*codexGatewayConnection, context.Context, error) {
	if r == nil {
		return nil, nil, errors.New("Codex gateway 未初始化")
	}
	if parent == nil {
		parent = context.Background()
	}
	r.codexGatewayMu.Lock()
	defer r.codexGatewayMu.Unlock()
	if r.codexGatewayClosing {
		return nil, nil, errCodexGatewayClosing
	}
	if len(r.codexGateways) >= appServerGatewayMaxConnections {
		return nil, nil, errCodexGatewayFull
	}
	if r.codexGateways == nil {
		r.codexGateways = map[uint64]*codexGatewayConnection{}
	}
	ctx, cancel := context.WithCancel(parent)
	r.codexGatewayNextID++
	connection := &codexGatewayConnection{cancel: cancel}
	r.codexGateways[r.codexGatewayNextID] = connection
	r.codexGatewayWG.Add(1)
	return connection, ctx, nil
}

func (r *Router) releaseCodexGateway(connection *codexGatewayConnection) {
	if r == nil || connection == nil {
		return
	}
	connection.close()
	r.codexGatewayMu.Lock()
	for id, current := range r.codexGateways {
		if current == connection {
			delete(r.codexGateways, id)
			r.codexGatewayWG.Done()
			break
		}
	}
	r.codexGatewayMu.Unlock()
}

func (r *Router) shutdownCodexGateways() {
	if r == nil {
		return
	}
	r.codexGatewayMu.Lock()
	r.codexGatewayClosing = true
	connections := make([]*codexGatewayConnection, 0, len(r.codexGateways))
	for _, connection := range r.codexGateways {
		connections = append(connections, connection)
	}
	r.codexGatewayMu.Unlock()

	r.shutdownApprovalObservers()

	var cleanup sync.WaitGroup
	cleanup.Add(len(connections))
	for _, connection := range connections {
		go func() {
			defer cleanup.Done()
			connection.close()
		}()
	}
	if transport, ok := r.appServerSSH.(interface{ Shutdown() }); ok {
		cleanup.Add(1)
		go func() {
			defer cleanup.Done()
			transport.Shutdown()
		}()
	}
	done := make(chan struct{})
	go func() {
		cleanup.Wait()
		r.codexGatewayWG.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(appServerGatewayShutdownWait):
		log.Printf("Codex gateway 关闭等待超时 active=%d", r.activeCodexGatewayCount())
	}
}

func (r *Router) activeCodexGatewayCount() int {
	if r == nil {
		return 0
	}
	r.codexGatewayMu.Lock()
	defer r.codexGatewayMu.Unlock()
	return len(r.codexGateways)
}

func writeCodexGatewayRuntimeError(conn *websocket.Conn, code string, message string) {
	payload, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      nil,
		"error": map[string]any{
			"code":    appServerPolicyErrorCode,
			"message": code + ": " + message,
			"data": map[string]any{
				"reason": strings.ToLower(code),
			},
		},
	})
	if err != nil {
		return
	}
	_ = conn.SetWriteDeadline(time.Now().Add(appServerGatewayWriteWindow))
	_ = conn.WriteMessage(websocket.TextMessage, payload)
}

func (r *Router) appServerUpstreamWebSocketURL() (string, error) {
	if !r.cfg.Codex.IsEnabled() {
		return "", fmt.Errorf("Codex 已在 Mimi 中关闭")
	}
	if r.appServerSSH == nil {
		return "", fmt.Errorf("app_server transport 未配置")
	}
	return r.appServerSSH.WebSocketURL()
}

func (r *Router) appServerUpstreamHeaders() (http.Header, error) {
	if r.appServerSSH == nil {
		return nil, fmt.Errorf("app_server transport 未配置")
	}
	return r.appServerSSH.WebSocketHeaders()
}

func (r *Router) appServerUpstreamDialer(timeout time.Duration) (websocket.Dialer, error) {
	if r.appServerSSH == nil {
		return websocket.Dialer{}, fmt.Errorf("app_server transport 未配置")
	}
	return r.appServerSSH.WebSocketDialer(timeout)
}
