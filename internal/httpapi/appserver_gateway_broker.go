package httpapi

import (
	"context"
	"encoding/json"
	"log"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
)

// Codex gateway 原本是 iOS 连接与上游 app-server 连接的一对一代理：客户端读出错就
// 同时关掉两端。iOS 退到后台时系统会挂起业务 WebSocket，于是 agentd 也随之失去接收
// 后续反向审批请求的连接，turn 卡在等待里没有任何人能看见。
//
// broker 把上游连接的所有权从「单次客户端连接」提升到「具名会话」：上游读循环由
// broker 独占，客户端只是可随时插拔的 sink。客户端离线期间 broker 继续消费上游帧，
// 只保留待审批反向请求原帧用于重连重放，其余帧直接丢弃 —— iOS 重连后本来就走
// thread/read 权威历史对账，不依赖网关缓冲会话内容。
//
// 边界：有界（数量、TTL、重放条数、单帧大小），且不持久化。agentd 重启后 broker
// 全部消失，上游 runtime 请求继续 fail closed。
const (
	// 长任务在锁屏后仍需送达最终回复。活跃任务最多保留一天；完成且没有
	// 待审批时仍立即回收，并继续使用下方的连接数量上限。
	codexGatewayBrokerDetachTTL = 24 * time.Hour
	// 同时常驻的 broker 上限。每个 broker 占一条上游连接，必须小于网关连接上限。
	codexGatewayBrokerMax = 4
	// 重连时重放的待审批请求条数上限。审批帧本身很小，这里限制的是异常上游的洪水。
	codexGatewayBrokerReplayMax     = 32
	codexGatewayBrokerSweepInterval = 30 * time.Second
)

// codexGatewaySink 是 broker 当前挂载的客户端连接。broker 只往 sink 写，不读它；
// 读客户端帧仍由持有该连接的 HTTP handler 负责。
type codexGatewaySink struct {
	conn    *websocket.Conn
	writeMu *sync.Mutex
	monitor *relayGatewayConnMonitor
	done    chan string
	once    sync.Once
	// gen 是 broker 分配给本次客户端连接的单调不可变代次（>=1），用于将 in-flight
	// thread/list 请求与返回路径精确绑定到发起该请求的 sink，防止换连接后跨 sink 下发。
	gen uint64
}

// monitorOrNil 是离线期间唯一安全的统计入口。
//
// relayGatewayConnMonitor 的方法都做了 nil receiver 保护，但那救不了从一个 nil
// sink 上**取字段**——那一步就已经解引用了。而「客户端离线、sink 为 nil」恰恰是
// broker 存在的意义，是这条路径最常见的状态，不是边角情况。
func (s *codexGatewaySink) monitorOrNil() *relayGatewayConnMonitor {
	if s == nil {
		return nil
	}
	return s.monitor
}

// finish 只送出第一个终止原因。broker 侧的上游故障与 handler 侧的客户端读错误
// 可能同时发生，重复写 channel 会让先到的原因被覆盖或阻塞。
func (s *codexGatewaySink) finish(reason string) {
	if s == nil {
		return
	}
	s.once.Do(func() {
		s.done <- reason
		close(s.done)
	})
}

// abort 结束 sink 并立即关闭底层连接。切网后旧连接收不到 FIN，往它写的帧会
// 一直卡到写超时（大帧最长 75 秒）；关掉 net.Conn 才能让这些写入马上失败。
func (s *codexGatewaySink) abort(reason string) {
	if s == nil {
		return
	}
	s.finish(reason)
	if s.conn != nil {
		_ = s.conn.Close()
	}
}

// writeFramesLocked 在调用方已持有 writeMu 时依次写出重放帧。
func (s *codexGatewaySink) writeFramesLocked(frames [][]byte) error {
	for _, frame := range frames {
		if err := writeWebSocketFrame(s.conn, nil, websocket.TextMessage, frame); err != nil {
			return err
		}
	}
	return nil
}

func (s *codexGatewaySink) lockWrites() {
	if s.writeMu != nil {
		s.writeMu.Lock()
	}
}

func (s *codexGatewaySink) unlockWrites() {
	if s.writeMu != nil {
		s.writeMu.Unlock()
	}
}

