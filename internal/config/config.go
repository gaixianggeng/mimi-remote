package config

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"

	"github.com/gaixianggeng/mimi-remote/internal/agybridge"
	"github.com/gaixianggeng/mimi-remote/internal/tailscaleinfo"
)

const (
	AppName                           = "mimi-remote"
	DefaultClaudeMaxConcurrentBridges = 3
	DefaultAgyMaxConcurrentSessions   = 3
	// DefaultDeepSeekMaxConcurrentSessions 限制同时打开的 Harness 会话订阅数。
	// 两台移动设备各自观察一个会话并短暂预热历史时会同时占用四条 remote.mux；
	// 上限仍保持有界，且不代表正在执行的模型任务数。
	DefaultDeepSeekMaxConcurrentSessions = 4
	DefaultPushProviderURL               = "https://api.code89757.com/mimi-push"
)

var ErrLegacyAppServerConfiguration = errors.New("legacy Codex Desktop sharing configuration")

// ErrAppServerTransportUnsupported 表示 app_server.transport 是一个本版本无法识别、
// 但可能由更新版本写入的取值。真正的原因是版本偏旧（配置被新版本写过，之后又运行了
// 旧的安装包），所以这里把「升级安装包」放在最前面。
var ErrAppServerTransportUnsupported = errors.New(
	"需要更新版本的 Mimi Remote；请升级到最新发布包后重试，并保留原配置",
)

// ErrAppServerTransportRemoved 表示配置里是本产品曾经支持、之后被移除的 transport。
// 这类配置安装最新发布包同样跑不起来，引导升级只会让用户白装一次；正确动作是重置配置。
var ErrAppServerTransportRemoved = errors.New(
	"请保留原配置并检查已移除的连接设置",
)

// removedAppServerTransports 记录已经移除的历史 transport。它们必须与「未来版本写入的
// 未知取值」分开判断：前者任何版本都修不好，后者才是升级安装包能解决的。
var removedAppServerTransports = map[string]bool{
	"stdio": true,
}

// IsRemovedAppServerTransport 报告某个取值是否是已经移除的历史 transport。
func IsRemovedAppServerTransport(name string) bool {
	return removedAppServerTransports[strings.ToLower(strings.TrimSpace(name))]
}

// AppServerTransportError 返回与无法使用的 transport 取值匹配的错误值。分类只在这里发生，
// 调用方用 %w 包装即可，不会各自漂移成「什么都引导升级」。
func AppServerTransportError(name string) error {
	if IsRemovedAppServerTransport(name) {
		return ErrAppServerTransportRemoved
	}
	return ErrAppServerTransportUnsupported
}

type OnboardingConfig struct {
	Confirmed *bool `json:"workspace_confirmed,omitempty"`
}

// Valid configurations written before onboarding have already granted their roots.
func (c Config) WorkspaceConfirmed() bool {
	return c.Onboarding.Confirmed == nil || *c.Onboarding.Confirmed
}

// SourceGeneration identifies the committed document that produced this instance.
func (c Config) SourceGeneration() string { return c.sourceGeneration }

// DotConfig is opt-in. No tunnel credentials are stored in the host config.
type DotConfig struct {
	Socket         string `json:"socket"`
	HTTPSProxyPort int    `json:"https_proxy_port,omitempty"`
}

type Config struct {
	Dot           DotConfig        `json:"dot,omitzero"`
	Onboarding    OnboardingConfig `json:"onboarding"`
	Listen        string           `json:"listen"`
	Network       NetworkConfig    `json:"network"`
	Auth          AuthConfig       `json:"auth"`
	Capabilities  CapabilityConfig `json:"capabilities"`
	Runtime       RuntimeConfig    `json:"runtime"`
	AppServer     AppServerConfig  `json:"app_server"`
	Voice         VoiceConfig      `json:"voice"`
	Codex         CodexConfig      `json:"codex"`
	Claude        ClaudeConfig     `json:"claude"`
	Agy           AgyConfig        `json:"agy"`
	Pi            PiConfig         `json:"pi"`
	DeepSeek      DeepSeekConfig   `json:"deepseek"`
	Push          PushConfig       `json:"push"`
	Tailcat       TailcatConfig    `json:"tailcat"`
	Debug         DebugConfig      `json:"debug"`
	Projects      []ProjectConfig  `json:"projects"`
	ScanRoots     []string         `json:"scan_roots"`
	BrowseRoots   []string         `json:"browse_roots"`
	WorktreesRoot string           `json:"worktrees_root"`
	Actions       []ActionConfig   `json:"actions"`
	DevInsecure   bool             `json:"dev_insecure"`

	sourceGeneration string
	pairingSettings  string
}

type NetworkConfig struct {
	// AllowLAN 是 Mimi 局域网入口的显式安全边界。独立模块控制启用后，
	// agentd 即使监听 IPv4 通配地址，也会在 Accept 后按实际 TCP 地址限制通道。
	AllowLAN bool `json:"allow_lan"`
	// nil preserves legacy listen semantics; a value opts into independent Mimi ingress controls.
	AllowTailscale *bool `json:"allow_tailscale,omitempty"`
}

type AuthConfig struct {
	Token           string `json:"token"`
	AllowQueryToken bool   `json:"allow_query_token"`
}

// CapabilityConfig 是仅保存在当前 Mac 配置文件中的紧急降级边界。
// disabled 允许提前写入尚未被当前版本识别的合法 capability；旧 agentd 会安全忽略，
// 升级到认识该能力的版本后则立即按本地禁用处理。
type CapabilityConfig struct {
	Disabled []string `json:"disabled,omitempty"`
}

func (c CapabilityConfig) IsDisabled(name string) bool {
	for _, disabled := range c.Disabled {
		if strings.TrimSpace(disabled) == name {
			return true
		}
	}
	return false
}

type CodexConfig struct {
	// Omitted in existing installations: Codex stays enabled.
	Enabled     *bool             `json:"enabled,omitempty"`
	Activation  string            `json:"activation,omitempty"`
	Bin         string            `json:"bin"`
	DefaultArgs []string          `json:"default_args"`
	Env         map[string]string `json:"env"`
}

type ClaudeConfig struct {
	Enabled   bool   `json:"enabled"`
	BridgeBin string `json:"bridge_bin"`
	// LegacyBridge 是保留一个版本周期的回退开关（#660）：默认用随包的 SDK 适配器，
	// 打开后改用旧 Rust bridge。
	LegacyBridge bool `json:"legacy_bridge,omitempty"`
	// TurnHintsEnabled 省略时保持开启，兼容升级前的配置；只作用于 SDK adapter。
	TurnHintsEnabled     *bool             `json:"turn_hints_enabled,omitempty"`
	Args                 []string          `json:"args,omitempty"`
	Env                  map[string]string `json:"env,omitempty"`
	MaxConcurrentBridges int               `json:"max_concurrent_bridges"`
}

