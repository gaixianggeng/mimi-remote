package httpapi

import (
	"bytes"
	"encoding/json"
	"strings"

	"github.com/gaixianggeng/mimi-remote/internal/codexhistory"
)

// gatewayWriterHeldElsewhereField 是网关附加在 Codex 会话上的展示字段：共享 App Server 没有
// 加载这条会话，但它的 writer 锁被电脑上另一个 Codex 进程（通常是普通 Desktop “This Mac”）
// 持有。它只说明占用，不代表正在运行，也不参与授权；能否写入仍以 thread/resume 的结果为准。
const gatewayWriterHeldElsewhereField = "writerHeldElsewhere"
const gatewayDesktopSettingsField = "mimiLastDesktopSettings"

type gatewayWriterLockInspector interface {
	HeldThreads(threadIDs []string) (held map[string]struct{}, known bool)
}

type appServerGatewayWriterHolderThread struct {
	ID     string          `json:"id"`
	Status json.RawMessage `json:"status"`
}

// gatewayThreadStatusIsNotLoaded 兼容对象和字符串两种 status 形态。
func gatewayThreadStatusIsNotLoaded(raw json.RawMessage) bool {
	var object struct {
		Type string `json:"type"`
	}
	if json.Unmarshal(raw, &object) == nil && object.Type != "" {
		return object.Type == "notLoaded"
	}
	var text string
	return json.Unmarshal(raw, &text) == nil && text == "notLoaded"
}

type gatewayWriterHoldersSnapshot struct {
	appServerOnly bool
	enabled       bool
	held          map[string]struct{}
	known         bool
}

// probeWriterHolders 在阶段 A 锁外只读探测候选 notLoaded 会话的 writer 锁状态，
// 避免阶段 B 持锁或提交后才读取磁盘目录并改变响应字节数。
func (p *appServerGatewayPolicy) probeWriterHolders(notLoadedIDs []string, appServerOnly bool) gatewayWriterHoldersSnapshot {
	if appServerOnly {
		return gatewayWriterHoldersSnapshot{appServerOnly: true}
	}
	if p == nil || p.router == nil || p.router.codexWriterLocks == nil || p.runtimeID != "codex" {
		return gatewayWriterHoldersSnapshot{}
	}
	held, known := p.router.codexWriterLocks.HeldThreads(notLoadedIDs)
	return gatewayWriterHoldersSnapshot{
		enabled: true,
		held:    held,
		known:   known,
	}
}

func clearGatewayDesktopAnnotations[T any](item map[string]T) {
	delete(item, gatewayWriterHeldElsewhereField)
	delete(item, gatewayDesktopSettingsField)
	delete(item, gatewayExternalActivityField)
	delete(item, gatewayTranscriptRevisionField)
	delete(item, gatewayTranscriptUpdatedAtField)
}

// applyWriterHolderAnnotationToMap 在纯内存中按预探测快照为单条响应对象写入 writerHeldElsewhere。
func applyWriterHolderAnnotationToMap(item map[string]any, threadID string, statusRaw json.RawMessage, snapshot gatewayWriterHoldersSnapshot) {
	if snapshot.appServerOnly {
		clearGatewayDesktopAnnotations(item)
		return
	}
	if !snapshot.enabled {
		return
	}
	clearGatewayDesktopAnnotations(item)
	threadID = strings.TrimSpace(threadID)
	if threadID == "" || !gatewayThreadStatusIsNotLoaded(statusRaw) {
		item[gatewayWriterHeldElsewhereField] = false
		return
	}
	if _, isHeld := snapshot.held[threadID]; isHeld {
		item[gatewayWriterHeldElsewhereField] = true
	} else if snapshot.known {
		item[gatewayWriterHeldElsewhereField] = false
	}
}

// annotateWriterHolders 给 Codex 的 thread/list 结果标注占用情况。只有共享 App Server 报告
// notLoaded 的会话才可能被别处持有：已加载的会话，锁就在共享实例自己手里。
// 无法确认的会话不带这个字段，由客户端沿用已知值，不能写成 false。
func (p *appServerGatewayPolicy) annotateWriterHolders(payload []byte) []byte {
	if p == nil || p.router == nil || p.router.codexWriterLocks == nil || p.runtimeID != "codex" {
		return payload
	}
	var response map[string]json.RawMessage
	if json.Unmarshal(payload, &response) != nil {
		return payload
	}
	var result map[string]json.RawMessage
	if raw := response["result"]; len(raw) == 0 || json.Unmarshal(raw, &result) != nil {
		return payload
	}
	var items []map[string]json.RawMessage
	if raw := result["data"]; len(raw) == 0 || bytes.Equal(bytes.TrimSpace(raw), []byte("null")) || json.Unmarshal(raw, &items) != nil {
		return payload
	}

	notLoaded := make(map[int]string, len(items))
	candidates := make([]string, 0, len(items))
	for index, item := range items {
		var thread appServerGatewayWriterHolderThread
		if id, ok := item["id"]; !ok || json.Unmarshal(id, &thread.ID) != nil {
			continue
		}
		thread.ID = strings.TrimSpace(thread.ID)
		if thread.ID == "" || !gatewayThreadStatusIsNotLoaded(item["status"]) {
			continue
		}
		notLoaded[index] = thread.ID
		candidates = append(candidates, thread.ID)
	}
	held, known := p.router.codexWriterLocks.HeldThreads(candidates)

	falseValue, trueValue := json.RawMessage("false"), json.RawMessage("true")
	for index, item := range items {
		// 上游不应带这个字段；先删掉，保证客户端看到的只可能来自这里。
		delete(item, gatewayWriterHeldElsewhereField)
		id, isCandidate := notLoaded[index]
		if !isCandidate {
			item[gatewayWriterHeldElsewhereField] = falseValue
			continue
		}
		if _, isHeld := held[id]; isHeld {
			item[gatewayWriterHeldElsewhereField] = trueValue
		} else if known {
			item[gatewayWriterHeldElsewhereField] = falseValue
		}
	}

	data, err := json.Marshal(items)
	if err != nil {
		return payload
	}
	result["data"] = data
	resultRaw, err := json.Marshal(result)
	if err != nil {
		return payload
	}
	response["result"] = resultRaw
	rewritten, err := json.Marshal(response)
	if err != nil {
		return payload
	}
	return rewritten
}

