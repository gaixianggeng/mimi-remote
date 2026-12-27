package httpapi

import (
	"bytes"
	"context"
	"encoding/json"
	"sync"
	"time"

	"github.com/gorilla/websocket"
)

func (r *Router) proxyAppServerGateway(ctx context.Context, client *websocket.Conn, upstream *websocket.Conn, monitor *relayGatewayConnMonitor) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	done := make(chan string, 5)
	var clientWriteMu sync.Mutex
	var upstreamWriteMu sync.Mutex
	configureGatewayReadConn(client)
	configureGatewayReadConn(upstream)
	policy := newAppServerGatewayPolicy(r, "codex")
	if r != nil && r.codexWriterLocks != nil {
		policy.attachCodexExternalWatcher(ctx, r.codexWriterLocks, func(payload []byte) {
			if ctx.Err() != nil {
				return
			}
			_ = writeWebSocketFrame(client, &clientWriteMu, websocket.TextMessage, payload)
		})
	}
	defer policy.close()

	go func() {
		done <- r.copyClientFramesToAppServer(ctx, client, upstream, &clientWriteMu, &upstreamWriteMu, policy, monitor, nil, nil, nil, nil)
	}()
	go func() {
		done <- copyWebSocketFrames(ctx, upstream, client, &upstreamWriteMu, &clientWriteMu, policy, monitor)
	}()
	// 两端各自保活，避免 client 与 upstream 的慢速大帧锁等待在同一个 ping loop 中串联。
	go func() {
		done <- pingGatewayConnection(ctx, client, &clientWriteMu, "client_ping_write")
	}()
	go func() {
		done <- pingGatewayConnection(ctx, upstream, &upstreamWriteMu, "upstream_ping_write")
	}()
	reason := <-done
	cancel()
	_ = client.Close()
	_ = upstream.Close()
	monitor.finish(reason)
}

// newAppServerGatewayPolicy 初始化一次连接（或一个 broker 会话）的全部策略状态。
// broker 与一对一代理必须共用同一套初始化，否则两条路径的裁剪规则会悄悄分叉。
func newAppServerGatewayPolicy(r *Router, runtimeID string) *appServerGatewayPolicy {
	var evictionEpoch uint64
	if r != nil {
		r.gatewayThreadsMu.Lock()
		evictionEpoch = r.gatewayRestrictionEvictionEpoch
		r.gatewayThreadsMu.Unlock()
	}
	return &appServerGatewayPolicy{
		router:                   r,
		runtimeID:                runtimeID,
		restrictionEvictionEpoch: evictionEpoch,
		pendingThreads:           map[string]appServerGatewayPendingThreadRequest{},
		pendingClientRequests:    map[string]appServerGatewayPendingClientRequest{},
		pendingServerRequests:    map[string]appServerGatewayPendingServerRequest{},
		activeServerTurns:        map[string]struct{}{},
		pendingHistory:           map[string]appServerGatewayPendingHistoryRequest{},
		historyBudgets:           map[string]appServerGatewayHistoryBudget{},
		allowedThreads:           map[string]appServerGatewayAllowedThread{},
	}
}

func configureGatewayReadConn(conn *websocket.Conn) {
	conn.SetReadLimit(appServerGatewayReadLimit)
	_ = conn.SetReadDeadline(time.Now().Add(appServerGatewayPongWait))
	conn.SetPongHandler(func(string) error {
		return conn.SetReadDeadline(time.Now().Add(appServerGatewayPongWait))
	})
}

func pingGatewayConnection(ctx context.Context, conn *websocket.Conn, writeMu *sync.Mutex, failureStage string) string {
	ticker := time.NewTicker(appServerGatewayPingPeriod)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return "context_done"
		case <-ticker.C:
			if err := writeWebSocketControl(conn, writeMu, websocket.PingMessage, nil, appServerGatewayWriteWindow); err != nil {
				return gatewayCloseReason(failureStage, err)
			}
		}
	}
}

// clientFrameInterceptor 让 broker 在帧到达上游之前把它接下来。
//
// 它存在的唯一原因是握手状态：broker 复用同一条上游连接，而 JSON-RPC 握手是
// 有状态的——客户端每次重连都会重发 initialize，上游那条连接却早已握过手，
// 会回 "already initialized"，客户端据此判定致命错误并重连，形成风暴。
//
// 返回 handled=true 表示这一帧不再转发；response 非空时直接回给客户端。
type clientFrameInterceptor func(payload []byte) (handled bool, response []byte)

