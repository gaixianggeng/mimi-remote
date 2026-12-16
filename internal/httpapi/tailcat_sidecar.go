package httpapi

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/tailcatevents"
	"github.com/gaixianggeng/mimi-remote/internal/tailcatsidecar"
)

const (
	// TailcatLocalControlHeader 携带只存在本机 0600 文件中的随机值。
	TailcatLocalControlHeader = "X-Mimi-Tailcat-Local-Control"
	defaultTailcatPort        = 8787
	// 普通控制调用只读内存状态或改白名单，5 秒足够。
	tailcatControlCallTimeout = 5 * time.Second
	// 配对要先向中继完成临时节点授权。agentd 重启后的第一次配对实测超过 5 秒，
	// 节点其实已经生成，却被报成失败。CLI 与 Mac App 各给 25 秒，这里留 20 秒
	// 让辅助程序把结果交回来。
	tailcatPairCallTimeout = 20 * time.Second
	// 取回超时后建好的配对节点时，剩余有效期（辅助程序给 10 分钟）至少要这么长；
	// 再短的话用户扫码前可能就过期了，宁可重新生成。
	tailcatPairReuseMinRemaining = 5 * time.Minute
	// 停止请求送达后，辅助程序关闭配对节点和稳定节点的宽限期，超时强制结束。
	tailcatSidecarStopGrace = 3 * time.Second
)

type tailcatStatus struct {
	Enabled           bool   `json:"enabled"`
	Mode              string `json:"mode"`
	Running           bool   `json:"running"`
	Version           string `json:"version,omitempty"`
	InstanceID        string `json:"instance_id,omitempty"`
	DERPMapURL        string `json:"derp_map_url,omitempty"`
	Address           string `json:"address,omitempty"`
	PublicKey         string `json:"public_key,omitempty"`
	MacInstallationID string `json:"mac_installation_id,omitempty"`
	PairAddress       string `json:"pair_address,omitempty"`
	PairPublicKey     string `json:"pair_public_key,omitempty"`
	PairExpiresAt     string `json:"pair_expires_at,omitempty"`
	PairedDeviceCount int    `json:"paired_device_count"`
	Error             string `json:"error,omitempty"`
	// 托管模式下给没开通设备用的免费节点。还没就绪时为空，二维码就只带托管节点。
	FreeAddress     string `json:"free_address,omitempty"`
	FreePairAddress string `json:"free_pair_address,omitempty"`
	// 免费线路走的中继地址，空值表示 Tailcat 默认中继。只从本机配置回填，不经过 sidecar。
	FreeDERPMapURL string `json:"-"`
}

type tailcatSidecar interface {
	Status(context.Context) tailcatStatus
	Start(context.Context) error
	StartAtBoot(onReady func())
	Stop(context.Context) error
	Pair(context.Context) (tailcatStatus, error)
	AllowClient(context.Context, string) (tailcatStatus, error)
	ReplaceManagedClients(context.Context, []string) (tailcatStatus, error)
	Reset(context.Context) (tailcatStatus, error)
	ConfigureDERPMap(context.Context, string) (tailcatStatus, error)
	ConfigureMode(context.Context, bool, func() error) (tailcatStatus, error)
	ConfigureRelay(context.Context, string, func() error) (tailcatStatus, error)
	Close()
}

type tailcatSidecarSupervisor struct {
	devInsecure    bool
	operationMu    sync.Mutex
	mu             sync.Mutex
	config         config.TailcatConfig
	configPath     string
	stateDir       string
	controlPath    string
	targetAddr     string
	forwardHandler http.Handler
	forwardMu      sync.Mutex
	forwardServer  *http.Server
	forwardClosed  bool
	cmd            *exec.Cmd
	done           chan struct{}
	starting       bool
	closing        bool
	lastError      string
	// 零值表示使用上面的默认超时；测试用短超时驱动。
	controlTimeout time.Duration
	pairTimeout    time.Duration
	// 上一次 /pair 超时、辅助程序可能还在把那个节点建完。受 operationMu 保护。
	pairTimedOut bool
	// 以下字段受 mu 保护，自动重启逻辑见 tailcat_sidecar_restart.go。
	// stoppingCmd 是正在被主动停止的进程，它的退出不算意外。
	stoppingCmd     *exec.Cmd
	readyAt         time.Time
	restartFailures int
	restartCancel   context.CancelFunc
	onRestarted     func(context.Context)
	// 零值表示使用默认值；测试用短间隔驱动。
	restartBaseDelay    time.Duration
	restartMaxDelay     time.Duration
	restartStableUptime time.Duration
}

