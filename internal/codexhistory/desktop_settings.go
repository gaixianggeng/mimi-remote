package codexhistory

import (
	"context"
	"database/sql"
	"encoding/json"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// DesktopSettings describes the last persisted turn, never the permission choice for a new request.
// Only a model identifier and a coarse access category may leave the host.
type DesktopSettings struct {
	Model  string `json:"model,omitempty"`
	Access string `json:"access,omitempty"`
}

var desktopModelID = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9._:/-]{0,95}$`)

func LookupDesktopSettings(home, threadID, cwd string) DesktopSettings {
	var settings DesktopSettings
	if !filepath.IsAbs(home) || !filepath.IsAbs(cwd) || strings.TrimSpace(threadID) == "" {
		return settings
	}
	dsn, err := sqliteReadOnlyDSN(filepath.Join(home, "state_5.sqlite"))
	if err != nil {
		return settings
	}
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return settings
	}
	defer db.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	var model, policy, approval sql.NullString
	err = db.QueryRowContext(ctx, `SELECT model, sandbox_policy, approval_mode FROM threads
        WHERE id = ? AND cwd = ? AND length(sandbox_policy) <= 65536 LIMIT 1`, threadID, cwd).Scan(&model, &policy, &approval)
	if err != nil {
		return settings
	}
	if desktopModelID.MatchString(model.String) {
		settings.Model = model.String
	}
	var sandbox struct {
		Type string `json:"type"`
	}
	if json.Unmarshal([]byte(policy.String), &sandbox) != nil {
		return settings
	}
	// Newer Codex versions persist a permission profile in sandbox_policy.
	// A managed profile can contain arbitrary path rules, so do not infer workspace access.
	switch sandbox.Type {
	case "disabled", "danger-full-access", "dangerFullAccess":
		if approval.String == "never" {
			settings.Access = "fullAccess"
		} else {
			settings.Access = "sandboxDisabled"
		}
	case "workspace-write", "workspaceWrite":
		settings.Access = "workspaceWrite"
	case "read-only", "readOnly":
		settings.Access = "readOnly"
	case "managed":
		settings.Access = "managed"
	}
	return settings
}