// clientFrameForwardTracker 在帧写入前登记 broker 必须保留的生命周期状态。
// 返回的 rollback 只在上游写入失败时调用。登记失败时由调用方撤销在途请求。
type clientFrameForwardTracker func(messageType int, payload []byte) (rollback func(), policyErr *appServerGatewayPolicyError)

// clientFrameAuthorizer 在策略校验前确认当前连接仍有上游写权限。broker 用同一把
// frameMu 串行化接管与整帧处理，避免旧连接先消费审批状态、随后才发现自己已被替换。
type clientFrameAuthorizer func() bool

func (r *Router) copyClientFramesToAppServer(ctx context.Context, client *websocket.Conn, upstream *websocket.Conn, clientWriteMu *sync.Mutex, upstreamWriteMu *sync.Mutex, policy *appServerGatewayPolicy, monitor *relayGatewayConnMonitor, frameMu *sync.Mutex, authorize clientFrameAuthorizer, intercept clientFrameInterceptor, trackForward clientFrameForwardTracker) string {
	return r.copyClientFramesToAppServerForSink(ctx, client, upstream, clientWriteMu, upstreamWriteMu, policy, monitor, frameMu, authorize, intercept, trackForward, 0)
}

func (r *Router) copyClientFramesToAppServerForSink(ctx context.Context, client *websocket.Conn, upstream *websocket.Conn, clientWriteMu *sync.Mutex, upstreamWriteMu *sync.Mutex, policy *appServerGatewayPolicy, monitor *relayGatewayConnMonitor, frameMu *sync.Mutex, authorize clientFrameAuthorizer, intercept clientFrameInterceptor, trackForward clientFrameForwardTracker, clientSinkGen uint64) string {
	for {
		messageType, payload, err := client.ReadMessage()
		if err != nil {
			return gatewayCloseReason("client_read", err)
		}
		if frameMu != nil {
			frameMu.Lock()
		}
		reason, stop := r.processClientFrameToAppServerForSink(ctx, client, upstream, clientWriteMu, upstreamWriteMu, policy, monitor, authorize, intercept, trackForward, messageType, payload, clientSinkGen)
		if frameMu != nil {
			frameMu.Unlock()
		}
		if stop {
			return reason
		}
	}
}

func (r *Router) processClientFrameToAppServer(ctx context.Context, client *websocket.Conn, upstream *websocket.Conn, clientWriteMu *sync.Mutex, upstreamWriteMu *sync.Mutex, policy *appServerGatewayPolicy, monitor *relayGatewayConnMonitor, authorize clientFrameAuthorizer, intercept clientFrameInterceptor, trackForward clientFrameForwardTracker, messageType int, payload []byte) (string, bool) {
	return r.processClientFrameToAppServerForSink(ctx, client, upstream, clientWriteMu, upstreamWriteMu, policy, monitor, authorize, intercept, trackForward, messageType, payload, 0)
}