func (c ClaudeConfig) TurnHintsAreEnabled() bool {
	return c.TurnHintsEnabled == nil || *c.TurnHintsEnabled
}

type AgyConfig struct {
	Enabled               bool              `json:"enabled"`
	Activation            string            `json:"activation,omitempty"`
	AdapterBin            string            `json:"adapter_bin"`
	Args                  []string          `json:"args,omitempty"`
	Env                   map[string]string `json:"env,omitempty"`
	MaxConcurrentSessions int               `json:"max_concurrent_sessions"`
}

// Pi is opt-in. Pi itself owns the provider settings, credentials and sessions.
type PiConfig struct {
	Enabled    bool   `json:"enabled"`
	AdapterBin string `json:"adapter_bin,omitempty"`
	Bin        string `json:"bin,omitempty"`
}

// DeepSeekConfig 配置 DeepSeek Harness 服务接入。默认关闭。
//
// Harness 是独立运行的本地服务，模型供应商、endpoint、密钥、套餐与推理参数都由
// Harness 自己管理。agentd 只连接它的服务接口，不负责安装、启动或配置它，
// 也不维护供应商配置。
type DeepSeekConfig struct {
	Enabled bool `json:"enabled"`
	// AutoDiscover 只在用户选择自动发现连接时设置。手动粘贴的连接即使也使用
	// 受管 token 文件，refresh 也不能把它替换为另一个本机 LaunchAgent 服务。
	// 唯一例外是同一地址上的凭据轮换：已存 token 被拒且本机 Harness 在同一地址上
	// 给出新 token 时，用户开启或重新检测会换上新凭据，并转为自动发现。
	AutoDiscover bool `json:"auto_discover,omitempty"`
	// BaseURL 是 Harness 服务的 origin。明文 HTTP 只允许回环地址：
	// 启动 token 会在认证请求的查询串里出现，不能走可被旁听的网络。
	BaseURL string `json:"base_url,omitempty"`
	// TokenFile 只保存 Harness 启动 token 的路径。凭据本身不写进主配置、
	// 不进日志、不下发给移动端。
	TokenFile string `json:"token_file,omitempty"`
	// MaxConcurrentSessions 限制同时打开的会话订阅数。
	MaxConcurrentSessions int `json:"max_concurrent_sessions,omitempty"`
}

// TailcatConfig 保存实验开关、中继与模式恢复记录。连接地址、节点私钥和
// 已配对客户端都保存在独立的 0600 状态文件中，不能进入主配置或日志。
type TailcatConfig struct {
	Enabled            bool   `json:"enabled"`
	SidecarBin         string `json:"sidecar_bin,omitempty"`
	DERPMapURL         string `json:"derp_map_url,omitempty"`
	ManagedDERPMapURL  string `json:"managed_derp_map_url,omitempty"`
	Mode               string `json:"mode,omitempty"`
	PreviousDERPMapURL string `json:"previous_derp_map_url,omitempty"`
}

// NormalizeTailcatDERPMapURL 校验用户配置的 DERP Map 地址。空值表示恢复
// Tailcat 默认中继；自定义地址只允许 HTTPS，避免把连接元数据发往明文端点。
func NormalizeTailcatDERPMapURL(raw string) (string, error) {
	value := strings.TrimSpace(raw)
	if value == "" {
		return "", nil
	}
	if len(value) > 2048 {
		return "", fmt.Errorf("tailcat.derp_map_url 最多 2048 个字符")
	}
	parsed, err := url.Parse(value)
	if err != nil || parsed.Scheme == "" || parsed.Host == "" {
		return "", fmt.Errorf("tailcat.derp_map_url 必须是完整的 HTTPS URL")
	}
	if !strings.EqualFold(parsed.Scheme, "https") {
		return "", fmt.Errorf("tailcat.derp_map_url 只允许 HTTPS")
	}
	if parsed.User != nil {
		return "", fmt.Errorf("tailcat.derp_map_url 不能包含用户名或密码")
	}
	if parsed.Fragment != "" {
		return "", fmt.Errorf("tailcat.derp_map_url 不能包含片段")
	}
	return parsed.String(), nil
}

type RuntimeConfig struct {
	Type string `json:"type"`
}

type AppServerConfig struct {
	Transport string `json:"transport"`
	// Windows 使用本机受管 WebSocket；macOS 与 Linux 默认使用共享本机 control socket，
	// 显式指定远端 target 时才使用 SSH transport。
	Managed bool   `json:"managed,omitempty"`
	Listen  string `json:"listen,omitempty"`
	// WSTokenFile 只保存本机 App Server capability token 的路径。
	// 外侧移动端 Token 不能复用到这个上游连接。
	WSTokenFile string `json:"ws_token_file,omitempty"`
	// SSHTarget 是 OpenSSH 的目标参数。它只作为 exec 参数传递，不能包含
	// 空白或以连字符开头，避免把配置误当成 shell/ssh option。
	SSHTarget string `json:"ssh_target,omitempty"`
	// AutoTitle 只在 Mac 端通过本机 app-server 生成标题，移动端不接触 provider 凭据。
	AutoTitle bool `json:"auto_title"`
	// PinTransport 记录 transport 是用户显式选择的结果（例如 --app-server-ssh-target）。
	// 启动时的自动迁移只改写历史默认值，不得覆盖被固定的选择。
	PinTransport bool `json:"pin_transport,omitempty"`
	// ApprovalBroker 让具名 gateway 会话的上游连接在移动端退到后台后有界存活，
	// 缺省时根据推送登记自动托管。显式关闭必须在配置重写后仍保留。
	ApprovalBroker *bool `json:"approval_broker,omitempty"`
	// SharedCodexHome 只隔离 Mac App 前门的后端历史；公共 SSH socket 仍使用原 CODEX_HOME。
	// 默认留空，启用前必须完成独立登录与显式冷切换。
	SharedCodexHome string `json:"shared_codex_home,omitempty"`
}

