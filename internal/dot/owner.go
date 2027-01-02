package dot

import (
	"bytes"
	"encoding/json"
	"io"
	"mime"
	"net/http"
	"unicode/utf8"
)

// OwnerHandler must be mounted behind the installation's bearer-only boundary.
// It never accepts subscriber credentials, thread IDs or arbitrary RPCs.
func OwnerHandler(s *Store) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		reject := func(status int, code string) {
			w.WriteHeader(status)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": code})
		}
		if r.URL.RawQuery != "" || r.Header.Get("Origin") != "" {
			reject(400, "invalid_request")
			return
		}
		if r.URL.Path == "/api/dot/status" && r.Method == http.MethodGet {
			var status Status
			if s != nil {
				status = s.Status()
			}
			_ = json.NewEncoder(w).Encode(status)
			return
		}
		if s == nil {
			reject(404, "disabled")
			return
		}
		switch r.URL.Path {
		case "/api/dot":
			if r.Method != http.MethodGet {
				reject(405, "method_not_allowed")
				return
			}
			_ = json.NewEncoder(w).Encode(s.Snapshot())
		case "/api/dot/messages":
			if r.Method != http.MethodPost {
				reject(405, "method_not_allowed")
				return
			}
			content, _, _ := mime.ParseMediaType(r.Header.Get("Content-Type"))
			if content != "application/json" {
				reject(415, "expected_json")
				return
			}
			fields, ok := decodeMessage(http.MaxBytesReader(w, r.Body, 64<<10))
			if !ok {
				reject(400, "invalid_message")
				return
			}
			snap, err := s.Send(fields["conversationId"], fields["clientId"], fields["text"])
			if err != nil {
				code := http.StatusConflict
				switch err {
				case errBusy:
					code = http.StatusTooManyRequests
				case errInvalid:
					code = http.StatusBadRequest
				case errUnavailable:
					code = http.StatusServiceUnavailable
				}
				reject(code, err.Error())
				return
			}
			w.WriteHeader(http.StatusAccepted)
			_ = json.NewEncoder(w).Encode(snap)
		default:
			reject(404, "not_found")
		}
	})
}

func decodeMessage(body io.Reader) (map[string]string, bool) {
	raw, err := io.ReadAll(body)
	if err != nil || !utf8.Valid(raw) {
		return nil, false
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	if t, err := dec.Token(); err != nil || t != json.Delim('{') {
		return nil, false
	}
	fields := make(map[string]string)
	for dec.More() {
		key, err := dec.Token()
		if err != nil || (key != "conversationId" && key != "clientId" && key != "text") {
			return nil, false
		}
		k := key.(string)
		if _, dup := fields[k]; dup {
			return nil, false
		}
		v, err := dec.Token()
		text, ok := v.(string)
		if err != nil || !ok {
			return nil, false
		}
		fields[k] = text
	}
	if _, err = dec.Token(); err != nil || len(fields) != 3 {
		return nil, false
	}
	_, err = dec.Token()
	return fields, err == io.EOF
}
