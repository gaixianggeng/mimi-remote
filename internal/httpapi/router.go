package httpapi

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"

	"github.com/gaixianggeng/mimi-remote/internal/appserver"
	"github.com/gaixianggeng/mimi-remote/internal/auth"
	"github.com/gaixianggeng/mimi-remote/internal/codexhistory"
	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/diagnosticlog"
	"github.com/gaixianggeng/mimi-remote/internal/doctor"
	"github.com/gaixianggeng/mimi-remote/internal/dot"
	"github.com/gaixianggeng/mimi-remote/internal/hostinfo"
	"github.com/gaixianggeng/mimi-remote/internal/networkaccess"
	"github.com/gaixianggeng/mimi-remote/internal/projects"
	"github.com/gaixianggeng/mimi-remote/internal/protocolcontract"
	"github.com/gaixianggeng/mimi-remote/internal/pushbridge"
	"github.com/gaixianggeng/mimi-remote/internal/setup"
	"github.com/gaixianggeng/mimi-remote/internal/tailscaleinfo"
)

type Router struct {
	desktopHandoff desktopHandoffControl
	projectPicker  projectPickerProbe
	// codexWriterLocks 只在本机共享 App Server 上存在：SSH 与 Windows 受管模式没有可读的锁目录。
	codexWriterLocks gatewayWriterLockInspector

	cfg            config.Config
	configPath     string
	projects       *projects.Registry
	doctor         *doctor.Checker
	auth           auth.Authenticator
	version        string
	installationID string
	upgrader       websocket.Upgrader
	monitor        *relayMonitor
	clients        connectedClientRegistry
	historyMedia   *appServerHistoryMediaStore
	artifacts      htmlArtifactRegistry
	historyOutput  *appServerHistoryMediaStore
	fileUploads    *fileUploadStore
	// sessionFileGrants 记录已授权会话里 AI 提到的临时目录文件，供 /api/files/read 精确放行。
	sessionFileGrants *sessionFileGrantStore
	capabilities      capabilityRegistry
	// tailscalePathLookup 只在连接验证/测速时读取一次本机 Tailscale 状态。
	// 使用可注入函数既避免常驻轮询，也让无 Tailscale 环境下的接口行为可测试。
	tailscalePathLookup tailscaleNetworkPathLookup
	networkAvailability func(context.Context) (bool, bool)
	pairingGeneration   func() string
	directCandidate     func(context.Context, string, config.Config, setup.PairingNetwork) (setup.Result, error)
	directReachable     func(context.Context, *net.TCPAddr) bool
	confirmLANPolicy    func(context.Context) string
	lanPolicyDiagnostic func() string
	// tailscaleHostResolver 只缓存 MagicDNS 路由元数据。installationID 仍是唯一身份边界；
	// 名称变化只会影响下一次候选连接，不会创建或合并 ConnectionProfile。
	tailscaleHostLookup func(context.Context) tailscaleinfo.Host
	// hostDeviceNameLookup 只负责 /api/version 的展示用设备名。Tailcat 与局域网宿主
	// 没有 Tailscale 名称，客户端据此在用户未自定义名字时显示真实设备名。nil 或空值时
	// 不宣告该字段，客户端继续按原有回退显示地址。
	hostDeviceNameLookup func(context.Context) string
	// Explicit doctor requests share a bounded upstream probe.
	upstreamReadiness *appServerReadinessProbe
	// runtimeStatus 只服务本机菜单栏。额度探测可能访问 OAuth/Keychain 和 provider，
	// 必须后台 single-flight 刷新，不能阻塞 readiness 或并发创建无上限连接。
	runtimeStatus  *runtimeStatusSnapshotCache
	runtimeWorkers runtimeProbeWorkers
	pairingStatus  *runtimeStatusSnapshotCache
	pairingWorkers runtimeProbeWorkers
	// autoThreadTitles 在 Mac 端串行生成新会话标题。它使用独立的 loopback
	// app-server 连接，不能阻塞或消费移动端 gateway 的 JSON-RPC 响应。
	autoThreadTitles autoThreadTitleScheduler
	// autoThreadTitleThreads 记录内部 ephemeral thread 的短期 tombstone。
	// app-server 会让已初始化连接监听新 thread，Gateway 必须据此丢弃内部标题 Turn 的事件。
	autoThreadTitleThreadsMu sync.Mutex
	autoThreadTitleThreads   map[string]time.Time
	// Codex app-server 由 serve 层启动、由 Router 探测。单独保存真实子进程启动时间，
	// 让菜单栏展示运行时长，而不是误用 agentd 或 Mac App 自身的存活时间。
	runtimeProcessMu      sync.RWMutex
	codexRuntimeStartedAt time.Time
	// Codex 连接探测与额度读取共用一个 app-server 会话。额度偶发超时时保留最近一次
	// 脱敏窗口，避免菜单把三个圆环整块移除；缓存只存百分比和重置时间，不含账号信息。
	codexRuntimeQuotaMu        sync.RWMutex
	codexRuntimeQuota          *runtimeRateLimits
	codexRuntimeQuotaCheckedAt time.Time
	// 菜单只为 Claude 额度等待很短时间；慢查询完成后把脱敏结果留在 Router，
	// 下一轮状态刷新无需依赖已经断开的匿名 bridge connection。
	claudeRuntimeQuotaMu        sync.RWMutex
	claudeRuntimeQuota          *runtimeRateLimits
	claudeRuntimeQuotaCheckedAt time.Time
	// Antigravity (agy) 额度同样按短展示预算探测并在 Router 内缓存脱敏窗口。
	// 与账户探测共用 agyMu，停用时原子清除额度并拒绝写入晚到的结果。
	agyRuntimeQuota          *runtimeRateLimits
	agyRuntimeQuotaCheckedAt time.Time
	// Token 活动只是低频展示数据。缓存成功响应可以让 iOS 重进「我的」页或重连后
	// 立即拿到最近快照，避免每次都等待 account/usage/read 的慢查询。
	accountTokenUsageMu                 sync.RWMutex
	accountTokenUsageResult             json.RawMessage
	accountTokenUsageCachedAt           time.Time
	accountTokenUsageCacheTTL           time.Duration
	gatewayThreadsMu                    sync.Mutex
	gatewayThreads                      map[string]appServerGatewayAllowedThread
	gatewayThreadsMutationEpoch         uint64
	nextGatewayThreadDirectInputVersion uint64
	gatewayThreadRestrictions           map[string]gatewayThreadRestrictionFloor
	gatewayRestrictionEvictionEpoch     uint64
	gatewayGitOwnership                 gatewayGitOwnershipCache
	mimiTaskClaimsMu                    sync.Mutex
	mimiTaskClaims                      map[string]mimiTaskDynamicClaim
	codexGatewayMu                      sync.Mutex
	codexGatewayClosing                 bool
	codexGatewayNextID                  uint64
	codexGateways                       map[uint64]*codexGatewayConnection
	codexGatewayWG                      sync.WaitGroup
	appServerSSH                        AppServerTransport
	sharedLocalSocketSafety             func() error
	// codexBrokers 让具名 gateway 会话的上游连接在客户端离线后有界存活，
	// iOS 退到后台期间仍能接住待审批反向请求。它不持久化：agentd 重启后
	// 全部消失，上游请求继续 fail closed。
	codexBrokersClosing bool
	codexBrokerMu       sync.Mutex
	codexBrokers        map[string]*codexGatewayBroker
	codexNotifications  *codexNotificationObserver
	resultPreviews      notificationResultCache
	// push 是锁屏审批提醒（MIM-112）的安全层。nil 或未启用时所有入口都是空操作。
	push *pushbridge.Manager
	// claudeObservers 让 Claude bridge 会话在移动端离线后仍被观察；否则 agentd
	// 看不到期间到达的审批请求，也就无从提醒。
	claudeObserversClosing bool
	claudeObserverMu       sync.Mutex
	claudeObservers        map[string]*claudeApprovalObserver
	// claudeObserverEpochs 让前台 attach 与断线 observer 安装共享同一个代际门。
	// 新连接先递增代际，旧 handler 随后到达时就不能再发布 observer。
	claudeObserverEpochs       map[string]uint64
	gatewayHistoryBudgetMu     sync.Mutex
	gatewayHistoryGlobalBudget appServerGatewayHistoryBudget
	claudeMu                   sync.Mutex
	claudeInspectMu            sync.Mutex
	claudeProbe                appServerBridgeProbe
	claudeProbeGen             uint64
	claudeCode                 claudeCodeVersionCache
	claudeBgRefreshRunning     bool
	claudeBgClosed             bool
	claudeBgCtx                context.Context
	claudeBgCancel             context.CancelFunc
	claudeBgWG                 sync.WaitGroup
	activeClaudeBridge         int
	// claudeForeground 按具名会话登记当前前台连接，由 claudeMu 保护。
	claudeForeground    map[string]*claudeForegroundLease
	claudeBridge        *claudeBridgeSupervisor
	agyMu               sync.Mutex
	agyInspectMu        sync.Mutex
	agyAdapterMu        sync.Mutex
	agyAdapterAccount   agyAccountKey // agyMu
	agyProbe            agyAdapterProbe
	agyAuth             agyAuthProbeCache
	agyMissingEpoch     uint64 // agyMu
	agyManualWaiting    int    // agyMu
	agyBgRefreshRunning bool   // agyMu
	agyBgClosed         bool   // agyMu
	agyBgCtx            context.Context
	agyBgCancel         context.CancelFunc
	agyBgRunCancel      context.CancelFunc // agyMu
	agyBgWG             sync.WaitGroup
	activeAgySessions   int
	agyForeground       map[string]*claudeForegroundLease
	agyAdapter          *claudeBridgeSupervisor
	piAdapter           *claudeBridgeSupervisor
	piMu                sync.Mutex
	piClients           map[string]*websocket.Conn
	// Harness 原生资源由独立 owner 关闭和限流，Router 只负责入口与组合。
	// harnessTurnPush 在手机离线后继续观察经 Mimi 提交的 DeepSeek 回合，结束时推送提醒。
	harnessNative     harnessNativeResources
	harnessTurnPush   harnessTurnPushWatchers
	tailcat           tailcatSidecar
	managedPairing    managedPairingService
	tailcatLocalToken string
	// 覆盖一次远程升级的完整流程，防止本机控制或自建 claim 在确认检查后插队。
	tailcatControlMu                     sync.Mutex
	tailcatActivation                    tailcatActivationStore
	managedWorktreesMu                   sync.Mutex
	managedWorktrees                     map[string]managedWorktree
	managedWorktreeColdCache             map[string]managedWorktree
	managedWorktreePendingRegistryDelete map[string]pendingRegistryDeleteEntry
	managedWorktreeDeleting              map[string]int
	managedWorktreeRecentDeletions       []deletedManagedWorktreeRecord
	managedWorktreeDeletionFloorEpoch    uint64
	managedWorktreeNextGen               atomic.Uint64
	managedWorktreeLifecycleEpoch        atomic.Uint64
	// managedWorktreeCommitMu 仅保护纯内存生命周期提交边界（微秒级，绝不跨 Git/磁盘 I/O 持有），
	// 与串行慢速批量清理的 managedWorktreeCleanupMu 分离，避免无关会话列表被慢速清理阻塞。
	managedWorktreeCommitMu       sync.Mutex
	managedWorktreeCleanupMu      sync.Mutex
	managedWorktreeCleanupPlans   map[string]worktreeCleanupPlan
	managedWorktreeCleanupDelete  managedWorktreeCleanupDeleteFunc
	managedWorktreePendingUses    map[string]int
	managedWorktreeRegistryRemove func(string) error
	// TestFlight 发布会持续数分钟，使用内存任务保存当前进度，避免让移动端 HTTP 请求长时间挂起。
	gitTestFlightMu   sync.Mutex
	gitTestFlightJobs map[string]*gitTestFlightReleaseJob
	// harnessNativeUpstream 是 /api/harness/rpc 的上游接缝。
	//
	// 生产路径留空：中继按请求从 cfg.DeepSeek 建连并认证。非空时完全替代真实连接，
	// 供同包测试注入 Spy——被拒的调用必须证明"没有触达 Harness"，而这件事只能靠
	// 一个可观测的替身来断言。
	harnessNativeUpstream func(context.Context) (harnessNativeRPCUpstream, error)
	// deepSeekCredential 在 Harness 重启换了启动 token 后，为受管连接换上新凭据。零值可用。
	deepSeekCredential deepSeekCredentialRenewal
	shutdownOnce       sync.Once
	diagnosticLogs     DiagnosticLogController
}

