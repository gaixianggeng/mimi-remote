package main

import (
	"context"
	"errors"
	"log"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/httpapi"
	"github.com/gorilla/websocket"
)

const (
	codexSSHRetryDelay   = 5 * time.Second
	codexShutdownTimeout = 5 * time.Second
)

var errCodexUnavailable = errors.New("Codex app-server 暂不可用")

type optionalCodex struct {
	ctx         context.Context
	cancel      context.CancelFunc
	stop        sync.Once
	retrySSH    bool
	prepare     func(context.Context) (*agentAppServerRuntime, error)
	managedDone chan struct{}
	localDone   chan struct{}

	mu      sync.Mutex
	done    chan struct{} // closes after preparation (the first attempt for local or managed WebSocket)
	retryAt time.Time
	runtime *agentAppServerRuntime
}

func startOptionalCodex(parent context.Context, cfg config.Config, configPath string) *optionalCodex {
	prepare := func(ctx context.Context) (*agentAppServerRuntime, error) {
		// 发现结果仅用于本次启动，避免把自动发现的路径变成后续重启的固定路径。
		attemptCfg := cfg
		if err := resolveLaunchCodex(ctx, &attemptCfg); err != nil {
			log.Print("Codex CLI unavailable")
			return nil, err
		}
		frontDoor, err := prepareMacAppCodexFront(attemptCfg, configPath)
		if err != nil {
			log.Print("Codex front door unavailable")
		}
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		r, err := prepareAgentAppServerRuntimeWithFrontDoor(ctx, attemptCfg, frontDoor)
		if err != nil && ctx.Err() == nil {
			log.Print("Codex upstream unavailable")
		}
		return r, err
	}
	return newOptionalCodex(parent, strings.ToLower(strings.TrimSpace(cfg.AppServer.Transport)), prepare)
}

func newOptionalCodex(parent context.Context, transport string, prepare func(context.Context) (*agentAppServerRuntime, error)) *optionalCodex {
	ctx, cancel := context.WithCancel(parent)
	s := &optionalCodex{ctx: ctx, cancel: cancel, retrySSH: transport == "ssh", prepare: prepare}
	switch transport {
	case "ws":
		s.done = make(chan struct{})
		s.managedDone = make(chan struct{})
		go s.superviseManaged()
	case "local":
		s.done = make(chan struct{})
		s.localDone = make(chan struct{})
		go s.discoverLocal()
	default:
		s.startPreparation()
	}
	return s
}

func (s *optionalCodex) discoverLocal() {
	defer close(s.localDone)
	firstAttemptDone := sync.OnceFunc(func() { close(s.done) })
	defer firstAttemptDone()
	delay := codexRetryMin
	for s.ctx.Err() == nil {
		r, err := s.prepare(s.ctx)
		s.mu.Lock()
		s.runtime = r
		s.mu.Unlock()
		// 首次失败后诊断仍可立即返回。发布共享 transport 后由它按需连接。
		firstAttemptDone()
		if err == nil {
			return
		}
		timer := time.NewTimer(delay)
		select {
		case <-s.ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
		}
		delay = min(2*delay, codexRetryMax)
	}
}

// Called before publication or with mu held. Clearing retryAt reserves the
// attempt, so concurrent requests cannot start another check.
func (s *optionalCodex) startPreparation() {
	s.done = make(chan struct{})
	s.retryAt = time.Time{}
	go func() {
		r, err := s.prepare(s.ctx)
		s.mu.Lock()
		defer s.mu.Unlock()
		s.runtime = r
		if err != nil && s.retrySSH {
			s.retryAt = time.Now().Add(codexSSHRetryDelay)
		}
		close(s.done)
	}()
}

func (s *optionalCodex) transport() (httpapi.AppServerTransport, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ctx.Err() != nil {
		return nil, errCodexUnavailable
	}
	if r := s.runtime; r != nil && r.transport != nil {
		if r.managedWS != nil {
			select {
			case <-r.managedWS.Done():
				return nil, errors.New("受管 Codex app-server 已退出")
			default:
			}
		}
		return r.transport, nil
	}
	if !s.retryAt.IsZero() && !time.Now().Before(s.retryAt) {
		s.startPreparation()
	}
	return nil, errCodexUnavailable
}

func (s *optionalCodex) EnsureReady(ctx context.Context) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	// Local and managed callers can wait for startup. SSH callers observe
	// unavailability immediately while its remote check is running.
	if !s.retrySSH {
		select {
		case <-s.ctx.Done():
			return errCodexUnavailable
		case <-ctx.Done():
			return ctx.Err()
		case <-s.done:
		}
	}
	transport, err := s.transport()
	if err != nil {
		return err
	}
	return transport.EnsureReady(ctx)
}
func (s *optionalCodex) WebSocketURL() (string, error) {
	transport, err := s.transport()
	if err != nil {
		return "", err
	}
	return transport.WebSocketURL()
}
func (s *optionalCodex) WebSocketHeaders() (http.Header, error) {
	transport, err := s.transport()
	if err != nil {
		return nil, err
	}
	return transport.WebSocketHeaders()
}
func (s *optionalCodex) WebSocketDialer(timeout time.Duration) (websocket.Dialer, error) {
	transport, err := s.transport()
	if err != nil {
		return websocket.Dialer{}, err
	}
	return transport.WebSocketDialer(timeout)
}
func (s *optionalCodex) Shutdown() {
	s.stop.Do(func() {
		s.cancel()
		s.mu.Lock()
		done := s.done
		if s.managedDone != nil {
			done = s.managedDone
		}
		if s.localDone != nil {
			done = s.localDone
		}
		s.mu.Unlock()
		stopped := make(chan struct{})
		// Keep ownership of the last attempt, even if it returns a runtime
		// after the daemon's shutdown deadline.
		go func() {
			defer close(stopped)
			<-done
			if r := s.runtime; r != nil {
				if t, ok := r.transport.(interface{ Shutdown() }); ok {
					t.Shutdown()
				}
				if err := r.shutdown(); err != nil {
					log.Print("Codex app-server shutdown failed")
				}
			}
		}()
		select {
		case <-stopped:
		case <-time.After(codexShutdownTimeout):
			log.Print("Codex app-server shutdown timed out")
		}
	})
}
