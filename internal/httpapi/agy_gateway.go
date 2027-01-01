package httpapi

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"

	"github.com/gaixianggeng/mimi-remote/internal/agybridge"
	"github.com/gaixianggeng/mimi-remote/internal/appserver"
	"github.com/gaixianggeng/mimi-remote/internal/claudeenv"
	"github.com/gaixianggeng/mimi-remote/internal/cliinspect"
	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/debuglog"
	"github.com/gaixianggeng/mimi-remote/internal/setup"
)

var appServerAgyAllowedMethods = map[string]struct{}{
	"initialize":              {},
	"initialized":             {},
	"thread/list":             {},
	"thread/loaded/list":      {},
	"thread/start":            {},
	"thread/resume":           {},
	"thread/fork":             {},
	"thread/read":             {},
	"thread/turns/list":       {},
	"thread/items/list":       {},
	"thread/name/set":         {},
	"turn/start":              {},
	"turn/steer":              {},
	"turn/interrupt":          {},
	"model/list":              {},
	"account/rateLimits/read": {},
	"slashCommand/list":       {},
}

type agyAdapterProbe struct {
	// 失效检查的观察代次，与常驻适配器的账户代次独立；同路径恢复也要推进。
	lookupRevision    uint64
	cliPath           string
	cliAbsent         bool
	cliFile           os.FileInfo
	account           agyAccountKey
	generation        uint64
	suspended         bool
	Status            string
	Path              string
	Version           string
	CLIVersion        string
	MinimumCLIVersion string
	Healthy           bool
	Error             string
	CheckedAt         time.Time
	Capabilities      *agybridge.AdapterCapabilities
}

type agyProbeMode uint8

const (
	agyProbeCached agyProbeMode = iota
	agyProbePairing
	agyProbeManual
)

type agyAccountKey struct {
	path, config string
}

type agyAuthProbeCache struct {
	account      agyAccountKey
	generation   uint64
	state        agybridge.AgyAuthState
	message      string
	suspended    bool
	pausePending bool
	syncPending  bool
	alignPending bool
	checkedAt    time.Time
}

const (
	agyAuthSignedInCacheTTL  = 2 * time.Minute
	agyAuthSignedOutCacheTTL = 5 * time.Second
	agyAuthUnknownCacheTTL   = 2 * time.Second
)

// 真实 `agy 1.5.14` 首次冷探测远端模型目录实测耗时约 7-10 秒；预留 15 秒避免正常已登录账号被误判为超时未知态（B11）。
var agyAuthProbeTimeout = 15 * time.Second
var agyBackgroundRefreshOverhead = 10 * time.Second

const agyMissingCLIMessage = "未检测到 Antigravity CLI (agy)。请先在电脑安装 agy 并完成登录。"
const agyAuthProbeTimeoutMessage = "Antigravity CLI 登录状态探测超时，正在重试确认"

func (p agyAdapterProbe) supportsMethod(method string) bool {
	return p.Healthy && p.Capabilities != nil && p.Capabilities.Supports(method)
}

func (p agyAdapterProbe) forkAvailable() bool {
	return p.Healthy && !p.suspended && p.Capabilities != nil && p.Capabilities.SupportsSessionFork(p.CLIVersion)
}

func (p agyAdapterProbe) fullAccessAvailable() bool {
	return p.Healthy && p.Capabilities != nil && p.Capabilities.FullAccess
}

func (p agyAdapterProbe) preserveThreadPermissionsAvailable() bool {
	return p.Healthy && p.Capabilities != nil && p.Capabilities.PreserveThreadPermissions
}

func newAgyAdapterSupervisor() *claudeBridgeSupervisor {
	return newResidentAdapterSupervisor(residentAdapterSupervisorConfig{
		RuntimeID:      appServerRuntimeAgyID,
		DisplayName:    "Antigravity adapter",
		TempDirPrefix:  "mimi-agy",
		DebugComponent: "agy-adapter",
		BuildEnv: func(extra map[string]string) ([]string, []string) {
			environment := agybridge.BuildEnv(extra)
			return environment, claudeenv.ProxyValues(environment)
		},
	})
}

func agyAdapterFix(probe agyAdapterProbe) string {
	switch probe.Status {
	case "agy_missing":
		return "安装 Antigravity CLI (agy) 并在终端登录"
	case "agy_unsupported":
		return "升级 Antigravity CLI (agy)"
	case "agy_signed_out":
		return "在终端运行 agy 完成登录"
	case "agy_auth_unknown":
		return "请稍后重试，或在终端运行 agy 确认登录状态"
	default:
		return agybridge.InstallHint
	}
}

func agyAccountConfigKey(cfg config.AgyConfig, environment []string) string {
	return strings.Join([]string{
		agybridge.AgyAuthCacheKey(environment),
		cfg.Env[agybridge.AgyBinaryEnvKey],
		os.Getenv(agybridge.AgyBinaryEnvKey),
		cfg.Env["PATH"],
		os.Getenv("PATH"),
	}, "\x00")
}

func (r *Router) resetAgyAuthLocked(account agyAccountKey) {
	r.agyAuth = agyAuthProbeCache{account: account, generation: r.agyAuth.generation + 1}
	r.agyRuntimeQuota = nil
	r.agyRuntimeQuotaCheckedAt = time.Time{}
}