// RouterOptions 只承载必须在构造时固定的进程级资源路径。
// 空持久化路径保持纯内存行为，供普通测试和嵌入式调用使用；agentd 生产入口
// 必须注入真实配置与私有状态路径。
type RouterOptions struct {
	Dot                    *dot.Store
	BoundListeners         []net.Listener
	ConfigPath             string
	EnableHostMetadata     bool
	NetworkAvailability    func(context.Context) (bool, bool)
	ConfirmLANPolicy       func(context.Context) string
	LANPolicyDiagnostic    func() string
	AppServerSSH           AppServerTransport
	DiagnosticLogs         DiagnosticLogController
	DiagnosticControlToken string
	tailcat                tailcatSidecar
	// managedPairing 只供同包测试注入；生产值使用官方控制面和本机 0600 状态。
	managedPairing managedPairingService
	// tailcatLocalToken 只供同包测试注入；生产值来自配置目录中的 0600 文件。
	tailcatLocalToken string
}

// AppServerTransport 为 Codex gateway 和主动诊断提供上游连接。
type AppServerTransport interface {
	EnsureReady(context.Context) error
	WebSocketURL() (string, error)
	WebSocketHeaders() (http.Header, error)
	WebSocketDialer(time.Duration) (websocket.Dialer, error)
}

