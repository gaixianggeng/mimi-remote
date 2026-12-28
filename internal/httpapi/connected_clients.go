package httpapi

import (
	"net/http"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/auth"
	"github.com/google/uuid"
)

const connectedHarnessRuntime = "deepseek"

// 本机只读取进程内的匿名序号。客户端上报的平台和实例标记仅用于展示归并，
// 不能用来鉴权、判定连接路径、接管会话或识别设备所有者。
type connectedClientSnapshot struct {
	Clients                 []connectedClientInfo `json:"clients"`
	UnidentifiedConnections int                   `json:"unidentified_connections"`
}

type connectedClientInfo struct {
	ID           uint64              `json:"id"`
	Platform     string              `json:"platform"`
	Runtimes     []string            `json:"runtimes"`
	ConnectedAt  time.Time           `json:"connected_at"`
	SessionScope *clientSessionScope `json:"session_scope,omitempty"`
}

type connectedClientKey struct {
	platform string
	instance uuid.UUID
}

type connectedClientGroup struct {
	id    uint64
	since time.Time
	refs  map[string]int
	scope *clientSessionScope
}

type connectedClientRegistry struct {
	mu            sync.Mutex
	nextID        uint64
	groups        map[connectedClientKey]*connectedClientGroup
	unidentified  int
	pendingScopes map[connectedClientKey]pendingClientScope
}

// 只跟踪已获准的外侧 WebSocket。上游 broker、离线审批 observer 以及
// Mac 本机列会话、连接探针都不代表一个在线客户端。隧道也可能走回环地址。
func (r *Router) trackConnectedClient(req *http.Request, runtimeID string) func() {
	// 开发模式下业务中间件可以放行未认证请求，但它们不应出现在在线列表。
	strict := auth.NewWithOptions(r.cfg.Auth.Token, false, auth.Options{AllowQueryToken: r.cfg.Auth.AllowQueryToken})
	if !strict.ValidRequest(req) {
		return func() {}
	}
	var session string
	if runtimeID != connectedHarnessRuntime {
		session = strings.TrimSpace(req.URL.Query().Get("session"))
		if session == "" || strings.HasSuffix(session, "-probe") {
			return func() {}
		}
	}
	key := connectedClientIdentity(req.Header, session, runtimeID)
	return r.clients.attach(key, runtimeID, r.clientScopeHeader(req, key))
}

func connectedClientInstance(header http.Header) connectedClientKey {
	platform := header.Get("X-Mimi-Client-Platform")
	switch platform {
	case "iphone", "ipad", "mac":
		raw := header.Get("X-Mimi-Client-Instance")
		if len(raw) == 36 {
			if id, err := uuid.Parse(raw); err == nil && id != uuid.Nil {
				return connectedClientKey{platform: platform, instance: id}
			}
		}
	}
	return connectedClientKey{}
}

func connectedClientIdentity(header http.Header, session, runtimeID string) connectedClientKey {
	if key := connectedClientInstance(header); key.platform != "" {
		return key
	}
	// 旧版 iOS 的常驻会话名为 32 位十六进制安装标记 + "-" + runtime。
	// 旧 Harness 没有会话名，无法判断是否属于已知客户端，只能单列连接数。
	if raw, ok := strings.CutSuffix(session, "-"+runtimeID); ok && len(raw) == 32 {
		if id, err := uuid.Parse(raw); err == nil && id != uuid.Nil {
			return connectedClientKey{platform: "legacy", instance: id}
		}
	}
	return connectedClientKey{}
}

// 注册与注销仅发生在建连和退出时。重连时新旧连接可能重叠，同一应用也可能
// 同时打开多条 Harness 流，因此每条连接只归还自己的一个引用。
func (c *connectedClientRegistry) attach(key connectedClientKey, runtimeID string, scope *clientSessionScope) func() {
	c.mu.Lock()
	defer c.mu.Unlock()

	if key.platform == "" {
		c.unidentified++
		return sync.OnceFunc(func() {
			c.mu.Lock()
			defer c.mu.Unlock()
			c.unidentified--
		})
	}

	group := c.groups[key]
	if group == nil {
		if c.groups == nil {
			c.groups = make(map[connectedClientKey]*connectedClientGroup)
		}
		c.nextID++
		now := time.Now()
		c.pruneScopesLocked(now)
		group = &connectedClientGroup{
			id:    c.nextID,
			since: now.UTC().Truncate(time.Second),
			scope: c.pendingScopes[key].scope,
			refs:  make(map[string]int),
		}
		delete(c.pendingScopes, key)
		c.groups[key] = group
	}
	group.updateScope(scope)
	group.refs[runtimeID]++
	return sync.OnceFunc(func() {
		c.mu.Lock()
		defer c.mu.Unlock()
		group.refs[runtimeID]--
		if group.refs[runtimeID] == 0 {
			delete(group.refs, runtimeID)
		}
		if len(group.refs) == 0 {
			delete(c.groups, key)
		}
	})
}

func (c *connectedClientRegistry) snapshot() connectedClientSnapshot {
	c.mu.Lock()
	result := connectedClientSnapshot{
		Clients:                 make([]connectedClientInfo, 0, len(c.groups)),
		UnidentifiedConnections: c.unidentified,
	}
	for key, group := range c.groups {
		item := connectedClientInfo{
			ID:           group.id,
			Platform:     key.platform,
			ConnectedAt:  group.since,
			SessionScope: group.scope,
		}
		for _, runtimeID := range []string{appServerRuntimeCodexID, appServerRuntimeClaudeID, appServerRuntimeAgyID, connectedHarnessRuntime, appServerRuntimePiID} {
			if group.refs[runtimeID] > 0 {
				item.Runtimes = append(item.Runtimes, runtimeID)
			}
		}
		result.Clients = append(result.Clients, item)
	}
	c.mu.Unlock()
	sort.Slice(result.Clients, func(i, j int) bool { return result.Clients[i].ID < result.Clients[j].ID })
	return result
}

// 旧版常驻连接的会话名包含安装标记。网关诊断也不应将它直接写入日志。
func isClientSessionName(value string) bool {
	name := strings.TrimSuffix(value, "-probe")
	if len(name) < 35 || name[32] != '-' {
		return false
	}
	switch name[33:] {
	case appServerRuntimeCodexID, appServerRuntimeClaudeID, appServerRuntimeAgyID, appServerRuntimePiID:
		_, err := uuid.Parse(name[:32])
		return err == nil
	default:
		return false
	}
}