func (r *Router) checkAgyAuthStatusCached(ctx context.Context, probe *agyAdapterProbe, env []string, mode agyProbeMode, startMissingEpoch uint64) (agybridge.AgyAuthState, string, bool) {
	r.agyMu.Lock()
	if r.agyMissingEpoch != startMissingEpoch {
		current := r.agyAuth
		r.agyMu.Unlock()
		return current.state, current.message, current.suspended
	}
	if probe.cliFile != nil && r.agyProbe.cliPath == probe.cliPath {
		// 新复查已经找到同一可执行文件，早于这次确认的缺失不能打断后续 models。
		r.agyProbe.lookupRevision++
	}
	if r.agyAuth.account != probe.account {
		r.resetAgyAuthLocked(probe.account)
		r.agyAuth.alignPending = r.agyAdapterAccount == probe.account
	}
	cached := r.agyAuth
	probe.generation = cached.generation
	r.agyMu.Unlock()

	if cached.alignPending {
		aligned, ok := r.alignAgyAdapterAccount(ctx, *probe, startMissingEpoch)
		if !ok {
			return agybridge.AgyAuthUnknown, agybridge.AgyAuthUnknownMessage, cached.suspended
		}
		cached = aligned
		probe.generation = cached.generation
	}

	ttl := agyAuthSignedInCacheTTL
	switch cached.state {
	case agybridge.AgyAuthSignedOut:
		ttl = agyAuthSignedOutCacheTTL
	case agybridge.AgyAuthUnknown:
		ttl = agyAuthUnknownCacheTTL
	}
	if (mode != agyProbeManual && cached.suspended) ||
		(mode == agyProbeCached && time.Since(cached.checkedAt) < ttl) {
		return cached.state, cached.message, cached.suspended
	}
	if ctx.Err() != nil {
		return cached.state, cached.message, cached.suspended
	}

	authCtx, cancel := context.WithTimeout(ctx, agyAuthProbeTimeout)
	state, message, suspended := agybridge.ProbeAgyAuthStatus(authCtx, probe.cliPath, env)
	callerCanceled := ctx.Err() != nil
	cancel()
	if callerCanceled {
		return cached.state, cached.message, cached.suspended
	}

	r.agyMu.Lock()
	if r.agyMissingEpoch != startMissingEpoch {
		current := r.agyAuth
		r.agyMu.Unlock()
		return current.state, current.message, current.suspended
	}
	if probe.account != r.agyAuth.account || probe.generation != r.agyAuth.generation {
		current := r.agyAuth
		r.agyMu.Unlock()
		if current.account == probe.account {
			probe.generation = current.generation
			return current.state, current.message, current.suspended
		}
		return agybridge.AgyAuthUnknown, agybridge.AgyAuthUnknownMessage, false
	}
	if r.agyAuth.suspended {
		if mode != agyProbeManual || state != agybridge.AgyAuthSignedIn || suspended {
			if suspended {
				r.agyAuth.state, r.agyAuth.message = state, message
				r.agyAuth.checkedAt = time.Now().UTC()
			}
			current := r.agyAuth
			r.agyMu.Unlock()
			return current.state, current.message, true
		}
		// 仅在确认常驻适配器同步成功后再换代并发布恢复结果，避免未同步前暴露健康态。
		prevGen := r.agyAuth.generation
		nextGen := prevGen + 1
		r.agyMu.Unlock()
		syncedGen, ok := r.updateRunningAgyAdapterAccount(ctx, *probe, nextGen, 0, false)
		r.agyMu.Lock()
		if r.agyMissingEpoch != startMissingEpoch {
			current := r.agyAuth
			r.agyMu.Unlock()
			return current.state, current.message, current.suspended
		}
		if probe.account != r.agyAuth.account || r.agyAuth.generation != prevGen {
			current := r.agyAuth
			r.agyMu.Unlock()
			if current.account == probe.account {
				probe.generation = current.generation
				return current.state, current.message, current.suspended
			}
			return agybridge.AgyAuthUnknown, agybridge.AgyAuthUnknownMessage, false
		}
		if !ok {
			current := r.agyAuth
			r.agyMu.Unlock()
			if current.state == agybridge.AgyAuthSignedIn {
				return agybridge.AgyAuthUnknown, agybridge.AgyAuthUnknownMessage, true
			}
			return current.state, current.message, true
		}
		finalGen := nextGen
		if syncedGen > finalGen {
			finalGen = syncedGen
		}
		r.agyAuth = agyAuthProbeCache{
			account:    probe.account,
			generation: finalGen,
			state:      state,
			message:    message,
			suspended:  false,
			checkedAt:  time.Now().UTC(),
		}
		r.agyRuntimeQuota = nil
		r.agyRuntimeQuotaCheckedAt = time.Time{}
		probe.generation = finalGen
		r.agyMu.Unlock()
		return state, message, false
	}

	if suspended {
		r.agyAuth.state, r.agyAuth.message = state, message
		r.markAgySuspendedLocked()
		r.agyAuth.pausePending = true
		r.agyMu.Unlock()
		// models 也可能在适配器已经常驻时首先发现停用，通知它暂停取额与新回合。
		r.retryAgyAdapterPause(ctx, *probe)
		return state, message, true
	}
	if mode == agyProbeManual && state == agybridge.AgyAuthSignedIn {
		// 健康同账户刷新先与常驻适配器同步：若适配器也健康则保留当前代次，避免影响正在进行的配对与回合；
		// 若适配器已失步或从停用态恢复，确认同步成功后再推进代次；同步失败则不发布健康结果。
		prevGen := r.agyAuth.generation
		syncGen := prevGen
		if r.agyAuth.syncPending {
			// 同步恢复后旧的配对快照也要重新确认。
			syncGen++
		}
		r.agyMu.Unlock()
		syncedGen, ok := r.updateRunningAgyAdapterAccount(ctx, *probe, syncGen, prevGen+1, false)
		r.agyMu.Lock()
		if r.agyMissingEpoch != startMissingEpoch {
			current := r.agyAuth
			r.agyMu.Unlock()
			return current.state, current.message, current.suspended
		}
		if probe.account != r.agyAuth.account || r.agyAuth.generation != prevGen {
			current := r.agyAuth
			r.agyMu.Unlock()
			if current.account == probe.account {
				probe.generation = current.generation
				return current.state, current.message, current.suspended
			}
			return agybridge.AgyAuthUnknown, agybridge.AgyAuthUnknownMessage, false
		}
		if !ok {
			r.agyAuth.checkedAt = time.Time{}
			r.agyAuth.syncPending = true
			suspendedNow := r.agyAuth.suspended
			r.agyMu.Unlock()
			return agybridge.AgyAuthUnknown, agybridge.AgyAuthUnknownMessage, suspendedNow
		}
		if r.agyAuth.suspended && syncedGen <= prevGen {
			current := r.agyAuth
			r.agyMu.Unlock()
			return current.state, current.message, true
		}
		if syncedGen > prevGen {
			r.agyAuth.generation = syncedGen
			r.agyAuth.suspended = false
			r.agyRuntimeQuota = nil
			r.agyRuntimeQuotaCheckedAt = time.Time{}
			probe.generation = syncedGen
		}
		r.agyAuth.state, r.agyAuth.message = state, message
		r.agyAuth.syncPending = false
		r.agyAuth.checkedAt = time.Now().UTC()
		current := r.agyAuth
		r.agyMu.Unlock()
		return current.state, current.message, current.suspended
	}
	r.agyAuth.state, r.agyAuth.message = state, message
	r.agyAuth.checkedAt = time.Now().UTC()
	r.agyMu.Unlock()
	return state, message, false
}

const agyAccountSuspendedLine = "mimi-agy-account-suspended "
const agyAccountProbeMethod = "mimi/internal/agy/account-probe"
const agyStartupGenerationEnv = "MIMI_INTERNAL_AGY_ACCOUNT_GENERATION"
const agyStartupSuspendedEnv = "MIMI_INTERNAL_AGY_ACCOUNT_SUSPENDED"
const agyStartupModelsSuspendedEnv = "MIMI_INTERNAL_AGY_ACCOUNT_MODELS_SUSPENDED"

func (r *Router) markAgySuspendedLocked() {
	if r.agyAuth.suspended {
		return
	}
	r.agyAuth.suspended = true
	r.agyAuth.checkedAt = time.Now().UTC()
	debuglog.Printf("agy-adapter", "account probe category=tos_suspended")
}

func (r *Router) observeAgyAdapterStderr(probe agyAdapterProbe, line string) bool {
	raw, ok := strings.CutPrefix(line, agyAccountSuspendedLine)
	if !ok {
		return false
	}
	parsedGen, err := strconv.ParseUint(raw, 10, 53)
	if err != nil {
		return true
	}
	generation := parsedGen
	if generation == 0 {
		generation = probe.generation
	}
	r.agyMu.Lock()
	defer r.agyMu.Unlock()
	if r.agyAuth.account != probe.account {
		return true
	}
	if parsedGen == 0 {
		if r.agyAuth.generation == generation {
			r.markAgySuspendedLocked()
		}
		return true
	}
	if generation >= r.agyAuth.generation {
		if generation > r.agyAuth.generation {
			r.agyAuth.generation = generation
		}
		r.markAgySuspendedLocked()
	}
	return true
}

func (r *Router) agyAdapterStderrConsumer(probe agyAdapterProbe) func(string) bool {
	return func(line string) bool {
		return r.observeAgyAdapterStderr(probe, line)
	}
}

func (r *Router) ensureAgyAdapter(bin string, probe agyAdapterProbe) (string, error) {
	return r.ensureAgyAdapterFor(bin, probe, true)
}

func (r *Router) ensureAgyAdapterFor(bin string, probe agyAdapterProbe, allowStart bool) (string, error) {
	// 启动与常驻适配器账户同步串行，替代进程使用已确认的账户状态，同时不被后台慢速 models 探测阻塞。
	r.agyAdapterMu.Lock()
	defer r.agyAdapterMu.Unlock()
	r.agyMu.Lock()
	state := r.agyAuth
	r.agyMu.Unlock()
	if state.account != probe.account {
		state = agyAuthProbeCache{}
	}
	startupEnv := map[string]string{
		agyStartupGenerationEnv:      strconv.FormatUint(state.generation, 10),
		agyStartupSuspendedEnv:       strconv.FormatBool(state.suspended),
		agyStartupModelsSuspendedEnv: strconv.FormatBool(state.suspended && state.state == agybridge.AgyAuthUnknown),
	}
	previousStart := r.agyAdapter.runningSince()
	address, err := r.agyAdapter.ensureWithStartupEnv(bin, r.cfg.Agy.Args, probe.launchEnv(r.cfg.Agy), allowStart, r.agyAdapterStderrConsumer(probe), startupEnv)
	if err == nil {
		if started := r.agyAdapter.runningSince(); started != nil && (previousStart == nil || !started.Equal(*previousStart)) {
			r.agyMu.Lock()
			r.agyAdapterAccount = probe.account
			r.agyMu.Unlock()
		}
	}
	return address, err
}