type codexGatewayBroker struct {
	router   *Router
	key      string
	upstream *websocket.Conn
	// upstreamWriteMu 跨客户端连接存活。它保护的是上游连接，不是某次会话。
	upstreamWriteMu sync.Mutex
	// clientFrameMu 把一条客户端帧的策略校验和上游写入，与 sink 接管串成一个
	// 原子边界。新 sink 发布后，旧连接不能再消费 policy 状态或写入 runtime。
	clientFrameMu sync.Mutex
	policy        *appServerGatewayPolicy
	cancel        context.CancelFunc

	mu   sync.Mutex
	sink *codexGatewaySink
	// nextSinkGen / activeSinkGen 以无锁原子维护当前活跃 sink 代次：
	// policy 阶段 B 只需读 activeSinkGen.Load()，绝不反拿 b.mu，保证无锁序反转。
	nextSinkGen   atomic.Uint64
	activeSinkGen atomic.Uint64
	// attachSeq 是最近一次开始的接管序号，sinkSeq 是当前 sink 来自哪次接管（初始 sink
	// 为 0）。只有最晚开始的接管能发布 sink；两者不等表示最新接管还在途，此时旧
	// handler 的 detach 不能把会话当成客户端离线，既不回收 broker，也不补发离线提醒。
	attachSeq   uint64
	sinkSeq     uint64
	closed      bool
	closeReason string
	createdAt   time.Time
	detachedAt  time.Time
	// activeTurns 记录仍在跑的 turn。客户端离线且没有活跃 turn、也没有待审批
	// 请求时，继续持有上游连接没有意义，立即回收。
	activeTurns map[brokerTurnKey]struct{}
	// startingTurns 覆盖 turn/start 或 thread/resume 已写入上游、运行状态尚未返回的窗口。
	// iPad 可能恰好在这里锁屏；只看 activeTurns 会误判为空闲并中断任务。
	// 每个请求独立持有占位，上一轮结束和其他请求的回执不能撤销它。
	startingTurns map[string]*brokerStartingTurn
	// 上游提交回执只结束 RPC，在匹配的 userMessage 开始前仍需保留订阅。
	queuedTurns    map[brokerQueuedMessageKey]*brokerQueuedMessage
	queuedAttempts map[string]*brokerQueuedAttempt
	// 页面退订只释放客户端观察意图；Mac 保留任务所需的上游订阅。
	deferredUnsubscribes map[string]struct{}
	subscriptionReleases map[string]*brokerSubscriptionRelease
	// pending 保存待审批反向请求原帧，pendingOrder 维持到达顺序，重连按序重放。
	pending      map[string][]byte
	pendingOrder []string
	// pendingBytes 与 gateway 的单帧读取上限共享一份总预算。这样任意一条合法
	// 审批帧都能重放，同时多条大请求不会把缓存放大到 ReplayMax 倍。
	pendingBytes int64
	// pendingDelivered 记录某条待审批最后送达的 sink。attach 重放与实时泵送共享
	// 这份状态，保证换连接窗口内既不漏帧，也不把同一帧重复交给新 sink。
	pendingDelivered map[string]*codexGatewaySink
	// initializeResult 是上游对第一次 initialize 的应答内容。
	//
	// JSON-RPC 握手是有状态的：上游连接只能被 initialize 一次，但客户端每次重连
	// 都会重发。缓存下来由 broker 本地应答，上游才不会回 "already initialized"
	// 把客户端推进重连风暴。
	initializeResult     json.RawMessage
	initializeRequestID  string
	initializeResponseID string
	initializedForwarded bool
}

// codexGatewayBrokerKey 读取客户端声明的具名会话。iOS 已经在 gateway URL 上带
// session；不带它的旧客户端保持原有语义：一次连接一套隔离状态，断开即回收。
func codexGatewayBrokerKey(req *http.Request) string {
	if req == nil {
		return ""
	}
	session := strings.TrimSpace(req.URL.Query().Get("session"))
	if strings.HasSuffix(session, "-probe") {
		return ""
	}
	return sanitizedClaudeSessionKey(session)
}

func (r *Router) codexGatewayBrokerEnabled() bool {
	if r == nil {
		return false
	}
	if enabled := r.cfg.AppServer.ApprovalBroker; enabled != nil {
		return *enabled
	}
	// 设备可能在握手后才登记。直到离开页面或断线才判断是否要保留订阅。
	return r.pushEnabled()
}

func (b *codexGatewayBroker) canObserveOffline() bool {
	if b.router == nil {
		return true
	}
	if enabled := b.router.cfg.AppServer.ApprovalBroker; enabled != nil {
		return *enabled
	}
	return b.router.pushEnabled() && len(b.router.push.Devices().Active()) > 0
}

// registerCodexGatewayBroker 把新建的上游连接交给 broker 管理。达到上限时回收
// 最久未使用的空闲 broker。占满时新连接退回一对一代理，保留在途任务的连接。
func (r *Router) registerCodexGatewayBroker(
	ctx context.Context,
	key string,
	upstream *websocket.Conn,
	policy *appServerGatewayPolicy,
	sink *codexGatewaySink,
) *codexGatewayBroker {
	return r.registerCodexGatewayBrokerWithEvictionHook(ctx, key, upstream, policy, sink, nil)
}

// onEvictionCandidate 仅用于测试，在持有注册表锁、尚未锁住候选 broker 时执行。
func (r *Router) registerCodexGatewayBrokerWithEvictionHook(
	ctx context.Context,
	key string,
	upstream *websocket.Conn,
	policy *appServerGatewayPolicy,
	sink *codexGatewaySink,
	onEvictionCandidate func(*codexGatewayBroker),
) *codexGatewayBroker {
	if key == "" || upstream == nil {
		return nil
	}
	for {
		r.codexBrokerMu.Lock()
		if r.codexBrokersClosing {
			r.codexBrokerMu.Unlock()
			return nil
		}
		if existing := r.codexBrokers[key]; existing != nil {
			r.codexBrokerMu.Unlock()
			if existing.attach(sink) {
				// 同名会话复用已登记的上游，竞争拨号没有启动读写循环。
				_ = upstream.Close()
				policy.close()
				return existing
			}
			r.forgetCodexGatewayBroker(key, existing)
			continue
		}

		var evicted *codexGatewayBroker
		if len(r.codexBrokers) >= codexGatewayBrokerMax {
			evicted = oldestDetachedCodexBroker(r.codexBrokers)
			if evicted == nil {
				r.codexBrokerMu.Unlock()
				return nil
			}
			if onEvictionCandidate != nil {
				onEvictionCandidate(evicted)
			}
			evicted.mu.Lock()
			if !evicted.evictableLocked() {
				// 选中后可能发生接管或关闭，重新核对同名会话和容量。
				evicted.mu.Unlock()
				r.codexBrokerMu.Unlock()
				continue
			}
			evicted.beginCloseLocked("broker_evicted")
			evicted.mu.Unlock()
			delete(r.codexBrokers, evicted.key)
		}

		brokerCtx, cancel := context.WithCancel(context.WithoutCancel(ctx))
		broker := &codexGatewayBroker{
			router:           r,
			key:              key,
			upstream:         upstream,
			policy:           policy,
			cancel:           cancel,
			createdAt:        time.Now(),
			sink:             sink,
			activeTurns:      map[brokerTurnKey]struct{}{},
			startingTurns:    map[string]*brokerStartingTurn{},
			pending:          map[string][]byte{},
			pendingDelivered: map[string]*codexGatewaySink{},
		}
		if sink != nil {
			initialGen := broker.nextSinkGen.Add(1)
			sink.gen = initialGen
			broker.activeSinkGen.Store(initialGen)
		}
		if policy != nil {
			policy.currentSinkGen = broker.activeSinkGen.Load
			if r.codexWriterLocks != nil {
				policy.attachCodexExternalWatcher(brokerCtx, r.codexWriterLocks, broker.sendSyntheticNotification)
			}
		}
		if r.codexBrokers == nil {
			r.codexBrokers = map[string]*codexGatewayBroker{}
		}
		r.codexBrokers[key] = broker
		r.codexBrokerMu.Unlock()

		go broker.pumpUpstream(brokerCtx)
		go broker.pingUpstream(brokerCtx)
		go broker.sweep(brokerCtx)
		if evicted != nil {
			evicted.finishClose(nil, "broker_evicted")
		}
		return broker
	}
}

