package httpapi

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/auth"
	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gorilla/websocket"
)

const (
	htmlArtifactCapability = "interactive_artifact_v1"
	htmlBindingHeader      = "X-Mimi-Artifact-Binding"
	htmlMaxSize            = 2 << 20
	htmlGrantTTL           = 15 * time.Minute
	htmlMaxGrantsPerClient = 256
	htmlMaxConcurrentReads = 4
)

func htmlLocalHome(cfg config.Config) (string, bool) {
	home, local := cfg.EffectiveLocalCodexHome()
	return filepath.Clean(home), runtime.GOOS != "windows" && cfg.Codex.IsEnabled() && local &&
		strings.EqualFold(strings.TrimSpace(cfg.AppServer.Transport), "local") && filepath.IsAbs(home)
}

func htmlHomeAvailable(cfg config.Config) bool {
	home, ok := htmlLocalHome(cfg)
	if !ok {
		return false
	}
	info, err := os.Lstat(home)
	return err == nil && info.IsDir()
}

// The request header binds a read to one live downstream socket, including when a broker
// reuses the upstream connection. Neither the public client ID nor a block ID is a credential.
type htmlArtifactRegistry struct {
	mu         sync.Mutex
	clients    map[*websocket.Conn]*htmlClient
	reads      int
	boundCount atomic.Int64
}

type htmlClient struct {
	binding   [32]byte
	grants    map[string]*htmlGrant
	reading   bool
	ctx       context.Context
	allowHTML bool
	allowA2UI bool
}

type htmlGrant struct {
	policy     *appServerGatewayPolicy
	sinkGen    uint64
	owner      appServerGatewayAllowedThread
	path       string
	relPath    string
	forkProof  *htmlForkGrantProof
	descriptor htmlBlock
	expires    time.Time
	delivered  chan struct{}
	clientCtx  context.Context
}

func htmlBinding(req *http.Request) ([32]byte, bool) {
	values := req.Header.Values(htmlBindingHeader)
	if len(values) != 1 || len(values[0]) != 64 {
		return [32]byte{}, false
	}
	raw, err := hex.DecodeString(values[0])
	if err != nil {
		return [32]byte{}, false
	}
	return sha256.Sum256(raw), true
}

func (r *Router) bindHTMLClient(conn *websocket.Conn, req *http.Request) func() {
	binding, ok := htmlBinding(req)
	wantsHTML, wantsA2UI, capsOK := artifactClientCapabilities(req)
	allowHTML := wantsHTML && r.capabilities.enabled(htmlArtifactCapability)
	allowA2UI := wantsA2UI && r.capabilities.enabled(a2uiArtifactCapability)
	// The general gateway can support legacy auth. Artifacts always require the strict header.
	if !ok || !capsOK || (!allowHTML && !allowA2UI) ||
		!auth.NewWithOptions(r.cfg.Auth.Token, false, auth.Options{}).ValidRequest(req) {
		return func() {}
	}
	registry := &r.artifacts
	registry.mu.Lock()
	defer registry.mu.Unlock()
	for _, client := range registry.clients {
		if client.binding == binding {
			return func() {}
		}
	}
	if registry.clients == nil {
		registry.clients = make(map[*websocket.Conn]*htmlClient)
	}
	ctx, cancel := context.WithCancel(req.Context())
	client := &htmlClient{
		binding:   binding,
		grants:    make(map[string]*htmlGrant),
		ctx:       ctx,
		allowHTML: allowHTML,
		allowA2UI: allowA2UI,
	}
	registry.clients[conn] = client
	registry.boundCount.Store(int64(len(registry.clients)))
	return func() {
		registry.mu.Lock()
		defer registry.mu.Unlock()
		if registry.clients[conn] == client {
			delete(registry.clients, conn)
			registry.boundCount.Store(int64(len(registry.clients)))
			cancel()
		}
	}
}

func (s *htmlArtifactRegistry) reserve(conn *websocket.Conn, grants []*htmlGrant) func(bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	client := s.clients[conn]
	if client == nil {
		return nil
	}
	now := time.Now()
	for id, g := range client.grants {
		if !now.Before(g.expires) {
			delete(client.grants, id)
		}
	}
	// Re-reading history must not exhaust the connection for the entire TTL. An evicted
	// reference can be refreshed through its authorized turn. Never evict pending writes.
	if excess := len(client.grants) + len(grants) - htmlMaxGrantsPerClient; excess > 0 {
		var delivered []*htmlGrant
		for _, g := range client.grants {
			select {
			case <-g.delivered:
				delivered = append(delivered, g)
			default:
			}
		}
		if excess > len(delivered) {
			return nil
		}
		slices.SortFunc(delivered, func(a, b *htmlGrant) int { return a.expires.Compare(b.expires) })
		for _, g := range delivered[:excess] {
			delete(client.grants, g.descriptor.ArtifactID)
		}
	}
	for _, g := range grants {
		g.clientCtx = client.ctx
		client.grants[g.descriptor.ArtifactID] = g
	}
	return func(success bool) {
		s.mu.Lock()
		defer s.mu.Unlock()
		for _, g := range grants {
			if !success {
				delete(client.grants, g.descriptor.ArtifactID)
			}
			close(g.delivered)
		}
	}
}

