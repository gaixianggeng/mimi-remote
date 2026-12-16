//go:build !windows

package setup

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/agybridge"
	"github.com/gaixianggeng/mimi-remote/internal/claudebridge"
	"github.com/gaixianggeng/mimi-remote/internal/config"
	"github.com/gaixianggeng/mimi-remote/internal/config/configtest"
)

// A shim can leave both a grandchild and an inherited output descriptor.
// Cancellation must reap the group before its delayed write, with no delay to
// the final report. The marker belongs only to this test's sandbox.
func TestPreflightHungCandidateDoesNotLeaveChild(t *testing.T) {
	dir := preflightSandbox(t)
	pin := filepath.Join(dir, "codex")
	const script = "#!/bin/sh\ncd \"$HOME\" || exit 1\n: > started\n( /bin/sleep 1; : > escaped ) &\nwait\n"
	if err := os.WriteFile(pin, []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	result := make(chan PreflightObservation, 1)
	go func() {
		result <- inspectPreflightRuntime(ctx, "codex", config.Config{AppServer: config.AppServerConfig{Transport: "local"}}, pin, PreflightHost{})
	}()
	for {
		if _, err := os.Stat(filepath.Join(dir, "started")); err == nil {
			break
		}
		select {
		case <-ctx.Done():
			t.Fatal("fixture shim never started")
		case <-time.After(10 * time.Millisecond):
		}
	}
	cancel()
	select {
	case obs := <-result:
		if obs.Code != "probe_timeout" {
			t.Fatalf("cancelled probe: %q", obs.Code)
		}
	case <-time.After(500 * time.Millisecond):
		t.Fatal("cancelled probe held the request open")
	}
	time.Sleep(1100 * time.Millisecond)
	if _, err := os.Stat(filepath.Join(dir, "escaped")); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("descendant survived cancellation")
	}
}

func TestPreflightRuntimeOnlyExecutesVersionAndScrubsPickerPath(t *testing.T) {
	home := preflightSandbox(t)
	t.Setenv("CODEX_HOME", "")
	t.Setenv("AGENTD_CODEX_BIN", "/bin/echo")
	pin := filepath.Join(home, "private-picker-name")
	// Only the explicit picker is permitted to run, and only in inspect mode.
	script := "#!/bin/sh\nif [ -f \"$CODEX_HOME\" ] && [ \"$#:$1\" = '1:--version' ]; then echo 'codex-cli 0.155.0'; else : > \"$HOME/unexpected-command\"; exit 1; fi\n"
	if err := os.WriteFile(pin, []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	cfg := config.Config{AppServer: config.AppServerConfig{Transport: "local"}}
	obs := observePreflightMember(t.Context(), "assistant_codex", cfg, pin, PreflightHost{})
	if obs.Source != "pin" || obs.Code != "runtime_probe_failed" || obs.Available != nil || obs.DetectedVersion != "0.155.0" || len(obs.Candidates) != 1 || obs.Candidates[0].Outcome != "selected" {
		t.Fatal("unexpected pinned runtime observation")
	}
	if strings.Contains(obs.Candidates[0].Path, home) || strings.Contains(obs.Candidates[0].Path, "private-picker-name") {
		t.Fatal("picker path leaked")
	}
	// A current daemon outage takes precedence over local account evidence.
	t.Setenv("AGENTD_CODEX_BIN", "")
	cfg.Codex.Bin = pin
	host := PreflightHost{Accounts: map[string]string{"codex": "upstream_unavailable"}}
	obs = observePreflightMember(t.Context(), "assistant_codex", cfg, "", host)
	if obs.Code != "codex_upstream_unavailable" || obs.Available == nil || *obs.Available {
		t.Fatal("reported an unusable upstream as eligible")
	}
	if _, err := os.Stat(filepath.Join(home, "unexpected-command")); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("unexpected CLI invocation")
	}
}

func TestPreflightChecksAgyAdapterVersion(t *testing.T) {
	dir := preflightSandbox(t)
	path := filepath.Join(dir, "fixture-adapter")
	for _, tc := range []struct{ version, want string }{
		{"", "agy_adapter_missing"}, {"0.0.1", "agy_adapter_missing"}, {"0.1.0", ""},
	} {
		body := "#!/bin/sh\necho '{\"version\":\"" + tc.version + "\",\"methods\":[\"initialize\"]}'\n"
		if err := os.WriteFile(path, []byte(body), 0700); err != nil {
			t.Fatal(err)
		}
		_, got := preflightAdapter(t.Context(), "agy", config.Config{Agy: config.AgyConfig{AdapterBin: path}}, "", "linux")
		if got != tc.want {
			t.Errorf("version %q: got %q, want %q", tc.version, got, tc.want)
		}
	}
}

