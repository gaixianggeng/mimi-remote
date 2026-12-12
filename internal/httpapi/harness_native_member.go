package httpapi

import (
	"context"
	"encoding/json"
	"net/http"
	"path/filepath"
	"strings"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/harnessclient"
)

// Only page and follow accept this union. Rebuild the native request after
// validation: memberCreatedAt is a relay-side pin, never a native argument.
type harnessNativeReadAddress struct {
	Kind      string `json:"kind"`
	SessionID string `json:"sessionId,omitempty"`
	Parent    string `json:"parentSessionId,omitempty"`
	Child     string `json:"childSessionId,omitempty"`
	Mode      string `json:"mode,omitempty"`
}

func (a harnessNativeReadAddress) ordinary() bool {
	return a.Parent == "" && a.Child == "" && a.Mode == ""
}

func (a harnessNativeReadAddress) member(created *int64, limit int) bool {
	validID := func(id string) bool { return id != "" && strings.TrimSpace(id) == id && !strings.ContainsRune(id, 0) }
	return a.Kind == "subagent" && a.SessionID == "" && validID(a.Parent) && validID(a.Child) && a.Parent != a.Child &&
		(a.Mode == "one-shot" || a.Mode == "continuable") && created != nil && *created >= 0 && limit > 0 && limit <= 50
}

func memberDenied() error {
	return harnessNativeReject(http.StatusForbidden, "无法核验子会话，只能查看摘要")
}

type memberDescriptor struct {
	Mode  string `json:"mode"`
	Label string `json:"label"`
	Seq   *int64 `json:"seq"`
}

type memberProjections struct {
	Kind   string `json:"kind"`
	AsOf   *int64 `json:"asOfSeq"`
	Values struct {
		Catalog []struct {
			ID      string `json:"id"`
			Created *int64 `json:"createdAt"`
			Mode    string `json:"mode"`
			Label   string `json:"label"`
		} `json:"subagentCatalog"`
		Child memberDescriptor `json:"subagent"`
	} `json:"values"`
}

func readMemberProjection(ctx context.Context, up harnessNativeRPCUpstream, id string) (memberProjections, bool) {
	// Internal evidence only. session/projections is not a client-facing method.
	raw, err := up.CallRaw(ctx, "session/projections", map[string]any{"request": map[string]any{"sessionId": id}})
	var p memberProjections
	valid := err == nil && json.Unmarshal(raw, &p) == nil && p.Kind == "sequenced" && p.AsOf != nil && *p.AsOf >= 0
	return p, valid
}

type memberProof struct {
	Address   harnessNativeReadAddress
	Created   int64
	Directory string
	Floor     int64
	Label     string
}

func (r *Router) memberDirectory(ctx context.Context, up harnessNativeRPCUpstream, a harnessNativeReadAddress, scope *gatewayScope) string {
	rows, err := up.ListSessions(ctx, harnessclient.SessionListRequest{})
	if err != nil {
		return ""
	}
	var parent, child string
	for _, s := range rows {
		if s.SessionID != a.Parent && s.SessionID != a.Child {
			continue
		}
		if s.Blank || !filepath.IsAbs(s.CWD) || strings.TrimSpace(s.CWD) != s.CWD {
			return ""
		}
		verified, ok := r.gatewayScopeForPath(s.CWD)
		if !ok || (scope != nil && !gatewayScopeContainsPath(*scope, s.CWD)) {
			return ""
		}
		if s.SessionID == a.Parent {
			if parent != "" || harnessNativeIsSubagent(s) {
				return ""
			}
			parent = verified.realPath
		} else {
			if child != "" || s.Origin != "subagent" || s.ParentSessionID != a.Parent {
				return ""
			}
			child = verified.realPath
		}
	}
	if parent != child {
		return ""
	}
	return parent
}

func (r *Router) authorizeMember(ctx context.Context, up harnessNativeRPCUpstream, a harnessNativeReadAddress, created int64, scope *gatewayScope, through int64) (memberProof, error) {
	ctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	proof := memberProof{Address: a, Created: created, Directory: r.memberDirectory(ctx, up, a, scope)}
	if proof.Directory == "" {
		return memberProof{}, memberDenied()
	}
	parent, ok := readMemberProjection(ctx, up, a.Parent)
	if !ok {
		return memberProof{}, memberDenied()
	}
	found := false
	for _, entry := range parent.Values.Catalog {
		if entry.ID != a.Child {
			continue
		}
		if found || entry.Created == nil || *entry.Created != created || entry.Mode != a.Mode ||
			(a.Mode == "continuable" && strings.TrimSpace(entry.Label) == "") {
			return memberProof{}, memberDenied()
		}
		found = true
		proof.Label = entry.Label
	}
	if !found {
		return memberProof{}, memberDenied()
	}
	child, ok := readMemberProjection(ctx, up, a.Child)
	d := child.Values.Child
	if !ok || *child.AsOf < through || d.Mode != a.Mode || d.Seq == nil || *d.Seq < 0 || *d.Seq > *child.AsOf || d.Label != proof.Label {
		return memberProof{}, memberDenied()
	}
	proof.Floor = *d.Seq
	return proof, nil
}