func (s *tailcatSidecarSupervisor) controlCallTimeout() time.Duration {
	if s.controlTimeout > 0 {
		return s.controlTimeout
	}
	return tailcatControlCallTimeout
}

func (s *tailcatSidecarSupervisor) pairCallTimeout() time.Duration {
	if s.pairTimeout > 0 {
		return s.pairTimeout
	}
	return tailcatPairCallTimeout
}

// tailcatSidecarLogWriter 把辅助程序的 stderr 按行转进事件日志与 agentd 日志。辅助程序只在
// 失败退出和配对计时时写 stderr；此前一律丢弃，进程为何退出、配对慢在哪一步都看不到。
type tailcatSidecarLogWriter struct {
	mu      sync.Mutex
	pending []byte
}

func (w *tailcatSidecarLogWriter) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.pending = append(w.pending, p...)
	for {
		index := bytes.IndexByte(w.pending, '\n')
		if index < 0 {
			break
		}
		line := strings.TrimRight(string(w.pending[:index]), "\r")
		w.pending = append([]byte(nil), w.pending[index+1:]...)
		if strings.TrimSpace(line) != "" && !tailcatevents.RecordSidecarLine(line) {
			log.Printf("tailcat sidecar: %s", line)
		}
	}
	// 没有换行的超长输出不无限积压，直接整段落盘。
	if len(w.pending) > 8<<10 {
		tailcatevents.RecordSidecarLine(string(w.pending))
		log.Printf("tailcat sidecar: %s", strings.TrimSpace(string(w.pending)))
		w.pending = nil
	}
	return len(p), nil
}

func newTailcatSidecarSupervisor(cfg config.Config, configPath string) *tailcatSidecarSupervisor {
	stateDir, _ := tailcatStateDirectory(configPath)
	supervisor := &tailcatSidecarSupervisor{
		devInsecure: cfg.DevInsecure,
		config:      cfg.Tailcat,
		configPath:  configPath,
		stateDir:    stateDir,
		controlPath: filepath.Join(stateDir, "control.sock"),
		targetAddr:  tailcatLoopbackTarget(cfg.Listen),
	}
	if stateDir != "" {
		if err := ensureTailcatLocalControlToken(stateDir); err != nil {
			supervisor.lastError = err.Error()
		}
	}
	return supervisor
}

func (s *tailcatSidecarSupervisor) Start(ctx context.Context) error {
	if s == nil {
		return errors.New("Tailcat 管理器未初始化")
	}
	s.operationMu.Lock()
	defer s.operationMu.Unlock()
	return s.start(ctx)
}

