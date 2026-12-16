package setup

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"testing"

	"github.com/gaixianggeng/mimi-remote/internal/agybridge"

	"github.com/gaixianggeng/mimi-remote/internal/config/configtest"
)

func TestB11Round3ConfigureAgyDistinguishesSignedInSignedOutAndUnknown(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX")
	}
	dir := t.TempDir()
	adapterPath := filepath.Join(dir, "mimi-agy-adapter")
	adapterScript := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "0.1.0"; exit 0; fi
if [ "$1" = "--capabilities" ]; then
  echo '{"name":"mimi-agy-adapter","version":"0.1.0","methods":["initialize","thread/list","turn/start"],"fullAccess":true,"agy":{"minimumVersion":"1.5.0"}}'
  exit 0
fi
exit 0
`
	if err := os.WriteFile(adapterPath, []byte(adapterScript), 0o755); err != nil {
		t.Fatal(err)
	}

	agyPath := filepath.Join(dir, "agy")
	agyScript := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.5.14"; exit 0; fi
while [ $# -gt 0 ]; do
  case "$1" in
    --gemini_dir|--app_data_dir) shift 2 ;;
    models)
      shift
      if [ $# -gt 0 ]; then echo "Usage: agy models [flags]" >&2; exit 2; fi
      case "$TEST_AUTH_STATE" in
        signed_in) echo "gemini-4-neon-high"; exit 0 ;;
        signed_out) echo "Error: Please sign in to view available models." >&2; exit 1 ;;
        suspended)
          echo "PERMISSION_DENIED (code 403): This service has been disabled in this account for violation of Terms of Service." >&2
          exit 1
          ;;
        unknown) echo "Usage: agy models [flags]" >&2; exit 2 ;;
      esac
      exit 2
      ;;
    *) echo "flags provided but not defined: $1" >&2; exit 2 ;;
  esac
done
exit 2
`
	if err := os.WriteFile(agyPath, []byte(agyScript), 0o755); err != nil {
		t.Fatal(err)
	}

	// 即使 PATH 中有较新的 CLI，也不应绕过配置探测它的版本。
	newerAgyDir := t.TempDir()
	newerAgyScript := `#!/bin/sh
: > "${0%/*}/invoked" || exit 1
if [ "$1" = "--version" ]; then echo "1.5.17"; exit 0; fi
exit 2
`
	if err := os.WriteFile(filepath.Join(newerAgyDir, "agy"), []byte(newerAgyScript), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", newerAgyDir+string(os.PathListSeparator)+os.Getenv("PATH"))

	writeCfg := func(t *testing.T, authState string) string {
		t.Helper()
		cfgPath := filepath.Join(t.TempDir(), "agentd.json")
		doc := map[string]any{
			"listen": "127.0.0.1:8787",
			"agy": map[string]any{
				"enabled":     false,
				"adapter_bin": adapterPath,
				"env": map[string]string{
					agybridge.AgyBinaryEnvKey:     agyPath,
					agybridge.AgyGeminiDirEnvKey:  ".gemini-iso",
					agybridge.AgyAppDataDirEnvKey: "iso-cli",
					"TEST_AUTH_STATE":             authState,
				},
			},
		}
		raw, err := json.MarshalIndent(doc, "", "  ")
		if err != nil {
			t.Fatal(err)
		}
		configtest.WritePrivateFile(t, cfgPath, raw)
		return cfgPath
	}

	// 1) Unknown / usage error must report agy_auth_unknown with LoggedIn == nil (NEVER agy_signed_out).
	resUnknown, err := ConfigureAgy(context.Background(), writeCfg(t, "unknown"), AgyActivationEnabled, nil)
	if err != nil {
		t.Fatalf("ConfigureAgy unknown: %v", err)
	}
	if resUnknown.Available || resUnknown.Reason != "agy_auth_unknown" || resUnknown.LoggedIn != nil {
		t.Fatalf("expected available=false reason=agy_auth_unknown logged_in=nil, got %+v", resUnknown)
	}
	resSuspended, err := ConfigureAgy(t.Context(), writeCfg(t, "suspended"), AgyActivationEnabled, nil)
	if err != nil {
		t.Fatal(err)
	}
	const wantDenial = "PERMISSION_DENIED (code 403): This service has been disabled in this account for violation of Terms of Service."
	if resSuspended.Available || resSuspended.Reason != "agy_auth_unknown" || resSuspended.LoggedIn != nil || resSuspended.Message != wantDenial {
		t.Fatalf("models ToS denial must preserve main unavailable status and CLI first-line message, got %+v", resSuspended)
	}

	// 2) Signed out must report agy_signed_out with LoggedIn == false.
	resSignedOut, err := ConfigureAgy(context.Background(), writeCfg(t, "signed_out"), AgyActivationEnabled, nil)
	if err != nil {
		t.Fatalf("ConfigureAgy signed_out: %v", err)
	}
	if resSignedOut.Available || resSignedOut.Reason != "agy_signed_out" || resSignedOut.LoggedIn == nil || *resSignedOut.LoggedIn {
		t.Fatalf("expected available=false reason=agy_signed_out logged_in=false, got %+v", resSignedOut)
	}

	// 3) Signed in with isolated account flags succeeds and enables channel.
	resSignedIn, err := ConfigureAgy(context.Background(), writeCfg(t, "signed_in"), AgyActivationEnabled, nil)
	if err != nil {
		t.Fatalf("ConfigureAgy signed_in: %v", err)
	}
	if !resSignedIn.Available || !resSignedIn.Enabled || resSignedIn.Reason != "ready" || resSignedIn.LoggedIn == nil || !*resSignedIn.LoggedIn {
		t.Fatalf("expected ready & enabled, got %+v", resSignedIn)
	}

	if _, err := os.Lstat(filepath.Join(newerAgyDir, "invoked")); err == nil {
		t.Fatal("unexpected invocation of newer agy on PATH")
	} else if !os.IsNotExist(err) {
		t.Fatalf("check newer agy invocation marker: %v", err)
	}
}
