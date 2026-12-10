package codexhistory

import (
	"context"
	"database/sql"
	"path/filepath"
	"strings"
	"time"
)

const rolloutLookupTimeout = 500 * time.Millisecond

// LookupRolloutPath 以严格只读（mode=ro）方式从 CODEX_HOME 下的 state_5.sqlite 查询
// 指定 threadID 的 rollout_path。数据库缺失、旧表无该列、找不到记录或路径非法时一律返回 "", false。
func LookupRolloutPath(codexHome string, threadID string) (string, bool) {
	codexHome = strings.TrimSpace(codexHome)
	threadID = strings.TrimSpace(threadID)
	if codexHome == "" || threadID == "" {
		return "", false
	}
	dbPath := filepath.Join(codexHome, "state_5.sqlite")
	if _, err := statFileFunc(dbPath); err != nil {
		return "", false
	}
	path, err := querySQLiteRolloutPath(dbPath, threadID)
	if err != nil {
		return "", false
	}
	path = strings.TrimSpace(path)
	if path == "" || !filepath.IsAbs(path) {
		return "", false
	}
	return path, true
}

func querySQLiteRolloutPath(databasePath string, threadID string) (string, error) {
	dsn, err := sqliteReadOnlyDSN(databasePath)
	if err != nil {
		return "", err
	}
	database, err := sql.Open("sqlite", dsn)
	if err != nil {
		return "", err
	}
	database.SetMaxOpenConns(1)
	defer database.Close()

	ctx, cancel := context.WithTimeout(context.Background(), rolloutLookupTimeout)
	defer cancel()

	var rolloutPath sql.NullString
	err = database.QueryRowContext(ctx, "select rollout_path from threads where id = ? limit 1", threadID).Scan(&rolloutPath)
	if err != nil || !rolloutPath.Valid {
		return "", err
	}
	return rolloutPath.String, nil
}