func (s *tailcatSidecarSupervisor) start(ctx context.Context) error {
	if s == nil {
		return errors.New("Tailcat 管理器未初始化")
	}
	if s.devInsecure {
		return errors.New("启用 Tailcat 前请关闭 dev_insecure 并重启服务")
	}
	s.mu.Lock()
	if s.closing {
		s.mu.Unlock()
		return errors.New("Tailcat 管理器正在关闭")
	}
	if err := s.config.Validate(); err != nil {
		s.mu.Unlock()
		return err
	}
	s.config.Enabled = true
	if s.cmd != nil {
		s.mu.Unlock()
		return nil
	}
	if s.starting {
		s.mu.Unlock()
		return errors.New("Tailcat 正在启动")
	}
	if s.stateDir == "" {
		s.mu.Unlock()
		return errors.New("Tailcat 缺少配置文件路径")
	}
	s.starting = true
	s.readyAt = time.Time{}
	s.lastError = ""
	s.mu.Unlock()

	bin, err := tailcatsidecar.Resolve(s.config.SidecarBin)
	if err != nil {
		s.finishStart(nil, err)
		return err
	}
	if err := s.leaveOfficialRelayWhenSelfHosted(); err != nil {
		s.finishStart(nil, err)
		return err
	}
	if err := os.MkdirAll(s.stateDir, 0o700); err != nil {
		err = fmt.Errorf("创建 Tailcat 状态目录：%w", err)
		s.finishStart(nil, err)
		return err
	}
	target, err := s.forwardAddress()
	if err != nil {
		s.finishStart(nil, err)
		return err
	}
	_ = os.Remove(s.controlPath)
	args := []string{
		"managed-host",
		"--target", target,
		"--port", strconv.Itoa(tailcatTargetPort(s.targetAddr)),
		"--state-dir", s.stateDir,
		"--control", s.controlPath,
	}
	if value := strings.TrimSpace(s.config.DERPMapURL); value != "" {
		args = append(args, "--derpmap-url", value)
	}
	if s.config.ConnectionMode() == config.TailcatModeManaged {
		args = append(args, "--free-node")
		if value := s.config.FreeRelayURL(); value != "" {
			args = append(args, "--free-derpmap-url", value)
		}
	}
	cmd := exec.Command(bin, args...)
	cmd.Stdout = io.Discard
	cmd.Stderr = &tailcatSidecarLogWriter{}
	prepareTailcatSidecarProcess(cmd)
	if err := startTailcatSidecarProcess(cmd); err != nil {
		err = fmt.Errorf("启动 Tailcat sidecar：%w", err)
		s.finishStart(nil, err)
		return err
	}
	done := make(chan struct{})
	s.mu.Lock()
	s.cmd = cmd
	s.done = done
	s.mu.Unlock()
	go s.reap(cmd, done)

	readyCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	if err := s.waitUntilReady(readyCtx); err != nil {
		s.finishStart(cmd, err)
		_ = s.stopProcess(context.Background(), cmd, done)
		return err
	}
	s.finishStart(cmd, nil)
	return nil
}

func (s *tailcatSidecarSupervisor) finishStart(cmd *exec.Cmd, err error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.starting = false
	if err != nil {
		tailcatevents.Record(tailcatevents.EventSidecarStartFailed, err.Error())
		s.lastError = err.Error()
		if cmd != nil && s.cmd == cmd {
			s.cmd = nil
			s.done = nil
		}
		return
	}
	tailcatevents.Record(tailcatevents.EventSidecarStarted, "")
	s.readyAt = time.Now()
	// 就绪后、这里之前就退出时，reap 看到的还是启动中，这次退出要在这里补上。
	if s.cmd != cmd {
		s.scheduleRestartLocked(cmd)
	}
}

func (s *tailcatSidecarSupervisor) reap(cmd *exec.Cmd, done chan struct{}) {
	err := cmd.Wait()
	releaseTailcatSidecarProcess(cmd)
	s.mu.Lock()
	if s.cmd == cmd {
		s.cmd = nil
		s.done = nil
		// 主动停止不算退出，sidecar_exited 只留给需要排查的意外退出。
		if !s.closing && s.stoppingCmd != cmd {
			if err != nil {
				s.lastError = "Tailcat sidecar 已退出：" + err.Error()
				tailcatevents.Record(tailcatevents.EventSidecarExited, err.Error())
			} else {
				s.lastError = "Tailcat sidecar 已退出"
				tailcatevents.Record(tailcatevents.EventSidecarExited, "")
			}
		} else {
			tailcatevents.Record(tailcatevents.EventSidecarStopped, "")
		}
		s.scheduleRestartLocked(cmd)
	}
	if s.stoppingCmd == cmd {
		s.stoppingCmd = nil
	}
	s.mu.Unlock()
	close(done)
}

