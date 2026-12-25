package httpapi

import (
	"encoding/json"
	"io"
	"net/http"
	"slices"
	"strings"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/auth"
)

const (
	clientSessionScopePath     = "/api/client/session-scope"
	clientSessionScopeMaxBytes = 4 << 10
	clientSessionScopeHeader   = "X-Mimi-Session-Scope"
	maxPendingClientScopes     = 32
	pendingClientScopeTTL      = 30 * time.Second
)

// 这份客户端会话筛选仅供本机展示，不决定助手授权、模块启停或实际连接状态。
// 发布后不再改写结构内容；更新只在锁内替换整份快照。
type clientSessionScope struct {
	Enabled   []string `json:"enabled"`
	Selection string   `json:"selection"`
	Revision  int64    `json:"revision"`
}

func (s *clientSessionScope) valid() bool {
	if s.Revision <= 0 || len(s.Enabled) == 0 || len(s.Enabled) > 5 {
		return false
	}
	for i, id := range s.Enabled {
		switch id {
		case appServerRuntimeCodexID, appServerRuntimeClaudeID, appServerRuntimeAgyID, appServerRuntimePiID, connectedHarnessRuntime:
		default:
			return false
		}
		if slices.Contains(s.Enabled[:i], id) {
			return false
		}
	}
	return s.Selection == "all" || slices.Contains(s.Enabled, s.Selection)
}

// 旧网关连接可能使用 query token。筛选信息只接收配对 Bearer 认证的实例，
// 无效的可选握手字段不应影响 WebSocket 本身。
func (r *Router) clientScopeHeader(req *http.Request, key connectedClientKey) *clientSessionScope {
	values := req.Header.Values(clientSessionScopeHeader)
	if len(values) != 1 || len(values[0]) > clientSessionScopeMaxBytes || key.platform == "" || key.platform == "legacy" {
		return nil
	}
	if !auth.NewWithOptions(r.cfg.Auth.Token, false, auth.Options{}).ValidRequest(req) {
		return nil
	}
	decoder := json.NewDecoder(strings.NewReader(values[0]))
	decoder.DisallowUnknownFields()
	var scope clientSessionScope
	if decoder.Decode(&scope) != nil || decoder.Decode(new(any)) != io.EOF || !scope.valid() {
		return nil
	}
	return &scope
}

func (r *Router) reportClientSessionScope(w http.ResponseWriter, req *http.Request) {
	if req.Method != http.MethodPost {
		methodNotAllowed(w)
		return
	}
	if !sameOriginOrNoOrigin(req) {
		writeError(w, http.StatusForbidden, "不接受跨站请求")
		return
	}
	key := connectedClientInstance(req.Header)
	if key.platform == "" {
		writeError(w, http.StatusBadRequest, "客户端实例无效")
		return
	}
	var scope clientSessionScope
	if !decodeJSONRequest(w, req, &scope) {
		return
	}
	if !scope.valid() {
		writeError(w, http.StatusBadRequest, "会话筛选无效")
		return
	}
	r.clients.reportScope(key, &scope)
	// 无论客户端是否已经建立通道、版本是否已过期，都不向远端暴露在线状态。
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (g *connectedClientGroup) updateScope(scope *clientSessionScope) {
	if scope != nil && (g.scope == nil || scope.Revision > g.scope.Revision) {
		g.scope = scope
	}
}

type pendingClientScope struct {
	scope     *clientSessionScope
	expiresAt time.Time
}

// POST 可能先于外侧通道完成。暂存项不计入在线列表，首次建连就取走，
// 断开后与最后一条通道一起释放，无需定时器或持久化。
func (c *connectedClientRegistry) reportScope(key connectedClientKey, scope *clientSessionScope) {
	c.mu.Lock()
	defer c.mu.Unlock()
	now := time.Now()
	c.pruneScopesLocked(now)
	if group := c.groups[key]; group != nil {
		group.updateScope(scope)
		return
	}
	if c.pendingScopes == nil {
		c.pendingScopes = make(map[connectedClientKey]pendingClientScope)
	}
	if current, ok := c.pendingScopes[key]; ok {
		if scope.Revision <= current.scope.Revision {
			return
		}
	} else if len(c.pendingScopes) >= maxPendingClientScopes {
		var oldest connectedClientKey
		var earliest time.Time
		for k, pending := range c.pendingScopes {
			if earliest.IsZero() || pending.expiresAt.Before(earliest) {
				oldest, earliest = k, pending.expiresAt
			}
		}
		delete(c.pendingScopes, oldest)
	}
	c.pendingScopes[key] = pendingClientScope{scope: scope, expiresAt: now.Add(pendingClientScopeTTL)}
}

func (c *connectedClientRegistry) pruneScopesLocked(now time.Time) {
	for key, pending := range c.pendingScopes {
		if !now.Before(pending.expiresAt) {
			delete(c.pendingScopes, key)
		}
	}
}
