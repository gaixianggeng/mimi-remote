package codexhistory

import (
	"context"
	"database/sql"
	"os"
	"path/filepath"
	"time"
)

// RecentActivity 只读最近的目录和时间，不读取标题、消息或 rollout，也不触发历史诊断扫描。
// 返回值尚未做项目授权校验，只允许在本机聚合。
func RecentActivity(ctx context.Context, home string) map[string]time.Time {
	path := filepath.Join(home, "state_5.sqlite")
	info, err := os.Stat(path)
	if err != nil || !info.Mode().IsRegular() || !filepath.IsAbs(home) {
		return nil
	}
	dsn, err := sqliteReadOnlyDSN(path)
	if err != nil {
		return nil
	}
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil
	}
	defer db.Close()
	ctx, cancel := context.WithTimeout(ctx, 100*time.Millisecond)
	defer cancel()
	rows, err := db.QueryContext(ctx, `SELECT cwd, updated_at_ms FROM threads
		WHERE archived=0 AND length(cwd) BETWEEN 1 AND 8192 ORDER BY updated_at_ms DESC LIMIT 512`)
	if err != nil {
		// 早期的 Codex 表只保存 Unix 秒。
		rows, err = db.QueryContext(ctx, `SELECT cwd, updated_at*1000 FROM threads
			WHERE archived=0 AND length(cwd) BETWEEN 1 AND 8192 ORDER BY updated_at DESC LIMIT 512`)
	}
	if err != nil {
		return nil
	}
	defer rows.Close()
	result := make(map[string]time.Time)
	for rows.Next() {
		var cwd string
		var ms int64
		if rows.Scan(&cwd, &ms) == nil && ms > 0 && result[cwd].IsZero() {
			result[cwd] = time.UnixMilli(ms).UTC()
		}
	}
	return result
}
