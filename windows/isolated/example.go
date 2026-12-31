// Synthetic state files for disposable Windows runner tests only.
package main

import (
	"errors"
	"os"
	"path/filepath"
	"runtime"

	"github.com/gaixianggeng/mimi-remote/internal/config"
)

func main() {
	if runtime.GOOS != "windows" || os.Getenv("GITHUB_ACTIONS") != "true" || os.Getenv("RUNNER_ENVIRONMENT") != "github-hosted" || os.Getenv("GITHUB_REPOSITORY") != "gaixianggeng/mimi-remote" || os.Getenv("GITHUB_EVENT_NAME") != "workflow_dispatch" || os.Getenv("MIMI_QA_EXPECTED_SESSION") == "" {
		os.Exit(2)
	}
	dir, err := os.UserConfigDir()
	if err != nil {
		os.Exit(3)
	}
	profile := filepath.Join(dir, "mimi-remote")
	example := filepath.Join(profile, "config.json")
	if err := config.CheckPrivatePermissions(example); err != nil {
		os.Exit(4)
	}
	if _, err := config.CheckCompanionPermissions(example); err != nil {
		os.Exit(5)
	}
	// Compare to a plain fixture with ordinary file inheritance under the disposable temp directory.
	temp := os.Getenv("RUNNER_TEMP")
	if temp == "" {
		os.Exit(6)
	}
	control := filepath.Join(temp, "fixture-comparison", "tailcat")
	if os.MkdirAll(control, 0700) != nil {
		os.Exit(7)
	}
	f := filepath.Join(control, "host.address")
	if _, err := os.Lstat(f); !errors.Is(err, os.ErrNotExist) {
		os.Exit(8)
	}
	if err := os.WriteFile(f, []byte("example"), 0600); err != nil {
		os.Exit(9)
	}
	_, ordinary := config.CheckCompanionPermissions(filepath.Join(filepath.Dir(control), "config.json"))
	target := filepath.Join(profile, "tailcat")
	for _, name := range []string{"host.address", "host.private.json", "clients.json", "managed-policy.json"} {
		path := filepath.Join(target, name)
		if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
			os.Exit(11)
		}
		body := []byte(`{"example":"preserve-on-upgrade"}`)
		if name == "clients.json" {
			body = []byte(`["synthetic-phone"]`)
		}
		if err := config.WritePrivateFile(path, body); err != nil {
			os.Exit(12)
		}
	}
	if _, err := config.CheckCompanionPermissions(example); err != nil {
		os.Exit(13)
	}
	if ordinary != nil {
		os.Exit(17)
	}
}