func (r *Router) retryAgyAdapterPause(ctx context.Context, probe agyAdapterProbe) {
	r.agyMu.Lock()
	state := r.agyAuth
	r.agyMu.Unlock()
	if !state.pausePending || state.account != probe.account || ctx.Err() != nil {
		return
	}
	// 首次暂停未送达时，下次读取仍需同步。若进程已退出，替代进程在预热前继承停用。
	if _, ok := r.updateRunningAgyAdapterAccount(ctx, probe, state.generation, 0, true); !ok {
		return
	}
	r.agyMu.Lock()
	if r.agyAuth.generation == state.generation {
		r.agyAuth.pausePending = false
	}
	r.agyMu.Unlock()
}

type agyAdapterAccountState struct {
	Generation       uint64 `json:"generation"`
	SuspensionSource string `json:"suspensionSource"`
}

func (r *Router) alignAgyAdapterAccount(ctx context.Context, probe agyAdapterProbe, startMissingEpoch uint64) (agyAuthProbeCache, bool) {
	// 自动发现切回常驻进程的 CLI 时，只对齐代次并读取已登记的停用状态。
	response, err := r.callRunningAgyAdapterAccount(ctx, probe, map[string]any{
		"generation": probe.generation,
		"alignOnly":  true,
	})
	if err != nil && !errors.Is(err, errAdapterRestartRequired) {
		return agyAuthProbeCache{}, false
	}
	if response != nil && response.Generation < probe.generation {
		return agyAuthProbeCache{}, false
	}
	r.agyMu.Lock()
	defer r.agyMu.Unlock()
	if r.agyMissingEpoch != startMissingEpoch {
		return r.agyAuth, false
	}
	if response != nil {
		r.agyAuth.generation = max(r.agyAuth.generation, response.Generation)
		if response.SuspensionSource != "" {
			if response.SuspensionSource == "models" {
				r.agyAuth.state, r.agyAuth.message = agybridge.AgyAuthUnknown, agybridge.AgyAuthUnknownMessage
			}
			r.markAgySuspendedLocked()
		}
	}
	r.agyAuth.alignPending = false
	return r.agyAuth, true
}

func (r *Router) updateRunningAgyAdapterAccount(ctx context.Context, probe agyAdapterProbe, generation, recoveryGeneration uint64, suspended bool) (uint64, bool) {
	params := map[string]any{"generation": generation, "suspended": suspended}
	if recoveryGeneration > generation {
		params["recoveryGeneration"] = recoveryGeneration
	}
	response, err := r.callRunningAgyAdapterAccount(ctx, probe, params)
	if err != nil {
		return 0, false
	}
	if response == nil {
		return generation, true
	}
	return max(generation, response.Generation), true
}

func (r *Router) callRunningAgyAdapterAccount(ctx context.Context, probe agyAdapterProbe, params map[string]any) (*agyAdapterAccountState, error) {
	r.agyAdapterMu.Lock()
	defer r.agyAdapterMu.Unlock()
	if r.agyAdapter == nil || r.agyAdapter.runningSince() == nil {
		return nil, nil
	}
	if _, err := r.agyAdapter.ensureRunning(probe.Path, r.cfg.Agy.Args, probe.launchEnv(r.cfg.Agy), false); err != nil {
		return nil, err
	}
	conn, _, err := r.agyAdapter.dial()
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	client := appserver.NewClient(conn, conn, appserver.ClientOptions{})
	defer client.Close()
	ctx, cancel := context.WithTimeout(ctx, claudeRuntimeProbeTimeout)
	defer cancel()
	var response agyAdapterAccountState
	err = client.Call(ctx, agyAccountProbeMethod, params, &response)
	var rpcErr *appserver.RPCError
	// 旧适配器不会报告终态，也没有需要清除的内部停用缓存。
	if errors.As(err, &rpcErr) && rpcErr.Code == -32601 {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &response, nil
}

func (r *Router) agyMissingEpochSnapshot() uint64 {
	r.agyMu.Lock()
	epoch := r.agyMissingEpoch
	r.agyMu.Unlock()
	return epoch
}

func (r *Router) refreshAgyAdapterProbe() agyAdapterProbe {
	r.agyInspectMu.Lock()
	defer r.agyInspectMu.Unlock()
	env := agybridge.BuildEnv(r.cfg.Agy.Env)
	startMissingEpoch := r.agyMissingEpochSnapshot()
	return r.setAgyAdapterProbeIfEpoch(
		r.inspectAgyAdapter(context.Background(), setup.NewRuntimeDiscovery(), env, agyAccountConfigKey(r.cfg.Agy, env), agyProbeCached, startMissingEpoch),
		startMissingEpoch,
		true,
	)
}

func (r *Router) inspectAgyAdapter(ctx context.Context, discovery setup.RuntimeDiscovery, env []string, configKey string, mode agyProbeMode, startMissingEpoch uint64) agyAdapterProbe {
	probe := agyAdapterProbe{Status: "disabled"}
	if !r.cfg.Agy.Enabled {
		return probe
	}
	bin := strings.TrimSpace(r.cfg.Agy.AdapterBin)
	path, ok := agybridge.ResolveBinary(bin)
	if !ok {
		probe.Path = bin
		probe.Status = "missing_command"
		probe.Error = "未找到 mimi-agy-adapter，可重新安装 Mimi Remote 或配置 agy.adapter_bin"
		return probe
	}
	probe.Path = path

	verCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	out, err := cliinspect.Stdout(verCtx, path, env, append(append([]string{}, r.cfg.Agy.Args...), "--version")...)
	cancel()
	if err != nil {
		probe.Status = "missing_version"
		probe.Error = agybridge.UpgradeMessage("")
		return probe
	}
	version, ok := agybridge.ParseVersion(string(bytes.TrimSpace(out)))
	probe.Version = version
	if !ok || !agybridge.IsSupported(version) {
		probe.Status = "unsupported_version"
		probe.Error = agybridge.UpgradeMessage(version)
		return probe
	}
	capabilities, err := agybridge.ReadAdapterCapabilities(ctx, path, r.cfg.Agy.Args, env)
	if err != nil {
		probe.Status = "missing_capabilities"
		probe.Error = "无法读取 Antigravity 适配器的能力声明：" + err.Error()
		return probe
	}
	probe.Capabilities = &capabilities
	probe.MinimumCLIVersion = strings.TrimSpace(capabilities.Agy.MinimumVersion)

	candidate, err := discovery.Resolve(ctx, setup.AgyRuntime(r.cfg.Agy, probe.MinimumCLIVersion, env))
	probe.CLIVersion, probe.cliPath = candidate.Version, candidate.Path
	if err != nil {
		probe.Status = "agy_missing"
		probe.cliAbsent = candidate.Path == ""
		probe.Error = "未检测到可用的 Antigravity CLI (agy)。请检查安装或配置的路径。"
		if errors.Is(err, setup.ErrRuntimeIncompatible) {
			probe.Status = "agy_unsupported"
			probe.Error = agybridge.AgyUpgradeMessage(candidate.Version, probe.MinimumCLIVersion)
		}
		return probe
	}
	probe.cliFile, err = os.Stat(candidate.Path)
	if isAgyExecutableMissingError(err) {
		// --version 执行期间入口也可能被移除。不要复用先前登录态或清空新一轮缺失检查。
		probe.Status = "agy_missing"
		probe.cliAbsent = true
		probe.Error = agyMissingCLIMessage
		return probe
	}
	probe.account = agyAccountKey{path: candidate.Path, config: configKey}
	return r.probeAgyAccount(ctx, probe, env, mode, startMissingEpoch)
}

func (r *Router) probeAgyAccount(ctx context.Context, probe agyAdapterProbe, env []string, mode agyProbeMode, startMissingEpoch uint64) agyAdapterProbe {
	authState, authMsg, suspended := r.checkAgyAuthStatusCached(ctx, &probe, env, mode, startMissingEpoch)
	probe.suspended = suspended
	switch authState {
	case agybridge.AgyAuthSignedOut:
		probe.Status = "agy_signed_out"
		probe.Healthy = false
		probe.Error = authMsg
		return probe
	case agybridge.AgyAuthUnknown:
		probe.Status = "agy_auth_unknown"
		probe.Healthy = false
		probe.Error = authMsg
		return probe
	}

	probe.Status = "ready"
	probe.Healthy = true
	probe.Error = ""
	return probe
}

func (r *Router) publishAgyProbeLocked(probe agyAdapterProbe) agyAdapterProbe {
	probe.lookupRevision = r.agyProbe.lookupRevision + 1
	r.agyProbe = r.applyAgySuspensionLocked(probe)
	if probe.Status == "agy_missing" && probe.cliAbsent {
		r.clearAgyMissingAccountLocked(probe)
	}
	return r.agyProbe
}

func (r *Router) setAgyAdapterProbe(probe agyAdapterProbe) agyAdapterProbe {
	return r.setAgyAdapterProbeIfEpoch(probe, 0, false)
}

func (r *Router) setAgyAdapterProbeIfEpoch(probe agyAdapterProbe, expectedMissingEpoch uint64, checkEpoch bool) agyAdapterProbe {
	r.agyMu.Lock()
	if checkEpoch && r.agyMissingEpoch != expectedMissingEpoch {
		current := r.applyAgySuspensionLocked(r.agyProbe)
		r.agyMu.Unlock()
		return current
	}
	if probe.generation != 0 && probe.generation != r.agyAuth.generation {
		current := r.applyAgySuspensionLocked(r.agyProbe)
		r.agyMu.Unlock()
		return current
	}
	probe.CheckedAt = time.Now().UTC()
	probe = r.publishAgyProbeLocked(probe)
	r.agyMu.Unlock()
	if debuglog.Enabled() {
		methods := -1
		if probe.Capabilities != nil {
			methods = len(probe.Capabilities.Methods)
		}
		debuglog.Printf("agy-adapter", "probe status=%s healthy=%t methods=%d", probe.Status, probe.Healthy, methods)
	}
	return probe
}

func (r *Router) agyAdapterProbeSnapshot() agyAdapterProbe {
	r.agyMu.Lock()
	defer r.agyMu.Unlock()
	if !r.cfg.Agy.Enabled {
		return agyAdapterProbe{Status: "disabled"}
	}
	if r.agyProbe.CheckedAt.IsZero() {
		return agyAdapterProbe{Status: "unknown"}
	}
	return r.applyAgySuspensionLocked(r.agyProbe)
}

func (r *Router) applyAgySuspensionLocked(probe agyAdapterProbe) agyAdapterProbe {
	if probe.account != (agyAccountKey{}) && probe.account == r.agyAuth.account && r.agyAuth.suspended {
		probe.suspended = true
	}
	return probe
}

func (p agyAdapterProbe) launchEnv(cfg config.AgyConfig) map[string]string {
	env := agybridge.BuildEnvMap(cfg.Env)
	if p.cliPath != "" {
		env[agybridge.AgyBinaryEnvKey] = p.cliPath
	}
	return env
}

func isAgyProbeCanceledOrTimedOut(ctx context.Context, err error) bool {
	return errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) || (ctx != nil && ctx.Err() != nil)
}