// observeCodexThreadReadWriterHolder 给 Codex 的 thread/read 响应补充 writerHeldElsewhere 与
// 初始外部活跃快照（externalActivity / transcriptRevision / transcriptUpdatedAt），并在确认
// 处于 notLoaded + writerHeldElsewhere 时登记 per-sink 外部活跃度监听；已加载会话则立停监听。
func (p *appServerGatewayPolicy) observeCodexThreadReadWriterHolder(payload []byte, fallbackThreadID string) []byte {
	if p == nil || p.router == nil || p.router.codexWriterLocks == nil || p.runtimeID != appServerRuntimeCodexID {
		return payload
	}
	var response map[string]json.RawMessage
	if json.Unmarshal(payload, &response) != nil {
		return payload
	}
	var result map[string]json.RawMessage
	if raw := response["result"]; len(raw) == 0 || json.Unmarshal(raw, &result) != nil {
		return payload
	}
	var thread map[string]json.RawMessage
	if raw := result["thread"]; len(raw) == 0 || bytes.Equal(bytes.TrimSpace(raw), []byte("null")) || json.Unmarshal(raw, &thread) != nil {
		return payload
	}

	var threadID string
	if rawID, ok := thread["id"]; ok {
		_ = json.Unmarshal(rawID, &threadID)
	}
	if strings.TrimSpace(threadID) == "" {
		if rawID, ok := thread["threadId"]; ok {
			_ = json.Unmarshal(rawID, &threadID)
		}
	}
	threadID = strings.TrimSpace(threadID)
	if threadID == "" {
		threadID = strings.TrimSpace(fallbackThreadID)
	}
	if threadID == "" {
		return payload
	}

	// 清除任何不可信的上游同名字段，保证 Codex 外部占用字段只由本网关生成。
	clearGatewayDesktopAnnotations(thread)

	watcher := p.codexWatcher()
	if !gatewayThreadStatusIsNotLoaded(thread["status"]) {
		thread[gatewayWriterHeldElsewhereField] = json.RawMessage("false")
		if watcher != nil {
			watcher.MarkLoaded(threadID)
		}
	} else {
		held, known := p.router.codexWriterLocks.HeldThreads([]string{threadID})
		if _, isHeld := held[threadID]; isHeld {
			thread[gatewayWriterHeldElsewhereField] = json.RawMessage("true")
			// Only after the gateway has validated this thread/read and its project scope.
			if source, ok := p.router.codexWriterLocks.(gatewayWriterLockInspectorWithHome); ok && threadID == fallbackThreadID {
				var cwd string
				if json.Unmarshal(thread["cwd"], &cwd) == nil {
					saved := codexhistory.LookupDesktopSettings(source.CodexHome(), threadID, cwd)
					if saved != (codexhistory.DesktopSettings{}) {
						if data, err := json.Marshal(saved); err == nil {
							thread[gatewayDesktopSettingsField] = data
						}
					}
				}
			}
			var pathHint string
			if rawPath, ok := thread["path"]; ok {
				_ = json.Unmarshal(rawPath, &pathHint)
			}
			var snapshot codexRolloutSnapshot
			if watcher != nil {
				snapshot = watcher.WatchFromThreadRead(threadID, pathHint)
			} else {
				snapshot = probeCodexRolloutSnapshot(p.router.codexWriterLocks, threadID, pathHint, p.now())
			}
			if encoded, err := json.Marshal(snapshot.Activity); err == nil {
				thread[gatewayExternalActivityField] = encoded
			}
			if snapshot.Revision != "" {
				if encoded, err := json.Marshal(snapshot.Revision); err == nil {
					thread[gatewayTranscriptRevisionField] = encoded
				}
				if encoded, err := json.Marshal(snapshot.UpdatedAtMs); err == nil {
					thread[gatewayTranscriptUpdatedAtField] = encoded
				}
			}
		} else if known {
			thread[gatewayWriterHeldElsewhereField] = json.RawMessage("false")
			if watcher != nil {
				watcher.Unwatch(threadID)
			}
		}
	}

	threadRaw, err := json.Marshal(thread)
	if err != nil {
		return payload
	}
	result["thread"] = threadRaw
	resultRaw, err := json.Marshal(result)
	if err != nil {
		return payload
	}
	response["result"] = resultRaw
	rewritten, err := json.Marshal(response)
	if err != nil {
		return payload
	}
	return rewritten
}
