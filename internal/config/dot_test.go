package config

import (
	"bytes"
	"encoding/json"
	"path/filepath"
	"testing"

	"github.com/google/uuid"
)

func TestDotOptIn(t *testing.T) {
	clearAgentdEnv(t)
	t.Setenv("AGENTD_TOKEN", uuid.NewString())
	t.Setenv("AGENTD_DOT_SOCKET", "")
	path := filepath.Join(t.TempDir(), "config.json")
	cfg, err := LoadForService(path)
	if err != nil {
		t.Fatal(err)
	}
	data, err := json.Marshal(cfg)
	if err != nil || bytes.Contains(data, []byte(`"dot":`)) {
		t.Fatal("default configuration must not enable Dot")
	}
	socket := filepath.Join(t.TempDir(), "dot.sock")
	t.Setenv("AGENTD_DOT_SOCKET", socket)
	cfg, err = LoadForService(path)
	if err != nil || cfg.Dot.Socket != socket {
		t.Fatal("failed to opt in", err)
	}
	for _, tc := range []DotConfig{{Socket: "local.sock"}, {Socket: socket, HTTPSProxyPort: 65536}, {HTTPSProxyPort: 1}, {Socket: socket, HTTPSProxyPort: -1}} {
		invalid := cfg
		invalid.Dot = tc
		if invalid.validate(false) == nil {
			t.Fatal("invalid Dot configuration accepted")
		}
	}
	cfg.DevInsecure = true
	if cfg.validate(false) == nil {
		t.Fatal("insecure authentication accepted")
	}
}