func isAgyExecutableMissingError(err error) bool {
	return errors.Is(err, exec.ErrNotFound) || errors.Is(err, os.ErrNotExist)
}

func (r *Router) invalidateAgyMissingProbe(lookupRevision uint64) agyAdapterProbe {
	r.agyMu.Lock()
	defer r.agyMu.Unlock()
	// 文件检查在锁外执行。只撤销发起检查时的那份快照，避免晚到的旧路径
	// 缺失覆盖手动恢复、切换 CLI 或后台超时后发布的新状态。
	if r.agyProbe.lookupRevision != lookupRevision {
		return r.applyAgySuspensionLocked(r.agyProbe)
	}
	probe := r.agyProbe
	probe.Status = "agy_missing"
	probe.cliAbsent = true
	probe.Healthy = false
	probe.Error = agyMissingCLIMessage
	probe.CheckedAt = time.Now().UTC()
	return r.publishAgyProbeLocked(probe)
}

func (r *Router) clearAgyMissingAccountLocked(probe agyAdapterProbe) {
	if probe.account != (agyAccountKey{}) && r.agyAuth.account != probe.account {
		// 另一条 CLI 路径已进入认证。旧入口失效应立即可见，但不能撤销新账户的在途结果。
		return
	}
	r.agyMissingEpoch++
	if !r.agyAuth.suspended {
		// 保留同一账户及其代次，避免 CLI 短暂移走再放回后丢弃常驻适配器的首次停用信号。
		r.agyAuth.state = agybridge.AgyAuthUnknown
		r.agyAuth.message = agybridge.AgyAuthUnknownMessage
		r.agyAuth.checkedAt = time.Time{}
	}
	r.agyRuntimeQuota = nil
	r.agyRuntimeQuotaCheckedAt = time.Time{}
}

// currentAgyAdapterProbe 统一返回 config、runtime/status 与新 WS 握手共享的就绪状态（B13）。
// 每次读取都在微秒级校验 agy 可执行入口是否仍在；若二进制已消失，立即令就绪缓存失效，
// 消除 5 秒 TTL 窗口内三者结论不一致的问题。
func (r *Router) currentAgyAdapterProbe() agyAdapterProbe {
	return r.currentAgyAdapterProbeWithDiscovery(setup.NewRuntimeDiscovery())
}

func (r *Router) currentAgyAdapterProbeWithDiscovery(discovery setup.RuntimeDiscovery) agyAdapterProbe {
	return r.currentAgyAdapterProbeFor(context.Background(), discovery, agyProbeCached)
}

func (r *Router) cancelAgyBackgroundRefreshForShutdown() {
	r.agyMu.Lock()
	r.agyBgClosed = true
	cancel := r.agyBgCancel
	runCancel := r.agyBgRunCancel
	r.agyMu.Unlock()
	if runCancel != nil {
		runCancel()
	}
	if cancel != nil {
		cancel()
	}
}

func (r *Router) waitAgyBackgroundRefresh() {
	r.agyBgWG.Wait()
}

func (r *Router) agyProbeStaleLocked(probe agyAdapterProbe, auth agyAuthProbeCache) (bool, bool) {
	probeStale := probe.CheckedAt.IsZero() || time.Since(probe.CheckedAt) >= claudeBridgeProbeCacheTTL
	authStale := probe.account != (agyAccountKey{}) &&
		auth.account == probe.account &&
		!auth.checkedAt.IsZero() &&
		time.Since(auth.checkedAt) >= agyAuthSignedInCacheTTL
	return probeStale, authStale
}

func (r *Router) triggerAgyBackgroundRefresh(discovery setup.RuntimeDiscovery, env []string, configKey string, missingEpoch uint64) bool {
	r.agyMu.Lock()
	if r.agyBgClosed || !r.cfg.Agy.Enabled || r.agyBgRefreshRunning || r.agyManualWaiting > 0 {
		r.agyMu.Unlock()
		return false
	}
	if r.agyBgCtx == nil {
		r.agyBgCtx, r.agyBgCancel = context.WithCancel(context.Background())
	}
	runCtx, runCancel := context.WithCancel(r.agyBgCtx)
	r.agyBgRefreshRunning = true
	r.agyBgRunCancel = runCancel
	r.agyBgWG.Add(1)
	r.agyMu.Unlock()

	go func() {
		defer r.agyBgWG.Done()
		defer func() {
			runCancel()
			r.agyMu.Lock()
			r.agyBgRefreshRunning = false
			r.agyBgRunCancel = nil
			r.agyMu.Unlock()
		}()
		r.runAgyBackgroundRefresh(runCtx, discovery, env, configKey, missingEpoch)
	}()
	return true
}