// NormalizeDeepSeekBaseURL 校验并规范化 Harness 服务地址。
//
// 明文 HTTP 只允许回环地址：认证把启动 token 放在查询串里，一旦走明文网络就等于
// 泄露访问凭据。远端部署必须用 HTTPS。
func NormalizeDeepSeekBaseURL(raw string) (string, error) {
	value := strings.TrimRight(strings.TrimSpace(raw), "/")
	if value == "" {
		return "", nil
	}
	if len(value) > 2048 {
		return "", fmt.Errorf("deepseek.base_url 最多 2048 个字符")
	}
	parsed, err := url.Parse(value)
	if err != nil || parsed.Scheme == "" || parsed.Host == "" {
		return "", fmt.Errorf("deepseek.base_url 必须是完整的 HTTP(S) URL")
	}
	if parsed.User != nil {
		return "", fmt.Errorf("deepseek.base_url 不能包含用户名或密码")
	}
	if parsed.RawQuery != "" || parsed.Fragment != "" {
		return "", fmt.Errorf("deepseek.base_url 不能包含查询串或片段")
	}
	if trimmed := strings.Trim(parsed.Path, "/"); trimmed != "" {
		return "", fmt.Errorf("deepseek.base_url 只写到 origin，不要带路径")
	}
	switch strings.ToLower(parsed.Scheme) {
	case "http":
		if !isLoopbackHost(parsed.Hostname()) {
			return "", fmt.Errorf("deepseek.base_url 使用明文 HTTP 时必须是回环地址")
		}
	case "https":
	default:
		return "", fmt.Errorf("deepseek.base_url 只允许 http 或 https")
	}
	parsed.Path = ""
	parsed.RawQuery = ""
	parsed.Fragment = ""
	return parsed.String(), nil
}

// isLoopbackHost 判定主机名是否是本机回环。只看主机名，不看端口。
func isLoopbackHost(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	if ip := net.ParseIP(host); ip != nil {
		return ip.IsLoopback()
	}
	return false
}

type VoiceConfig struct {
	CodexTranscriptionBaseURL string `json:"codex_transcription_base_url,omitempty"`
	CodexAuthFile             string `json:"codex_auth_file,omitempty"`
}

// PushConfig 控制电脑端消息通知。默认提供官方推送服务，但只有 App 已授权并
// 注册设备后才会发送通知；显式关闭后不产生通知请求。
type PushConfig struct {
	Enabled     bool   `json:"enabled"`
	ProviderURL string `json:"provider_url,omitempty"`
	// Environment 是电脑端报告的兼容默认值。App 按签名中的 aps-environment
	// 向 Provider 注册，实际投递环境保存在 Ticket 中，Device Token 不能跨环境使用。
	Environment string `json:"environment,omitempty"`
}

func DefaultPushConfig() PushConfig {
	return PushConfig{Enabled: true, ProviderURL: DefaultPushProviderURL}
}

type DebugConfig struct {
	EnableCodexHistory bool `json:"enable_codex_history"`
}

type ProjectConfig struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	Path string `json:"path"`
}

type ActionConfig struct {
	ID                   string   `json:"id"`
	Name                 string   `json:"name"`
	Command              string   `json:"command"`
	Args                 []string `json:"args,omitempty"`
	WorkingDir           string   `json:"working_dir,omitempty"`
	TimeoutSeconds       int      `json:"timeout_seconds,omitempty"`
	RequiresConfirmation bool     `json:"requires_confirmation,omitempty"`
}

func DefaultPath() string {
	if v := strings.TrimSpace(os.Getenv("AGENTD_CONFIG")); v != "" {
		return v
	}
	return PlatformDefaultPath()
}

// PlatformDefaultPath 返回 Homebrew service 固定读取的平台默认配置路径。
// 它故意忽略 AGENTD_CONFIG，避免后台命令拿自定义配置做就绪检查，实际 launchd 却启动默认配置。
func PlatformDefaultPath() string {
	dir, err := UserConfigDir()
	if err != nil {
		return "config.json"
	}
	return filepath.Join(dir, "config.json")
}

// ConfigPathIdentity 返回用于跨进程配置锁的稳定路径身份。它按所在卷的
// 大小写语义规范化路径；同一配置文件的 `/Config.json` 与 `/config.json`
// 在普通 APFS 上必须取得同一把锁，而 case-sensitive APFS 上仍保持独立。
func ConfigPathIdentity(path string) (string, error) {
	absolute, err := absoluteExpandedPath(path)
	if err != nil {
		return "", err
	}
	// 配置文件本身可能尚未创建；目录存在时仍解析目录 symlink，避免同一个
	// 配置文件经不同路径写法仍必须取得同一把提交锁。
	parent := filepath.Dir(absolute)
	for {
		if _, e := os.Stat(parent); !errors.Is(e, os.ErrNotExist) || filepath.Dir(parent) == parent {
			break
		}
		parent = filepath.Dir(parent)
	}
	if resolved, e := filepath.EvalSymlinks(parent); e == nil {
		relative, e := filepath.Rel(parent, absolute)
		if e != nil {
			return "", e
		}
		absolute = filepath.Join(resolved, relative)
	}
	caseSensitive, err := configPathCaseSensitive(parent)
	if err == nil && !caseSensitive {
		absolute = strings.ToLower(absolute)
	}
	return filepath.Clean(absolute), nil
}

func UserConfigDir() (string, error) {
	dir, err := os.UserConfigDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, AppName), nil
}

func Load(path string) (Config, error) {
	cfg, err := load(path)
	if err != nil {
		return Config{}, err
	}
	if err := cfg.Validate(); err != nil {
		return Config{}, err
	}
	return cfg, nil
}

// LoadForService keeps the authenticated control plane available when a
// workspace has not been selected. All other configuration checks still apply.
func LoadForService(path string) (Config, error) {
	raw, err := ReadPrivatePreflightFile(ExpandPath(path), 4<<20)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return Config{}, err
	}
	if err == nil {
		if saved := InspectCommittedDocument(raw); saved.Code != "" {
			return Config{}, fmt.Errorf("后台服务配置不可用（%s）", saved.Code)
		}
	}
	cfg, err := loadSnapshot(raw)
	if err != nil {
		return Config{}, err
	}
	if err := cfg.validate(false); err != nil {
		return Config{}, err
	}
	return cfg, nil
}

// LoadSnapshot 从调用方已经原子读取的一份配置快照解析完整 Config。共享
// 配置事务必须让 typed cfg、未知 JSON 字段与 CAS baseline 全部来自
// 同一组 bytes；不能先 Load(path) 后再 ReadFile(path)，否则并发写入会把两代
// 配置拼成一个事务。它保留普通 Load 的默认值、环境覆盖、项目发现和校验语义。
func LoadSnapshot(raw []byte) (Config, error) {
	cfg, err := loadSnapshot(raw)
	if err != nil {
		return Config{}, err
	}
	if err := cfg.Validate(); err != nil {
		return Config{}, err
	}
	return cfg, nil
}