// NewRouterWithInstallationIDAndOptions 由拥有进程生命周期的入口使用。
// 它返回 Router，确保调用方能关闭常驻 Claude bridge 等进程级资源。
func NewRouterWithInstallationIDAndOptions(
	cfg config.Config,
	registry *projects.Registry,
	checker *doctor.Checker,
	version string,
	installationID string,
	options RouterOptions,
) (http.Handler, *Router) {
	if options.NetworkAvailability == nil {
		options.NetworkAvailability = networkaccess.AvailabilityContext
	}
	fileUploads := newFileUploadStore(defaultFileUploadRoot())
	tailcat := options.tailcat
	if tailcat == nil {
		tailcat = newTailcatSidecarSupervisor(cfg, options.ConfigPath)
	}
	managedPairing := options.managedPairing
	if managedPairing == nil {
		managedPairing = newDefaultManagedPairingController(options.ConfigPath, installationID, tailcat)
	}
	if supervisor, ok := tailcat.(*tailcatSidecarSupervisor); ok && managedPairing != nil {
		// 托管白名单只在辅助程序内存中，重启后立即重放，不等 5 分钟轮询。
		supervisor.setRestartHandler(func(ctx context.Context) {
			if err := managedPairing.Sync(ctx); err != nil {
				log.Printf("tailcat sidecar: 重启后同步托管策略失败，等待下次轮询")
			}
		})
	}
	tailcatLocalToken := strings.TrimSpace(options.tailcatLocalToken)
	if tailcatLocalToken == "" {
		tailcatLocalToken, _ = ReadTailcatLocalControlToken(options.ConfigPath)
	}
	r := &Router{
		desktopHandoff: desktopHandoffControl{run: bundledDesktopControl()},
		cfg:            cfg,
		configPath:     options.ConfigPath,
		projects:       registry,
		doctor:         checker,
		installationID: installationID,
		auth: auth.NewWithOptions(cfg.Auth.Token, cfg.DevInsecure, auth.Options{
			AllowQueryToken: cfg.Auth.AllowQueryToken,
		}),
		version: version,
		upgrader: websocket.Upgrader{
			CheckOrigin: sameOriginOrNoOrigin,
		},
		monitor:                     newRelayMonitor(),
		historyMedia:                newAppServerHistoryMediaStore(),
		historyOutput:               newAppServerHistoryOutputStore(),
		fileUploads:                 fileUploads,
		sessionFileGrants:           newSessionFileGrantStore(),
		capabilities:                newCapabilityRegistry(cfg, fileUploads),
		tailscalePathLookup:         defaultTailscaleNetworkPathLookup,
		networkAvailability:         options.NetworkAvailability,
		confirmLANPolicy:            options.ConfirmLANPolicy,
		lanPolicyDiagnostic:         options.LANPolicyDiagnostic,
		gatewayThreads:              map[string]appServerGatewayAllowedThread{},
		codexGateways:               map[uint64]*codexGatewayConnection{},
		managedWorktrees:            map[string]managedWorktree{},
		managedWorktreeCleanupPlans: map[string]worktreeCleanupPlan{},
		managedWorktreePendingUses:  map[string]int{},
		gitTestFlightJobs:           map[string]*gitTestFlightReleaseJob{},
		accountTokenUsageCacheTTL:   defaultAccountTokenUsageCacheTTL,
		claudeBridge:                newClaudeBridgeSupervisor(),
		agyAdapter:                  newAgyAdapterSupervisor(),
		piAdapter:                   newResidentAdapterSupervisor(residentAdapterSupervisorConfig{RuntimeID: appServerRuntimePiID, DisplayName: "Pi adapter"}),
		piClients:                   make(map[string]*websocket.Conn),
		tailcat:                     tailcat,
		managedPairing:              managedPairing,
		tailcatLocalToken:           tailcatLocalToken,
		appServerSSH:                options.AppServerSSH,
		diagnosticLogs:              options.DiagnosticLogs,
	}
	r.pairingGeneration = r.appliedPairingGeneration
	r.directCandidate = setup.DirectPairCandidate
	r.directReachable = func(ctx context.Context, addr *net.TCPAddr) bool {
		return networkaccess.DirectListenerReachable(ctx, options.BoundListeners, addr)
	}
	r.upstreamReadiness = newAppServerReadinessProbe(r.probeAppServerUpstream)
	r.runtimeStatus = newRuntimeStatusSnapshotCache(r.refreshRuntimeStatus, r.runtimeStatusPlaceholder)
	r.pairingStatus = newRuntimeStatusSnapshotCache(func(ctx context.Context) runtimeStatusResponse {
		return r.refreshPairingAssistants(ctx, explicitPairing)
	}, func() runtimeStatusResponse { return runtimeStatusResponse{} })
	r.pairingStatus.passivePairingProbe = func(ctx context.Context) runtimeStatusResponse {
		return r.refreshPairingAssistants(ctx, passivePairing)
	}
	r.pairingStatus.timeout = pairingRefreshTimeout
	if cfg.Codex.IsEnabled() && strings.EqualFold(strings.TrimSpace(cfg.AppServer.Transport), "local") {
		if home, ok := cfg.EffectiveLocalCodexHome(); ok {
			r.codexWriterLocks = appserver.NewWriterLockInspector(home)
		}
	}
	if cfg.Codex.IsEnabled() && cfg.AppServer.AutoTitle {
		r.autoThreadTitles = newAutoThreadTitleCoordinator(
			newCodexAutoThreadTitleGenerator(r),
			autoThreadTitleTimeout,
		)
	}
	r.push = newPushManager(pushManagerConfig{
		Enabled:         cfg.Push.Enabled,
		ProviderURL:     cfg.Push.ProviderURL,
		Environment:     cfg.Push.Environment,
		InstallationID:  installationID,
		DeviceStorePath: pushDeviceStorePath(options.ConfigPath),
		RouteStorePath:  pushRouteStorePath(options.ConfigPath),
		// 活动票据与设备注册表同目录（#830）。
		ActivityTicketStorePath: pushLiveActivityStorePath(options.ConfigPath),
	})
	if r.pushEnabled() && cfg.Codex.IsEnabled() {
		r.codexNotifications = newCodexNotificationObserver(r, options.ConfigPath)
	}
	mux := http.NewServeMux()
	r.registerLocalDiagnostics(mux, options.DiagnosticControlToken)
	mux.HandleFunc("/healthz", r.healthz)
	mux.HandleFunc("/api/health", r.healthz)
	mux.HandleFunc("/api/pair/claim", r.pairingClaimHandler)
	mux.HandleFunc("/api/pair/local", r.localPairingClaimHandler)
	// 先认证再判断协议窗口，既不向未认证请求暴露服务端修订，也让 REST/WS 共用同一条 fail-closed 边界。
	authed := func(handler http.Handler) http.Handler {
		return r.auth.Middleware(protocolCompatibilityMiddleware(handler))
	}
	coreAuth := auth.NewWithOptions(cfg.Auth.Token, false, auth.Options{})
	dotOwner := coreAuth.Middleware(protocolCompatibilityMiddleware(dot.OwnerHandler(options.Dot)))
	for _, path := range []string{"/api/dot", "/api/dot/status", "/api/dot/messages"} {
		mux.Handle(path, dotOwner)
	}
	mux.Handle("/api/local/pair/issue", coreAuth.Middleware(http.HandlerFunc(r.localPairIssue)))
	mux.Handle(desktopHandoffPath, coreAuth.Middleware(protocolCompatibilityMiddleware(http.HandlerFunc(r.controlDesktop))))
	mux.Handle("/api/readyz", coreAuth.Middleware(protocolCompatibilityMiddleware(http.HandlerFunc(r.readyz))))
	mux.Handle(clientSessionScopePath, coreAuth.Middleware(protocolCompatibilityMiddleware(http.HandlerFunc(r.reportClientSessionScope))))
	mux.Handle("/api/version", authed(http.HandlerFunc(r.versionHandler)))
	mux.Handle("/api/doctor", authed(http.HandlerFunc(r.doctorHandler)))
	mux.Handle("/api/diagnostics/relay", authed(http.HandlerFunc(r.relayDiagnosticsHandler)))
	mux.Handle("/api/diagnostics/tailscale-path", authed(http.HandlerFunc(r.tailscaleNetworkPathHandler)))
	mux.Handle("/api/local/tailcat", authed(http.HandlerFunc(r.tailcatLocalHandler)))
	// 远程启用和免费授权都必须持有电脑的 Bearer，开发免鉴权和 query token 均不适用。
	tailcatPairingAuth := coreAuth
	mux.Handle("/api/local/preflight", tailcatPairingAuth.Middleware(http.HandlerFunc(r.preflightHost)))
	mux.Handle("/api/tailcat/managed-pairing-link", tailcatPairingAuth.Middleware(
		protocolCompatibilityMiddleware(http.HandlerFunc(r.tailcatManagedPairingLinkHandler)),
	))
	for _, path := range []string{"/api/tailcat/managed-pairing-operations", "/api/tailcat/managed-pairing-operations/"} {
		mux.Handle(path, tailcatPairingAuth.Middleware(protocolCompatibilityMiddleware(http.HandlerFunc(r.tailcatActivationHandler))))
	}
	mux.Handle("/api/tailcat/free-route", tailcatPairingAuth.Middleware(
		protocolCompatibilityMiddleware(http.HandlerFunc(r.tailcatFreeRouteHandler)),
	))
	mux.Handle("/api/tailcat/node-ownership-proof", tailcatPairingAuth.Middleware(
		protocolCompatibilityMiddleware(http.HandlerFunc(r.tailcatNodeOwnershipHandler)),
	))
	mux.Handle("/api/tailcat/relay-choice", tailcatPairingAuth.Middleware(
		protocolCompatibilityMiddleware(http.HandlerFunc(r.tailcatRelayChoiceHandler)),
	))
	if cfg.Debug.EnableCodexHistory && cfg.Codex.IsEnabled() {
		mux.Handle("/api/debug/codex-history", authed(http.HandlerFunc(r.codexHistoryDebugHandler)))
	} else {
		mux.HandleFunc("/api/debug/codex-history", r.codexHistoryDebugDisabledHandler)
	}
	mux.Handle("/api/projects", authed(http.HandlerFunc(r.projectsHandler)))
	mux.Handle("/api/workspaces/resolve", authed(http.HandlerFunc(r.workspaceResolveHandler)))
	mux.Handle("/api/directories/list", authed(http.HandlerFunc(r.directoryListHandler)))
	mux.Handle("/api/files/read", authed(http.HandlerFunc(r.fileReadHandler)))
	mux.Handle("/api/file-uploads", authed(http.HandlerFunc(r.fileUploadHandler)))
	mux.Handle("/api/file-uploads/", authed(http.HandlerFunc(r.fileUploadHandler)))
	mux.Handle("/api/worktrees/list", authed(http.HandlerFunc(r.worktreeListHandler)))
	mux.Handle("/api/worktrees/branches", authed(http.HandlerFunc(r.worktreeBranchListHandler)))
	mux.Handle("/api/worktrees/create", authed(http.HandlerFunc(r.worktreeCreateHandler)))
	mux.Handle("/api/worktrees/delete", authed(http.HandlerFunc(r.worktreeDeleteHandler)))
	mux.Handle("/api/worktrees/prune", authed(http.HandlerFunc(r.worktreePruneHandler)))
	mux.Handle("/api/worktrees/cleanup", authed(http.HandlerFunc(r.worktreeCleanupHandler)))
	mux.Handle("/api/capabilities/list", authed(http.HandlerFunc(r.capabilityListHandler)))
	mux.Handle("/api/push/status", authed(http.HandlerFunc(r.pushStatusHandler)))
	mux.Handle("/api/push/devices", authed(http.HandlerFunc(r.pushDeviceHandler)))
	mux.Handle("/api/push/v2/registration", authed(http.HandlerFunc(r.pushRegistrationHandler)))
	mux.Handle("/api/push/live-activities", authed(http.HandlerFunc(r.pushLiveActivityHandler)))
	mux.Handle("/api/push/actions/route", authed(http.HandlerFunc(r.pushActionRouteHandler)))
	mux.Handle("/api/push/actions/decide", authed(http.HandlerFunc(r.pushDecideHandler)))
	mux.Handle("/api/actions/list", authed(http.HandlerFunc(r.commandActionListHandler)))
	mux.Handle("/api/actions/run", authed(http.HandlerFunc(r.commandActionRunHandler)))
	mux.Handle("/api/git/status", authed(http.HandlerFunc(r.gitStatusHandler)))
	mux.Handle("/api/git/action", authed(http.HandlerFunc(r.gitActionHandler)))
	mux.Handle("/api/git/commit", authed(http.HandlerFunc(r.gitCommitHandler)))
	mux.Handle("/api/git/push", authed(http.HandlerFunc(r.gitPushHandler)))
	mux.Handle("/api/git/quick-publish", authed(http.HandlerFunc(r.gitQuickPublishHandler)))
	mux.Handle("/api/git/testflight/status", authed(http.HandlerFunc(r.gitTestFlightStatusHandler)))
	mux.Handle("/api/git/testflight/run", authed(http.HandlerFunc(r.gitTestFlightRunHandler)))
	mux.Handle("/api/git/pull-request", authed(http.HandlerFunc(r.gitPullRequestHandler)))
	mux.Handle("/api/git/pull-request/status", authed(http.HandlerFunc(r.gitPullRequestStatusHandler)))
	mux.Handle("/api/voice/transcribe", authed(http.HandlerFunc(r.voiceTranscribeHandler)))
	mux.Handle("/api/runtime/status", authed(http.HandlerFunc(r.runtimeStatusHandler)))
	mux.Handle("/api/host/modules", authed(http.HandlerFunc(r.moduleStatusHandler)))
	mux.Handle("/api/local/lan-policy", coreAuth.Middleware(http.HandlerFunc(r.confirmLANHandler)))
	mux.Handle("/api/app-server/config", authed(http.HandlerFunc(r.appServerConfigHandler)))
	mux.Handle("/api/app-server/history-media/", authed(http.HandlerFunc(r.appServerHistoryMediaHandler)))
	mux.Handle("/api/artifacts/read", coreAuth.Middleware(protocolCompatibilityMiddleware(http.HandlerFunc(r.readHTMLArtifact))))
	mux.Handle("/api/app-server/history-output/", authed(http.HandlerFunc(r.appServerHistoryOutputHandler)))
	mux.Handle("/api/app-server/ws", authed(http.HandlerFunc(r.appServerGatewayWS)))
	// 原生 Harness 只读中继：与 app-server 网关并列的第三条通道。认证走同一条
	// fail-closed 边界，协议兼容窗口也一并生效。
	mux.Handle("/api/harness/rpc", authed(http.HandlerFunc(r.harnessNativeRPCHandler)))
	// 原生 Harness 流中继：承载 $events / session/follow / session/control。
	// 与 rpc 并列而非合并——HTTP 与 WebSocket 的失败语义不同，混在一个入口里
	// 会让"这条错误来自哪条通道"变得难以判断。
	mux.Handle("/api/harness/ws", authed(http.HandlerFunc(r.harnessNativeStreamHandler)))
	handler := logging(negotiatePairingErrors(limitAPIRequestBodies(mux)), r.monitor)
	if options.EnableHostMetadata {
		r.tailscaleHostLookup = tailscaleinfo.NewResolver(time.Minute).Lookup
		r.hostDeviceNameLookup = hostinfo.NewResolver(time.Minute).Lookup
	}
	if supervisor, ok := tailcat.(*tailcatSidecarSupervisor); ok {
		supervisor.forwardHandler = handler
	}
	if cfg.Tailcat.Enabled {
		go r.tailcat.StartAtBoot(func() {
			if r.managedPairing != nil {
				r.managedPairing.Start()
			}
		})
	}
	return handler, r
}