func (s *tailcatSidecarSupervisor) Stop(ctx context.Context) error {
	if s == nil {
		return nil
	}
	s.mu.Lock()
	s.cancelRestartLocked()
	s.mu.Unlock()
	s.operationMu.Lock()
	defer s.operationMu.Unlock()
	return s.stop(ctx)
}

func (s *tailcatSidecarSupervisor) stop(ctx context.Context) error {
	if s == nil {
		return nil
	}
	s.mu.Lock()
	s.config.Enabled = false
	s.cancelRestartLocked()
	s.restartFailures = 0
	cmd := s.cmd
	done := s.done
	s.lastError = ""
	s.mu.Unlock()
	if cmd == nil {
		_ = os.Remove(s.controlPath)
		return nil
	}
	return s.stopProcess(ctx, cmd, done)
}

func (s *tailcatSidecarSupervisor) stopProcess(ctx context.Context, cmd *exec.Cmd, done chan struct{}) error {
	if cmd == nil || cmd.Process == nil || done == nil {
		return nil
	}
	s.mu.Lock()
	if s.cmd == cmd {
		s.stoppingCmd = cmd
	}
	s.mu.Unlock()
	// 停止请求没有送达（进程已退出、尚未建好控制通道，或旧辅助程序不认识
	// /shutdown）时不再空等宽限期，直接结束进程。
	grace := tailcatSidecarStopGrace
	if !s.requestSidecarExit(cmd) {
		grace = 0
	}
	timer := time.NewTimer(grace)
	defer timer.Stop()
	select {
	case <-done:
	case <-ctx.Done():
		killTailcatSidecarProcess(cmd)
		return ctx.Err()
	case <-timer.C:
		killTailcatSidecarProcess(cmd)
		<-done
	}
	_ = os.Remove(s.controlPath)
	return nil
}

// freeNodeDERPMapURL 返回免费线路用的中继：托管模式下是进入托管前的中继，否则就是当前中继。
func freeNodeDERPMapURL(cfg config.TailcatConfig) string {
	if cfg.ConnectionMode() == config.TailcatModeManaged {
		return cfg.FreeRelayURL()
	}
	return strings.TrimSpace(cfg.DERPMapURL)
}

func (s *tailcatSidecarSupervisor) Status(ctx context.Context) tailcatStatus {
	if s == nil {
		return tailcatStatus{}
	}
	s.mu.Lock()
	enabled := s.config.Enabled
	derpMapURL := s.config.DERPMapURL
	mode := s.config.ConnectionMode()
	freeDERPMapURL := freeNodeDERPMapURL(s.config)
	running := s.cmd != nil
	starting := s.starting
	lastError := s.lastError
	s.mu.Unlock()
	status := tailcatStatus{
		Enabled: enabled, Running: running, DERPMapURL: derpMapURL, Mode: mode, FreeDERPMapURL: freeDERPMapURL,
	}
	if !enabled {
		return status
	}
	if running {
		if err := s.call(ctx, s.controlCallTimeout(), http.MethodGet, "/status", nil, &status); err == nil {
			status.Enabled = true
			status.DERPMapURL = derpMapURL
			status.Mode = mode
			status.FreeDERPMapURL = freeDERPMapURL
			return status
		} else if lastError == "" && !starting {
			lastError = err.Error()
		}
	}
	status.Running = false
	status.Error = lastError
	if starting && status.Error == "" {
		status.Error = "Tailcat 正在启动"
	}
	return status
}

