package auth

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestAuthenticatorValidRequest(t *testing.T) {
	const token = "0123456789abcdef0123456789abcdef"
	const wrong = "0123456789abcdef0123456789abcdee"
	for _, tc := range []struct {
		name       string
		bearer     string
		query      string
		allowQuery bool
		want       bool
	}{
		{name: "valid bearer", bearer: token, want: true},
		{name: "wrong bearer of same length", bearer: wrong},
		{name: "query disabled by default", query: token},
		{name: "browser compatibility", query: token, allowQuery: true, want: true},
		{name: "wrong query in compatibility mode", query: wrong, allowQuery: true},
		{name: "query cannot override wrong bearer", bearer: wrong, query: token, allowQuery: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			a := NewWithOptions(token, false, Options{AllowQueryToken: tc.allowQuery})
			req := httptest.NewRequest(http.MethodGet, "/api/projects", nil)
			if tc.bearer != "" {
				req.Header.Set("Authorization", "Bearer "+tc.bearer)
			}
			if tc.query != "" {
				req.URL.RawQuery = "token=" + tc.query
			}
			if got := a.ValidRequest(req); got != tc.want {
				t.Fatalf("ValidRequest() = %t, want %t", got, tc.want)
			}
		})
	}
}