func (b *codexGatewayBroker) detachedLocked() bool {
	return !b.closed && b.sink == nil && b.attachSeq == b.sinkSeq
}

func (b *codexGatewayBroker) hasWorkLocked() bool {
	b.removeCompletedLocked()
	return len(b.startingTurns) > 0 || len(b.queuedTurns) > 0 || len(b.activeTurns) > 0 || len(b.pendingOrder) > 0
}

func (b *codexGatewayBroker) evictableLocked() bool {
	return b.detachedLocked() && !b.hasWorkLocked()
}

func oldestDetachedCodexBroker(brokers map[string]*codexGatewayBroker) *codexGatewayBroker {
	var oldest *codexGatewayBroker
	var oldestAt time.Time
	for _, broker := range brokers {
		broker.mu.Lock()
		if broker.evictableLocked() && (oldest == nil || broker.detachedAt.Before(oldestAt)) {
			oldest, oldestAt = broker, broker.detachedAt
		}
		broker.mu.Unlock()
	}
	return oldest
}

func (r *Router) forgetCodexGatewayBroker(key string, broker *codexGatewayBroker) {
	r.codexBrokerMu.Lock()
	if current, ok := r.codexBrokers[key]; ok && (broker == nil || current == broker) {
		delete(r.codexBrokers, key)
	}
	r.codexBrokerMu.Unlock()
}

// attach 让新连接接管 broker。旧 sink 先被终止：同名会话只应有一条在线连接，
// 否则上游响应会分裂到两个客户端。
//
// 返回 false 只表示 broker 已关闭，调用方需要另起上游。被更晚到达的同名连接抢先时
// 返回 true，但 sink 已被结束，调用方照常进入客户端循环并立即退出。
func (b *codexGatewayBroker) attach(sink *codexGatewaySink) bool {
	if b == nil || sink == nil {
		return false
	}
	// 同名会话的新连接到达，说明旧连接多半已随切网失联。它可能正卡在大帧写入里，
	// 它的 handler 也可能握着 clientFrameMu 等同一把写锁。先断开它，下面取锁才不用
	// 等旧连接的写超时。
	b.mu.Lock()
	b.attachSeq++
	seq := b.attachSeq
	stale := b.sink
	if stale != nil && stale != sink {
		// 立刻令旧 sink 代次归零，在释放 b.mu 与 stale.abort 之前就阻断旧 sink 的
		// 在途 thread/list 提交与新登记，消除接管窗口内的跨 sink 泄漏。
		b.activeSinkGen.CompareAndSwap(stale.gen, 0)
	}
	b.mu.Unlock()
	if stale != sink {
		stale.abort("broker_sink_replaced")
	}

	b.clientFrameMu.Lock()
	b.mu.Lock()
	if b.closed {
		b.mu.Unlock()
		b.clientFrameMu.Unlock()
		return false
	}
	if seq != b.attachSeq {
		// 更晚到达的同名连接已经开始接管。取锁顺序不等于到达顺序：本次接管若在
		// 断开旧 sink 后被抢先，再发布就会顶掉更新的连接，所以按到达顺序让位。
		b.mu.Unlock()
		b.clientFrameMu.Unlock()
		sink.abort("broker_sink_replaced")
		return true
	}
	previous := b.sink
	if previous != nil && previous != sink {
		b.activeSinkGen.CompareAndSwap(previous.gen, 0)
	}
	if sink.gen == 0 {
		sink.gen = b.nextSinkGen.Add(1)
	}
	b.sink = sink
	b.sinkSeq = seq
	b.activeSinkGen.Store(sink.gen)
	b.detachedAt = time.Time{}
	frames := b.replayFramesLocked(sink)
	// 先拿新 sink 的写锁再放开 b.mu：泵送只能在 b.mu 下看到新 sink，随后的实时帧
	// 会排在重放帧之后。写入本身不持有 b.mu，慢连接拖不住泵送和下一次接管。
	sink.lockWrites()
	b.mu.Unlock()
	b.clientFrameMu.Unlock()
	replayErr := sink.writeFramesLocked(frames)
	sink.unlockWrites()

	if previous != nil && previous != sink {
		previous.abort("broker_sink_replaced")
	}
	if replayErr != nil {
		sink.abort(gatewayCloseReason("client_replay_write", replayErr))
	}
	return true
}