// LoadForLocalControl reads the committed private document and process overrides
// without scanning projects. Control commands must still reach the daemon when
// a workspace volume is disconnected or slow.
func LoadForLocalControl(path string) (Config, error) {
	raw, err := ReadPrivatePreflightFile(ExpandPath(path), 4<<20)
	if err != nil {
		return Config{}, err
	}
	return loadRawWithoutProjectDiscovery(raw)
}

func LoadForDoctor(path string) (Config, error) {
	return load(path)
}

func load(path string) (Config, error) {
	cfg, err := loadWithoutProjectDiscovery(path)
	if err != nil {
		return Config{}, err
	}
	scanned, err := discoverProjects(cfg.ScanRoots)
	if err != nil {
		return Config{}, err
	}
	cfg.Projects = mergeProjects(cfg.Projects, scanned)
	return cfg, nil
}

func loadSnapshot(raw []byte) (Config, error) {
	cfg, err := loadRawWithoutProjectDiscovery(raw)
	if err != nil {
		return Config{}, err
	}
	scanned, err := discoverProjects(cfg.ScanRoots)
	if err != nil {
		return Config{}, err
	}
	cfg.Projects = mergeProjects(cfg.Projects, scanned)
	return cfg, nil
}

// loadWithoutProjectDiscovery 只解析配置文件、默认值与进程级覆盖，不访问
// scan_roots，避免无关网络盘或受保护目录影响基础配置读取。
func loadWithoutProjectDiscovery(path string) (Config, error) {
	path = ExpandPath(path)
	var raw []byte
	if path != "" {
		if b, err := os.ReadFile(path); err == nil {
			raw = b
		} else if !errors.Is(err, os.ErrNotExist) {
			return Config{}, fmt.Errorf("读取配置文件失败：%w", err)
		}
	}
	return loadRawWithoutProjectDiscovery(raw)
}

func loadRawWithoutProjectDiscovery(raw []byte) (Config, error) {
	return parseConfigDocument(raw, true)
}

func parseConfigDocument(raw []byte, environment bool) (Config, error) {
	cfg := defaults()
	if raw != nil {
		sum := sha256.Sum256(raw)
		cfg.sourceGeneration = hex.EncodeToString(sum[:])
		cfg.pairingSettings = pairingSettingsDigest(raw)
		if err := RejectLegacyAppServerConfiguration(raw); err != nil {
			return Config{}, err
		}
		if err := json.Unmarshal(raw, &cfg); err != nil {
			return Config{}, fmt.Errorf("解析配置文件失败：%w", err)
		}
		// defaults() must remain valid when used directly by tests and embedded
		// callers, so it carries the SSH target. A local transport that omits
		// ssh_target must not inherit that unrelated default; an explicitly mixed
		// ssh_target remains present and is rejected by Validate below.
		var document struct {
			AppServer map[string]json.RawMessage `json:"app_server"`
		}
		if json.Unmarshal(raw, &document) == nil && strings.EqualFold(cfg.AppServer.Transport, "local") {
			if _, explicitTarget := document.AppServer["ssh_target"]; !explicitTarget {
				cfg.AppServer.SSHTarget = ""
			}
		}
	}
	if strings.TrimSpace(cfg.Codex.Bin) == "" {
		cfg.Codex.Bin = "codex"
	}
	if cfg.Claude.MaxConcurrentBridges == 0 {
		// Older setup versions serialized the disabled Claude section from a
		// zero-value Config, then the tray could enable Claude while preserving
		// that zero. Treat exactly zero as the legacy default so an upgrade can
		// still start; negative values remain invalid, and an explicit env
		// override is applied below and continues to fail validation.
		cfg.Claude.MaxConcurrentBridges = DefaultClaudeMaxConcurrentBridges
	}
	if cfg.Agy.MaxConcurrentSessions == 0 {
		cfg.Agy.MaxConcurrentSessions = DefaultAgyMaxConcurrentSessions
	}
	if cfg.DeepSeek.MaxConcurrentSessions == 0 {
		// 手工只写 enabled 时并发字段会缺省为零值。恰好为零按默认处理，
		// 负值仍然非法，环境变量覆盖发生在下面并继续参与校验。
		cfg.DeepSeek.MaxConcurrentSessions = DefaultDeepSeekMaxConcurrentSessions
	}

	cfg.Runtime.Type = normalizeRuntimeType(cfg.Runtime.Type)
	cfg.AppServer.Transport = normalizeTransport(cfg.AppServer.Transport)
	if environment {
		applyEnv(&cfg)
	}
	cfg.AppServer.Transport = normalizeTransport(cfg.AppServer.Transport)
	if strings.EqualFold(cfg.AppServer.Transport, "ssh") && cfg.AppServer.SSHTarget == "" {
		cfg.AppServer.SSHTarget = DefaultAppServerSSHTarget()
	}
	if strings.EqualFold(cfg.AppServer.Transport, "ws") && cfg.AppServer.Listen == "" {
		cfg.AppServer.Listen = DefaultManagedAppServerListen()
	}
	if strings.EqualFold(cfg.AppServer.Transport, "ws") {
		cfg.AppServer.SSHTarget = ""
	}
	return cfg, nil
}

// RejectLegacyAppServerConfiguration 在任何自动修复发生前识别已移除的共享配置。
// 调用方必须原样保留文件，让用户先通过旧实验版本完成退场。
func RejectLegacyAppServerConfiguration(raw []byte) error {
	var document map[string]json.RawMessage
	if err := json.Unmarshal(raw, &document); err != nil {
		return fmt.Errorf("解析配置文件失败：%w", err)
	}
	rawAppServer, ok := document["app_server"]
	if !ok || string(rawAppServer) == "null" {
		return nil
	}
	var appServer map[string]json.RawMessage
	if err := json.Unmarshal(rawAppServer, &appServer); err != nil {
		return fmt.Errorf("解析 app_server 配置失败：%w", err)
	}
	if _, exists := appServer["shared_fallback"]; exists {
		return fmt.Errorf("%w：检测到已移除的 app_server.shared_fallback；请先用旧实验版本关闭 Codex Desktop 共享", ErrLegacyAppServerConfiguration)
	}
	for _, key := range []string{"transport", "listen"} {
		encoded, exists := appServer[key]
		if !exists {
			continue
		}
		var value string
		if err := json.Unmarshal(encoded, &value); err != nil {
			continue
		}
		value = strings.ToLower(strings.TrimSpace(value))
		if value == "unix" || strings.HasPrefix(value, "unix://") {
			return fmt.Errorf("%w：检测到已移除的 app_server Unix transport；请先用旧实验版本关闭 Codex Desktop 共享", ErrLegacyAppServerConfiguration)
		}
	}
	return nil
}

