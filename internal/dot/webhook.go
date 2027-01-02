package dot

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"
)

var (
	errCallback  = errors.New("dot: callback unavailable")
	errDelivery  = errors.New("dot: delivery not acknowledged")
	callbackName = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)*(openai|chatgpt)\.com$`)
)

// Callback URLs and signing keys belong to a single subscription. Do not put
// them (or errors returned by net/http, which can include URLs) in any log.
type callback struct {
	id, url                         string
	key, oldKey                     []byte
	rotationEnds, verified, expires time.Time
	client                          *http.Client
	lifetime                        context.Context
	cancel                          context.CancelFunc
}

func webhookID() string {
	var id [16]byte
	rand.Read(id[:])
	return hex.EncodeToString(id[:])
}

func signingKey(secret string) []byte {
	encoded, ok := strings.CutPrefix(secret, "whsec_")
	key, err := base64.StdEncoding.Strict().DecodeString(encoded)
	if !ok || err != nil || len(key) < 24 || len(key) > 64 || base64.StdEncoding.EncodeToString(key) != encoded {
		return nil
	}
	return key
}

func publicWebhookIP(ip netip.Addr) bool {
	if !ip.Is4() || !ip.IsGlobalUnicast() || ip.IsPrivate() {
		return false
	}
	for _, block := range []string{"0.0.0.0/8", "100.64.0.0/10", "192.0.0.0/24", "192.0.2.0/24", "192.88.99.0/24",
		"198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "240.0.0.0/4"} {
		if netip.MustParsePrefix(block).Contains(ip) {
			return false
		}
	}
	return true
}

// Direct delivery resolves once per connection and dials that exact public IPv4
// address. Never inherit an environment proxy. A trusted local CONNECT proxy is
// an explicit alternative for operators who delegate DNS to that proxy.
func webhookClient(raw string, proxyPort int) (*http.Client, error) {
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "https" || u.User != nil || u.Opaque != "" || strings.Contains(raw, "#") || len(raw) > 8192 ||
		proxyPort < 0 || proxyPort > 65535 {
		return nil, errCallback
	}
	host := strings.ToLower(u.Hostname())
	if len(host) > 253 || !callbackName.MatchString(host) || (u.Port() != "" && u.Port() != "443") || strings.HasSuffix(u.Host, ":") {
		return nil, errCallback
	}
	tr := &http.Transport{DisableKeepAlives: true, DisableCompression: true, MaxResponseHeaderBytes: 16384}
	if proxyPort != 0 {
		proxy := &url.URL{Scheme: "http", Host: net.JoinHostPort("127.0.0.1", strconv.Itoa(proxyPort))}
		tr.Proxy = http.ProxyURL(proxy)
	} else {
		tr.DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
			if !strings.EqualFold(addr, net.JoinHostPort(host, "443")) {
				return nil, errCallback
			}
			ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip4", host+".")
			if err != nil || len(ips) == 0 {
				return nil, errCallback
			}
			for _, ip := range ips {
				if !publicWebhookIP(ip.Unmap()) {
					return nil, errCallback
				}
			}
			return (&net.Dialer{}).DialContext(ctx, "tcp4", net.JoinHostPort(ips[0].Unmap().String(), "443"))
		}
	}
	return &http.Client{Transport: tr, Timeout: 10 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}, nil
}

func webhookSignature(key []byte, id, when string, body []byte) string {
	h := hmac.New(sha256.New, key)
	h.Write([]byte(id + "." + when + "."))
	h.Write(body)
	return "v1," + base64.StdEncoding.EncodeToString(h.Sum(nil))
}

func (c *callback) post(ctx context.Context, id string, body []byte) (int, []byte) {
	ctx, cancel := context.WithDeadline(ctx, c.expires)
	defer cancel()
	stop := context.AfterFunc(c.lifetime, cancel)
	defer stop()
	if c.lifetime.Err() != nil || len(body) > 256*1024 || ctx.Err() != nil {
		return 0, nil
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.url, bytes.NewReader(body))
	if err != nil {
		return 0, nil
	}
	now := time.Now()
	when := strconv.FormatInt(now.Unix(), 10)
	sig := webhookSignature(c.key, id, when, body)
	if len(c.oldKey) != 0 && now.Before(c.rotationEnds) {
		sig += " " + webhookSignature(c.oldKey, id, when, body)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("webhook-id", id)
	req.Header.Set("webhook-timestamp", when)
	req.Header.Set("webhook-signature", sig)
	req.Header.Set("X-MCP-Subscription-Id", c.id)
	resp, err := c.client.Do(req)
	if err != nil {
		return 0, nil
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 4097))
	if err != nil || len(data) > 4096 {
		data = nil
	}
	return resp.StatusCode, data
}

func (c *callback) verify(ctx context.Context) bool {
	challenge := webhookID()
	body, _ := json.Marshal(map[string]string{"type": "verification", "challenge": challenge})
	status, raw := c.post(ctx, webhookID(), body)
	var echo struct {
		Challenge string `json:"challenge"`
	}
	return status >= 200 && status < 300 && json.Unmarshal(raw, &echo) == nil && hmac.Equal([]byte(echo.Challenge), []byte(challenge))
}

// Deliver never holds the subscription lock over I/O. A subscriber can call
// read_message or reply even before its webhook request has returned.
func (b *Bridge) Deliver(ctx context.Context, subID, messageID string) error {
	if !validMessageRef.MatchString(messageID) {
		return errDelivery
	}
	id := webhookID()
	body, _ := json.Marshal(mcpFields{
		"eventId": id, "name": messageEvent, "timestamp": time.Now().UTC().Format(time.RFC3339Nano),
		"cursor": nil, "data": map[string]string{"message_id": messageID},
	})
	for attempt := 0; attempt < 3; attempt++ {
		b.mu.Lock()
		c := b.currentLocked()
		b.mu.Unlock()
		if c == nil || c.id != subID || ctx.Err() != nil {
			return errDelivery
		}
		status, _ := c.post(ctx, id, body)
		if status >= 200 && status < 300 {
			return nil
		}
		if status == http.StatusGone {
			b.mu.Lock()
			if b.active == c {
				b.revokeLocked()
			}
			b.mu.Unlock()
		}
		if attempt == 2 || (status != 0 && status != http.StatusRequestTimeout && status != http.StatusTooManyRequests && status < 500) {
			break
		}
		select {
		case <-ctx.Done():
			return errDelivery
		case <-c.lifetime.Done():
			return errDelivery
		case <-time.After(time.Second << attempt):
		}
	}
	return errDelivery
}