// Reduce to the child’s own committed activity. Never forward raw context,
// projections, tool arguments/results, reasoning, upstream errors or headers.
type memberRecord struct {
	Type  string `json:"type"`
	Event struct {
		Type    string          `json:"type"`
		Seq     *int64          `json:"seq"`
		Data    json.RawMessage `json:"data"`
		Surface json.RawMessage `json:"surfaceOp"`
		Sources json.RawMessage `json:"sourceEventSeqs"`
	} `json:"event"`
}

func (row memberRecord) project() any {
	kind := row.Event.Type
	text := ""
	switch kind {
	case "assistant/message":
		// user/message also carries runtime context and compacted inherited
		// history. Only a new, model-authored append can supply visible text.
		var data struct {
			Message struct {
				Role    string
				Source  struct{ Kind string }
				Content []struct{ Type, Text string }
			}
		}
		if string(row.Event.Surface) == `"append"` && len(row.Event.Sources) == 0 &&
			json.Unmarshal(row.Event.Data, &data) == nil && data.Message.Role == "assistant" && data.Message.Source.Kind == "model" {
			var b strings.Builder
			for _, part := range data.Message.Content {
				if part.Type == "text" {
					b.WriteString(part.Text)
				}
			}
			text = b.String()
		}
		if text == "" {
			kind = "other"
		}
	case "tool/call", "tool/result", "turn/start", "turn/end":
	default:
		kind = "other"
	}
	event := map[string]any{"type": kind, "seq": *row.Event.Seq}
	if text != "" {
		event["data"] = map[string]any{"text": text}
	}
	return map[string]any{"type": "event", "event": event}
}

type memberWindow struct {
	Type    string         `json:"type"`
	Cursor  *int64         `json:"cursor"`
	HasMore *bool          `json:"hasMore"`
	Records []memberRecord `json:"records"`
	Header  struct {
		ID, Origin, ParentSession, CWD string
		CreatedAt                      *int64
	} `json:"header"`
	Projections memberProjections `json:"projections"`
}

func (p memberProof) window(raw json.RawMessage, opening bool, through, before int64) (json.RawMessage, error) {
	var w memberWindow
	if json.Unmarshal(raw, &w) != nil || w.Cursor == nil || *w.Cursor < p.Floor || w.HasMore == nil || w.Records == nil {
		return nil, memberDenied()
	}
	result := map[string]any{"cursor": *w.Cursor, "memberFloor": p.Floor, "memberCreatedAt": p.Created}
	if opening {
		h, d := w.Header, w.Projections.Values.Child
		if w.Type != "snapshot" || h.ID != p.Address.Child || h.Origin != "subagent" || h.ParentSession != p.Address.Parent ||
			h.CreatedAt == nil || *h.CreatedAt != p.Created || !filepath.IsAbs(h.CWD) || !harnessNativeSessionInDirectory(gatewayScope{realPath: p.Directory}, h.CWD) ||
			w.Projections.AsOf == nil || *w.Projections.AsOf != *w.Cursor || d.Seq == nil || *d.Seq != p.Floor || d.Mode != p.Address.Mode || d.Label != p.Label {
			return nil, memberDenied()
		}
		result["type"] = "snapshot"
	} else if *w.Cursor != through || before <= p.Floor+1 || before > through {
		return nil, memberDenied()
	}
	result["address"] = p.Address
	last := *w.Cursor
	if !opening {
		last = before - 1
	}
	// Native pages are contiguous event slices, with an inclusive cursor and
	// exclusive beforeSeq. A missing boundary cannot establish a safe next page.
	first := last - int64(len(w.Records)) + 1
	if first < 0 || first > p.Floor+1 && !*w.HasMore {
		return nil, memberDenied()
	}
	records := make([]any, 0, len(w.Records))
	for i, row := range w.Records {
		if row.Type != "event" || row.Event.Type == "" || row.Event.Seq == nil || *row.Event.Seq != first+int64(i) {
			return nil, memberDenied()
		}
		if *row.Event.Seq > p.Floor {
			records = append(records, row.project())
		}
	}
	if len(records) == 0 && last > p.Floor {
		return nil, memberDenied()
	}
	result["records"] = records
	result["hasMore"] = first > p.Floor+1
	return json.Marshal(result)
}