// Shutdown releases the long-lived runtimes the router started. Call it after
// the HTTP server has drained: the resident Claude bridge spawns Claude Code
// children of its own, and killing it earlier would cut turns that in-flight
// requests are still watching.
func (r *Router) Shutdown() {
	if r == nil {
		return
	}
	r.shutdownOnce.Do(func() {
		if supervisor, ok := r.tailcat.(*tailcatSidecarSupervisor); ok {
			supervisor.closeForwarding()
		}
		r.tailcatActivation.close()
		r.harnessNative.shutdown()
		// 观察订阅可能正在投递回合提醒，必须先于 push.Close 退出。
		r.harnessTurnPush.shutdown()
		r.shutdownCodexGateways()
		r.codexNotifications.close()
		r.resultPreviews.clear()
		if r.push != nil {
			// 等在途通知投递结束并落盘定位记录，之后才拆运行时与临时目录。
			r.push.Close()
		}
		if r.autoThreadTitles != nil {
			r.autoThreadTitles.Close()
		}
		// 先停止后台刷新调度并取消在途后台探测，避免正在等锁的 runtime/pairing worker 卡住关闭流程。
		r.cancelClaudeBridgeBackgroundRefreshForShutdown()
		r.cancelAgyBackgroundRefreshForShutdown()
		if r.runtimeStatus != nil {
			r.runtimeStatus.Close()
			r.runtimeWorkers.wg.Wait()
		}
		if r.pairingStatus != nil {
			r.pairingStatus.Close()
			r.pairingWorkers.wg.Wait()
		}
		r.waitClaudeBridgeBackgroundRefresh()
		r.waitAgyBackgroundRefresh()
		if r.claudeBridge != nil {
			r.claudeBridge.shutdown()
		}
		if r.agyAdapter != nil {
			r.agyAdapter.shutdown()
		}
		if r.piAdapter != nil {
			r.piAdapter.shutdown()
		}
		if r.tailcat != nil {
			if r.managedPairing != nil {
				r.managedPairing.Close()
			}
			r.tailcat.Close()
		}
	})
}

