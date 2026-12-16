package codexhistory

import (
	"database/sql"
	"os"
	"path/filepath"
	"testing"

	_ "modernc.org/sqlite"
)

func createTestStateDB(t *testing.T, dir string, schema string, inserts ...string) string {
	t.Helper()
	dbPath := filepath.Join(dir, "state_5.sqlite")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("open test sqlite: %v", err)
	}
	defer db.Close()
	if _, err := db.Exec(schema); err != nil {
		t.Fatalf("create schema: %v", err)
	}
	for _, stmt := range inserts {
		if _, err := db.Exec(stmt); err != nil {
			t.Fatalf("seed row: %v", err)
		}
	}
	return dbPath
}

func TestLookupRolloutPathReadsSQLiteReadOnly(t *testing.T) {
	codexHome := t.TempDir()
	rolloutPath := filepath.Join(codexHome, "sessions", "2026", "rollout-thr-1.jsonl")
	if err := os.MkdirAll(filepath.Dir(rolloutPath), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(rolloutPath, []byte("{}\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	dbPath := createTestStateDB(
		t,
		codexHome,
		`create table threads (id text primary key, rollout_path text);`,
		`insert into threads (id, rollout_path) values ('thr-1', '`+rolloutPath+`');`,
		`insert into threads (id, rollout_path) values ('thr-rel', 'relative/rollout.jsonl');`,
		`insert into threads (id, rollout_path) values ('thr-empty', '');`,
	)
	if err := os.Chmod(dbPath, 0o400); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(dbPath, 0o600) })

	got, ok := LookupRolloutPath(codexHome, "thr-1")
	if !ok || got != rolloutPath {
		t.Fatalf("期望查到 rollout_path=%q，实际 got=%q ok=%v", rolloutPath, got, ok)
	}
	if got, ok := LookupRolloutPath(codexHome, "thr-missing"); ok || got != "" {
		t.Fatalf("不存在的 thread 不应命中：got=%q ok=%v", got, ok)
	}
	if got, ok := LookupRolloutPath(codexHome, "thr-rel"); ok || got != "" {
		t.Fatalf("相对路径必须拒绝：got=%q ok=%v", got, ok)
	}
	if got, ok := LookupRolloutPath(codexHome, "thr-empty"); ok || got != "" {
		t.Fatalf("空路径必须拒绝：got=%q ok=%v", got, ok)
	}
	if got, ok := LookupRolloutPath(t.TempDir(), "thr-1"); ok || got != "" {
		t.Fatalf("缺少 state_5.sqlite 时不应命中：got=%q ok=%v", got, ok)
	}
}

func TestLookupRolloutPathGracefullyHandlesLegacySchema(t *testing.T) {
	codexHome := t.TempDir()
	createTestStateDB(
		t,
		codexHome,
		`create table threads (id text primary key, title text);`,
		`insert into threads (id, title) values ('thr-legacy', 'hello');`,
	)
	if got, ok := LookupRolloutPath(codexHome, "thr-legacy"); ok || got != "" {
		t.Fatalf("旧表缺少 rollout_path 列时应安全降级：got=%q ok=%v", got, ok)
	}
}