func (s *htmlArtifactRegistry) acquire(ctx context.Context, binding [32]byte, id string) (*htmlGrant, func(), int) {
	s.mu.Lock()
	var client *htmlClient
	for _, candidate := range s.clients {
		if candidate.binding == binding {
			client = candidate
			break
		}
	}
	if client == nil || client.grants[id] == nil {
		s.mu.Unlock()
		return nil, nil, http.StatusNotFound
	}
	g := client.grants[id]
	if client.reading || s.reads >= htmlMaxConcurrentReads {
		s.mu.Unlock()
		return g, nil, http.StatusTooManyRequests
	}
	client.reading = true
	s.reads++
	s.mu.Unlock()
	release := func() {
		s.mu.Lock()
		client.reading = false
		s.reads--
		s.mu.Unlock()
	}
	// The HTTP request can overtake the writer's completion callback on a fast local connection.
	select {
	case <-g.delivered:
		s.mu.Lock()
		ok := client.grants[id] == g
		s.mu.Unlock()
		if ok {
			return g, release, http.StatusOK
		}
	case <-ctx.Done():
	case <-client.ctx.Done():
	case <-time.After(time.Second):
	}
	release()
	return nil, nil, http.StatusNotFound
}

func (r *Router) grantCurrent(ctx context.Context, binding [32]byte, g *htmlGrant) bool {
	if g == nil || ctx.Err() != nil || g.clientCtx.Err() != nil || g.policy.router != r || g.policy.isClosed() ||
		g.policy.activeSinkGen() != g.sinkGen || !time.Now().Before(g.expires) ||
		!r.artifactCapabilityEnabledForKind(g.descriptor.Kind) {
		return false
	}
	switch g.descriptor.Kind {
	case htmlArtifactKind:
		if g.owner.runtimeID != appServerRuntimeCodexID {
			return false
		}
	case a2uiArtifactKind:
		if !a2uiRuntimeLocal(r.cfg, g.owner.runtimeID) ||
			g.policy.isTerminalFailureTurnForA2UI(g.owner.id, g.descriptor.TurnID) {
			return false
		}
	default:
		return false
	}
	thread, ok := g.policy.allowedThread(g.owner.id)
	if !ok || thread.id != g.owner.id || thread.runtimeID != g.owner.runtimeID || thread.pushSeededOnly || thread.cwdMissing ||
		thread.cwd != g.owner.cwd || thread.scopeID != g.owner.scopeID {
		return false
	}
	scope, ok := r.gatewayScopeForPath(thread.cwd)
	if !ok || scope.id != thread.scopeID || scope.realPath != thread.cwd {
		return false
	}
	r.artifacts.mu.Lock()
	defer r.artifacts.mu.Unlock()
	for _, client := range r.artifacts.clients {
		if client.binding == binding && client.grants[g.descriptor.ArtifactID] == g {
			if (g.descriptor.Kind == htmlArtifactKind && !client.allowHTML) ||
				(g.descriptor.Kind == a2uiArtifactKind && !client.allowA2UI) {
				return false
			}
			return ctx.Err() == nil && g.policy.activeSinkGen() == g.sinkGen
		}
	}
	return false
}