func sameOriginOrNoOrigin(r *http.Request) bool {
	origin := strings.TrimSpace(r.Header.Get("Origin"))
	if origin == "" {
		return true
	}
	parsed, err := url.Parse(origin)
	if err != nil {
		return false
	}
	return strings.EqualFold(parsed.Host, r.Host)
}

func logging(next http.Handler, monitor *relayMonitor) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}
		localDiagnostics := strings.HasPrefix(r.URL.Path, "/api/local/diagnostics/") || r.URL.Path == "/api/local/preflight"
		if strings.HasPrefix(r.URL.Path, "/api/") && monitor != nil && !localDiagnostics {
			monitor.beginHTTP()
		}
		next.ServeHTTP(rec, r)
		// 控制日志的请求不记录自身，清空后不会立刻被自己的 HTTP 记录填回。
		if localDiagnostics {
			return
		}
		if strings.HasPrefix(r.URL.Path, "/api/") {
			duration := time.Since(start)
			outcome := "succeeded"
			if rec.status >= 400 {
				// 未认证请求也可产生 4xx；只在用户临时排障时记录，避免挤掉故障证据。
				outcome = "rejected"
			}
			if rec.status >= 500 {
				outcome = "failed"
			}
			diagnosticlog.Record("http", outcome, diagnosticlog.Fields{StatusCode: rec.status, Duration: duration})
			log.Printf("%s %s remote=%s host=%s status=%d bytes=%d duration=%s write_duration=%s write_calls=%d", r.Method, redactedRequestURI(r.URL), requestRemoteHost(r), r.Host, rec.status, rec.bytes, duration.Round(time.Millisecond), rec.writeDuration.Round(time.Millisecond), rec.writeCalls)
			if monitor != nil {
				monitor.recordHTTP(relayHTTPSample{
					EndedAt:        time.Now().UTC(),
					Method:         r.Method,
					Path:           redactedRequestURI(r.URL),
					Remote:         requestRemoteHost(r),
					Host:           r.Host,
					Status:         rec.status,
					ResponseBytes:  rec.bytes,
					DurationMillis: duration.Milliseconds(),
					WriteMillis:    rec.writeDuration.Milliseconds(),
					WriteCalls:     rec.writeCalls,
				})
			}
		}
	})
}