// ExpandPath 把前导 "~/" 展开为当前用户主目录，其它输入只裁剪首尾空白。
// agentd、config 与 doctor 共用这一份实现，不再各写一遍。
func ExpandPath(path string) string {
	value := strings.TrimSpace(path)
	if !strings.HasPrefix(value, "~/") {
		return value
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return value
	}
	return filepath.Join(home, strings.TrimPrefix(value, "~/"))
}

const (
	defaultAppServerSSHTarget     = "127.0.0.1"
	defaultManagedAppServerListen = "ws://127.0.0.1:4222"
)

func DefaultAppServerTransport() string {
	return "ssh"
}

func DefaultAppServerSSHTarget() string {
	return defaultAppServerSSHTarget
}

func DefaultManagedAppServerListen() string {
	return defaultManagedAppServerListen
}

func SupportsManagedAppServer() bool {
	return runtime.GOOS == "windows"
}

// SupportsSharedLocalAppServer 表示本机可以直接连接 Codex 标准 control socket。
// macOS 与 Linux 的终端客户端、Codex Desktop 的 SSH 主机代理和 agentd 共用同一个 socket。
func SupportsSharedLocalAppServer() bool {
	return runtime.GOOS == "linux" || runtime.GOOS == "darwin"
}

func DefaultManagedAppServerConfig() AppServerConfig {
	return AppServerConfig{
		Transport: "ws",
		Managed:   true,
		Listen:    DefaultManagedAppServerListen(),
		AutoTitle: true,
	}
}

func DefaultSharedLocalAppServerConfig() AppServerConfig {
	return AppServerConfig{
		Transport: "local",
		AutoTitle: true,
	}
}

func DefaultClaudeConfig() ClaudeConfig {
	return ClaudeConfig{
		Enabled:              false,
		BridgeBin:            "alleycat-claude-bridge",
		MaxConcurrentBridges: DefaultClaudeMaxConcurrentBridges,
		Env: map[string]string{
			"TERM": "xterm-256color",
		},
	}
}

func DefaultAgyConfig() AgyConfig {
	return AgyConfig{
		Enabled:               false,
		AdapterBin:            agybridge.AdapterName,
		MaxConcurrentSessions: DefaultAgyMaxConcurrentSessions,
		Env: map[string]string{
			"TERM": "xterm-256color",
		},
	}
}

func DefaultDeepSeekConfig() DeepSeekConfig {
	return DeepSeekConfig{
		Enabled:               false,
		MaxConcurrentSessions: DefaultDeepSeekMaxConcurrentSessions,
	}
}

func defaults() Config {
	return Config{
		Listen: "127.0.0.1:8787",
		Runtime: RuntimeConfig{
			Type: "codex_app_server",
		},
		AppServer: AppServerConfig{
			Transport: DefaultAppServerTransport(),
			SSHTarget: DefaultAppServerSSHTarget(),
			AutoTitle: true,
		},
		Voice: VoiceConfig{
			CodexTranscriptionBaseURL: "https://chatgpt.com/backend-api",
		},
		Codex: CodexConfig{
			Bin:         "codex",
			DefaultArgs: []string{"--no-alt-screen"},
			Env: map[string]string{
				"TERM": "xterm-256color",
			},
		},
		Claude:   DefaultClaudeConfig(),
		Agy:      DefaultAgyConfig(),
		DeepSeek: DefaultDeepSeekConfig(),
		Push:     DefaultPushConfig(),
	}
}

func applyEnv(cfg *Config) {
	if v := os.Getenv("AGENTD_DOT_SOCKET"); v != "" {
		cfg.Dot.Socket = v
	}
	if v := os.Getenv("AGENTD_LISTEN"); v != "" {
		cfg.Listen = v
	} else {
		bind := os.Getenv("AGENTD_BIND")
		port := os.Getenv("AGENTD_PORT")
		if bind != "" || port != "" {
			if bind == "" {
				bind = "127.0.0.1"
			}
			if port == "" {
				port = "8787"
			}
			cfg.Listen = net.JoinHostPort(bind, port)
		}
	}
	if v := os.Getenv("AGENTD_TOKEN"); v != "" {
		cfg.Auth.Token = v
	}
	if v := os.Getenv("AGENTD_ALLOW_QUERY_TOKEN"); v == "1" || strings.EqualFold(v, "true") {
		cfg.Auth.AllowQueryToken = true
	}
	if v := os.Getenv("AGENTD_CODEX_BIN"); v != "" {
		cfg.Codex.Bin = v
	}
	if v := os.Getenv("AGENTD_CODEX_ARGS"); v != "" {
		cfg.Codex.DefaultArgs = strings.Fields(v)
	}
	if v := os.Getenv("AGENTD_CLAUDE_ENABLED"); v != "" {
		cfg.Claude.Enabled = truthy(v)
	}
	if v := os.Getenv("AGENTD_CLAUDE_BRIDGE_BIN"); v != "" {
		cfg.Claude.BridgeBin = strings.TrimSpace(v)
	}
	if v := os.Getenv("AGENTD_CLAUDE_LEGACY_BRIDGE"); v != "" {
		cfg.Claude.LegacyBridge = truthy(v)
	}
	if v := os.Getenv("AGENTD_CLAUDE_BRIDGE_ARGS"); v != "" {
		cfg.Claude.Args = strings.Fields(v)
	}
	if v := os.Getenv("AGENTD_CLAUDE_MAX_CONCURRENT_BRIDGES"); v != "" {
		if n, err := strconv.Atoi(strings.TrimSpace(v)); err == nil {
			cfg.Claude.MaxConcurrentBridges = n
		}
	}
	if v := os.Getenv("AGENTD_AGY_ENABLED"); v != "" {
		cfg.Agy.Enabled = truthy(v)
	}
	if v := os.Getenv("AGENTD_AGY_ADAPTER_BIN"); v != "" {
		cfg.Agy.AdapterBin = strings.TrimSpace(v)
	}
	if v := os.Getenv("AGENTD_AGY_ADAPTER_ARGS"); v != "" {
		cfg.Agy.Args = strings.Fields(v)
	}
	if v := os.Getenv("AGENTD_AGY_MAX_CONCURRENT_SESSIONS"); v != "" {
		if n, err := strconv.Atoi(strings.TrimSpace(v)); err == nil {
			cfg.Agy.MaxConcurrentSessions = n
		}
	}
	if v := os.Getenv("AGENTD_DEEPSEEK_ENABLED"); v != "" {
		cfg.DeepSeek.Enabled = truthy(v)
	}
	if v := os.Getenv("AGENTD_DEEPSEEK_BASE_URL"); v != "" {
		cfg.DeepSeek.BaseURL = strings.TrimSpace(v)
	}
	if v := os.Getenv("AGENTD_DEEPSEEK_TOKEN_FILE"); v != "" {
		cfg.DeepSeek.TokenFile = strings.TrimSpace(v)
	}
	if v := os.Getenv("AGENTD_DEEPSEEK_MAX_CONCURRENT_SESSIONS"); v != "" {
		if n, err := strconv.Atoi(strings.TrimSpace(v)); err == nil {
			cfg.DeepSeek.MaxConcurrentSessions = n
		}
	}
	if v := os.Getenv("AGENTD_APP_SERVER_SSH_TARGET"); v != "" {
		cfg.AppServer.SSHTarget = v
	}
	if v := os.Getenv("AGENTD_APP_SERVER_AUTO_TITLE"); v != "" {
		cfg.AppServer.AutoTitle = truthy(v)
	}
	if v := os.Getenv("AGENTD_CODEX_TRANSCRIPTION_BASE_URL"); v != "" {
		cfg.Voice.CodexTranscriptionBaseURL = strings.TrimRight(strings.TrimSpace(v), "/")
	}
	if v := os.Getenv("AGENTD_CODEX_AUTH_FILE"); v != "" {
		cfg.Voice.CodexAuthFile = strings.TrimSpace(v)
	}
	if v := os.Getenv("AGENTD_DEV_INSECURE"); v == "1" || strings.EqualFold(v, "true") {
		cfg.DevInsecure = true
	}
	if v := os.Getenv("AGENTD_DEBUG_CODEX_HISTORY"); v != "" {
		cfg.Debug.EnableCodexHistory = truthy(v)
	}
	if v := os.Getenv("AGENTD_PROJECTS"); v != "" {
		cfg.Projects = parseProjectsEnv(v)
	}
	if v := os.Getenv("AGENTD_SCAN_ROOTS"); v != "" {
		cfg.ScanRoots = splitCSV(v)
	}
	if v := os.Getenv("AGENTD_BROWSE_ROOTS"); v != "" {
		cfg.BrowseRoots = splitCSV(v)
	}
	if v := os.Getenv("AGENTD_WORKTREES_ROOT"); v != "" {
		cfg.WorktreesRoot = strings.TrimSpace(v)
	}
}

