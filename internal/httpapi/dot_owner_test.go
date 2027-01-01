package httpapi

import (
	"net/http/httptest"
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/dot"
)

func TestPrivateDotRoutes(t *testing.T) {
	cfg, reg, doctor, _ := appServerGatewayBaseFixture(t)
	cfg.Auth.AllowQueryToken = true
	store := dot.NewStore()
	store.Subscribe("test", time.Now().Add(time.Hour))
	for _, enabled := range []bool{false, true} {
		var options RouterOptions
		if enabled {
			options.Dot = store
		}
		handler, router := NewRouterWithInstallationIDAndOptions(cfg, reg, doctor, "test", testInstallationID, options)
		defer router.Shutdown()
		probe := func(path string, bearer bool, want int) {
			req := httptest.NewRequest("GET", path, nil)
			if bearer {
				req.Header.Set("Authorization", "Bearer "+cfg.Auth.Token)
			}
			w := httptest.NewRecorder()
			handler.ServeHTTP(w, req)
			if w.Code != want {
				t.Errorf("unexpected %d, want %d", w.Code, want)
			}
		}
		probe("/api/dot/status", false, 401)
		probe("/api/dot/status", true, 200)
		probe("/api/dot", false, 401)
		probe("/api/dot/messages", false, 401)
		probe("/api/dot?token="+cfg.Auth.Token, false, 401)
		probe("/mcp", true, 404)
		if enabled {
			probe("/api/dot", true, 200)
		} else {
			probe("/api/dot", true, 404)
		}
	}
}