func (s *tailcatSidecarSupervisor) Pair(ctx context.Context) (tailcatStatus, error) {
	if s == nil {
		return tailcatStatus{}, errors.New("Tailcat 管理器未初始化")
	}
	s.operationMu.Lock()
	defer s.operationMu.Unlock()
	timeout := s.pairCallTimeout()
	if s.pairTimedOut {
		if status, reused, err := s.reclaimTimedOutPair(ctx, timeout); reused || err != nil {
			s.applyConfigurationToStatus(&status)
			return status, err
		}
	}
	if err := ctx.Err(); err != nil {
		var status tailcatStatus
		s.applyConfigurationToStatus(&status)
		return status, err
	}
	var status tailcatStatus
	started := time.Now()
	err := s.call(ctx, timeout, http.MethodPost, "/pair", nil, &status)
	elapsed := time.Since(started).Round(time.Millisecond)
	s.pairTimedOut = false
	switch {
	case err == nil:
		log.Printf("tailcat pair: 辅助程序 %s 内生成配对节点", elapsed)
	case errors.Is(err, context.DeadlineExceeded):
		// 辅助程序不看请求是否还在，配对节点会继续建完；下一次配对先取回它，不能重发 /pair。
		log.Printf("tailcat pair: 辅助程序 %s 内未返回配对结果", elapsed)
		s.pairTimedOut = true
		err = tailcatPairPendingError(timeout)
	case errors.Is(err, context.Canceled):
		// 调用方取消后辅助程序同样会继续把配对节点建完；保留待取回标记，避免下次重试直接拆掉重建。
		log.Printf("tailcat pair: 调用方在 %s 后取消等待，保留待取回标记", elapsed)
		s.pairTimedOut = true
	default:
		log.Printf("tailcat pair: 辅助程序返回失败（耗时 %s）：%v", elapsed, err)
	}
	s.applyConfigurationToStatus(&status)
	return status, err
}

// reclaimTimedOutPair 取回上一次超时的配对。辅助程序的 StartPairing 会先销毁现有节点再重建，
// 直接重发 /pair 会把刚建好的节点拆掉、再走一遍慢授权，可能一直超时下去。辅助程序在配对
// 期间持有状态锁，这里读 /status 会等到那次配对结束。返回 reused=false 且 err 为空时，
// 由调用方按正常流程重新生成。
func (s *tailcatSidecarSupervisor) reclaimTimedOutPair(
	ctx context.Context,
	timeout time.Duration,
) (tailcatStatus, bool, error) {
	var status tailcatStatus
	err := s.call(ctx, timeout, http.MethodGet, "/status", nil, &status)
	if errors.Is(err, context.DeadlineExceeded) {
		log.Printf("tailcat pair: 上一次的配对节点仍未建好")
		return status, false, tailcatPairPendingError(timeout)
	}
	if errors.Is(err, context.Canceled) {
		log.Printf("tailcat pair: 调用方取消取回，保留待取回标记")
		return status, false, err
	}
	s.pairTimedOut = false
	if err != nil || strings.TrimSpace(status.PairAddress) == "" {
		// 上一次最终失败、已过期，或辅助程序已重启：重新生成。
		return tailcatStatus{}, false, nil
	}
	expiresAt, parseErr := time.Parse(time.RFC3339Nano, status.PairExpiresAt)
	if parseErr != nil || time.Until(expiresAt) < tailcatPairReuseMinRemaining {
		return tailcatStatus{}, false, nil
	}
	log.Printf("tailcat pair: 复用上一次超时后建好的配对节点（剩余 %s）", time.Until(expiresAt).Round(time.Second))
	return status, true, nil
}

func tailcatPairPendingError(timeout time.Duration) error {
	return fmt.Errorf("Tailcat 配对节点仍在等待中继授权，%s 内未完成；节点可能已经生成，请稍后重试一次", timeout)
}

// callControlWithStatus 是「加锁 -> 调 sidecar 控制接口 -> 把配置投影回 status」
// 这一骨架的唯一实现。allow / managed-clients / reset 三个端点此前各写了一遍。
func (s *tailcatSidecarSupervisor) callControlWithStatus(
	ctx context.Context,
	method string,
	path string,
	body any,
) (tailcatStatus, error) {
	if s == nil {
		return tailcatStatus{}, errors.New("Tailcat 管理器未初始化")
	}
	s.operationMu.Lock()
	defer s.operationMu.Unlock()
	var status tailcatStatus
	err := s.call(ctx, s.controlCallTimeout(), method, path, body, &status)
	s.applyConfigurationToStatus(&status)
	return status, err
}