func truthy(raw string) bool {
	return raw == "1" || strings.EqualFold(raw, "true") || strings.EqualFold(raw, "yes")
}

func normalizeRuntimeType(raw string) string {
	value := strings.TrimSpace(strings.ToLower(raw))
	switch value {
	case "app_server", "app-server", "codex-app-server":
		return "codex_app_server"
	case "pty":
		// 旧配置平滑迁移：不再启动 PTY runtime，只把历史字段归一到当前 app-server 链路。
		return "codex_app_server"
	default:
		return value
	}
}

func normalizeTransport(raw string) string {
	value := strings.TrimSpace(strings.ToLower(raw))
	switch value {
	case "":
		return DefaultAppServerTransport()
	default:
		return value
	}
}

func parseProjectsEnv(raw string) []ProjectConfig {
	parts := splitCSV(raw)
	projects := make([]ProjectConfig, 0, len(parts))
	seen := map[string]int{}
	for _, path := range parts {
		name := filepath.Base(path)
		id := sanitizeID(name)
		seen[id]++
		if seen[id] > 1 {
			id = fmt.Sprintf("%s-%d", id, seen[id])
		}
		projects = append(projects, ProjectConfig{ID: id, Name: name, Path: path})
	}
	return projects
}

func splitCSV(raw string) []string {
	parts := strings.Split(raw, ",")
	out := make([]string, 0, len(parts))
	for _, part := range parts {
		item := strings.TrimSpace(part)
		if item != "" {
			out = append(out, item)
		}
	}
	return out
}

func discoverProjects(roots []string) ([]ProjectConfig, error) {
	var projects []ProjectConfig
	for _, root := range roots {
		abs, err := filepath.Abs(root)
		if err != nil {
			return nil, fmt.Errorf("解析扫描根目录失败 %s：%w", root, err)
		}
		entries, err := os.ReadDir(abs)
		// A saved mount may disappear between setup and restart. The registry
		// keeps the missing root and revalidates it before granting access.
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return nil, fmt.Errorf("读取扫描根目录失败 %s：%w", abs, err)
		}

		// 根目录本身也加入，方便用户仍然能在整个工作区运行 Codex。
		projects = append(projects, projectFromPath(abs))
		for _, entry := range entries {
			if !entry.IsDir() || skipScanDir(entry.Name()) {
				continue
			}
			child := filepath.Join(abs, entry.Name())
			projects = append(projects, projectFromPath(child))
		}
	}
	return projects, nil
}

func skipScanDir(name string) bool {
	if strings.HasPrefix(name, ".") {
		return true
	}
	switch name {
	case "node_modules", "vendor", "dist", "build", "target", "tmp", "temp":
		return true
	default:
		return false
	}
}

func projectFromPath(path string) ProjectConfig {
	name := filepath.Base(path)
	return ProjectConfig{ID: sanitizeID(name), Name: name, Path: path}
}

func mergeProjects(explicit, scanned []ProjectConfig) []ProjectConfig {
	merged := make([]ProjectConfig, 0, len(explicit)+len(scanned))
	seenPath := map[string]bool{}
	seenID := map[string]int{}
	add := func(project ProjectConfig) {
		abs, err := filepath.Abs(project.Path)
		if err == nil {
			project.Path = abs
		}
		key := project.Path
		if seenPath[key] {
			return
		}
		seenPath[key] = true
		if project.ID == "" {
			project.ID = sanitizeID(filepath.Base(project.Path))
		}
		baseID := project.ID
		seenID[baseID]++
		if seenID[baseID] > 1 {
			project.ID = fmt.Sprintf("%s-%d", baseID, seenID[baseID])
		}
		if project.Name == "" {
			project.Name = filepath.Base(project.Path)
		}
		merged = append(merged, project)
	}
	for _, project := range explicit {
		add(project)
	}
	for _, project := range scanned {
		add(project)
	}
	return merged
}