func (r *Router) runAgyBackgroundRefresh(runCtx context.Context, discovery setup.RuntimeDiscovery, env []string, configKey string, missingEpoch uint64) {
	if runCtx.Err() != nil || !r.cfg.Agy.Enabled {
		return
	}
	r.agyInspectMu.Lock()
	defer r.agyInspectMu.Unlock()
	if runCtx.Err() != nil || !r.cfg.Agy.Enabled {
		return
	}
	currentEnv := agybridge.BuildEnv(r.cfg.Agy.Env)
	if agyAccountConfigKey(r.cfg.Agy, currentEnv) != configKey {
		return
	}

	r.agyMu.Lock()
	if r.agyBgClosed || r.agyManualWaiting > 0 || r.agyMissingEpoch != missingEpoch {
		r.agyMu.Unlock()
		return
	}
	probe := r.agyProbe
	auth := r.agyAuth
	suspended := probe.generation != 0 && probe.generation == auth.generation && auth.suspended
	probeStale, authStale := r.agyProbeStaleLocked(probe, auth)
	r.agyMu.Unlock()

	if suspended || (!probeStale && !authStale) {
		return
	}

	// 为外层背景刷新预留大于 agyAuthProbeTimeout 的预算，确保常规情况下 agy models 超时能先被
	// checkAgyAuthStatusCached 识别；若发现阶段加认证阶段整体耗尽后台预算，则主动发布不可用诊断，
	// 避免继续复用过期的已登录快照。
	refreshTimeout := agyAuthProbeTimeout + agyBackgroundRefreshOverhead
	refreshCtx, cancel := context.WithTimeout(runCtx, refreshTimeout)
	defer cancel()

	inspected := r.inspectAgyAdapter(refreshCtx, discovery, env, configKey, agyProbeCached, missingEpoch)
	if runCtx.Err() != nil {
		// 主动取消（Shutdown 或手动刷新抢占）不覆盖当前状态。
		return
	}
	if agyAccountConfigKey(r.cfg.Agy, agybridge.BuildEnv(r.cfg.Agy.Env)) != configKey {
		return
	}
	if errors.Is(refreshCtx.Err(), context.DeadlineExceeded) {
		target := probe
		if inspected.account != (agyAccountKey{}) && inspected.generation != 0 {
			// 已选定新 CLI 并完成鉴权换代时，使用本轮选中的 CLI 与代次发布不可用诊断，避免快照滞留在旧代次。
			target = inspected
		}
		r.publishAgyBackgroundTimeout(target, missingEpoch)
		return
	}
	if refreshCtx.Err() != nil {
		return
	}
	r.setAgyAdapterProbeIfEpoch(inspected, missingEpoch, true)
}

func (r *Router) publishAgyBackgroundTimeout(target agyAdapterProbe, expectedMissingEpoch uint64) {
	now := time.Now().UTC()
	r.agyMu.Lock()
	defer r.agyMu.Unlock()
	if r.agyBgClosed || r.agyManualWaiting > 0 || r.agyMissingEpoch != expectedMissingEpoch {
		return
	}
	if target.account != (agyAccountKey{}) && r.agyAuth.account != target.account {
		return
	}
	if target.generation != 0 && r.agyAuth.generation != target.generation {
		return
	}
	if r.agyAuth.suspended {
		return
	}
	r.agyAuth.state = agybridge.AgyAuthUnknown
	r.agyAuth.message = agyAuthProbeTimeoutMessage
	r.agyAuth.checkedAt = now

	timedOut := target
	timedOut.Status = "agy_auth_unknown"
	timedOut.Healthy = false
	timedOut.Error = agyAuthProbeTimeoutMessage
	timedOut.CheckedAt = now
	r.publishAgyProbeLocked(timedOut)
}

func (r *Router) tryFastCachedAgyAdapterProbe(
	ctx context.Context,
	discovery setup.RuntimeDiscovery,
	env []string,
	configKey string,
) (agyAdapterProbe, bool) {
	r.agyMu.Lock()
	if !r.cfg.Agy.Enabled {
		r.agyMu.Unlock()
		return agyAdapterProbe{Status: "disabled"}, true
	}
	probe := r.agyProbe
	auth := r.agyAuth
	missingEpoch := r.agyMissingEpoch
	if !probe.CheckedAt.IsZero() {
		probe = r.applyAgySuspensionLocked(probe)
	}
	r.agyMu.Unlock()

	// 冷启动或非健康快照走同步路径，确保首次探测与异常恢复及时收敛。
	if probe.CheckedAt.IsZero() || !probe.Healthy {
		return agyAdapterProbe{}, false
	}
	// 账户配置变更走同步路径，避免返回旧 profile 快照。
	if probe.account.path != "" && probe.account.config != configKey {
		return agyAdapterProbe{}, false
	}
	// 停用态与待对齐/同步态沿用原有同步路径（停用态常规读取不会触发 agy models）。
	suspended := probe.generation != 0 && probe.generation == auth.generation && auth.suspended
	if suspended {
		return agyAdapterProbe{}, false
	}
	if probe.account != (agyAccountKey{}) && auth.account == probe.account && (auth.alignPending || auth.syncPending) {
		return agyAdapterProbe{}, false
	}
	if ctx.Err() != nil {
		return r.agyAdapterProbeSnapshot(), true
	}

	req := setup.AgyRuntime(r.cfg.Agy, probe.MinimumCLIVersion, env)
	path := firstNonEmpty(probe.cliPath, os.Getenv(agybridge.AgyBinaryEnvKey), req.Pin, "agy")
	if _, err := discovery.LookupExecutable(ctx, req, path); err != nil {
		if isAgyProbeCanceledOrTimedOut(ctx, err) {
			return r.agyAdapterProbeSnapshot(), true
		}
		if isAgyExecutableMissingError(err) {
			return r.invalidateAgyMissingProbe(probe.lookupRevision), true
		}
		return r.agyAdapterProbeSnapshot(), true
	}

	probeStale, authStale := r.agyProbeStaleLocked(probe, auth)
	if probeStale || authStale {
		r.triggerAgyBackgroundRefresh(discovery, env, configKey, missingEpoch)
	}
	return r.agyAdapterProbeSnapshot(), true
}

func (r *Router) currentAgyAdapterProbeFor(ctx context.Context, discovery setup.RuntimeDiscovery, mode agyProbeMode) agyAdapterProbe {
	if !r.cfg.Agy.Enabled {
		return agyAdapterProbe{Status: "disabled"}
	}
	env := agybridge.BuildEnv(r.cfg.Agy.Env)
	configKey := agyAccountConfigKey(r.cfg.Agy, env)
	if mode == agyProbeCached {
		if fastProbe, ok := r.tryFastCachedAgyAdapterProbe(ctx, discovery, env, configKey); ok {
			return fastProbe
		}
	}

	if mode == agyProbeManual {
		// 显式手动诊断优先于在途后台刷新：立即取消后台探测并阻止新后台探测抢占 agyInspectMu，
		// 避免后台慢查询消耗手动诊断预算导致漏报登出或超时。
		r.agyMu.Lock()
		r.agyManualWaiting++
		// 旧文件查询不得抢占本次复查；复查期间新发起的查询仍可立即报告真实移除。
		r.agyProbe.lookupRevision++
		runCancel := r.agyBgRunCancel
		r.agyMu.Unlock()
		if runCancel != nil {
			runCancel()
		}
		defer func() {
			r.agyMu.Lock()
			r.agyManualWaiting--
			r.agyMu.Unlock()
		}()
	}

	startedAt := time.Now()
	r.agyInspectMu.Lock()
	defer r.agyInspectMu.Unlock()
	probe := r.agyAdapterProbeSnapshot()
	if !r.cfg.Agy.Enabled {
		return probe
	}
	env = agybridge.BuildEnv(r.cfg.Agy.Env)
	configKey = agyAccountConfigKey(r.cfg.Agy, env)
	refresh := func() agyAdapterProbe {
		if ctx.Err() != nil {
			return r.agyAdapterProbeSnapshot()
		}
		startMissingEpoch := r.agyMissingEpochSnapshot()
		inspected := r.inspectAgyAdapter(ctx, discovery, env, configKey, mode, startMissingEpoch)
		if ctx.Err() != nil {
			return r.agyAdapterProbeSnapshot()
		}
		return r.setAgyAdapterProbeIfEpoch(inspected, startMissingEpoch, true)
	}
	if probe.account.path != "" && probe.account.config != configKey {
		return refresh()
	}
	ttl := claudeBridgeProbeCacheTTL
	if probe.Status == "agy_auth_unknown" {
		ttl = agyAuthUnknownCacheTTL
	}
	r.agyMu.Lock()
	suspended := probe.generation != 0 && probe.generation == r.agyAuth.generation && r.agyAuth.suspended
	// 配对等待同账户刷新时，只复用等待期间完成的成功 models 结果。
	joinedHealthyProbe := mode == agyProbePairing && probe.Healthy &&
		probe.account == r.agyAuth.account && probe.generation == r.agyAuth.generation &&
		r.agyAuth.state == agybridge.AgyAuthSignedIn && r.agyAuth.checkedAt.After(startedAt)
	r.agyMu.Unlock()
	if suspended && mode != agyProbeManual {
		r.retryAgyAdapterPause(ctx, probe)
	}
	if probe.CheckedAt.IsZero() || (!suspended && !joinedHealthyProbe && (mode != agyProbeCached || time.Since(probe.CheckedAt) >= ttl)) {
		return refresh()
	}
	if probe.Status == "agy_missing" && !probe.cliAbsent {
		// CLI 仍在但探测失败时，等待短期缓存到期再试。
		return probe
	}
	if ctx.Err() != nil {
		return r.agyAdapterProbeSnapshot()
	}
	req := setup.AgyRuntime(r.cfg.Agy, probe.MinimumCLIVersion, env)
	path := firstNonEmpty(probe.cliPath, os.Getenv(agybridge.AgyBinaryEnvKey), req.Pin, "agy")
	if _, err := discovery.LookupExecutable(ctx, req, path); err != nil {
		if isAgyProbeCanceledOrTimedOut(ctx, err) {
			return r.agyAdapterProbeSnapshot()
		}
		if isAgyExecutableMissingError(err) {
			if probe.Status != "agy_missing" {
				return r.invalidateAgyMissingProbe(probe.lookupRevision)
			}
			return probe
		}
		return r.agyAdapterProbeSnapshot()
	}
	if probe.Status == "agy_missing" {
		return refresh()
	}
	if (suspended || joinedHealthyProbe) && probe.cliFile != nil {
		file, err := os.Stat(probe.cliPath)
		if err == nil && (!os.SameFile(probe.cliFile, file) || !probe.cliFile.ModTime().Equal(file.ModTime()) || probe.cliFile.Size() != file.Size()) {
			if joinedHealthyProbe && !suspended {
				return refresh()
			}
			// 同一路径上的 CLI 被替换也允许重新探测。
			mode = agyProbeManual
			probe.cliFile = file
		}
	}
	if suspended && mode == agyProbeManual {
		startMissingEpoch := r.agyMissingEpochSnapshot()
		rechecked := r.probeAgyAccount(ctx, probe, env, mode, startMissingEpoch)
		if ctx.Err() != nil {
			return r.agyAdapterProbeSnapshot()
		}
		return r.setAgyAdapterProbeIfEpoch(rechecked, startMissingEpoch, true)
	}
	return r.agyAdapterProbeSnapshot()
}