func redactedRequestURI(u *url.URL) string {
	if u == nil {
		return ""
	}
	next := *u
	query := next.Query()
	for key := range query {
		switch strings.ToLower(key) {
		case "token", "access_token", "authorization", "pair_sig", "session":
			query.Set(key, "<redacted>")
		}
	}
	next.RawQuery = query.Encode()
	return next.RequestURI()
}

func requestRemoteHost(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

type statusRecorder struct {
	http.ResponseWriter
	status        int
	bytes         int
	writeDuration time.Duration
	writeMax      time.Duration
	writeCalls    int
}

func (r *statusRecorder) WriteHeader(status int) {
	r.status = status
	r.ResponseWriter.WriteHeader(status)
}

func (r *statusRecorder) Write(data []byte) (int, error) {
	start := time.Now()
	n, err := r.ResponseWriter.Write(data)
	elapsed := time.Since(start)
	r.bytes += n
	r.writeDuration += elapsed
	if elapsed > r.writeMax {
		r.writeMax = elapsed
	}
	r.writeCalls++
	return n, err
}

func (r *statusRecorder) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	hijacker, ok := r.ResponseWriter.(http.Hijacker)
	if !ok {
		return nil, nil, fmt.Errorf("response writer 不支持 hijack")
	}
	r.status = http.StatusSwitchingProtocols
	return hijacker.Hijack()
}