func sanitizeID(raw string) string {
	raw = strings.ToLower(raw)
	var b strings.Builder
	for _, r := range raw {
		switch {
		case r >= 'a' && r <= 'z':
			b.WriteRune(r)
		case r >= '0' && r <= '9':
			b.WriteRune(r)
		case r == '-' || r == '_':
			b.WriteRune(r)
		default:
			b.WriteRune('-')
		}
	}
	id := strings.Trim(b.String(), "-_")
	if id == "" {
		return "project"
	}
	return id
}

func (c Config) Validate() error {
	return c.validate(true)
}

func (c Config) validate(requireProjects bool) error {
	if c.Listen == "" {
		return fmt.Errorf("listen 不能为空")
	}
	if err := validateAgentListen(c.moduleValidationListen(), c.Network.AllowLAN); err != nil {
		return err
	}
	if c.Auth.Token == "" && !c.DevInsecure {
		return fmt.Errorf("AGENTD_TOKEN 或 auth.token 不能为空；开发临时绕过请设置 AGENTD_DEV_INSECURE=true")
	}
	if c.DevInsecure && (!isLoopbackListen(c.moduleValidationListen()) || c.LANAccessEnabled() || c.TailscaleAccessEnabled() || c.Tailcat.Enabled) {
		return fmt.Errorf("dev_insecure 只允许本机 loopback，远程访问必须使用 Bearer Token")
	}
	if c.Auth.Token != "" && len(c.Auth.Token) < 16 {
		return fmt.Errorf("token 太短，建议至少 32 字符")
	}
	if strings.Contains(strings.ToLower(c.Auth.Token), "change-me") {
		return fmt.Errorf("token 仍是示例占位值，请执行 agentd setup 生成随机 token")
	}
	if c.Dot != (DotConfig{}) {
		if !filepath.IsAbs(c.Dot.Socket) || filepath.Clean(c.Dot.Socket) != c.Dot.Socket || c.Dot.HTTPSProxyPort < 0 || c.Dot.HTTPSProxyPort > 65535 {
			return fmt.Errorf("dot.socket 必须为绝对路径，dot.https_proxy_port 应为 0 到 65535")
		}
		if c.DevInsecure || c.Auth.Token == "" {
			return fmt.Errorf("Dot 需要启用主机 Bearer 认证")
		}
	}
	if err := validateCapabilities(c.Capabilities); err != nil {
		return err
	}
	if c.Codex.IsEnabled() && c.Codex.Bin == "" {
		return fmt.Errorf("codex.bin 不能为空")
	}

	if c.Claude.Enabled && c.Claude.MaxConcurrentBridges <= 0 {
		return fmt.Errorf("claude.max_concurrent_bridges 必须大于 0")
	}

	if c.Agy.Enabled && c.Agy.MaxConcurrentSessions <= 0 {
		return fmt.Errorf("agy.max_concurrent_sessions 必须大于 0")
	}
	if _, err := NormalizeDeepSeekBaseURL(c.DeepSeek.BaseURL); err != nil {
		return err
	}
	if c.DeepSeek.Enabled {
		if strings.TrimSpace(c.DeepSeek.BaseURL) == "" {
			return fmt.Errorf("deepseek.base_url 不能为空")
		}
		// 凭据只从文件读取：主配置不进日志、不随安装包分发，不适合放 token。
		if strings.TrimSpace(c.DeepSeek.TokenFile) == "" {
			return fmt.Errorf("deepseek.token_file 不能为空")
		}
		if c.DeepSeek.MaxConcurrentSessions <= 0 {
			return fmt.Errorf("deepseek.max_concurrent_sessions 必须大于 0")
		}
	}
	if err := c.Tailcat.Validate(); err != nil {
		return err
	}
	switch normalizeRuntimeType(c.Runtime.Type) {
	case "codex_app_server":
	default:
		return fmt.Errorf("runtime.type 只支持 codex_app_server")
	}
	if err := c.validateSharedCodexHomePath(); err != nil {
		return err
	}
	switch strings.ToLower(strings.TrimSpace(c.AppServer.Transport)) {
	case "ssh":
		if err := ValidateAppServerSSHTarget(c.AppServer.SSHTarget); err != nil {
			return fmt.Errorf("app_server.ssh_target 无效：%w", err)
		}
	case "ws":
		if !SupportsManagedAppServer() {
			return fmt.Errorf("app_server.transport=ws 只支持 Windows 本机宿主")
		}
		if !c.AppServer.Managed {
			return fmt.Errorf("本机 app_server.transport=ws 必须由 agentd 管理")
		}
		if strings.TrimSpace(c.AppServer.WSTokenFile) == "" {
			return fmt.Errorf("本机 app_server.ws_token_file 不能为空")
		}
		if err := validateLoopbackWebSocketListen(c.AppServer.Listen); err != nil {
			return err
		}
	case "local":
		if !SupportsSharedLocalAppServer() {
			// 平台能力差异：本机共享 local 在任何版本都只支持 macOS 与 Linux，
			// 升级安装包不会改变这一点，所以不能报成「需要更新版本」。
			return fmt.Errorf("app_server.transport=local 只支持 macOS 与 Linux 本机宿主")
		}
		if c.AppServer.Managed || strings.TrimSpace(c.AppServer.Listen) != "" ||
			strings.TrimSpace(c.AppServer.WSTokenFile) != "" || strings.TrimSpace(c.AppServer.SSHTarget) != "" {
			return fmt.Errorf("共享本机 app_server.transport=local 不能混用 managed、listen、ws_token_file 或 ssh_target")
		}
	default:
		if IsRemovedAppServerTransport(c.AppServer.Transport) {
			return fmt.Errorf(
				"app_server.transport=%q 已被移除：%w",
				c.AppServer.Transport,
				ErrAppServerTransportRemoved,
			)
		}
		return fmt.Errorf(
			"app_server.transport=%q 无法识别：只支持 ssh，macOS 与 Linux 另支持共享 local，Windows 另支持受管 ws；%w",
			c.AppServer.Transport,
			ErrAppServerTransportUnsupported,
		)
	}
	if requireProjects && len(c.Projects) == 0 {
		return fmt.Errorf("projects 不能为空；可在 config.json 配置，或设置 AGENTD_PROJECTS=/path/a,/path/b 或 AGENTD_SCAN_ROOTS=/workspace")
	}
	if err := validateActions(c.Actions); err != nil {
		return err
	}
	return nil
}

func IsManagedLoopbackWS(listen string) bool { return validateLoopbackWebSocketListen(listen) == nil }

