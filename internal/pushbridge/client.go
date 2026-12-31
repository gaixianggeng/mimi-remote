package pushbridge

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

// Provider 客户端。它只发送固定枚举与匿名短标签：Prompt、源码、完整命令、
// 文件内容、模型输出和 agentd 访问 Token 都不会离开这台 Mac。
const (
	providerTimeout   = 8 * time.Second
	providerUserAgent = "mimi-agentd-push/1"
)

// ErrDeviceUnregistered 表示 APNs 已确认该设备 Token 失效，或 Provider 确认这张
// Ticket 已被撤销；两种情况下本机注册都不可能再投递成功，调用方应删除本地设备。
var ErrDeviceUnregistered = errors.New("设备 Token 已失效")

var (
	ErrInvalidTicket    = errors.New("invalid_ticket")
	errTicketRevoked    = fmt.Errorf("%w: ticket_revoked", ErrDeviceUnregistered)
	errProviderLimited  = errors.New("provider 限流")
	errProviderRejected = errors.New("provider 拒绝")
	errAPNsTransient    = errors.New("APNs 临时拒绝")
	errAPNsRejected     = errors.New("APNs 拒绝")
	errUnknownReceipt   = errors.New("无法确认推送回执")
)

type Notification struct {
	Version      int    `json:"version"`
	Event        string `json:"event"`
	Ticket       string `json:"ticket"`
	ActionID     string `json:"action_id"`
	DeviceID     string `json:"device_id"`
	ProfileID    string `json:"profile_id"`
	Runtime      string `json:"runtime"`
	ApprovalKind string `json:"approval_kind"`
	HostTag      string `json:"host_tag"`
	SessionTag   string `json:"session_tag"`
	ExpiresAt    string `json:"expires_at"`
}

const (
	EventApprovalPending  = "approval.pending"
	EventApprovalResolved = "approval.resolved"
	EventHolderWaiting    = "holder.waiting"
)

type Client struct {
	baseURL string
	http    *http.Client
}

func NewClient(baseURL string) *Client {
	return &Client{
		baseURL: strings.TrimRight(strings.TrimSpace(baseURL), "/"),
		http:    &http.Client{Timeout: providerTimeout},
	}
}

func (c *Client) Configured() bool { return c != nil && c.baseURL != "" }

// Notify 是本包唯一的生产调用路径：Ticket 的签发与撤销由 iOS 的
// PushProviderClient 直接完成，agentd 只负责投递审批提醒。
func (c *Client) Notify(ctx context.Context, notification Notification) error {
	if !c.Configured() {
		return errors.New("未配置推送 Provider")
	}
	notification.Version = 1
	var response struct {
		Delivered  *bool `json:"delivered"`
		APNsStatus int   `json:"apns_status"`
	}
	if err := c.post(ctx, "/v1/notify", notification, &response); err != nil {
		return err
	}
	if response.Delivered == nil {
		return errUnknownReceipt
	}
	if !*response.Delivered {
		// Provider 用 200 + delivered:false 回报 APNs 的协议级拒绝，避免托管 CDN
		// 替换 5xx 响应体时丢掉 reason。这里必须当成失败，不能默认成功。
		switch {
		case response.APNsStatus == 429 || (response.APNsStatus >= 500 && response.APNsStatus < 600):
			return errAPNsTransient
		case response.APNsStatus >= 400 && response.APNsStatus < 500:
			return errAPNsRejected
		default:
			return errUnknownReceipt
		}
	}
	return nil
}

func (c *Client) post(ctx context.Context, path string, body any, target any) error {
	encoded, err := json.Marshal(body)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.baseURL+path, bytes.NewReader(encoded))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("User-Agent", providerUserAgent)
	resp, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 16<<10))
	if resp.StatusCode == http.StatusGone {
		return ErrDeviceUnregistered
	}
	if resp.StatusCode == http.StatusUnauthorized && providerReason(raw) == "invalid_ticket" {
		return ErrInvalidTicket
	}
	if resp.StatusCode == http.StatusTooManyRequests {
		return errProviderLimited
	}
	if resp.StatusCode == http.StatusForbidden && providerReason(raw) == providerReasonTicketRevoked {
		// 手机把消息提醒换绑到另一台电脑时，旧 Ticket 在 Provider 被撤销，而这台电脑
		// 可能根本没被联系到。Provider 以 ticket_revoked 拒绝后按设备失效处理，
		// 避免之后每次审批都拿同一张死 Ticket 重试。
		return errTicketRevoked
	}
	if resp.StatusCode >= 400 && resp.StatusCode < 500 {
		return errProviderRejected
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return errUnknownReceipt
	}
	if target == nil {
		return nil
	}
	return json.Unmarshal(raw, target)
}

// providerReasonTicketRevoked 是 Provider 对已撤销 Ticket 返回的固定错误枚举。
const providerReasonTicketRevoked = "ticket_revoked"

func providerReason(raw []byte) string {
	var body struct {
		Error  string `json:"error"`
		Reason string `json:"reason"`
	}
	if json.Unmarshal(raw, &body) != nil {
		return "unknown"
	}
	if body.Error != "" {
		return body.Error
	}
	if body.Reason != "" {
		return body.Reason
	}
	return "unknown"
}