func (r *Router) agyChannelConfig(req *http.Request) appServerChannel {
	agySpec, _ := appServerRuntimeSpecFor(appServerRuntimeAgyID)
	probe := r.currentAgyAdapterProbe()
	methods := appServerAllowedMethodListForRuntime(agySpec.ID)
	if probe.Capabilities != nil {
		methods = filterAppServerMethods(methods, probe.Capabilities.Supports)
	}
	rateLimitsAvailable := probe.supportsMethod("account/rateLimits/read")
	if !rateLimitsAvailable {
		methods = removeAppServerMethod(methods, "account/rateLimits/read")
	}
	if !probe.supportsMethod("slashCommand/list") {
		methods = removeAppServerMethod(methods, "slashCommand/list")
	}
	if !probe.supportsMethod("thread/items/list") {
		methods = removeAppServerMethod(methods, "thread/items/list")
	}
	if !probe.supportsMethod("thread/name/set") {
		methods = removeAppServerMethod(methods, "thread/name/set")
	}
	if !probe.forkAvailable() {
		methods = removeAppServerMethod(methods, "thread/fork")
	}
	if !probe.supportsMethod("turn/steer") {
		methods = removeAppServerMethod(methods, "turn/steer")
	}

	capabilities := agySpec.Capabilities
	capabilities.PreserveThreadPermissions = probe.preserveThreadPermissionsAvailable()
	capabilities.RateLimits = rateLimitsAvailable
	capabilities.Rename = probe.supportsMethod("thread/name/set")

	policy := agySpec.Policy
	policy.ApprovalPolicies = append([]string{}, policy.ApprovalPolicies...)
	policy.SandboxModes = append([]string{}, policy.SandboxModes...)
	if probe.fullAccessAvailable() {
		policy.ApprovalPolicies = append(policy.ApprovalPolicies, "never")
		policy.SandboxModes = append(policy.SandboxModes, "danger-full-access")
	}

	return appServerChannel{
		ID:               agySpec.ID,
		RuntimeID:        agySpec.ID,
		Title:            "Antigravity",
		Provider:         "agy",
		Type:             "agy_acp_adapter",
		Protocol:         "app_server_jsonrpc_stdio_v1",
		Enabled:          true,
		GatewayWSURL:     r.appServerGatewayURLForRuntime(req, agySpec.ID),
		GatewayAvailable: probe.Healthy,
		Managed:          false,
		Experimental:     agySpec.Experimental,
		Lifecycle:        "per_connection",
		Bridge: &appServerBridgeMetadata{
			Name:              agybridge.AdapterName,
			Version:           probe.Version,
			MinimumVersion:    agybridge.MinimumVersion,
			CLIVersion:        probe.CLIVersion,
			MinimumCLIVersion: probe.MinimumCLIVersion,
			Path:              probe.Path,
			Status:            probe.Status,
			Healthy:           probe.Healthy,
			LastProbeError:    probe.Error,
			Fix:               agyAdapterFix(probe),
		},
		Methods:      methods,
		Capabilities: capabilities,
		Policy:       policy,
	}
}

func (r *Router) claimAgyForeground(sessionKey string, client *websocket.Conn) (*claudeForegroundLease, bool) {
	limit := r.cfg.Agy.MaxConcurrentSessions
	if limit <= 0 {
		limit = config.DefaultAgyMaxConcurrentSessions
	}
	lease := &claudeForegroundLease{
		sessionKey: sessionKey,
		client:     client,
		policy:     newAppServerGatewayPolicy(r, appServerRuntimeAgyID),
	}
	r.agyMu.Lock()
	var previous *claudeForegroundLease
	if sessionKey != "" {
		previous = r.agyForeground[sessionKey]
	}
	var previousClient *websocket.Conn
	var previousUpstream io.Closer
	if previous != nil {
		// 发布新租约前释放旧登记，让每一代重连都能立即重试同页。
		previous.policy.retireHistory()
		previous.superseded = true
		lease.holdsSlot = previous.holdsSlot
		previous.holdsSlot = false
		lease.attachMu = previous.attachMu
		previousClient = previous.client
		previousUpstream = previous.upstream
	} else {
		lease.attachMu = &sync.Mutex{}
	}
	if !lease.holdsSlot {
		if r.activeAgySessions >= limit {
			r.agyMu.Unlock()
			return nil, false
		}
		r.activeAgySessions++
		lease.holdsSlot = true
	}
	if sessionKey != "" {
		if r.agyForeground == nil {
			r.agyForeground = map[string]*claudeForegroundLease{}
		}
		r.agyForeground[sessionKey] = lease
	}
	r.agyMu.Unlock()

	if previous != nil {
		log.Printf("agy gateway session reconnected; closing previous connection session=%s", sanitizeGatewayDiagnostic(sessionKey))
		if previousClient != nil {
			_ = previousClient.Close()
		}
		if previousUpstream != nil {
			_ = previousUpstream.Close()
		}
	}
	return lease, true
}

func (r *Router) setAgyForegroundUpstream(lease *claudeForegroundLease, upstream io.Closer) bool {
	r.agyMu.Lock()
	defer r.agyMu.Unlock()
	lease.upstream = upstream
	return !lease.superseded
}

func (r *Router) agyForegroundSuperseded(lease *claudeForegroundLease) bool {
	r.agyMu.Lock()
	defer r.agyMu.Unlock()
	return lease.superseded
}

func (r *Router) handOffAgyForegroundUpstream(lease *claudeForegroundLease) bool {
	r.agyMu.Lock()
	defer r.agyMu.Unlock()
	if lease.superseded {
		return false
	}
	lease.upstream = nil
	return true
}

func (r *Router) releaseAgyForeground(lease *claudeForegroundLease) {
	if lease == nil {
		return
	}
	r.agyMu.Lock()
	defer r.agyMu.Unlock()
	if lease.holdsSlot {
		lease.holdsSlot = false
		if r.activeAgySessions > 0 {
			r.activeAgySessions--
		}
	}
	if lease.sessionKey != "" && r.agyForeground[lease.sessionKey] == lease {
		delete(r.agyForeground, lease.sessionKey)
	}
}