// interceptClientFrame 在帧到达上游之前处理握手和页面订阅的交接。
//
// 第一次 initialize 与 initialized 照常放行，完成上游握手；此后每次重连的
// initialize 都由 broker 用缓存结果本地应答，重复 initialized 才由 broker 吞掉。
func (b *codexGatewayBroker) interceptClientFrame(payload []byte) (bool, []byte) {
	var frame appServerGatewayFrame
	if json.Unmarshal(payload, &frame) != nil {
		return false, nil
	}
	if handled, response := b.interceptThreadSubscription(payload, &frame); handled {
		return true, response
	}
	switch strings.TrimSpace(frame.Method) {
	case "initialize":
		b.mu.Lock()
		cached := b.initializeResult
		if len(cached) == 0 {
			requestID := gatewayRequestIDKey(frame.ID)
			if requestID == "" {
				b.mu.Unlock()
				return false, nil
			}
			if b.initializeRequestID == "" {
				b.initializeRequestID = requestID
				b.initializeResponseID = requestID
				b.mu.Unlock()
				return false, nil
			}
			// 首次 initialize 仍在上游飞行。新的 sink 只登记自己的响应 id，
			// 不再把第二个 initialize 写给同一条有状态连接。
			b.initializeResponseID = requestID
			b.mu.Unlock()
			return true, nil
		}
		b.mu.Unlock()
		if frame.ID == nil {
			return true, nil
		}
		response, err := json.Marshal(map[string]any{
			"jsonrpc": "2.0",
			"id":      frame.ID,
			"result":  cached,
		})
		if err != nil {
			// 宁可放行让上游报错，也不静默吞掉客户端的握手。
			return false, nil
		}
		return true, response
	case "initialized":
		b.mu.Lock()
		if b.initializeRequestID == "" {
			b.mu.Unlock()
			// 让上游按协议拒绝乱序通知，broker 不伪造握手状态。
			return false, nil
		}
		if !b.initializedForwarded {
			b.mu.Unlock()
			// 第一次 initialized 是完整握手的一部分，必须送到上游。
			return false, nil
		}
		b.mu.Unlock()
		// 上游已经收过 initialized，重连后的重复通知由 broker 吞掉。
		return true, nil
	default:
		return false, nil
	}
}

// rewriteInitializeResponse 捕获首次 initialize 结果，并在重连发生于响应飞行期间时
// 把响应 id 改成最新 sink 使用的 id。结果内容保持上游原样。
func (b *codexGatewayBroker) rewriteInitializeResponse(inbound decodedGatewayFrame) decodedGatewayFrame {
	frame := inbound.rpc
	if frame == nil || frame.ID == nil || len(frame.Result) == 0 {
		return inbound
	}
	key := gatewayRequestIDKey(frame.ID)
	b.mu.Lock()
	if key == "" || key != b.initializeRequestID || len(b.initializeResult) > 0 {
		b.mu.Unlock()
		return inbound
	}
	b.initializeResult = append(json.RawMessage(nil), frame.Result...)
	responseID := b.initializeResponseID
	b.mu.Unlock()
	if responseID == "" || responseID == key {
		return inbound
	}
	var object map[string]json.RawMessage
	if json.Unmarshal(inbound.payload, &object) != nil {
		return inbound
	}
	object["id"] = json.RawMessage(responseID)
	rewritten, err := json.Marshal(object)
	if err != nil {
		return inbound
	}
	return decodeGatewayFrame(rewritten)
}

// replayFramesLocked 只重放 policy 仍认为待处理的请求。policy 已经实现了
// resolved / turn 结束 / thread 关闭 / TTL 的全部清理规则，这里不复制第二套判定。
func (b *codexGatewayBroker) replayFramesLocked(sink *codexGatewaySink) [][]byte {
	frames := make([][]byte, 0, len(b.pendingOrder))
	kept := b.pendingOrder[:0]
	for _, key := range b.pendingOrder {
		frame, ok := b.pending[key]
		if !ok {
			continue
		}
		id := json.RawMessage(key)
		if _, stillPending := b.policy.pendingServerRequest(&id); !stillPending {
			b.removePendingLocked(key)
			continue
		}
		kept = append(kept, key)
		frames = append(frames, frame)
		b.pendingDelivered[key] = sink
	}
	b.pendingOrder = kept
	return frames
}

// detach 摘掉客户端连接。仍有启动中/活跃 turn 或待审批请求时保留上游连接，否则立即回收。
func (b *codexGatewayBroker) detach(sink *codexGatewaySink) {
	if b == nil {
		return
	}
	b.mu.Lock()
	if b.closed || b.sink != sink || b.attachSeq != b.sinkSeq {
		// 已经关闭、接管或正在接管时，旧 handler 退出不影响 broker。
		b.mu.Unlock()
		return
	}
	b.sink = nil
	if sink != nil {
		b.activeSinkGen.CompareAndSwap(sink.gen, 0)
	}
	b.detachedAt = time.Now()
	keepAlive := b.hasWorkLocked() && b.canObserveOffline()
	if keepAlive && b.router != nil && b.router.codexNotifications != nil {
		// 可能先有运行回合，随后才登记接收端。离开时补一份可恢复的快照。
		b.router.codexNotifications.requestSnapshot()
	}
	if !keepAlive {
		const reason = "broker_idle_detached"
		sinkToClose := b.beginCloseLocked(reason)
		b.mu.Unlock()
		b.finishClose(sinkToClose, reason)
		return
	}
	b.mu.Unlock()
	if b.policy != nil {
		b.policy.clearCodexExternalWatches()
	}

	log.Printf("codex gateway broker detached pending=%d", b.pendingCount())
	// 审批「到达时用户在看」不等于「用户一直会看」。带着未应答的审批走开是这个
	// 需求要解决的核心场景，所以客户端离开时必须为仍然挂着的审批补一条提醒。
	// NotifyPending 按请求去重，已经提醒过的不会重复打扰。
	b.notifyPendingApprovalsAfterDetach()
}

// notifyPendingApprovalsAfterDetach 为客户端离开时仍未应答的审批补发提醒。
func (b *codexGatewayBroker) notifyPendingApprovalsAfterDetach() {
	b.mu.Lock()
	frames := make([][]byte, 0, len(b.pendingOrder))
	for _, key := range b.pendingOrder {
		if frame, ok := b.pending[key]; ok {
			frames = append(frames, frame)
		}
	}
	b.mu.Unlock()
	for _, payload := range frames {
		var frame appServerGatewayFrame
		if json.Unmarshal(payload, &frame) != nil || frame.ID == nil {
			continue
		}
		b.notifyPendingApprovalIfDetached(frame)
	}
}

