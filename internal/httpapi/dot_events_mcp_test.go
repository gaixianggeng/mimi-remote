package httpapi

import (
	"crypto/hmac"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"regexp"
	"sync"
	"time"
)

type dotFields = map[string]any

func dotProbeID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

type dotParams struct {
	Protocol  string            `json:"protocolVersion"`
	Name      string            `json:"name"`
	Arguments map[string]string `json:"arguments"`
	Delivery  dotDelivery       `json:"delivery"`
	TTL       *int64            `json:"ttlMs"`
}

type dotLab struct {
	mu                      sync.Mutex
	port                    int
	hook                    *dotWebhook
	alerts                  *dotAlerts
	ready                   chan struct{}
	reply                   chan string
	ended                   bool
	dialog, read, natural   bool
	delivered               int
	stopped                 chan struct{}
	messageID, text, answer string
}

func dotStrings(names ...string) dotFields {
	fields := dotFields{}
	for _, k := range names {
		fields[k] = dotFields{"type": "string"}
	}
	return dotFields{"type": "object", "properties": fields, "required": names, "additionalProperties": false}
}

func (d *dotLab) tools() []dotFields {
	action := "Write the exact CHECK-number answer once to the test message's original Mimi conversation. No other recipient is possible."
	if d.natural {
		action = "Send one concise Chinese plain-text answer to the current synthetic Mimi message. No identifiers, links, paths or other recipients."
	}
	if d.alerts != nil {
		action = "Reply to one synthetic Mimi owner message. First send 已接收. Later call again independently for each result on that same message_id. Start text with 完成, 失败, 待确认 or 受阻. One per kind. No other recipients."
	}
	return []dotFields{
		{"name": "read_message", "description": "Read the single synthetic Mimi test message identified by the event.",
			"inputSchema": dotStrings("message_id"), "annotations": dotFields{"readOnlyHint": true}},
		{"name": "reply", "description": action,
			"inputSchema": dotStrings("message_id", "text"),
			"annotations": dotFields{"readOnlyHint": false, "openWorldHint": false, "destructiveHint": false, "idempotentHint": true}},
	}
}

