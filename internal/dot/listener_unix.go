//go:build darwin || linux

package dot

import (
	"errors"
	"net"
	"os"
	"path/filepath"
	"syscall"
)

func privateListener(path string) (net.Listener, error) {
	dir := filepath.Dir(path)
	info, err := os.Lstat(dir)
	if err != nil || !filepath.IsAbs(path) || filepath.Clean(path) != path || !info.IsDir() || info.Mode().Perm() != 0700 ||
		info.Sys().(*syscall.Stat_t).Uid != uint32(os.Geteuid()) {
		return nil, errors.New("Dot socket requires a private 0700 directory owned by the current user")
	}
	// Do not remove an existing socket, even if the address appears stale.
	listener, err := net.Listen("unix", path)
	if err != nil {
		return nil, errors.New("cannot bind private Dot socket; check path length and existing listeners")
	}
	if err := os.Chmod(path, 0600); err != nil {
		listener.Close()
		return nil, errors.New("cannot secure private Dot socket")
	}
	return listener, nil
}
