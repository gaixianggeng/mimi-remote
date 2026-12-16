package codexhistory

import (
	"database/sql"
	"testing"
)

func TestDesktopSettingsAreScopedAndOnlyReturnKnownCategories(t *testing.T) {
	home := t.TempDir()
	cwd := t.TempDir()
	dbPath := createTestStateDB(t, home,
		`CREATE TABLE threads (id TEXT PRIMARY KEY, cwd TEXT, sandbox_policy TEXT, approval_mode TEXT, model TEXT);`)
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec(`INSERT INTO threads VALUES
          ('full',?1,'{"type":"disabled"}','never','gpt-6'),
          ('limited',?1,'{"type":"workspace-write","extra":"ignored"}','on-request','model'),
          ('managed',?1,'{"type":"managed","file_system":{"entries":[]}}','on-request',null),
          ('view',?1,'{"type":"readOnly"}','on-request','gpt-6'),
          ('unknown',?1,'{"type":"custom"}','never','invalid model');`, cwd); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct{ id, cwd, model, access string }{
		{"full", cwd, "gpt-6", "fullAccess"},
		{"limited", cwd, "model", "workspaceWrite"},
		{"managed", cwd, "", "managed"},
		{"view", cwd, "gpt-6", "readOnly"},
		{"full", t.TempDir(), "", ""},
		{"missing", cwd, "", ""},
		{"unknown", cwd, "", ""},
	} {
		if got := LookupDesktopSettings(home, tc.id, tc.cwd); got != (DesktopSettings{Model: tc.model, Access: tc.access}) {
			t.Errorf("%s: unexpected saved settings: %+v", tc.id, got)
		}
	}
}
