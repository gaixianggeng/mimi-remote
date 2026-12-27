package httpapi

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"strings"
	"time"
)

var errGatewayAmbiguousRPC = errors.New("ambiguous upstream server request id")

// An error response with the conflicting RPC id could itself answer the
// wrong request. Retire the stream without sending either decision.
func ambiguousServerRequestDecision() upstreamFrameDecision {
	return upstreamFrameDecision{policyErr: &appServerGatewayPolicyError{
		resetConnection: true, message: errGatewayAmbiguousRPC.Error(),
	}}
}

func serverRequestIdentity(method string, raw json.RawMessage) ([32]byte, bool) {
	params, err := decodeGatewayParams(raw)
	if err != nil {
		return sha256.Sum256(raw), false
	}
	mode, _ := params["mode"].(string)
	independent := method == "mcpServer/elicitation/request" && strings.EqualFold(strings.TrimSpace(mode), "url")
	// Reordered JSON keys on replay are not changes to the requested action.
	encoded, err := json.Marshal(params)
	if err != nil {
		return sha256.Sum256(raw), independent
	}
	return sha256.Sum256(encoded), independent
}

// A reply consumes the right to respond. Retain only its scope briefly so
// an acknowledgement carrying just requestId can reach the authorized UI.
type gatewaySubmittedOwner struct {
	threadID string
	until    time.Time
}

func (p *appServerGatewayPolicy) submitPendingRequest(id *json.RawMessage, expected appServerGatewayPendingServerRequest) bool {
	key := gatewayRequestIDKey(id)
	p.mu.Lock()
	defer p.mu.Unlock()
	now := time.Now()
	p.prunePendingServerRequestsLocked(now)
	current, ok := p.pendingServerRequests[key]
	if !ok || current.identity != expected.identity || current.method != expected.method || current.createdAt != expected.createdAt {
		return false
	}
	delete(p.pendingServerRequests, key)
	if current.threadID == "" || current.method == "item/tool/call" {
		return true
	}
	if p.submittedOwners == nil {
		p.submittedOwners = map[string]gatewaySubmittedOwner{}
	}
	if len(p.submittedOwners) >= appServerGatewayPendingServerRequestMax {
		var oldest string
		for k, entry := range p.submittedOwners {
			if oldest == "" || entry.until.Before(p.submittedOwners[oldest].until) {
				oldest = k
			}
		}
		delete(p.submittedOwners, oldest)
	}
	p.submittedOwners[key] = gatewaySubmittedOwner{threadID: current.threadID, until: now.Add(2 * time.Minute)}
	return true
}

func (b *codexGatewayBroker) hasPendingForThreadLocked(threadID string) bool {
	b.policy.mu.Lock()
	defer b.policy.mu.Unlock()
	for _, key := range b.pendingOrder {
		if request, ok := b.policy.pendingServerRequests[key]; ok && request.threadID == threadID {
			return true
		}
	}
	return false
}