func (s *tailcatSidecarSupervisor) ReplaceManagedClients(
	ctx context.Context,
	publicKeys []string,
) (tailcatStatus, error) {
	return s.callControlWithStatus(
		ctx,
		http.MethodPut,
		"/managed-clients",
		map[string][]string{"public_keys": publicKeys},
	)
}

func (s *tailcatSidecarSupervisor) Reset(ctx context.Context) (tailcatStatus, error) {
	return s.callControlWithStatus(ctx, http.MethodPost, "/reset", nil)
}

func (s *tailcatSidecarSupervisor) applyConfigurationToStatus(status *tailcatStatus) {
	s.mu.Lock()
	defer s.mu.Unlock()
	status.Enabled = s.config.Enabled
	status.DERPMapURL = s.config.DERPMapURL
	status.Mode = s.config.ConnectionMode()
}

func (s *tailcatSidecarSupervisor) stopForReconfiguration(ctx context.Context) error {
	s.mu.Lock()
	cmd := s.cmd
	done := s.done
	s.mu.Unlock()
	return s.stopProcess(ctx, cmd, done)
}

func (s *tailcatSidecarSupervisor) rollbackDERPMap(
	ctx context.Context,
	previousConfig config.TailcatConfig,
	wasRunning bool,
	snapshot tailcatIdentitySnapshot,
	applyError error,
) (tailcatStatus, error) {
	_ = s.stopForReconfiguration(context.Background())
	restoreError := restoreTailcatIdentityState(s.stateDir, snapshot)
	s.mu.Lock()
	s.config = previousConfig
	s.mu.Unlock()
	restartFailed := false
	if restoreError == nil && wasRunning {
		// 新中继的就绪等待可能已经耗尽原请求 deadline。恢复必须使用独立
		// 的短期上下文，否则会留下 enabled 但未运行的旧配置。
		restoreCtx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
		restoreError = s.start(restoreCtx)
		cancel()
		restartFailed = restoreError != nil
	}
	if restoreError != nil {
		if restartFailed {
			// 身份和原配置已恢复且仍为开启，只是这一次拉起失败（例如网络暂时不可达）。
			// start 失败时 reap 不会接手，这里交给退避重启，否则要等重启 agentd 才恢复。
			s.ensureRestartLoop()
		}
		return s.Status(ctx), fmt.Errorf("应用 Tailcat 中继失败：%v；恢复原中继也失败：%w", applyError, restoreError)
	}
	return s.Status(ctx), fmt.Errorf("应用 Tailcat 中继失败，已恢复原配置：%w", applyError)
}

var tailcatIdentityFiles = config.TailcatIdentityFiles()

type tailcatIdentitySnapshot map[string][]byte

func snapshotTailcatIdentityState(stateDir string) (tailcatIdentitySnapshot, error) {
	snapshot := tailcatIdentitySnapshot{}
	for _, name := range tailcatIdentityFiles {
		data, err := config.ReadPrivatePreflightFile(filepath.Join(stateDir, name), 4<<20)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return nil, fmt.Errorf("备份 Tailcat 状态：%w", err)
		}
		snapshot[name] = data
	}
	return snapshot, nil
}

func clearTailcatIdentityState(stateDir string) error {
	for _, name := range tailcatIdentityFiles {
		if err := os.Remove(filepath.Join(stateDir, name)); err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("清理 Tailcat %s：%w", name, err)
		}
	}
	return nil
}