// notifyPendingApprovalIfDetached 把 broker 状态检查与 Action 签发放在同一临界区。
// close() 只能在签发完成后撤销，快速 resolved/close 不会留下迟到的旧 Action。
func (b *codexGatewayBroker) notifyPendingApprovalIfDetached(frame appServerGatewayFrame) {
	requestID := gatewayRequestIDKey(frame.ID)
	if requestID == "" {
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	threadID, _, _ := appServerGatewayServerRequestScope(frame.Params)
	_, pageLeft := b.deferredUnsubscribes[threadID]
	if b.closed || (b.sink != nil && !pageLeft) {
		return
	}
	if _, ok := b.pending[requestID]; !ok {
		return
	}
	b.router.notifyPendingApproval(
		"codex",
		b.key,
		threadID,
		b.policy.threadRouteFacts(threadID),
		requestID,
		strings.TrimSpace(frame.Method),
	)
}

func (b *codexGatewayBroker) pendingCount() int {
	b.mu.Lock()
	defer b.mu.Unlock()
	return len(b.pendingOrder)
}

func (b *codexGatewayBroker) currentSink() *codexGatewaySink {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.sink
}

func (b *codexGatewayBroker) sendSyntheticNotification(payload []byte) {
	if b == nil || len(payload) == 0 {
		return
	}
	b.mu.Lock()
	sink := b.sink
	closed := b.closed
	b.mu.Unlock()
	if closed || sink == nil || sink.conn == nil {
		return
	}
	_ = writeWebSocketFrame(sink.conn, sink.writeMu, websocket.TextMessage, payload)
}

func (b *codexGatewayBroker) acceptsClientFrame(sink *codexGatewaySink) bool {
	if b == nil || sink == nil {
		return false
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	return !b.closed && b.sink == sink
}

func (b *codexGatewayBroker) close(reason string) {
	if b == nil {
		return
	}
	b.mu.Lock()
	if b.closed {
		b.mu.Unlock()
		return
	}
	sink := b.beginCloseLocked(reason)
	b.mu.Unlock()
	b.finishClose(sink, reason)
}

// beginCloseLocked 在注册表发布替代项前禁止旧 broker 再接管连接。
func (b *codexGatewayBroker) beginCloseLocked(reason string) *codexGatewaySink {
	b.closed = true
	for _, release := range b.subscriptionReleases {
		close(release.done)
	}
	b.subscriptionReleases = nil
	b.closeReason = reason
	sink := b.sink
	b.sink = nil
	b.activeSinkGen.Store(0)
	b.pending = map[string][]byte{}
	b.pendingOrder = nil
	b.pendingBytes = 0
	b.pendingDelivered = map[string]*codexGatewaySink{}
	// 先撤销会话句柄，再允许注册表释放这个会话名。这里只同步更新句柄状态，
	// 发给设备的清理通知由推送服务异步投递。
	b.router.resolveApprovalNotifications("codex", b.key, "")
	return sink
}

func (b *codexGatewayBroker) finishClose(sink *codexGatewaySink, reason string) {
	if b.cancel != nil {
		b.cancel()
	}
	_ = b.upstream.Close()
	b.policy.close()
	b.router.forgetCodexGatewayBroker(b.key, b)
	sink.finish(reason)
}

// pumpUpstream 独占上游读端。客户端在线与否都要继续消费，否则上游会因为无人读取
// 而阻塞，审批请求也无从登记。
func (b *codexGatewayBroker) pumpUpstream(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			b.close("context_done")
			return
		default:
		}
		messageType, payload, err := b.upstream.ReadMessage()
		if err != nil {
			b.close(gatewayCloseReason("upstream_read", err))
			return
		}
		if b.handleUpstreamFrame(messageType, payload) {
			return
		}
	}
}