func (d *dotLab) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/mcp" || r.Header.Get("Origin") != "" {
		http.NotFound(w, r)
		return
	}
	if r.Method != http.MethodPost {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	var req struct {
		ID     json.RawMessage
		Method string
		Params dotParams
	}
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 65536)).Decode(&req) != nil {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	if len(req.ID) == 0 {
		w.WriteHeader(http.StatusAccepted)
		return
	}
	out := dotFields{"jsonrpc": "2.0", "id": req.ID}
	result, failure := d.call(req.Method, req.Params)
	if failure != nil {
		out["error"] = failure
	} else {
		out["result"] = result
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(out)
}

func (d *dotLab) call(method string, p dotParams) (dotFields, dotFields) {
	switch method {
	case "initialize":
		return dotFields{"protocolVersion": p.Protocol, "capabilities": dotFields{"tools": dotFields{}, "events": dotFields{}},
			"serverInfo": dotFields{"name": "mimi-dot-lab", "version": "0.1.0"}}, nil
	case "ping":
		return dotFields{}, nil
	case "tools/list":
		return dotFields{"tools": d.tools()}, nil
	case "events/list":
		fmt.Println("MCP event discovery")
		schema := dotStrings("channel_id")
		schema["properties"] = dotFields{"channel_id": dotFields{"type": "string", "enum": []string{"mimi-lab"}}}
		return dotFields{"events": []dotFields{{"name": "message.created",
			"description": "One new synthetic owner message in the isolated Mimi lab conversation.",
			"delivery":    []string{"webhook"}, "inputSchema": schema, "payloadSchema": dotStrings("message_id")}}}, nil
	case "events/subscribe", "events/unsubscribe":
		return d.subscribe(method, p)
	case "tools/call":
		text, ok := d.tool(p)
		if !ok {
			text = "Rejected: invalid or expired test reference, content or target"
		}
		return dotFields{"isError": !ok, "content": []dotFields{{"type": "text", "text": text}}}, nil
	default:
		return nil, dotFields{"code": -32601, "message": "Unknown method"}
	}
}

func (d *dotLab) subscribe(method string, p dotParams) (dotFields, dotFields) {
	d.mu.Lock()
	defer d.mu.Unlock()
	reject := dotFields{"code": -32602, "message": "Expected the one test conversation"}
	if p.Name != "message.created" || len(p.Arguments) != 1 || p.Arguments["channel_id"] != "mimi-lab" || p.Delivery.Mode != "webhook" {
		return nil, reject
	}
	if method == "events/unsubscribe" {
		if d.hook != nil && d.hook.url != p.Delivery.URL {
			return nil, reject
		}
		if d.stopped != nil && !d.ended {
			close(d.stopped)
		}
		d.hook = nil
		d.ended = true
		d.messageID = ""
		fmt.Println("MCP unsubscribed")
		return dotFields{}, nil
	}
	if d.ended || (p.TTL != nil && *p.TTL <= 0) {
		return nil, reject
	}
	if d.hook == nil {
		lifetime := 10 * time.Minute
		if d.dialog || d.alerts != nil {
			lifetime = 20 * time.Minute
		}
		if p.TTL != nil && *p.TTL < lifetime.Milliseconds() {
			lifetime = time.Duration(*p.TTL) * time.Millisecond
		}
		h, reason := verifyDotWebhook(p.Delivery, d.port, time.Now().Add(lifetime))
		if h == nil {
			fmt.Println("MCP verification rejected:", reason)
			return nil, dotFields{"code": -32015, "message": "CallbackEndpointError", "data": dotFields{"reason": reason}}
		}
		d.hook = h
		close(d.ready)
		fmt.Println("MCP signed callback verified")
	} else if d.hook.url != p.Delivery.URL || !time.Now().Before(d.hook.expires) || !hmac.Equal([]byte(p.Delivery.Secret), []byte(d.hook.encodedKey())) {
		return nil, reject
	}
	return dotFields{"id": d.hook.subscription, "refreshBefore": d.hook.expires.UTC().Format(time.RFC3339Nano), "cursor": nil, "truncated": false}, nil
}

var dotAnswerPattern = regexp.MustCompile(`^CHECK-[0-9]{1,8}$`)

func (d *dotLab) tool(p dotParams) (string, bool) {
	d.mu.Lock()
	defer d.mu.Unlock()
	switch {
	case d.hook == nil || d.ended:
		fmt.Println("tool rejected: inactive subscription")
		return "", false
	case !time.Now().Before(d.hook.expires):
		fmt.Println("tool rejected: expired subscription")
		return "", false
	case d.messageID == "":
		fmt.Println("tool rejected: message not ready")
		return "", false
	case p.Arguments["message_id"] != d.messageID:
		fmt.Println("tool rejected: mismatched reference")
		return "", false
	}
	switch p.Name {
	case "read_message":
		if len(p.Arguments) == 1 {
			d.read = true
			fmt.Println("MCP read_message accepted")
			return d.text, true
		}
	case "reply":
		answer := p.Arguments["text"]
		if d.alerts != nil {
			if !d.read || len(p.Arguments) != 2 || !dotPlainReply(answer) {
				fmt.Println("tool rejected: reply format")
				return "", false
			}
			if answer != "已接收" || d.answer != "" {
				return d.alerts.record(answer, d.answer)
			}
		}
		valid := dotAnswerPattern.MatchString(answer) || d.alerts != nil
		if d.natural {
			valid = dotPlainReply(answer)
		}
		if !d.read || len(p.Arguments) != 2 || !valid {
			fmt.Println("tool rejected: reply format")
			return "", false
		}
		if d.answer == "" {
			d.answer = answer
			d.reply <- answer
			fmt.Println("MCP reply accepted")
		}
		return "recorded", answer == d.answer
	}
	fmt.Println("tool rejected: unexpected arguments or tool")
	return "", false
}

func (d *dotLab) publish(text string) int {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.hook == nil || d.ended || !time.Now().Before(d.hook.expires) ||
		d.delivered >= 3 || d.delivered > 0 && (!d.dialog || d.answer == "" || len(d.reply) != 0) {
		return 0
	}
	d.delivered++
	d.read = false
	d.answer = ""
	// Short, opaque reference scoped to this one synthetic subscription.
	d.messageID = "msg_" + dotProbeID()[:12]
	d.text = text
	mid := dotProbeID()
	status, _ := d.hook.post(mid, dotFields{"eventId": mid, "name": "message.created",
		"timestamp": time.Now().UTC().Format(time.RFC3339Nano), "cursor": nil, "data": dotFields{"message_id": d.messageID}})
	return status
}