func (r *Router) processClientFrameToAppServerForSink(ctx context.Context, client *websocket.Conn, upstream *websocket.Conn, clientWriteMu *sync.Mutex, upstreamWriteMu *sync.Mutex, policy *appServerGatewayPolicy, monitor *relayGatewayConnMonitor, authorize clientFrameAuthorizer, intercept clientFrameInterceptor, trackForward clientFrameForwardTracker, messageType int, payload []byte, clientSinkGen uint64) (string, bool) {
	if authorize != nil && !authorize() {
		return "broker_sink_replaced", true
	}
	if intercept != nil && messageType == websocket.TextMessage {
		if handled, response := intercept(payload); handled {
			if len(response) > 0 {
				if err := writeWebSocketFrame(client, clientWriteMu, websocket.TextMessage, response); err != nil {
					return gatewayCloseReason("client_intercept_write", err), true
				}
			}
			return "", false
		}
	}
	policyStart := time.Now()
	forwardPayload, policyErr := policy.validateClientFrameForSink(ctx, messageType, payload, clientSinkGen)
	policyDuration := time.Since(policyStart)
	monitor.logSessionListStage(payload, "request_policy", policyDuration)
	var rollbackForward func()
	if policyErr == nil {
		if cachedPayload, ok := policy.cachedAccountTokenUsageResponse(payload, time.Now()); ok {
			writeStart := time.Now()
			if err := writeWebSocketFrame(client, clientWriteMu, websocket.TextMessage, cachedPayload); err != nil {
				return gatewayCloseReason("client_cache_write", err), true
			}
			monitor.recordForward("upstream_to_client", len(cachedPayload), len(cachedPayload), policyDuration, time.Since(writeStart), cachedPayload)
			return "", false
		}
		if trackForward != nil {
			// 先登记再写上游，极快的回执或事件才能找到所属提交。
			rollbackForward, policyErr = trackForward(messageType, forwardPayload)
			if policyErr != nil {
				policy.consumePendingClientRequest(policyErr.id)
			}
		}
	}
	if policyErr != nil {
		monitor.recordPolicyError("client_to_upstream", policy.runtimeID, payload, policyErr, policyDuration)
		if policyErr.historyBudgetRejected {
			monitor.recordHistoryBudgetRejected()
		}
		// 被策略拒绝的请求只回 JSON-RPC 错误，避免发送给上游。
		if !writeGatewayPolicyError(client, clientWriteMu, policyErr) {
			return "client_policy_error_write_failed", true
		}
		if policyErr.resetConnection {
			return appServerGatewayTrackingExhaustedReason, true
		}
		return "", false
	}
	requestID := monitor.beginRPCRequest(forwardPayload, len(forwardPayload))
	writeStart := time.Now()
	if err := writeWebSocketFrame(upstream, upstreamWriteMu, messageType, forwardPayload); err != nil {
		if rollbackForward != nil {
			rollbackForward()
		}
		monitor.cancelRPCRequest(requestID)
		return gatewayCloseReason("upstream_write", err), true
	}
	writeDuration := time.Since(writeStart)
	monitor.recordForward("client_to_upstream", len(payload), len(forwardPayload), policyDuration, writeDuration, forwardPayload)
	monitor.logSessionListStage(forwardPayload, "upstream_written", writeDuration)
	r.scheduleAutoThreadTitleFromMessage(forwardPayload, policy, autoThreadTitleClientNotifier(client, clientWriteMu))
	return "", false
}

// 上游原帧只读。策略、broker 和诊断共用信封，解码失败不能使用部分填充的字段。
type decodedGatewayFrame struct {
	payload           []byte
	rpc               *appServerGatewayFrame
	exactResponseKeys bool
}

func decodeGatewayUpstreamFrame(payload []byte) decodedGatewayFrame {
	// 大历史页的 result 通常占整帧绝大部分。先按精确键名解码，供响应认领复用。
	if len(payload) > appServerHistoryInlinePageBytes {
		// 只用开头的字段提示选择解码方式，避免把工具通知正文中的 result 当作大响应。
		header := payload[:512]
		if bytes.Contains(header, []byte(`"result"`)) && !bytes.Contains(header, []byte(`"method"`)) {
			if rpc := decodeGatewayResponse(payload); rpc != nil {
				return decodedGatewayFrame{payload: payload, rpc: rpc, exactResponseKeys: true}
			}
		}
	}
	return decodeGatewayFrame(payload)
}

func decodeGatewayFrame(payload []byte) decodedGatewayFrame {
	var rpc appServerGatewayFrame
	if json.Unmarshal(payload, &rpc) != nil {
		return decodedGatewayFrame{payload: payload}
	}
	return decodedGatewayFrame{payload: payload, rpc: &rpc}
}

// 只接受标准响应的字段。混合大小写、method 以及扩展字段交回原结构体处理，
// 保留 encoding/json 对别名、重复键和错误类型的处理。RawMessage 保留显式 null。
func decodeGatewayResponse(payload []byte) *appServerGatewayFrame {
	var fields map[string]json.RawMessage
	if json.Unmarshal(payload, &fields) != nil {
		return nil
	}
	for key := range fields {
		switch key {
		case "jsonrpc", "id", "result", "error", claudeBridgeSeqField:
		default:
			return nil
		}
	}
	id := rawMessagePointer(fields["id"])
	if id == nil || fields["result"] == nil {
		return nil
	}
	return &appServerGatewayFrame{ID: id, Result: fields["result"], Error: fields["error"]}
}

// 策略裁剪、握手换 ID 和展示投影都会返回新切片，即使长度未变也要按实际下发内容判断。
func (f decodedGatewayFrame) forPayload(payload []byte) decodedGatewayFrame {
	if len(payload) == len(f.payload) && (len(payload) == 0 || &payload[0] == &f.payload[0]) {
		return f
	}
	return decodeGatewayFrame(payload)
}