func (b *codexGatewayBroker) handleUpstreamFrame(messageType int, payload []byte) bool {
	decodeStart := time.Now()
	inbound := decodeGatewayUpstreamFrame(payload)
	decodeDuration := time.Since(decodeStart)
	if b.consumeSubscriptionReleaseResponse(inbound.rpc) {
		return false
	}
	// 回执可能超过客户端等待时间。先处理上游回执，再由 policy 决定是否下发。
	queueRejected := b.observeQueuedReply(messageType, inbound.rpc)
	turnSettled := b.observeTurnReply(messageType, inbound.rpc)
	policyStart := time.Now()
	decision := b.policy.observeDecodedUpstreamFrame(messageType, inbound)
	if queueRejected || turnSettled {
		// 即使客户端已离开或回执被下行策略丢弃，也要重新核对退订。
		go b.releaseIdleThreadSubscriptions()
	}
	policyDuration := time.Since(policyStart)
	if messageType == websocket.TextMessage {
		policyDuration += decodeDuration
	}
	pinGrace := time.Duration(0)
	defer func() {
		if decision.releasePins != nil {
			decision.releasePins(pinGrace)
		}
	}()

	if decision.policyErr != nil {
		policyErr := decision.policyErr
		if policyErr.resetConnection {
			b.close("ambiguous_server_request")
			return true
		}
		targetGen := decision.targetSinkGen
		if targetGen == 0 {
			targetGen = policyErr.targetSinkGen
		}
		if policyErr.target == "client" {
			b.mu.Lock()
			sink := b.sink
			matched := sink != nil && (targetGen == 0 || sink.gen == targetGen)
			b.mu.Unlock()
			if !matched {
				return false
			}
			sink.monitorOrNil().recordPolicyError("upstream_to_client", b.policy.runtimeID, payload, policyErr, policyDuration)
			if policyErr.historyResponseBlocked {
				sink.monitorOrNil().recordHistoryResponseBlocked(len(payload), payload)
			}
			if !writeGatewayPolicyError(sink.conn, sink.writeMu, policyErr) {
				sink.finish("client_policy_error_write_failed")
			}
			return false
		}
		sink := b.currentSink()
		sink.monitorOrNil().recordPolicyError("upstream_to_client", b.policy.runtimeID, payload, policyErr, policyDuration)
		if policyErr.historyResponseBlocked {
			sink.monitorOrNil().recordHistoryResponseBlocked(len(payload), payload)
		}
		if !writeGatewayPolicyError(b.upstream, &b.upstreamWriteMu, policyErr) {
			b.close("upstream_policy_error_write_failed")
			return true
		}
		return false
	}
	if !decision.forward {
		sink := b.currentSink()
		sink.monitorOrNil().recordDropped("upstream_to_client", len(payload), policyDuration)
		return false
	}
	forwarded := b.rewriteInitializeResponse(inbound.forPayload(decision.forwardPayload))
	b.observeLifecycleFrame(messageType, forwarded)
	b.closeIfFinished()
	pendingKey := serverRequestFrameKey(forwarded.rpc)
	// 接管途中（旧 sink 已断开、新 sink 未发布）读到的帧会写给旧 sink 并失败，与离线
	// 期间一样丢弃：新连接的请求要等接管完成才会发出，会话内容由重连后的权威历史
	// 补齐，待审批帧则由 attach 重放。这里不能等接管落定：旧 handler 可能握着
	// clientFrameMu 等一个只有泵送才能读到的退订 ACK。
	b.mu.Lock()
	sink := b.sink
	if sink == nil || (decision.targetSinkGen != 0 && sink.gen != decision.targetSinkGen) {
		b.mu.Unlock()
		// 离线期间或已换代 sink 只保留审批帧；旧 sink 的 thread/list 响应绝不投递给新 sink。
		return false
	}
	if pendingKey != "" {
		if b.pendingDelivered[pendingKey] == sink {
			b.mu.Unlock()
			return false
		}
		// 写之前登记：接管若发生在写入期间，新 sink 由 attach 重放这条审批，
		// 不会漏；旧 sink 的这次写入失败也不影响新 sink 的登记。
		b.pendingDelivered[pendingKey] = sink
	}
	b.mu.Unlock()
	// 不持有 b.mu 写客户端。切网后旧连接收不到 FIN，大帧写入最长要等 75 秒；
	// 持锁写会让同名会话的新连接卡在 attach 上，连 initialize 都得不到应答。
	forwardPayload, finishArtifacts := b.policy.prepareHTMLDelivery(sink.conn, sink.gen, forwarded.payload, decision.artifactHistory)
	writeStart := time.Now()
	if err := writeWebSocketFrame(sink.conn, sink.writeMu, messageType, forwardPayload); err != nil {
		if finishArtifacts != nil {
			finishArtifacts(false)
		}
		// 客户端写失败只摘掉 sink：上游 turn 仍在跑，broker 必须活着接住后续审批。
		sink.finish(gatewayCloseReason("client_write", err))
		return false
	}
	if finishArtifacts != nil {
		finishArtifacts(b.activeSinkGen.Load() == sink.gen)
	}
	pinGrace = appServerHistoryMediaReadGrace
	sink.monitor.recordUpstreamForward(len(payload), forwarded, forwardPayload, policyDuration, time.Since(writeStart))
	return false
}

func (b *codexGatewayBroker) pingUpstream(ctx context.Context) {
	ticker := time.NewTicker(appServerGatewayPingPeriod)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if err := writeWebSocketControl(b.upstream, &b.upstreamWriteMu, websocket.PingMessage, nil, appServerGatewayWriteWindow); err != nil {
				b.close(gatewayCloseReason("upstream_ping_write", err))
				return
			}
		}
	}
}

// 终态归并在 policy 内完成，之后才能释放已离线的最后一条订阅。
func (b *codexGatewayBroker) closeIfFinished() {
	if b.router == nil || b.router.cfg.AppServer.ApprovalBroker != nil {
		return
	}
	b.mu.Lock()
	if !b.evictableLocked() {
		b.mu.Unlock()
		return
	}
	const reason = "broker_task_finished"
	sink := b.beginCloseLocked(reason)
	b.mu.Unlock()
	b.finishClose(sink, reason)
}

// sweep 是有界性的兜底：客户端可能永远不再回来，被系统挂起的会话不能无限期
// 占住上游连接。
func (b *codexGatewayBroker) sweep(ctx context.Context) {
	ticker := time.NewTicker(codexGatewayBrokerSweepInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case now := <-ticker.C:
			b.releaseIdleThreadSubscriptions()
			b.mu.Lock()
			reason := b.sweepCloseReasonLocked(now)
			if reason != "" {
				sink := b.beginCloseLocked(reason)
				b.mu.Unlock()
				b.finishClose(sink, reason)
				return
			}
			b.mu.Unlock()
		}
	}
}

func (b *codexGatewayBroker) sweepCloseReasonLocked(now time.Time) string {
	if !b.detachedLocked() {
		return ""
	}
	if !b.detachedAt.IsZero() && now.Sub(b.detachedAt) > codexGatewayBrokerDetachTTL {
		return "broker_detach_ttl"
	}
	b.prunePendingLocked()
	if !b.hasWorkLocked() {
		return "broker_idle_expired"
	}
	if !b.canObserveOffline() {
		return "broker_no_recipients"
	}
	return ""
}