func (r *Router) attachAgyAdapterSession(
	reader *bufio.Reader,
	upstream io.Writer,
	mu *sync.Mutex,
	sessionKey string,
	clientCursor uint64,
	hasClientCursor bool,
) (claudeBridgeAttachResult, error) {
	result := claudeBridgeAttachResult{}
	params := map[string]any{"sessionKey": sessionKey}
	serverCursor, instanceKnown := r.agyAdapter.resumeCursor(sessionKey)
	cursor, trustedClientCursor := uint64(0), false
	if instanceKnown && hasClientCursor && clientCursor <= serverCursor {
		cursor, trustedClientCursor = clientCursor, true
	}
	params["lastSeen"] = cursor
	preamble, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  claudeBridgeAttachMethod,
		"params":  params,
	})
	if err != nil {
		return result, err
	}
	if err := writeStdioBridgeCompactedFrame(upstream, mu, preamble); err != nil {
		return result, err
	}
	line, oversize, err := readBridgeStdoutLine(reader, int(appServerGatewayReadLimit))
	if oversize {
		return result, errors.New("Antigravity adapter attach 应答超出大小上限")
	}
	if err != nil && len(bytes.TrimSpace(line)) == 0 {
		return result, fmt.Errorf("读取 Antigravity adapter attach 应答失败：%w", err)
	}
	var ack struct {
		Method string `json:"method"`
		Params struct {
			Kind       string `json:"kind"`
			CurrentSeq uint64 `json:"currentSeq"`
			FloorSeq   uint64 `json:"floorSeq"`
		} `json:"params"`
	}
	if err := json.Unmarshal(bytes.TrimSpace(line), &ack); err != nil {
		return result, fmt.Errorf("解析 Antigravity adapter attach 应答失败：%w", err)
	}
	if ack.Method != claudeBridgeAttachedMethod {
		return result, fmt.Errorf("Antigravity adapter attach 应答方法异常：%s", sanitizeGatewayDiagnostic(ack.Method))
	}
	renumbered := ack.Params.Kind != "resumed" || ack.Params.CurrentSeq < cursor
	result.resetClientCursor = hasClientCursor && (!trustedClientCursor || renumbered)
	if (instanceKnown || trustedClientCursor) && renumbered {
		r.agyAdapter.forgetCursor(sessionKey)
	}
	return result, nil
}

func (r *Router) appServerAgyGatewayWS(w http.ResponseWriter, req *http.Request) {
	client, err := r.upgrader.Upgrade(w, req, nil)
	if err != nil {
		log.Printf("agy gateway ws upgrade failed err=%v", err)
		return
	}
	defer client.Close()
	defer r.bindHTMLClient(client, req)()

	if !r.cfg.Agy.Enabled {
		writeGatewayRuntimeError(client, "AGY_DISABLED", "Antigravity runtime 未启用")
		return
	}
	probe := r.currentAgyAdapterProbe()
	if !probe.Healthy {
		minVer := agybridge.MinimumVersion
		if probe.Status == "agy_unsupported" && probe.MinimumCLIVersion != "" {
			minVer = probe.MinimumCLIVersion
		}
		writeGatewayRuntimeErrorWithData(client, "AGY_ADAPTER_UNAVAILABLE", firstNonEmpty(probe.Error, "Antigravity 适配器不可用"), map[string]any{
			"bridgeStatus":      probe.Status,
			"bridgeVersion":     probe.Version,
			"minimumVersion":    minVer,
			"cliVersion":        probe.CLIVersion,
			"minimumCLIVersion": probe.MinimumCLIVersion,
			"fix":               agyAdapterFix(probe),
		})
		return
	}

	sessionKey := claudeGatewaySessionKey(req)
	lease, ok := r.claimAgyForeground(sessionKey, client)
	if !ok {
		writeGatewayRuntimeError(client, "AGY_ADAPTER_LIMIT_EXCEEDED", "Antigravity 会话连接并发数已达上限，请稍后重试")
		return
	}
	defer r.releaseAgyForeground(lease)

	ctx, cancel := context.WithCancel(req.Context())
	defer cancel()
	bin := firstNonEmpty(probe.Path, strings.TrimSpace(r.cfg.Agy.AdapterBin))
	start := time.Now()
	if _, err := r.ensureAgyAdapter(bin, probe); err != nil {
		log.Printf("agy adapter ensure failed err=%v", err)
		if errors.Is(err, errAdapterRestartRequired) {
			writeGatewayRuntimeError(client, "AGY_ADAPTER_START_FAILED", errAdapterRestartRequired.Error())
		} else {
			writeGatewayRuntimeError(client, "AGY_ADAPTER_START_FAILED", "启动 Antigravity 适配器失败")
		}
		return
	}
	upstream, cursorEpoch, err := r.agyAdapter.dial()
	if err != nil {
		log.Printf("agy adapter dial failed err=%v", err)
		writeGatewayRuntimeError(client, "AGY_ADAPTER_UNAVAILABLE", "连接 Antigravity 适配器失败")
		return
	}
	upstreamOwnedByObserver := false
	defer func() {
		if !upstreamOwnedByObserver {
			_ = upstream.Close()
		}
	}()
	if !r.setAgyForegroundUpstream(lease, upstream) {
		return
	}

	reader := bufio.NewReaderSize(upstream, 64*1024)
	var upstreamWriteMu sync.Mutex
	var observerEpoch uint64
	if sessionKey != "" {
		lease.attachMu.Lock()
		if r.agyForegroundSuperseded(lease) {
			lease.attachMu.Unlock()
			return
		}
		observerEpoch = r.stopResidentApprovalObserver(appServerRuntimeAgyID, sessionKey)
		clientCursor, hasClientCursor := claudeGatewayLastSeen(req)
		attachResult, attachErr := r.attachAgyAdapterSession(reader, upstream, &upstreamWriteMu, sessionKey, clientCursor, hasClientCursor)
		lease.attachMu.Unlock()
		if attachErr != nil {
			log.Printf("agy adapter attach failed session=%s err=%v", sanitizeGatewayDiagnostic(sessionKey), attachErr)
			writeGatewayRuntimeError(client, "AGY_ADAPTER_UNAVAILABLE", "连接 Antigravity 会话失败")
			return
		}
		if attachResult.resetClientCursor {
			payload, marshalErr := json.Marshal(map[string]any{
				"jsonrpc": "2.0",
				"method":  claudeReplayCursorResetMethod,
				"params":  map[string]any{"sequence": 0},
			})
			if marshalErr != nil || client.WriteMessage(websocket.TextMessage, payload) != nil {
				return
			}
		}
	}

	defer r.trackConnectedClient(req, appServerRuntimeAgyID)()
	monitor := r.monitor.startGatewayConnection(requestRemoteHost(req), req.Host, "agy:"+filepath.Base(bin), time.Since(start))
	done := make(chan string, 3)
	var clientWriteMu sync.Mutex
	configureGatewayReadConn(client)
	policy := lease.policy
	defer func() {
		if !upstreamOwnedByObserver {
			policy.close()
		}
	}()

	go func() {
		done <- copyClientFramesToClaudeBridge(client, upstream, &clientWriteMu, &upstreamWriteMu, policy, monitor)
	}()
	upstreamReaderDone := make(chan string, 1)
	go func() {
		readerReason := copyClaudeBridgeFrames(
			ctx,
			reader,
			client,
			&clientWriteMu,
			policy,
			monitor,
			r.agyAdapter,
			sessionKey,
			cursorEpoch,
			func(payload []byte) error {
				upstreamWriteMu.Lock()
				defer upstreamWriteMu.Unlock()
				if err := ctx.Err(); err != nil {
					return err
				}
				// 等待上游写锁期间，当前租约也可能已被新连接退休。
				if !policy.canSendAgyGlobalListContinuation() {
					return context.Canceled
				}
				return writeStdioBridgeCompactedFrame(upstream, nil, payload)
			},
		)
		upstreamReaderDone <- readerReason
		done <- readerReason
	}()
	go func() {
		pingClientGateway(ctx, client, &clientWriteMu)
		done <- "ping_failed_or_context_done"
	}()

	reason := <-done
	cancel()
	_ = client.Close()
	policy.stopAgyGlobalListSearches()
	_ = upstream.SetReadDeadline(time.Now())
	readerReleased := false
	select {
	case <-upstreamReaderDone:
		readerReleased = true
	case <-time.After(2 * time.Second):
	}
	_ = upstream.SetReadDeadline(time.Time{})

	observerStarted := readerReleased &&
		r.handOffAgyForegroundUpstream(lease) &&
		r.startResidentApprovalObserver(appServerRuntimeAgyID, sessionKey, upstream, &upstreamWriteMu, reader, policy, observerEpoch)
	if observerStarted {
		upstreamOwnedByObserver = true
	} else {
		r.releaseResidentApprovalObserverEpoch(appServerRuntimeAgyID, sessionKey, observerEpoch)
		_ = upstream.Close()
	}
	if monitor != nil {
		monitor.finish(reason)
	}
}