func restoreTailcatIdentityState(stateDir string, snapshot tailcatIdentitySnapshot) error {
	if err := config.CheckTailcatIdentityPermissions(stateDir); err != nil {
		return err
	}
	if err := clearTailcatIdentityState(stateDir); err != nil {
		return err
	}
	for _, name := range tailcatIdentityFiles {
		data, exists := snapshot[name]
		if !exists {
			continue
		}
		if err := writeTailcatPrivateFile(filepath.Join(stateDir, name), data); err != nil {
			return fmt.Errorf("恢复 Tailcat %s：%w", name, err)
		}
	}
	return nil
}

func (s *tailcatSidecarSupervisor) Close() {
	if s == nil {
		return
	}
	s.closeForwarding()
	s.mu.Lock()
	s.cancelRestartLocked()
	s.mu.Unlock()
	s.operationMu.Lock()
	defer s.operationMu.Unlock()
	s.mu.Lock()
	s.closing = true
	s.cancelRestartLocked()
	cmd := s.cmd
	done := s.done
	s.mu.Unlock()
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	_ = s.stopProcess(ctx, cmd, done)
}

// Only the sidecar target uses this listener. Remote peers arrive via a
// loopback TCP hop but must never inherit the local client's authority.
// The sidecar continues advertising the original configured service port.
func (s *tailcatSidecarSupervisor) forwardAddress() (string, error) {
	s.forwardMu.Lock()
	defer s.forwardMu.Unlock()
	if s.forwardClosed {
		return "", http.ErrServerClosed
	}
	if s.forwardServer != nil {
		return s.forwardServer.Addr, nil
	}
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return "", err
	}
	handler := s.forwardHandler
	if handler == nil {
		handler = http.NotFoundHandler()
	}
	server := &http.Server{
		Addr: l.Addr().String(), ReadHeaderTimeout: 10 * time.Second,
		Handler: http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			req.RemoteAddr = "tailcat"
			handler.ServeHTTP(w, req)
		}),
	}
	s.forwardServer = server
	go server.Serve(l)
	return server.Addr, nil
}

func (s *tailcatSidecarSupervisor) closeForwarding() {
	s.forwardMu.Lock()
	server := s.forwardServer
	s.forwardClosed = true
	s.forwardServer = nil
	s.forwardMu.Unlock()
	if server != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		if err := server.Shutdown(ctx); err != nil {
			_ = server.Close()
		}
	}
}

func (s *tailcatSidecarSupervisor) waitUntilReady(ctx context.Context) error {
	ticker := time.NewTicker(50 * time.Millisecond)
	defer ticker.Stop()
	for {
		var status tailcatStatus
		if err := s.call(ctx, s.controlCallTimeout(), http.MethodGet, "/status", nil, &status); err == nil && status.Running {
			return nil
		}
		s.mu.Lock()
		running := s.cmd != nil
		s.mu.Unlock()
		if !running {
			return errors.New("Tailcat sidecar 在启动期间退出")
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("等待 Tailcat sidecar 就绪：%w", ctx.Err())
		case <-ticker.C:
		}
	}
}

// call 按操作给定超时。超时错误原样返回（可用 errors.Is 判 context.DeadlineExceeded），
// 由调用方决定怎么向用户解释。
func (s *tailcatSidecarSupervisor) call(
	ctx context.Context,
	timeout time.Duration,
	method string,
	path string,
	payload any,
	result any,
) error {
	if s == nil || s.controlPath == "" {
		return errors.New("Tailcat 控制通道不可用")
	}
	if timeout > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, timeout)
		defer cancel()
	}
	var body io.Reader
	if payload != nil {
		encoded, err := json.Marshal(payload)
		if err != nil {
			return err
		}
		body = bytes.NewReader(encoded)
	}
	req, err := http.NewRequestWithContext(ctx, method, "http://tailcat.local"+path, body)
	if err != nil {
		return err
	}
	if payload != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	transport := &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", s.controlPath)
		},
	}
	defer transport.CloseIdleConnections()
	client := http.Client{Transport: transport}
	response, err := client.Do(req)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		var failure struct {
			Error string `json:"error"`
		}
		_ = json.NewDecoder(io.LimitReader(response.Body, 16<<10)).Decode(&failure)
		if strings.TrimSpace(failure.Error) == "" {
			failure.Error = fmt.Sprintf("Tailcat 控制接口返回 HTTP %d", response.StatusCode)
		}
		return errors.New(failure.Error)
	}
	if result == nil {
		return nil
	}
	if err := json.NewDecoder(io.LimitReader(response.Body, 64<<10)).Decode(result); err != nil {
		return fmt.Errorf("解析 Tailcat 状态：%w", err)
	}
	return nil
}