// observeLifecycleFrame 记录重放所需的最小状态：待审批请求原帧与活跃 turn。
func (b *codexGatewayBroker) observeLifecycleFrame(messageType int, forwarded decodedGatewayFrame) {
	frame := forwarded.rpc
	if messageType != websocket.TextMessage || frame == nil {
		return
	}
	method := strings.TrimSpace(frame.Method)
	b.observeQueuedTurn(frame)
	// 收尾独立于上游 reader。新页面等待退订 ACK 时，reader 仍须能消费该 ACK。
	if method == "turn/completed" || method == "thread/closed" || method == "error" || method == "serverRequest/resolved" {
		defer func() { go b.releaseIdleThreadSubscriptions() }()
	}
	if method != "" && frame.ID != nil {
		created := b.rememberServerRequestFrame(frame.ID, forwarded.payload)
		if created {
			// 只在客户端确实离线时提醒。App 在前台时审批卡片本来就会实时出现，
			// 再推一条只是重复打扰。
			b.notifyPendingApprovalIfDetached(*frame)
		}
		return
	}
	// 增量通知不改变活跃回合，避免为了无用的 scope 解码整段正文。
	switch method {
	case "turn/started":
		threadID, turnID, _ := appServerGatewayServerRequestScope(frame.Params)
		if threadID != "" {
			b.mu.Lock()
			if !b.closed {
				b.observeTurnEventLocked(threadID, turnID, false)
				b.activateTurnLocked(threadID, turnID)
			}
			b.mu.Unlock()
		}
	case "turn/completed", "thread/closed", "error":
		if gatewayErrorWillRetry(frame) || (method == "error" && b.router != nil && b.router.codexNotifications != nil) {
			return
		}
		threadID, turnID, _ := appServerGatewayServerRequestScope(frame.Params)
		b.mu.Lock()
		if b.closed {
			b.mu.Unlock()
			return
		}
		if method == "thread/closed" {
			turnID = ""
		}
		b.observeTurnEventLocked(threadID, turnID, true)
		b.retireActiveTurnsLocked(threadID, turnID)
		pruned := b.prunePendingLocked()
		// 单一回合结束后，新回合的审批仍可能在等待。
		if b.threadHasActiveTurnLocked(threadID) || b.hasPendingForThreadLocked(threadID) {
			for _, requestID := range pruned {
				b.router.resolveApprovalNotifications("codex", b.key, requestID)
			}
		} else {
			b.router.resolveApprovalNotificationsForThread("codex", b.key, threadID)
		}
		b.mu.Unlock()
	case "serverRequest/resolved":
		b.mu.Lock()
		if b.closed {
			b.mu.Unlock()
			return
		}
		b.prunePendingLocked()
		// 审批已被处理：只作废这一条对应的句柄，撤下其它设备上的旧通知。
		for _, requestID := range resolvedServerRequestIDs(frame.Params) {
			b.router.resolveApprovalNotifications("codex", b.key, requestID)
		}
		b.mu.Unlock()
	}
}

// trackClientFrameForward 在 turn/start 写入上游前登记启动占位。客户端断线与
// 上游首个 turn/started 的先后顺序不再影响 broker 是否继续泵上游。
func (b *codexGatewayBroker) trackClientFrameForward(messageType int, payload []byte) (func(), *appServerGatewayPolicyError) {
	if b == nil || messageType != websocket.TextMessage {
		return nil, nil
	}
	var frame appServerGatewayFrame
	if json.Unmarshal(payload, &frame) != nil {
		return nil, nil
	}
	method := strings.TrimSpace(frame.Method)
	if method == "thread/resume" {
		threadID, _, _ := appServerGatewayServerRequestScope(frame.Params)
		b.mu.Lock()
		delete(b.deferredUnsubscribes, threadID)
		b.mu.Unlock()
	}
	if method == "thread/queue/add" {
		return b.trackQueuedTurn(&frame)
	}
	if method == "initialized" {
		b.mu.Lock()
		if b.initializeRequestID == "" {
			b.mu.Unlock()
			return nil, nil
		}
		previous := b.initializedForwarded
		b.initializedForwarded = true
		b.mu.Unlock()
		return func() {
			b.mu.Lock()
			b.initializedForwarded = previous
			b.mu.Unlock()
		}, nil
	}
	if method == "turn/start" || method == "thread/resume" || method == "thread/queue/start" {
		return b.trackTurnRequest(&frame, method)
	}
	return nil, nil
}

// 返回 true 表示这是一条新的待审批请求，值得提醒用户。
func (b *codexGatewayBroker) rememberServerRequestFrame(id *json.RawMessage, payload []byte) bool {
	key := gatewayRequestIDKey(id)
	// configureGatewayReadConn 已经用同一上限约束上游。这里再次检查，避免直接
	// 调用或未来改动绕过有界缓存。
	if key == "" || int64(len(payload)) > appServerGatewayReadLimit {
		return false
	}
	frame := make([]byte, len(payload))
	copy(frame, payload)
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.closed {
		return false
	}
	previous, exists := b.pending[key]
	previousBytes := int64(len(previous))
	for b.pendingBytes-previousBytes+int64(len(frame)) > appServerGatewayReadLimit {
		oldestIndex := 0
		if exists && len(b.pendingOrder) > 0 && b.pendingOrder[0] == key {
			oldestIndex = 1
		}
		if oldestIndex >= len(b.pendingOrder) {
			// payload 自身不超过上限；只有损坏的内部计数才可能走到这里。
			return false
		}
		oldest := b.pendingOrder[oldestIndex]
		b.pendingOrder = append(b.pendingOrder[:oldestIndex], b.pendingOrder[oldestIndex+1:]...)
		b.removePendingLocked(oldest)
	}
	if !exists {
		if len(b.pendingOrder) >= codexGatewayBrokerReplayMax {
			// 丢最旧的一条而不是拒绝新的：最近的审批请求才是用户要处理的那条。
			oldest := b.pendingOrder[0]
			b.pendingOrder = b.pendingOrder[1:]
			b.removePendingLocked(oldest)
		}
		b.pendingOrder = append(b.pendingOrder, key)
	}
	b.pending[key] = frame
	b.pendingBytes += int64(len(frame)) - previousBytes
	return !exists
}