func (r *Router) probeAgyRuntime(ctx context.Context) runtimeAccountStatus {
	status := runtimeAccountStatus{
		ID:           "agy",
		Title:        "Antigravity",
		Enabled:      r.cfg.Agy.Enabled,
		State:        runtimeStateDisabled,
		Reason:       "disabled",
		LoginCommand: "agy",
	}
	if !r.cfg.Agy.Enabled {
		return status
	}
	status.State = runtimeStateUnavailable
	status.Reason = "adapter_unavailable"
	probe := r.currentAgyAdapterProbeFor(ctx, setup.NewRuntimeDiscovery(), agyRuntimeProbeMode(ctx))
	status.agyGeneration = probe.generation
	if !probe.Healthy {
		switch probe.Status {
		case "agy_missing", "agy_unsupported", "agy_auth_unknown":
			status.Reason = probe.Status
		case "agy_signed_out":
			status.State = runtimeStateSignedOut
			status.Reason = "agy_signed_out"
		}
		return status
	}
	connectCtx, cancelConnect := context.WithTimeout(ctx, claudeRuntimeProbeTimeout)
	defer cancelConnect()

	bin := firstNonEmpty(probe.Path, strings.TrimSpace(r.cfg.Agy.AdapterBin))
	ensureDone := make(chan error, 1)
	go func() {
		_, err := r.ensureAgyAdapter(bin, probe)
		ensureDone <- err
	}()
	select {
	case <-connectCtx.Done():
		return status
	case err := <-ensureDone:
		if err != nil {
			if errors.Is(err, errAdapterRestartRequired) {
				status.Reason = "adapter_restart_required"
			}
			return status
		}
	}
	status.StartedAt = r.agyAdapter.runningSince()
	if connectCtx.Err() != nil {
		return status
	}
	conn, _, err := r.agyAdapter.dial()
	if err != nil {
		return status
	}
	keepQuotaProbeAlive := false
	defer func() {
		if !keepQuotaProbeAlive {
			_ = conn.Close()
		}
	}()

	client := appserver.NewClient(conn, conn, appserver.ClientOptions{
		ClientInfo: appserver.ClientInfo{
			Name:    "mimi_remote_mac_status",
			Title:   "Mimi Remote Mac",
			Version: r.version,
		},
	})
	defer func() {
		if !keepQuotaProbeAlive {
			_ = client.Close()
		}
	}()
	initialization, err := client.Initialize(connectCtx)
	if err != nil {
		return status
	}
	status.Version = runtimeVersionFromUserAgent(initialization.UserAgent)
	status.State = runtimeStateAvailable
	status.Reason = ""

	if !probe.supportsMethod("account/rateLimits/read") {
		return status
	}
	limits, quotaRead := r.agyRuntimeQuotaFor(probe.generation, time.Now().UTC())
	if quotaRead == agyQuotaReadAdapterCache {
		// 预热或回合后的额度可能只存在于 adapter，读取时也不能触发 /usage。
		var envelope runtimeRateLimitsEnvelope
		if err := client.Call(connectCtx, agyAccountProbeMethod, map[string]bool{"quotaOnly": true}, &envelope); err == nil {
			if cached := normalizeRuntimeRateLimits(envelope, "agy"); runtimeRateLimitsShowAuthenticated(cached) {
				limits = cached
			}
		}
		r.agyMu.Lock()
		current := r.agyAuth.generation == probe.generation
		r.agyMu.Unlock()
		if !current {
			return status
		}
	}
	if quotaRead != agyQuotaFetch {
		applyAgyRuntimeQuota(&status, limits)
		return status
	}

	type quotaProbeResult struct {
		limits runtimeRateLimitsEnvelope
		err    error
	}
	quotaCtx, cancelQuota := context.WithTimeout(
		context.WithoutCancel(ctx),
		agyRuntimeQuotaHardLimit,
	)
	quotaResult := make(chan quotaProbeResult, 1)
	go func() {
		var limits runtimeRateLimitsEnvelope
		err := client.Call(
			quotaCtx,
			"account/rateLimits/read",
			map[string]any{},
			&limits,
		)
		quotaResult <- quotaProbeResult{limits: limits, err: err}
	}()
	presentationTimer := time.NewTimer(claudeRuntimeQuotaTimeout)
	defer presentationTimer.Stop()

	select {
	case result := <-quotaResult:
		cancelQuota()
		if result.err != nil {
			return status
		}
		limits := normalizeRuntimeRateLimits(result.limits, "agy")
		// 首次 /usage 可以先报告停用再返回公开额度回退。允许当次展示，禁止晚到结果写缓存。
		if r.storeAgyRuntimeQuota(probe.generation, limits) {
			applyAgyRuntimeQuota(&status, limits)
		}
	case <-presentationTimer.C:
		status.Reason = "quota_refresh_in_progress"
		keepQuotaProbeAlive = true
		go func() {
			defer cancelQuota()
			defer client.Close()
			defer conn.Close()
			select {
			case result := <-quotaResult:
				if result.err == nil {
					r.storeAgyRuntimeQuota(probe.generation,
						normalizeRuntimeRateLimits(result.limits, "agy"),
					)
				}
			case <-quotaCtx.Done():
			}
		}()
	case <-ctx.Done():
		cancelQuota()
		return status
	}
	return status
}

const agyRuntimeQuotaHardLimit = 22 * time.Second

type agyRuntimeQuotaRead uint8

const (
	agyQuotaUseSnapshot agyRuntimeQuotaRead = iota
	agyQuotaReadAdapterCache
	agyQuotaFetch
)

func (r *Router) agyRuntimeQuotaFor(generation uint64, now time.Time) (*runtimeRateLimits, agyRuntimeQuotaRead) {
	r.agyMu.Lock()
	defer r.agyMu.Unlock()
	if r.agyAuth.generation != generation {
		return nil, agyQuotaUseSnapshot
	}
	cached := r.agyRuntimeQuota
	age := now.Sub(r.agyRuntimeQuotaCheckedAt)
	if cached != nil && !r.agyRuntimeQuotaCheckedAt.IsZero() && age >= 0 && age < runtimeStatusSuccessTTL {
		return cached, agyQuotaUseSnapshot
	}
	if r.agyAuth.suspended {
		// 与 main 的 /usage 失败回退一致，停用后仍可展示过期的额度与套餐。
		if cached != nil {
			return cached, agyQuotaReadAdapterCache
		}
		return &runtimeRateLimits{
			LimitID:           "agy",
			LimitName:         "Gemini",
			Availability:      "unavailable",
			UnavailableReason: "headless_statusline_unavailable",
		}, agyQuotaReadAdapterCache
	}
	return nil, agyQuotaFetch
}

// 返回值表示额度可用于当次同代次响应。停用后只允许展示，缓存保持原有回退值。
func (r *Router) storeAgyRuntimeQuota(generation uint64, limits *runtimeRateLimits) bool {
	r.agyMu.Lock()
	defer r.agyMu.Unlock()
	if r.agyAuth.generation != generation {
		return false
	}
	if !r.agyAuth.suspended && limits != nil && !strings.EqualFold(limits.Availability, "unavailable") {
		r.agyRuntimeQuota = limits
		r.agyRuntimeQuotaCheckedAt = time.Now().UTC()
	}
	return true
}

func applyAgyRuntimeQuota(status *runtimeAccountStatus, limits *runtimeRateLimits) {
	if limits == nil {
		return
	}
	status.RateLimits = limits
	if limits.PlanType != "" {
		status.PlanType = limits.PlanType
	}
	if runtimeRateLimitsShowAuthenticated(limits) {
		status.State = runtimeStateConnected
		status.Reason = ""
	}
}