func copyWebSocketFrames(ctx context.Context, from *websocket.Conn, to *websocket.Conn, fromWriteMu *sync.Mutex, toWriteMu *sync.Mutex, policy *appServerGatewayPolicy, monitor *relayGatewayConnMonitor) string {
	for {
		select {
		case <-ctx.Done():
			return "context_done"
		default:
		}
		messageType, payload, err := from.ReadMessage()
		if err != nil {
			return gatewayCloseReason("upstream_read", err)
		}
		decodeStart := time.Now()
		inbound := decodeGatewayUpstreamFrame(payload)
		decodeDuration := time.Since(decodeStart)
		meta := inbound.relayMeta()
		monitor.logSessionListStageMeta(meta, len(payload), "upstream_received", 0)
		policyStart := time.Now()
		decision := policy.observeDecodedUpstreamFrame(messageType, inbound)
		policyDuration := time.Since(policyStart)
		if messageType == websocket.TextMessage {
			// 原策略耗时包含信封解码，但不包含 upstream_received 日志。
			policyDuration += decodeDuration
		}
		monitor.logSessionListStageMeta(meta, len(payload), "response_policy", policyDuration)
		if decision.policyErr != nil {
			if decision.releasePins != nil {
				decision.releasePins(0)
			}
			policyErr := decision.policyErr
			if policyErr.resetConnection {
				return "ambiguous_server_request"
			}
			monitor.recordPolicyError("upstream_to_client", policy.runtimeID, payload, policyErr, policyDuration)
			if policyErr.historyResponseBlocked {
				monitor.recordHistoryResponseBlocked(len(payload), payload)
			}
			if policyErr.target == "client" {
				if !writeGatewayPolicyError(to, toWriteMu, policyErr) {
					return "client_policy_error_write_failed"
				}
			} else if !writeGatewayPolicyError(from, fromWriteMu, policyErr) {
				return "upstream_policy_error_write_failed"
			}
			continue
		}
		if !decision.forward {
			if decision.releasePins != nil {
				decision.releasePins(0)
			}
			monitor.recordDropped("upstream_to_client", len(payload), policyDuration)
			continue
		}
		frame, finishArtifacts := policy.prepareHTMLDelivery(to, 0, decision.forwardPayload, decision.artifactHistory)
		writeStart := time.Now()
		err = writeWebSocketFrame(to, toWriteMu, messageType, frame)
		if finishArtifacts != nil {
			finishArtifacts(err == nil && ctx.Err() == nil)
		}
		if err != nil {
			if decision.releasePins != nil {
				decision.releasePins(0)
			}
			return gatewayCloseReason("client_write", err)
		}
		if decision.releasePins != nil {
			decision.releasePins(appServerHistoryMediaReadGrace)
		}
		writeDuration := time.Since(writeStart)
		monitor.logSessionListStageMeta(meta, len(payload), "client_written", writeDuration)
		monitor.recordUpstreamForward(len(payload), inbound, frame, policyDuration, writeDuration)
	}
}

func writeWebSocketFrame(conn *websocket.Conn, mu *sync.Mutex, messageType int, payload []byte) error {
	if mu != nil {
		mu.Lock()
		defer mu.Unlock()
	}
	_ = conn.SetWriteDeadline(time.Now().Add(appServerGatewayFrameWriteWindow(len(payload))))
	return conn.WriteMessage(messageType, payload)
}

func appServerGatewayFrameWriteWindow(payloadBytes int) time.Duration {
	if payloadBytes <= appServerGatewayLargeFrameThreshold {
		return appServerGatewayWriteWindow
	}

	// 向上取整，确保不足一秒的尾部数据也拥有完整的一秒写入余量。
	remainingBytes := payloadBytes - appServerGatewayLargeFrameThreshold
	extraSeconds := (remainingBytes + appServerGatewayLargeFrameBytesPerSecond - 1) /
		appServerGatewayLargeFrameBytesPerSecond
	maxExtraSeconds := int((appServerGatewayLargeFrameMaxWriteWindow - appServerGatewayWriteWindow) / time.Second)
	if extraSeconds >= maxExtraSeconds {
		return appServerGatewayLargeFrameMaxWriteWindow
	}
	return appServerGatewayWriteWindow + time.Duration(extraSeconds)*time.Second
}

func writeWebSocketControl(conn *websocket.Conn, mu *sync.Mutex, messageType int, payload []byte, writeWindow time.Duration) error {
	if mu != nil {
		mu.Lock()
		defer mu.Unlock()
	}
	// 大帧可能长时间持有同一把写锁。deadline 必须在拿到锁后生成；若在等待锁前生成，
	// 取锁时它可能早已过期，健康连接会被 ping 误判失败并整页重传。
	return conn.WriteControl(messageType, payload, time.Now().Add(writeWindow))
}