// removePendingLocked 统一维护 map 与字节计数。调用方负责从 pendingOrder 移除 key。
func (b *codexGatewayBroker) removePendingLocked(key string) {
	if frame, ok := b.pending[key]; ok {
		b.pendingBytes -= int64(len(frame))
		if b.pendingBytes < 0 {
			b.pendingBytes = 0
		}
	}
	delete(b.pending, key)
	delete(b.pendingDelivered, key)
}

func serverRequestFrameKey(frame *appServerGatewayFrame) string {
	if frame == nil || frame.ID == nil || strings.TrimSpace(frame.Method) == "" {
		return ""
	}
	return gatewayRequestIDKey(frame.ID)
}

// prunePendingLocked 以 policy 的待处理表为准，丢掉已经被上游解决或过期的帧。
func (b *codexGatewayBroker) prunePendingLocked() []string {
	var removed []string
	kept := b.pendingOrder[:0]
	for _, key := range b.pendingOrder {
		id := json.RawMessage(key)
		if _, stillPending := b.policy.pendingServerRequest(&id); !stillPending {
			b.removePendingLocked(key)
			removed = append(removed, key)
			continue
		}
		kept = append(kept, key)
	}
	b.pendingOrder = kept
	return removed
}

func newCodexGatewaySink(conn *websocket.Conn, writeMu *sync.Mutex, monitor *relayGatewayConnMonitor) *codexGatewaySink {
	return &codexGatewaySink{
		conn:    conn,
		writeMu: writeMu,
		monitor: monitor,
		done:    make(chan string, 1),
	}
}

// serveAttachedCodexGatewayBroker 复用同名会话仍存活的上游连接。命中时完全跳过
// 拨号：iOS 重连后拿回的是同一条 app-server 连接，未应答的审批请求 id 依然有效。
func (r *Router) serveAttachedCodexGatewayBroker(req *http.Request, client *websocket.Conn, key string) bool {
	r.codexBrokerMu.Lock()
	broker := r.codexBrokers[key]
	r.codexBrokerMu.Unlock()
	if broker == nil {
		return false
	}
	var clientWriteMu sync.Mutex
	monitor := r.monitor.startGatewayConnection(requestRemoteHost(req), req.Host, "codex:broker", 0)
	sink := newCodexGatewaySink(client, &clientWriteMu, monitor)
	if !broker.attach(sink) {
		r.forgetCodexGatewayBroker(key, broker)
		monitor.finish("broker_attach_failed")
		return false
	}
	configureGatewayReadConn(client)
	defer r.trackConnectedClient(req, appServerRuntimeCodexID)()
	log.Printf("codex gateway broker reattached pending=%d", broker.pendingCount())
	r.runCodexGatewayBrokerClient(req.Context(), broker, client, &clientWriteMu, sink, monitor)
	return true
}

// serveNewCodexGatewayBroker 把刚拨通的上游连接托管给 broker。托管失败（例如已达
// 上限且全部在线）时返回 false，调用方退回原有一对一代理。
func (r *Router) serveNewCodexGatewayBroker(
	req *http.Request,
	client *websocket.Conn,
	upstream *websocket.Conn,
	monitor *relayGatewayConnMonitor,
	key string,
) bool {
	var clientWriteMu sync.Mutex
	sink := newCodexGatewaySink(client, &clientWriteMu, monitor)
	policy := newAppServerGatewayPolicy(r, "codex")
	configureGatewayReadConn(client)
	configureGatewayReadConn(upstream)
	broker := r.registerCodexGatewayBroker(req.Context(), key, upstream, policy, sink)
	if broker == nil {
		r.codexNotifications.note("broker_capacity")
		policy.close()
		return false
	}
	r.runCodexGatewayBrokerClient(req.Context(), broker, client, &clientWriteMu, sink, monitor)
	return true
}

// runCodexGatewayBrokerClient 只负责这次客户端连接的生命周期。上游读循环归 broker，
// 因此客户端断开不再关闭上游，只是摘掉 sink。
func (r *Router) runCodexGatewayBrokerClient(
	ctx context.Context,
	broker *codexGatewayBroker,
	client *websocket.Conn,
	clientWriteMu *sync.Mutex,
	sink *codexGatewaySink,
	monitor *relayGatewayConnMonitor,
) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	go func() {
		sink.finish(r.copyClientFramesToAppServerForSink(ctx, client, broker.upstream, clientWriteMu, &broker.upstreamWriteMu, broker.policy, monitor, &broker.clientFrameMu, func() bool {
			return broker.acceptsClientFrame(sink)
		}, broker.interceptClientFrame, broker.trackClientFrameForward, sink.gen))
	}()
	go func() {
		sink.finish(pingGatewayConnection(ctx, client, clientWriteMu, "client_ping_write"))
	}()

	reason := <-sink.done
	cancel()
	_ = client.Close()
	if reason == appServerGatewayTrackingExhaustedReason {
		// policy 跨重连复用；只摘 sink 会让下一次重连继续卡在同一批超时登记上。
		// 关闭上游后旧响应不可能再到达，iOS 重连时拿到新的上游连接和空登记。
		broker.close(reason)
	} else {
		broker.detach(sink)
	}
	monitor.finish(reason)
}

// Explicit RPC identity wins over the display alias used by legacy notifications.
func resolvedServerRequestIDs(params json.RawMessage) []string {
	if keys := gatewayResolutionRequestKeys(params); len(keys) > 0 {
		return keys
	}
	var body struct {
		ApprovalID json.RawMessage `json:"approvalId"`
	}
	if json.Unmarshal(params, &body) == nil {
		if key := gatewayRequestIDKey(rawMessagePointer(body.ApprovalID)); key != "" {
			return []string{key}
		}
	}
	return nil
}
