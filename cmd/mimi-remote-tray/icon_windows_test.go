//go:build windows

package main

import (
	"path/filepath"
	"runtime"
	"testing"
)

func TestWindowsTrayIconsCanBeLoaded(t *testing.T) {
	_, sourceFile, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("cannot locate icon test source")
	}
	for _, name := range []string{"mimi-remote.ico", "mimi-remote-tray-white.ico", "mimi-remote-tray-black.ico"} {
		iconPath := filepath.Join(
			filepath.Dir(sourceFile),
			"..",
			"..",
			"packaging",
			"windows",
			name,
		)
		icon := loadIconFromPath(iconPath)
		if icon == 0 {
			t.Fatalf("Windows could not load the packaged icon: %s", iconPath)
		}
		procDestroyIcon.Call(icon)
	}
}