func (r *statusRecorder) Flush() {
	if flusher, ok := r.ResponseWriter.(http.Flusher); ok {
		flusher.Flush()
	}
}

func (r *statusRecorder) Unwrap() http.ResponseWriter {
	return r.ResponseWriter
}

func (r *Router) healthz(w http.ResponseWriter, req *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "version": r.version})
}

func (r *Router) readyz(w http.ResponseWriter, req *http.Request) {
	results := r.capabilities.appendDoctorCheck(r.doctor.RunReadiness(req.Context()))
	status := http.StatusOK
	if !results.OK {
		status = http.StatusServiceUnavailable
	}
	writeJSON(w, status, results)
}

func (r *Router) versionHandler(w http.ResponseWriter, req *http.Request) {
	host := tailscaleinfo.Host{}
	if r.tailscaleHostLookup != nil {
		host = r.tailscaleHostLookup(req.Context())
	}
	response := protocolcontract.CurrentVersionResponseWithTailscale(
		r.version,
		r.installationID,
		host.DNSName,
		host.DeviceName,
		r.capabilities.enabledNames(),
		r.capabilities.statuses(),
	)
	// 设备名是纯展示的加法字段：读不到时保持省略，旧客户端与旧档案都不受影响。
	if r.hostDeviceNameLookup != nil {
		response.DeviceName = strings.TrimSpace(r.hostDeviceNameLookup(req.Context()))
	}
	writeJSON(w, http.StatusOK, response)
}

