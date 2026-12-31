package main

import "testing"

func TestWindowsTrayIconFollowsTaskbarTheme(t *testing.T) {
	if got := windowsTrayIconFileName(false); got != "mimi-remote-tray-white.ico" {
		t.Fatalf("dark taskbar icon = %q", got)
	}
	if got := windowsTrayIconFileName(true); got != "mimi-remote-tray-black.ico" {
		t.Fatalf("light taskbar icon = %q", got)
	}
}