func (r *Router) readHTMLArtifact(w http.ResponseWriter, req *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	if req.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	if !r.capabilities.enabled(htmlArtifactCapability) && !r.capabilities.enabled(a2uiArtifactCapability) {
		r.capabilities.writeUnavailable(w, r.primaryUnavailableArtifactCapability())
		return
	}
	var input struct {
		ArtifactID   string `json:"artifactId"`
		KnownVersion string `json:"knownContentVersion"`
	}
	decoder := json.NewDecoder(http.MaxBytesReader(w, req.Body, 1024))
	decoder.DisallowUnknownFields()
	if req.URL.RawQuery != "" || decoder.Decode(&input) != nil || decoder.Decode(new(any)) != io.EOF ||
		len(input.ArtifactID) != 32 || (input.KnownVersion != "" && len(input.KnownVersion) != 64) {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	binding, ok := htmlBinding(req)
	if !ok {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	g, release, status := r.artifacts.acquire(req.Context(), binding, input.ArtifactID)
	if status != http.StatusOK {
		// Only current grants may signal backpressure. A 404 triggers history replay.
		if status == http.StatusTooManyRequests && r.grantCurrent(req.Context(), binding, g) {
			w.Header().Set("Retry-After", "1")
			w.WriteHeader(status)
			return
		}
		w.WriteHeader(http.StatusNotFound)
		return
	}
	defer release()
	ctx, cancel := context.WithCancel(req.Context())
	defer cancel()
	stop := context.AfterFunc(g.clientCtx, cancel)
	defer stop()
	if !r.grantCurrent(ctx, binding, g) || !r.forkProofCurrent(g) {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	data, err := r.readArtifactFile(ctx, g)
	if !r.forkProofCurrent(g) || !r.grantCurrent(ctx, binding, g) {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	if errors.Is(err, errHTMLTooLarge) {
		if g.descriptor.Kind == htmlArtifactKind {
			w.Header().Set("X-Mimi-Artifact-Max-Bytes", strconv.Itoa(htmlMaxSize))
		}
		w.WriteHeader(http.StatusRequestEntityTooLarge)
		return
	}
	if errors.Is(err, os.ErrNotExist) {
		w.Header().Set(artifactErrorHeader, artifactErrorFileNotFound)
		w.WriteHeader(http.StatusNotFound)
		return
	}
	if err != nil {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	digest := sha256.Sum256(data)
	version := hex.EncodeToString(digest[:])
	if ctx.Err() != nil || g.policy.activeSinkGen() != g.sinkGen {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	w.Header().Set("X-Mimi-Content-Version", version)
	if input.KnownVersion == version {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	_, _ = w.Write(data)
}

var errHTMLTooLarge = errors.New("HTML preview exceeds size limit")

func (r *Router) readArtifactFile(ctx context.Context, g *htmlGrant) ([]byte, error) {
	switch g.descriptor.Kind {
	case htmlArtifactKind:
		return r.readVisualizationFile(ctx, g)
	case a2uiArtifactKind:
		return r.readA2UIArtifactFile(ctx, g)
	default:
		return nil, errFilePathOutsideScope
	}
}

func (r *Router) readVisualizationFile(ctx context.Context, g *htmlGrant) ([]byte, error) {
	home, ok := htmlLocalHome(r.cfg)
	threadID := g.owner.id
	if g.forkProof != nil {
		threadID = g.forkProof.parentThreadID
	}
	if !ok || !validVisualizationPath(home, threadID, g.path) {
		return nil, errFilePathOutsideScope
	}
	return readVerifiedArtifactFile(ctx, home, g.path, htmlMaxSize)
}

// readVerifiedArtifactFile 从已核验的授权根逐级 O_NOFOLLOW 打开目标文件，
// 读取前后双重验证文件身份、属主、单硬链接、大小上限与修改时间，关闭 TOCTOU 窗口。
func readVerifiedArtifactFile(ctx context.Context, root, path string, maxSize int64) ([]byte, error) {
	// Open every component beneath the configured root with O_NOFOLLOW. Never grant
	// a directory or add an artifact to the ordinary /api/files/read exceptions.
	f, err := openPreviewFileNoFollow(root, path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	before, err := f.Stat()
	if err != nil || !before.Mode().IsRegular() || !fileOwnedByCurrentUserWithSingleLink(before) {
		return nil, errFilePathOutsideScope
	}
	if before.Size() > maxSize {
		return nil, errHTMLTooLarge
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	data, err := io.ReadAll(io.LimitReader(htmlContextReader{ctx, f}, maxSize+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > maxSize {
		return nil, errHTMLTooLarge
	}
	current, err := openPreviewFileNoFollow(root, path)
	if err != nil {
		return nil, err
	}
	defer current.Close()
	after, err := current.Stat()
	if err != nil || !os.SameFile(before, after) || !after.Mode().IsRegular() || !fileOwnedByCurrentUserWithSingleLink(after) ||
		before.Size() != after.Size() || int64(len(data)) != before.Size() || !before.ModTime().Equal(after.ModTime()) {
		return nil, errFilePathOutsideScope
	}
	return data, ctx.Err()
}

type htmlContextReader struct {
	ctx  context.Context
	file *os.File
}

func (r htmlContextReader) Read(b []byte) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.file.Read(b)
}

func validVisualizationPath(home, threadID, path string) bool {
	if threadID == "" {
		return false
	}
	got, ok := visualizationPathThreadID(home, path)
	return ok && got == threadID
}

func visualizationPathThreadID(home, path string) (string, bool) {
	if len(path) > 4096 || path != filepath.Clean(path) ||
		!strings.EqualFold(filepath.Ext(path), ".html") || strings.ContainsAny(path, "\r\n\x00") {
		return "", false
	}
	rel, err := filepath.Rel(filepath.Join(home, "visualizations"), path)
	if err != nil || filepath.IsAbs(rel) {
		return "", false
	}
	parts := strings.Split(filepath.ToSlash(rel), "/")
	if len(parts) != 5 || parts[3] == "" {
		return "", false
	}
	if _, err := time.Parse("2006/01/02", strings.Join(parts[:3], "/")); err != nil {
		return "", false
	}
	return parts[3], true
}