func (r *Router) doctorHandler(w http.ResponseWriter, req *http.Request) {
	results := r.doctor.Run(req.Context(), false)
	results = appendReadinessCheck(results, r.appServerUpstreamReadinessCheck(req.Context()))
	writeJSON(w, http.StatusOK, r.capabilities.appendDoctorCheck(results))
}

func (r *Router) codexHistoryDebugHandler(w http.ResponseWriter, req *http.Request) {
	if req.Method != http.MethodGet {
		methodNotAllowed(w)
		return
	}
	if !r.cfg.Debug.EnableCodexHistory {
		writeError(w, http.StatusNotFound, "codex history debug endpoint disabled")
		return
	}
	limit := positiveLimit(req.URL.Query().Get("limit"))
	if limit == 0 {
		limit = 80
	}
	projectID := strings.TrimSpace(req.URL.Query().Get("project_id"))
	writeJSON(w, http.StatusOK, codexhistory.Diagnose(r.projects, projectID, limit))
}

func (r *Router) codexHistoryDebugDisabledHandler(w http.ResponseWriter, req *http.Request) {
	writeError(w, http.StatusNotFound, "not found")
}

func (r *Router) projectsHandler(w http.ResponseWriter, req *http.Request) {
	if req.Method != http.MethodGet {
		methodNotAllowed(w)
		return
	}
	projectList := r.pickerProjects(req.Context())
	log.Printf("projects response remote=%s host=%s projects=%d", requestRemoteHost(req), req.Host, len(projectList))
	writeJSON(w, http.StatusOK, map[string]any{"projects": projectList})
}

func positiveLimit(raw string) int {
	if raw == "" {
		return 0
	}
	n, err := strconv.Atoi(raw)
	if err != nil || n <= 0 {
		return 0
	}
	if n > 300 {
		return 300
	}
	return n
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, status int, message string) {
	writeJSON(w, status, map[string]any{"error": message})
}

func methodNotAllowed(w http.ResponseWriter) {
	writeError(w, http.StatusMethodNotAllowed, "method not allowed")
}
