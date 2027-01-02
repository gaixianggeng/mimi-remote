package dot

import (
	"context"
	"crypto/hmac"
	"net/http"
	"sync"
	"time"
)

const (
	messageEvent    = "message.created"
	privateChannel  = "mimi-private"
	subscriptionTTL = time.Hour
)

type messageStore interface {
	Subscribe(string, time.Time)
	Unsubscribe(string)
	Read(string, string) (string, error)
	Reply(string, string, string, string) error
}

// Bridge is the MCP endpoint for one owner and one private conversation.
// Its sole principal is the dedicated private tunnel connection. Serve only
// on the owner's protected Unix socket, never on agentd's mobile listener.
type Bridge struct {
	store                   messageStore
	clientFor               func(string, int) (*http.Client, error)
	proxyPort               int
	mu                      sync.Mutex
	active                  *callback // immutable after publication; renewal swaps the pointer
	pending                 *callback
	closed                  bool
	window                  time.Time
	requests, verifications int
}

func New(store *Store, proxyPort int) *Bridge {
	return &Bridge{store: store, proxyPort: proxyPort, clientFor: webhookClient}
}

func (b *Bridge) admit() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.closed {
		return false
	}
	if time.Since(b.window) >= time.Minute {
		b.window = time.Now()
		b.requests, b.verifications = 0, 0
	}
	b.requests++
	return b.requests <= 240
}

func (b *Bridge) currentLocked() *callback {
	if b.active != nil && !time.Now().Before(b.active.expires) {
		b.revokeLocked()
	}
	return b.active
}

func (b *Bridge) revokeLocked() {
	if b.pending != nil {
		b.pending.cancel()
		b.pending = nil
	}
	if b.active != nil {
		b.active.cancel()
		b.store.Unsubscribe(b.active.id)
		b.active = nil
	}
}

func (b *Bridge) Close() {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.closed = true
	b.revokeLocked()
}

func (b *Bridge) activateLocked(c *callback) (mcpFields, mcpFields) {
	b.active = c
	b.store.Subscribe(c.id, c.expires)
	return mcpFields{"id": c.id, "refreshBefore": c.expires.UTC().Format(time.RFC3339Nano), "cursor": nil, "truncated": false}, nil
}

func callbackError(reason string) mcpFields {
	return mcpFields{"code": -32015, "message": "CallbackEndpointError", "data": mcpFields{"reason": reason}}
}

func (b *Bridge) subscription(ctx context.Context, stop bool, p mcpParams) (mcpFields, mcpFields) {
	if p.Name != messageEvent || len(p.Arguments) != 1 || p.Arguments["channel_id"] != privateChannel || p.Delivery.Mode != "webhook" || p.Delivery.URL == "" {
		return nil, invalidParams()
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	old := b.currentLocked()
	if b.closed || old != nil && old.url != p.Delivery.URL || b.pending != nil && b.pending.url != p.Delivery.URL {
		return nil, invalidParams()
	}
	if stop {
		b.revokeLocked()
		return mcpFields{}, nil
	}
	if b.pending != nil {
		return nil, callbackError("verification_pending")
	}
	ttl := subscriptionTTL
	if p.TTL != nil {
		if *p.TTL <= 0 {
			return nil, invalidParams()
		}
		if *p.TTL < ttl.Milliseconds() {
			ttl = time.Duration(*p.TTL) * time.Millisecond
		}
	}
	key := signingKey(p.Delivery.Secret)
	if key == nil {
		return nil, invalidParams()
	}
	now := time.Now()
	if old != nil && now.Sub(old.verified) < subscriptionTTL && hmac.Equal(key, old.key) {
		next := *old
		next.expires = now.Add(ttl)
		if !now.Before(old.rotationEnds) {
			next.oldKey = nil
		}
		return b.activateLocked(&next)
	}
	if b.verifications >= 8 {
		return nil, callbackError("rate_limited")
	}
	client, err := b.clientFor(p.Delivery.URL, b.proxyPort)
	if err != nil {
		return nil, callbackError("destination_rejected")
	}
	c := &callback{id: webhookID(), url: p.Delivery.URL, key: key, expires: now.Add(ttl), client: client}
	c.lifetime, c.cancel = context.WithCancel(context.Background())
	if old != nil {
		c.id = old.id
	}
	b.pending = c
	b.verifications++
	b.mu.Unlock()
	verified := c.verify(ctx)
	b.mu.Lock()
	if c != b.pending {
		c.cancel()
		return nil, callbackError("challenge_failed")
	}
	b.pending = nil
	if !verified || ctx.Err() != nil || !time.Now().Before(c.expires) || old != b.currentLocked() {
		c.cancel()
		return nil, callbackError("challenge_failed")
	}
	if old != nil {
		c.cancel()
		c.lifetime, c.cancel = old.lifetime, old.cancel
		if !hmac.Equal(old.key, key) {
			c.oldKey = old.key
			c.rotationEnds = time.Now().Add(2 * time.Minute)
		}
	}
	c.verified = time.Now()
	return b.activateLocked(c)
}
