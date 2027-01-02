//go:build darwin || linux

package dot

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestDotPrivateSocket(t *testing.T) {
	// Unix domain sockets have a short path limit on Darwin.
	dir, err := os.MkdirTemp("/tmp", "dot-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	path := filepath.Join(dir, "mcp.sock")
	reject := func(p string) {
		t.Helper()
		if l, e := privateListener(p); e == nil {
			l.Close()
			t.Fatal("unexpectedly opened a listener")
		}
	}
	if err := os.Chmod(dir, 0755); err != nil {
		t.Fatal(err)
	}
	reject(path)
	if err := os.Chmod(dir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(dir, filepath.Join(dir, "link")); err != nil {
		t.Fatal(err)
	}
	reject(filepath.Join(dir, "link", "mcp.sock"))
	srv, err := Start(context.Background(), path, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()
	if st, err := os.Lstat(path); err != nil || st.Mode().Perm() != 0600 || st.Mode()&os.ModeSocket == 0 {
		t.Fatal("invalid socket mode")
	}
	reject(path)
	if _, err := os.Lstat(path); err != nil {
		t.Fatal("removed existing listener")
	}
	srv.Close()
	if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("socket left behind")
	}
}
