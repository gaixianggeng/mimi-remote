package httpapi

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"time"
)

var dotProxyPort = flag.Int("dot-https-proxy-port", 0, "use an existing trusted loopback CONNECT proxy for private callbacks")

// Local simulation has exactly one loopback sink selected by the operator.
// A private run accepts only HTTPS connections to OpenAI. By default, pin the
// resolved public address on each dial. With an explicit trusted CONNECT
// proxy, DNS is delegated to that proxy. TLS still authenticates the origin.
func dotCallbackClient(raw string, port, proxyPort int) (*http.Client, error) {
	reject := errors.New("probe callback outside allowed destination")
	u, err := url.Parse(raw)
	if err != nil || u.User != nil || u.Fragment != "" || proxyPort < 0 || proxyPort > 65535 || port != 0 && proxyPort != 0 {
		return nil, reject
	}
	transport := &http.Transport{DisableKeepAlives: true, MaxResponseHeaderBytes: 16384}
	if port > 0 {
		if port > 65535 || raw != fmt.Sprintf("http://127.0.0.1:%d/events", port) {
			return nil, reject
		}
	} else {
		host := strings.ToLower(u.Hostname())
		if u.Scheme != "https" || u.Port() != "" && u.Port() != "443" ||
			!(strings.HasSuffix(host, ".openai.com") || strings.HasSuffix(host, ".chatgpt.com") || host == "chatgpt.com") {
			return nil, reject
		}
		if proxyPort != 0 {
			proxy := &url.URL{Scheme: "http", Host: net.JoinHostPort("127.0.0.1", strconv.Itoa(proxyPort))}
			transport.Proxy = http.ProxyURL(proxy)
		} else {
			transport.DialContext = func(ctx context.Context, network, address string) (net.Conn, error) {
				if !strings.EqualFold(address, net.JoinHostPort(host, "443")) {
					return nil, reject
				}
				ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip4", host)
				if err != nil || len(ips) == 0 {
					return nil, reject
				}
				for _, ip := range ips {
					if !dotPublicIPv4(ip.Unmap()) {
						return nil, reject
					}
				}
				return (&net.Dialer{}).DialContext(ctx, "tcp4", net.JoinHostPort(ips[0].Unmap().String(), "443"))
			}
		}
	}
	return &http.Client{
		Transport: transport, Timeout: 10 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}, nil
}

func dotPublicIPv4(ip netip.Addr) bool {
	if !ip.Is4() || !ip.IsGlobalUnicast() || ip.IsPrivate() {
		return false
	}
	for _, block := range []string{"0.0.0.0/8", "100.64.0.0/10", "192.0.0.0/24", "192.0.2.0/24",
		"192.88.99.0/24", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "240.0.0.0/4"} {
		if netip.MustParsePrefix(block).Contains(ip) {
			return false
		}
	}
	return true
}

type dotDelivery struct {
	Mode   string `json:"mode"`
	URL    string `json:"url"`
	Secret string `json:"secret"`
}

type dotWebhook struct {
	client            *http.Client
	url, subscription string
	key               []byte
	expires           time.Time
}

func (h *dotWebhook) post(mid string, payload any) (int, []byte) {
	body, err := json.Marshal(payload)
	if err != nil || len(body) > 256*1024 || !time.Now().Before(h.expires) {
		return 0, nil
	}
	req, err := http.NewRequest(http.MethodPost, h.url, bytes.NewReader(body))
	if err != nil {
		return 0, nil
	}
	when := strconv.FormatInt(time.Now().Unix(), 10)
	mac := hmac.New(sha256.New, h.key)
	mac.Write([]byte(mid + "." + when + "."))
	mac.Write(body)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("webhook-id", mid)
	req.Header.Set("webhook-timestamp", when)
	req.Header.Set("webhook-signature", "v1,"+base64.StdEncoding.EncodeToString(mac.Sum(nil)))
	req.Header.Set("X-MCP-Subscription-Id", h.subscription)
	resp, err := h.client.Do(req)
	if err != nil {
		fmt.Println("webhook transport failed")
		return 0, nil
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 4096))
	if err != nil {
		return 0, nil
	}
	return resp.StatusCode, data
}

func verifyDotWebhook(delivery dotDelivery, port int, expires time.Time) (*dotWebhook, string) {
	client, err := dotCallbackClient(delivery.URL, port, *dotProxyPort)
	if err != nil {
		return nil, "destination_rejected"
	}
	encoded, ok := strings.CutPrefix(delivery.Secret, "whsec_")
	key, err := base64.StdEncoding.DecodeString(encoded)
	if !ok || err != nil || len(key) < 24 || len(key) > 64 {
		return nil, "invalid_secret"
	}
	h := &dotWebhook{client: client, url: delivery.URL, subscription: dotProbeID(), key: key, expires: expires}
	challenge := dotProbeID()
	status, b := h.post(dotProbeID(), map[string]string{"type": "verification", "challenge": challenge})
	var echo struct{ Challenge string }
	if status < 200 || status >= 300 || json.Unmarshal(b, &echo) != nil || !hmac.Equal([]byte(echo.Challenge), []byte(challenge)) {
		fmt.Println("verification HTTP status", status)
		return nil, "challenge_failed"
	}
	return h, ""
}

func (h *dotWebhook) encodedKey() string {
	return "whsec_" + base64.StdEncoding.EncodeToString(h.key)
}