func tailcatLoopbackTarget(listen string) string {
	_, rawPort, err := net.SplitHostPort(strings.TrimSpace(listen))
	if err != nil || rawPort == "" {
		rawPort = strconv.Itoa(defaultTailcatPort)
	}
	return net.JoinHostPort("127.0.0.1", rawPort)
}

func tailcatTargetPort(target string) int {
	_, rawPort, err := net.SplitHostPort(target)
	if err != nil {
		return defaultTailcatPort
	}
	port, err := strconv.Atoi(rawPort)
	if err != nil || port < 1 || port > 65535 {
		return defaultTailcatPort
	}
	return port
}

func tailcatStateDirectory(configPath string) (string, error) {
	value := strings.TrimSpace(configPath)
	if value == "" {
		return "", errors.New("Tailcat 缺少配置文件路径")
	}
	absolute, err := filepath.Abs(value)
	if err != nil {
		return "", err
	}
	return filepath.Join(filepath.Dir(absolute), "tailcat"), nil
}

func ensureTailcatLocalControlToken(stateDir string) error {
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return fmt.Errorf("创建 Tailcat 状态目录：%w", err)
	}
	path := filepath.Join(stateDir, "local-control.token")
	if data, err := config.ReadPrivatePreflightFile(path, 4096); err == nil {
		if strings.TrimSpace(string(data)) == "" {
			return errors.New("Tailcat 本机控制凭据为空")
		}
		return nil
	} else if err != nil && !os.IsNotExist(err) {
		return fmt.Errorf("读取 Tailcat 本机控制凭据：%w", err)
	}
	random := make([]byte, 32)
	if _, err := rand.Read(random); err != nil {
		return fmt.Errorf("生成 Tailcat 本机控制凭据：%w", err)
	}
	err := writeTailcatPrivateFile(path, []byte(hex.EncodeToString(random)+"\n"))
	if errors.Is(err, os.ErrExist) {
		data, err := config.ReadPrivatePreflightFile(path, 4096)
		if err != nil {
			return err
		}
		if strings.TrimSpace(string(data)) == "" {
			return errors.New("Tailcat 本机控制凭据为空")
		}
		return nil
	}
	return err
}

func writeTailcatPrivateFile(path string, data []byte) error {
	temporary, err := config.CreatePrivateTemp(filepath.Dir(path), ".tailcat-token-")
	if err != nil {
		return err
	}
	temporaryPath := temporary.Name()
	defer os.Remove(temporaryPath)
	if _, err := temporary.Write(data); err != nil {
		_ = temporary.Close()
		return err
	}
	if err := temporary.Close(); err != nil {
		return err
	}
	return os.Link(temporaryPath, path)
}

// ReadTailcatLocalControlToken 只供同机 agentd CLI/Mac App 读取本地控制凭据。
// 该值不会进入二维码、远程 API 响应或日志。
func ReadTailcatLocalControlToken(configPath string) (string, error) {
	stateDir, err := tailcatStateDirectory(configPath)
	if err != nil {
		return "", err
	}
	data, err := config.ReadPrivatePreflightFile(filepath.Join(stateDir, "local-control.token"), 4096)
	if err != nil {
		return "", fmt.Errorf("读取 Tailcat 本机控制凭据：%w", err)
	}
	value := strings.TrimSpace(string(data))
	if value == "" {
		return "", errors.New("Tailcat 本机控制凭据为空")
	}
	return value, nil
}
