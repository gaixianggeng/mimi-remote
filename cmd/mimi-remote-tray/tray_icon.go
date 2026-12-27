package main

func windowsTrayIconFileName(lightTaskbar bool) string {
	if lightTaskbar {
		return "mimi-remote-tray-black.ico"
	}
	return "mimi-remote-tray-white.ico"
}