func validateLoopbackWebSocketListen(raw string) error {
	value := strings.TrimSpace(raw)
	if !strings.Contains(value, "://") {
		value = "ws://" + value
	}
	parsed, err := url.Parse(value)
	if err != nil || !strings.EqualFold(parsed.Scheme, "ws") || parsed.Port() == "" {
		return fmt.Errorf("本机 app_server.listen 必须是有效的 ws:// loopback 地址")
	}
	host := parsed.Hostname()
	ip := net.ParseIP(host)
	if !strings.EqualFold(host, "localhost") && (ip == nil || !ip.IsLoopback()) {
		return fmt.Errorf("本机 app_server.listen 只能使用 loopback 地址")
	}
	return nil
}

func validateCapabilities(capabilities CapabilityConfig) error {
	if len(capabilities.Disabled) > 32 {
		return fmt.Errorf("capabilities.disabled 最多配置 32 项")
	}
	seen := map[string]bool{}
	for index, raw := range capabilities.Disabled {
		name := strings.TrimSpace(raw)
		if !validCapabilityName(name) {
			return fmt.Errorf("capabilities.disabled[%d] 必须使用小写 snake_case_vN 格式", index)
		}
		if seen[name] {
			return fmt.Errorf("capabilities.disabled 重复：%s", name)
		}
		seen[name] = true
	}
	return nil
}

func validCapabilityName(name string) bool {
	versionSeparator := strings.LastIndex(name, "_v")
	if versionSeparator <= 0 || versionSeparator+2 >= len(name) {
		return false
	}
	base, version := name[:versionSeparator], name[versionSeparator+2:]
	if version[0] < '1' || version[0] > '9' {
		return false
	}
	for _, char := range version[1:] {
		if char < '0' || char > '9' {
			return false
		}
	}
	if base[0] < 'a' || base[0] > 'z' {
		return false
	}
	for _, char := range base[1:] {
		if (char < 'a' || char > 'z') && (char < '0' || char > '9') && char != '_' {
			return false
		}
	}
	return !strings.Contains(base, "__") && !strings.HasSuffix(base, "_")
}

func validateActions(actions []ActionConfig) error {
	if len(actions) > 50 {
		return fmt.Errorf("actions 最多配置 50 个")
	}
	seen := map[string]bool{}
	for index, action := range actions {
		prefix := fmt.Sprintf("actions[%d]", index)
		id := strings.TrimSpace(action.ID)
		if id == "" {
			return fmt.Errorf("%s.id 不能为空", prefix)
		}
		if !isSafeConfigID(id) {
			return fmt.Errorf("%s.id 只能包含字母、数字、下划线和短横线", prefix)
		}
		if seen[id] {
			return fmt.Errorf("actions.id 重复：%s", id)
		}
		seen[id] = true
		if strings.TrimSpace(action.Name) == "" {
			return fmt.Errorf("%s.name 不能为空", prefix)
		}
		command := strings.TrimSpace(action.Command)
		if command == "" {
			return fmt.Errorf("%s.command 不能为空", prefix)
		}
		if strings.ContainsRune(command, '\x00') || strings.ContainsAny(command, " \t\r\n") {
			return fmt.Errorf("%s.command 必须是单个可执行文件路径或 PATH 命令名，参数请放到 args", prefix)
		}
		if strings.ContainsRune(action.WorkingDir, '\x00') {
			return fmt.Errorf("%s.working_dir 不能包含非法字符", prefix)
		}
		if action.TimeoutSeconds < 0 || action.TimeoutSeconds > 120 {
			return fmt.Errorf("%s.timeout_seconds 必须在 0 到 120 秒之间", prefix)
		}
		if len(action.Args) > 64 {
			return fmt.Errorf("%s.args 最多 64 项", prefix)
		}
		for argIndex, arg := range action.Args {
			if strings.ContainsRune(arg, '\x00') {
				return fmt.Errorf("%s.args[%d] 不能包含非法字符", prefix, argIndex)
			}
			if len([]rune(arg)) > 1024 {
				return fmt.Errorf("%s.args[%d] 最多 1024 个字符", prefix, argIndex)
			}
		}
	}
	return nil
}

func isSafeConfigID(raw string) bool {
	for _, r := range raw {
		switch {
		case r >= 'a' && r <= 'z':
		case r >= 'A' && r <= 'Z':
		case r >= '0' && r <= '9':
		case r == '-' || r == '_':
		default:
			return false
		}
	}
	return true
}

func isLoopbackListen(raw string) bool {
	value := strings.TrimSpace(raw)
	if value == "" {
		return true
	}
	if strings.Contains(value, "://") {
		parsed, err := url.Parse(value)
		if err != nil {
			return false
		}
		value = parsed.Host
	}

	host := value
	if parsedHost, _, err := net.SplitHostPort(value); err == nil {
		host = parsedHost
	} else if strings.HasPrefix(value, "[") && strings.HasSuffix(value, "]") {
		host = strings.TrimPrefix(strings.TrimSuffix(value, "]"), "[")
	}
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

func validateAgentListen(raw string, allowLAN bool) error {
	value := strings.TrimSpace(raw)
	host, port, err := net.SplitHostPort(value)
	if err != nil || strings.TrimSpace(port) == "" {
		return fmt.Errorf("listen 必须是 host:port，实际为 %q", raw)
	}
	host = strings.Trim(strings.TrimSpace(host), "[]")
	if strings.EqualFold(host, "localhost") {
		return nil
	}
	ip := net.ParseIP(host)
	if ip == nil {
		return fmt.Errorf("listen 只允许 loopback、Tailscale 或私有局域网 IP，不能使用主机名或公网地址：%q", host)
	}
	if ip.IsLoopback() || isTailscaleListenIP(ip) {
		return nil
	}
	if ip.IsUnspecified() || ip.IsPrivate() {
		if !allowLAN {
			return fmt.Errorf("listen %q 会暴露到局域网，必须同时设置 network.allow_lan=true", raw)
		}
		return nil
	}
	return fmt.Errorf("listen 不能绑定公网或非私有地址：%q", host)
}

// isTailscaleListenIP 对 Tailscale 两个地址族一视同仁：IPv4 100.64.0.0/10 与 IPv6
// fd7a:115c:a1e0::/48。手动写成 Tailscale IPv6 的 listen 与 IPv4 一样只在 tailnet 内可达，
// 既不需要 allow_lan，也必须被识别为 Tailscale 意图；其他 IPv6 ULA 仍按局域网处理。
func isTailscaleListenIP(ip net.IP) bool {
	addr, ok := netip.AddrFromSlice(ip)
	return ok && tailscaleinfo.IsTailscaleAddress(addr)
}