func TestPreflightCodexAccountGuidanceReachesReport(t *testing.T) {
	for _, tc := range []struct {
		name, hostAccount, code, detail string
		available                       *bool
		fileKey, ssh                    bool
	}{
		{name: "missing file leaves Keychain uncertainty", code: "runtime_probe_failed", detail: "codex login status"},
		{name: "stored API key", available: knownAvailability(true), detail: "尚未验证密钥", fileKey: true},
		{name: "cached API key", hostAccount: PreflightCodexAPIKeyUnverified, available: knownAvailability(true), detail: "尚未验证密钥"},
		{name: "confirmed signed out", hostAccount: "signed_out", available: knownAvailability(false), code: "codex_signed_out", detail: "请按说明登录 Codex", fileKey: true},
		{name: "SSH does not borrow local key", code: "codex_upstream_unavailable", detail: "无法连接 Codex 服务", fileKey: true, ssh: true},
		{name: "cached SSH API key", hostAccount: PreflightCodexAPIKeyUnverified, available: knownAvailability(true), detail: "尚未验证密钥", ssh: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			home := preflightSandbox(t)
			t.Setenv("CODEX_HOME", "")
			const secret = "private-fixture-only-api-key"
			const binaryName = "private-codex-fixture-path"
			binary := filepath.Join(home, binaryName)
			t.Setenv("AGENTD_CODEX_BIN", binary)
			script := "#!/bin/sh\n[ \"$#:$1\" = '1:--version' ] || exit 1\necho 'codex-cli 0.155.0'\n"
			if err := os.WriteFile(binary, []byte(script), 0700); err != nil {
				t.Fatal(err)
			}
			if tc.fileKey {
				dir := filepath.Join(home, ".codex")
				if err := os.Mkdir(dir, 0700); err != nil {
					t.Fatal(err)
				}
				configtest.CreatePrivateFile(t, filepath.Join(dir, "auth.json"), []byte(`{"auth_mode":"apikey","OPENAI_API_KEY":"`+secret+`"}`))
			}
			var progressRow PreflightCheck
			report := InspectPreflight(t.Context(), PreflightOptions{ConfigPath: filepath.Join(home, "absent-config.json"), ScanRoot: home}, PreflightProbes{
				Platform: "linux",
				Member: func(ctx context.Context, id string, _ config.Config, _ string, _ PreflightHost) PreflightObservation {
					if id == "assistant_claude" {
						return PreflightObservation{Code: "runtime_probe_failed", codexAccountHint: codexPreflightLoginUnknown}
					}
					if id != "assistant_codex" {
						return unavailable("probe_timeout")
					}
					cfg := config.Config{AppServer: config.AppServerConfig{Transport: "local"}}
					if tc.ssh {
						cfg.AppServer.Transport = "ssh"
					}
					return inspectPreflightRuntime(ctx, "codex", cfg, "", PreflightHost{Accounts: map[string]string{"codex": tc.hostAccount}})
				},
			}, func(row PreflightCheck) {
				if row.ID == "assistant_codex" {
					progressRow = row
				}
				if row.ID == "assistant_claude" && strings.Contains(row.Detail, "codex login") {
					t.Fatal("another assistant received the Codex hint")
				}
			})
			raw, err := json.Marshal(report)
			if err != nil {
				t.Fatal(err)
			}
			if bytes.Contains(raw, []byte(secret)) || bytes.Contains(raw, []byte(binaryName)) {
				t.Fatal("report exposed credential or candidate path")
			}
			for _, row := range report.Checks {
				if row.ID != "assistant_codex" {
					continue
				}
				if row.Code != tc.code || !strings.Contains(row.Detail, tc.detail) || row.Available == nil {
					t.Fatalf("unexpected report row: %+v", row)
				}
				if row.Detail != progressRow.Detail || row.State != progressRow.State {
					t.Fatal("the final streamed check disagrees with the report")
				}
				if tc.code == "" && (row.State != "ok" || row.Fix != nil) {
					t.Fatal("available, unverified authentication changed the report contract")
				}
				got := *row.Available
				if (got == nil) != (tc.available == nil) || got != nil && *got != *tc.available {
					t.Fatal("incorrect account availability")
				}
				return
			}
			t.Fatal("missing Codex row")
		})
	}
}

func TestPreflightLinuxUnbundledAdapterIsOptional(t *testing.T) {
	for _, tc := range []struct{ name, standard, missing string }{
		{"agy", agybridge.AdapterName, "agy_adapter_missing"},
		{"claude", claudebridge.BinaryName, "claude_bridge_missing"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := preflightSandbox(t)
			t.Setenv(agybridge.AgyBinaryEnvKey, "")
			t.Setenv(claudeBinaryEnvKey, "")
			cfg := config.Config{
				Agy:    config.AgyConfig{AdapterBin: agybridge.AdapterName},
				Claude: config.ClaudeConfig{BridgeBin: claudebridge.BinaryName},
			}
			assertCode := func(platform, override, want string) {
				t.Helper()
				if _, got := preflightAdapter(t.Context(), tc.name, cfg, override, platform); got != want {
					t.Fatalf("platform %s: code %q, want %q", platform, got, want)
				}
			}
			assertCode("linux", "", "runtime_unsupported_platform")
			assertCode("darwin", "", tc.missing)
			assertCode("linux", filepath.Join(dir, "selected-cli"), tc.missing)
			row := PreflightCheck{ID: "assistant_" + tc.name, Enabled: knownAvailability(true)}
			row.finish(&PreflightReport{Stage: "setup"}, "runtime_unsupported_platform")
			if row.State != "optional" || row.Blocking || row.Fix == nil || row.Fix.Kind != "skip" || row.Fix.URL != "" {
				t.Fatal("unbundled platform did not offer a nonblocking skip")
			}
			noAdapter := cfg
			noAdapter.Agy.AdapterBin = filepath.Join(dir, "explicit-missing-adapter")
			noAdapter.Claude.BridgeBin = noAdapter.Agy.AdapterBin
			if _, got := preflightAdapter(t.Context(), tc.name, noAdapter, "", "linux"); got != tc.missing {
				t.Fatalf("explicit adapter failure was hidden: %q", got)
			}
			// A present default adapter with wrong permissions is broken, not absent.
			if err := os.WriteFile(filepath.Join(dir, tc.standard), []byte("unusable"), 0600); err != nil {
				t.Fatal(err)
			}
			assertCode("linux", "", tc.missing)
		})
	}
}
