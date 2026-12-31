package httpapi

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"regexp"
	"strings"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/pushbridge"
)

const pushTicketHeader = "X-Mimi-Push-Ticket"

var registrationIdentifier = regexp.MustCompile("^[a-zA-Z0-9_-]{1,64}$")

type pushRegistrationRequest struct {
	pushDeviceRegisterRequest
	OperationID string `json:"operation_id"`
	Version     *int64 `json:"registration_version"`
}

func (body pushDeviceRegisterRequest) device(expiry time.Time) pushbridge.Device {
	return pushbridge.Device{
		ID:                       strings.TrimSpace(body.DeviceID),
		Ticket:                   strings.TrimSpace(body.Ticket),
		Platform:                 strings.TrimSpace(body.Platform),
		TerminalOnly:             body.TerminalOnly,
		SupportsHolderWaiting:    body.SupportsHolderWaiting,
		SupportsDeepSeekMessages: body.SupportsDeepSeekMessages,
		ExpiresAt:                expiry,
	}
}

// v2 限于接收结果和定位。主机授权由外层路由校验，已有登记另需提交原票。
func (r *Router) pushRegistrationHandler(w http.ResponseWriter, req *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.push == nil {
		writeError(w, http.StatusServiceUnavailable, "推送未启用")
		return
	}
	proof := req.Header.Get(pushTicketHeader)
	switch req.Method {
	case http.MethodGet:
		id := req.URL.Query().Get("device_id")
		if !registrationIdentifier.MatchString(id) {
			writeRegistrationError(w, pushbridge.ErrRegistrationInvalid)
			return
		}
		d, status, err := r.push.Devices().Registration(id, proof)
		if err != nil {
			writeRegistrationError(w, err)
			return
		}
		if status == "retired" || status == "missing" {
			writeJSON(w, http.StatusOK, map[string]any{"status": status, "device_id": id, "registration_version": 0})
			return
		}
		writeJSON(w, http.StatusOK, r.registrationStatus(d))
		return
	case http.MethodPut, http.MethodDelete:
	default:
		methodNotAllowed(w)
		return
	}
	var body pushRegistrationRequest
	decoder := json.NewDecoder(http.MaxBytesReader(w, req.Body, 8<<10))
	if decoder.Decode(&body) != nil || decoder.Decode(new(any)) != io.EOF ||
		!registrationIdentifier.MatchString(body.DeviceID) || !registrationIdentifier.MatchString(body.OperationID) ||
		body.Version == nil || *body.Version < 0 {
		writeRegistrationError(w, pushbridge.ErrRegistrationInvalid)
		return
	}
	change := pushbridge.RegistrationChange{Proof: proof, OperationID: body.OperationID, Version: *body.Version}
	if req.Method == http.MethodDelete {
		if err := r.push.UnregisterV2(body.DeviceID, change); err != nil {
			writeRegistrationError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]bool{"removed": true})
		return
	}
	expiry, err := time.Parse(time.RFC3339, body.ExpiresAt)
	if err != nil {
		writeRegistrationError(w, pushbridge.ErrRegistrationInvalid)
		return
	}
	device, err := r.push.RegisterV2(body.device(expiry), change)
	if err != nil {
		writeRegistrationError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, r.registrationStatus(device))
}

func (r *Router) registrationStatus(d pushbridge.Device) map[string]any {
	start, update := r.push.LiveActivities().TicketStatus(d.ID)
	status := map[string]any{
		"device_id":                  d.ID,
		"platform":                   d.Platform,
		"expires_at":                 d.ExpiresAt.UTC().Format(time.RFC3339),
		"needs_refresh":              d.NeedsRefresh(time.Now()),
		"terminal_only":              d.TerminalOnly,
		"supports_holder_waiting":    d.SupportsHolderWaiting,
		"supports_deepseek_messages": d.SupportsDeepSeekMessages,
		"live_activity_start":        start,
		"live_activity_update":       update,
		"status":                     d.Status(),
		"registration_version":       d.Version,
	}
	if d.Paused {
		status["reason"] = "invalid_ticket"
	}
	if d.Version > 0 {
		status["operation_id"] = d.OperationID
	}
	return status
}

func writeRegistrationError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, pushbridge.ErrRegistrationInvalid):
		writeError(w, http.StatusBadRequest, err.Error())
	case errors.Is(err, pushbridge.ErrRegistrationConflict):
		writeError(w, http.StatusConflict, err.Error())
	case errors.Is(err, pushbridge.ErrRegistrationForbidden):
		writeError(w, http.StatusForbidden, err.Error())
	case errors.Is(err, pushbridge.ErrTooManyDevices):
		writeError(w, http.StatusTooManyRequests, err.Error())
	default:
		writeError(w, http.StatusInternalServerError, "无法保存推送登记")
	}
}
