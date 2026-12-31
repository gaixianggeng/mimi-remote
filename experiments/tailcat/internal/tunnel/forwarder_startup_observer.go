package tunnel

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync/atomic"
)

// StartupFailureKind 区分 Tailcat 首连失败发生在中转建连阶段还是对端响应阶段。
type StartupFailureKind string

const (
	StartupFailureRelayUnreachable StartupFailureKind = "relay_unreachable"
	StartupFailurePeerUnreachable  StartupFailureKind = "peer_unreachable"
)

// StartupPingError 为移动端提供脱敏且稳定的阶段标识，同时保留底层错误供 errors.Is 核对。
type StartupPingError struct {
	Kind StartupFailureKind
	Err  error
}

func (e *StartupPingError) Error() string {
	if e == nil {
		return ""
	}
	return fmt.Sprintf("连接 Tailcat 服务端（%s）：%v", e.Kind, e.Err)
}

func (e *StartupPingError) Unwrap() error {
	if e == nil {
		return nil
	}
	return e.Err
}

// startupProbeObserver 仅在 StartForwarder 的首次 Ping 期间监听上游 magicsock 格式串，
// 判断客户端是否已经连上 DERP 中转，结束后立即停用以免运行期产生额外开销。
type startupProbeObserver struct {
	stopped       atomic.Bool
	derpConnected atomic.Bool
	peerUnknown   atomic.Bool
}

func (o *startupProbeObserver) logf(format string, _ ...any) {
	if o == nil || o.stopped.Load() {
		return
	}
	switch {
	case format == "magicsock: derp-%d connected; connGen=%v":
		o.derpConnected.Store(true)
	case strings.HasPrefix(format, "magicsock: derp-%d does not know about peer "):
		o.derpConnected.Store(true)
		o.peerUnknown.Store(true)
	}
}

func (o *startupProbeObserver) stop() {
	if o != nil {
		o.stopped.Store(true)
	}
}

func (o *startupProbeObserver) classify(err error) error {
	if err == nil {
		return nil
	}
	if errors.Is(err, context.Canceled) {
		return fmt.Errorf("连接 Tailcat 服务端：%w", err)
	}
	if o != nil && (o.derpConnected.Load() || o.peerUnknown.Load()) {
		return &StartupPingError{Kind: StartupFailurePeerUnreachable, Err: err}
	}
	return &StartupPingError{Kind: StartupFailureRelayUnreachable, Err: err}
}
