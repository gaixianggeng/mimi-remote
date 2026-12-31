package httpapi

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/codexhistory"
)

// 只访问本机助手保存的索引，不唤醒 bridge、CLI 或远端 App Server。
func (r *Router) visitProjectActivity(ctx context.Context, visit func(string, string, time.Time)) {
	if home, ok := r.cfg.EffectiveLocalCodexHome(); ok && ctx.Err() == nil {
		for cwd, at := range codexhistory.RecentActivity(ctx, home) {
			visit(cwd, "codex", at)
		}
	}
	if ctx.Err() == nil {
		visitAgyActivity(ctx, r.cfg.Agy.Env, visit)
	}
	if ctx.Err() == nil {
		visitClaudeActivity(ctx, r.cfg.Claude.Env, visit)
	}
}

func pickerEnv(env map[string]string, key string) string {
	if value, ok := env[key]; ok {
		return value
	}
	return os.Getenv(key)
}

// 与 bridges/agy-acp/src/app.ts 的 defaultStateDir 保持一致。
func agyOverlayDir(env map[string]string) string {
	if dir := pickerEnv(env, "MIMI_AGY_ADAPTER_STATE_DIR"); dir != "" {
		return dir
	}
	base, _ := os.UserConfigDir()
	if runtime.GOOS != "darwin" && runtime.GOOS != "windows" {
		base = pickerEnv(env, "XDG_STATE_HOME")
		if base == "" {
			base = filepath.Join(pickerEnv(env, "HOME"), ".local", "state")
		}
	}
	return filepath.Join(base, "mimi-remote", "agy-adapter")
}

func visitAgyActivity(ctx context.Context, env map[string]string, visit func(string, string, time.Time)) {
	var overlay struct {
		Version  int
		Sessions map[string]struct {
			CWD                  string
			UpdatedAt, CreatedAt int64
			Archived             bool
		}
	}
	data := pickerReadFile(filepath.Join(agyOverlayDir(env), "overlay.json"), 4<<20)
	if json.Unmarshal(data, &overlay) != nil || overlay.Version != 1 {
		return
	}
	for _, session := range overlay.Sessions {
		if ctx.Err() != nil {
			return
		}
		if !session.Archived {
			visit(session.CWD, "agy", time.Unix(max(session.UpdatedAt, session.CreatedAt), 0).UTC())
		}
	}
}

func pickerReadDir(path string, limit int) []os.DirEntry {
	if !filepath.IsAbs(path) {
		return nil
	}
	info, err := os.Lstat(path)
	if err != nil || !info.IsDir() {
		return nil
	}
	dir, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer dir.Close()
	entries, _ := dir.ReadDir(limit)
	return entries
}

func pickerReadFile(path string, limit int64) []byte {
	info, err := os.Lstat(path)
	if err != nil || !filepath.IsAbs(path) || !info.Mode().IsRegular() || info.Size() > limit {
		return nil
	}
	file, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, limit+1))
	if err != nil || int64(len(data)) > limit {
		return nil
	}
	return data
}

func visitClaudeActivity(ctx context.Context, env map[string]string, visit func(string, string, time.Time)) {
	root := pickerEnv(env, "CLAUDE_CONFIG_DIR")
	if root == "" {
		home, _ := os.UserHomeDir()
		if env["HOME"] != "" {
			home = env["HOME"]
		}
		root = filepath.Join(home, ".claude")
	}
	root = filepath.Join(root, "projects")
	type transcript struct {
		path     string
		modified time.Time
	}
	var files []transcript
	for _, dir := range pickerReadDir(root, 256) {
		if ctx.Err() != nil || len(files) >= 2048 {
			break
		}
		if !dir.IsDir() {
			continue
		}
		sub := filepath.Join(root, dir.Name())
		for _, entry := range pickerReadDir(sub, 256) {
			if ctx.Err() != nil || len(files) >= 2048 {
				break
			}
			if !strings.HasSuffix(entry.Name(), ".jsonl") {
				continue
			}
			if info, err := entry.Info(); err == nil && info.Mode().IsRegular() {
				files = append(files, transcript{filepath.Join(sub, entry.Name()), info.ModTime()})
			}
		}
	}
	slices.SortFunc(files, func(a, b transcript) int { return b.modified.Compare(a.modified) })
	for _, file := range files[:min(len(files), 128)] {
		if ctx.Err() != nil {
			return
		}
		cwd, at := claudeTranscriptActivity(file.path)
		if cwd != "" {
			if at.IsZero() {
				at = file.modified
			}
			visit(cwd, "claude", at.UTC())
		}
	}
}

// 桌面端打开旧会话也会 touch 文件。首尾各取一个小窗口，以实际对话的时间为准。
// 不从 Claude 的有损编码目录名推断 cwd，也不将另一个 cwd 的时间附到首条记录上。
func claudeTranscriptActivity(path string) (string, time.Time) {
	file, err := os.Open(path)
	if err != nil {
		return "", time.Time{}
	}
	defer file.Close()
	const window = 32 << 10
	var buf [window]byte
	var cwd string
	var at time.Time
	read := func(offset int64) {
		n, _ := file.ReadAt(buf[:], offset)
		for line := range bytes.Lines(buf[:n]) {
			var event struct {
				CWD, Type, Timestamp string
				IsSidechain, IsMeta  bool
			}
			if json.Unmarshal(line, &event) != nil || event.IsSidechain || event.IsMeta || event.CWD == "" ||
				(event.Type != "assistant" && event.Type != "user") {
				continue
			}
			if cwd == "" {
				cwd = event.CWD
			}
			if t, err := time.Parse(time.RFC3339Nano, event.Timestamp); err == nil && t.After(at) {
				cwd, at = event.CWD, t
			}
		}
	}
	read(0)
	if info, err := file.Stat(); err == nil && info.Size() > window {
		read(info.Size() - window)
	}
	return cwd, at
}