func (r *Router) memberPage(ctx context.Context, up harnessNativeRPCUpstream, parsed harnessNativeParsedArgs, scope *gatewayScope) (json.RawMessage, error) {
	req := parsed.Member.Request
	proof, err := r.authorizeMember(ctx, up, req.Address, *req.MemberCreatedAt, scope, *req.ThroughSeq)
	if err != nil || req.BeforeSeq <= proof.Floor+1 || req.BeforeSeq > *req.ThroughSeq {
		return nil, memberDenied()
	}
	raw, err := up.CallRaw(ctx, harnessclient.MethodSessionPage, parsed.Forward)
	if err != nil {
		return nil, memberDenied()
	}
	page, err := proof.window(raw, false, *req.ThroughSeq, req.BeforeSeq)
	if err != nil {
		return nil, memberDenied()
	}
	fresh, err := r.authorizeMember(ctx, up, req.Address, *req.MemberCreatedAt, scope, *req.ThroughSeq)
	if err != nil || fresh != proof || ctx.Err() != nil {
		return nil, memberDenied()
	}
	return page, nil
}

const memberReadTimeout = 12 * time.Second

type memberOpen struct {
	address harnessNativeReadAddress
	created int64
	args    any
}

// Heartbeats prove transport health, not that a snapshot will ever arrive.
// This context covers only opening. Live events keep the lease's lifetime.
func (c *harnessNativeStreamConn) openMemberSnapshot(ctx context.Context, up harnessNativeRPCUpstream, stream *harnessNativeWSStream) bool {
	opening, cancel := context.WithDeadline(ctx, stream.memberDeadline)
	defer cancel()
	select {
	case frame, ok := <-stream.upstream.Frames():
		if ok && opening.Err() == nil {
			return c.forwardMemberBatch(opening, up, stream, frame, true)
		}
	case <-opening.Done():
	}
	if ctx.Err() == nil {
		c.writeBoundStreamError(stream, harnessNativeWSError("gateway/service-unavailable", "未收到子会话快照，请重新连接"))
	}
	return false
}

func memberStreamFailure() *harnessclient.RemoteError {
	return harnessNativeWSError("gateway/result-invalid", "无法继续核验子会话，请重新打开")
}

// An idle member also loses access after a grant or catalog change. A failed
// child read retires only that lease, leaving the parent and $events intact.
func (c *harnessNativeStreamConn) memberStillVisible(ctx context.Context, up harnessNativeRPCUpstream, stream *harnessNativeWSStream) bool {
	p := stream.member
	fresh, err := c.router.authorizeMember(ctx, up, p.Address, p.Created, nil, stream.memberCursor)
	if err != nil || fresh != *p || ctx.Err() != nil {
		c.writeBoundStreamError(stream, memberStreamFailure())
		return false
	}
	return true
}

// Group short bursts on a single lease. Revalidate after collecting, never
// reuse proof for a later frame. An isolated update waits at most 8 ms.
func collectMemberFrames(ctx context.Context, first harnessclient.StreamValue, frames <-chan harnessclient.StreamValue) []harnessclient.StreamValue {
	batch := []harnessclient.StreamValue{first}
	window := time.NewTimer(8 * time.Millisecond)
	defer window.Stop()
	for len(batch) < 32 {
		select {
		case frame, ok := <-frames:
			if !ok {
				return batch
			}
			batch = append(batch, frame)
		case <-window.C:
			return batch
		case <-ctx.Done():
			return nil
		}
	}
	return batch
}

func (c *harnessNativeStreamConn) forwardMemberBatch(ctx context.Context, up harnessNativeRPCUpstream, stream *harnessNativeWSStream, first harnessclient.StreamValue, opening bool) bool {
	batch := []harnessclient.StreamValue{first}
	if !opening {
		batch = collectMemberFrames(ctx, first, stream.upstream.Frames())
		if len(batch) == 0 {
			return false
		}
	}
	values := make([]json.RawMessage, 0, len(batch))
	for _, frame := range batch {
		raw := stream.projectMemberFrame(frame, opening)
		if raw == nil {
			c.writeBoundStreamError(stream, memberStreamFailure())
			return false
		}
		values = append(values, raw)
	}
	if !c.memberStillVisible(ctx, up, stream) {
		return false
	}
	for _, raw := range values {
		c.writeItem(stream, raw)
	}
	return true
}

func (stream *harnessNativeWSStream) projectMemberFrame(frame harnessclient.StreamValue, opening bool) json.RawMessage {
	if opening && frame.Type == harnessclient.FrameSnapshot {
		raw, err := stream.member.window(frame.Raw, true, 0, 0)
		var header struct{ Cursor int64 }
		if err != nil || json.Unmarshal(raw, &header) != nil {
			return nil
		}
		stream.memberCursor = header.Cursor
		return raw
	}
	if !opening && frame.Type == harnessclient.FrameDurableEvent {
		var row memberRecord
		if json.Unmarshal(frame.Raw, &row) == nil && row.Type == "event" && row.Event.Type != "" && row.Event.Type != "subagent/descriptor" &&
			row.Event.Seq != nil && *row.Event.Seq == stream.memberCursor+1 {
			stream.memberCursor = *row.Event.Seq
			raw, _ := json.Marshal(row.project())
			return raw
		}
	}
	return nil
}
