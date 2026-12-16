package codexhistory

import "testing"

func TestDesktopSettingsAreScopedAndOnlyReturnKnownCategories(t *testing.T) {
	home := t.TempDir()
	createTestStateDB(t, home,
		`CREATE TABLE threads (id TEXT PRIMARY KEY, cwd TEXT, sandbox_policy TEXT, approval_mode TEXT, model TEXT);`,
		`INSERT INTO threads VALUES
          ('full','/work','{"type":"disabled"}','never','gpt-6'),
          ('limited','/work','{"type":"workspace-write","extra":"ignored"}','on-request','model'),
          ('managed','/work','{"type":"managed","file_system":{"entries":[]}}','on-request',null),
          ('view','/work','{"type":"readOnly"}','on-request','gpt-6'),
          ('unknown','/work','{"type":"custom"}','never','invalid model');`)
	for _, tc := range []struct{ id, cwd, model, access string }{
		{"full", "/work", "gpt-6", "fullAccess"},
		{"limited", "/work", "model", "workspaceWrite"},
		{"managed", "/work", "", "managed"},
		{"view", "/work", "gpt-6", "readOnly"},
		{"full", "/other", "", ""},
		{"missing", "/work", "", ""},
		{"unknown", "/work", "", ""},
	} {
		if got := LookupDesktopSettings(home, tc.id, tc.cwd); got != (DesktopSettings{Model: tc.model, Access: tc.access}) {
			t.Errorf("%s: unexpected saved settings: %+v", tc.id, got)
		}
	}
}
