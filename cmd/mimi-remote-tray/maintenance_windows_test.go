//go:build windows

package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/windows"
)

func writeMarkerAtomically(path, content string) error {
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, []byte(content), 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func TestTrayBoundProcessHelper(t *testing.T) {
	sep := -1
	for i, arg := range os.Args {
		if arg == "--" {
			sep = i
			break
		}
	}
	if sep < 0 || sep+2 >= len(os.Args) || os.Args[sep+1] != "tray-bound-helper" {
		return
	}
	mode := os.Args[sep+2]
	args := os.Args[sep+3:]
	switch mode {
	case "echo":
		if len(args) != 1 {
			os.Exit(2)
		}
		_, _ = fmt.Fprintln(os.Stdout, args[0])
		os.Exit(0)
	case "touch":
		if len(args) != 1 {
			os.Exit(2)
		}
		if err := writeMarkerAtomically(args[0], "touched"); err != nil {
			os.Exit(3)
		}
		os.Exit(0)
	case "spawn-descendant", "spawn-and-exit":
		if len(args) != 1 {
			os.Exit(2)
		}
		selfExe, err := os.Executable()
		if err != nil {
			fmt.Fprintf(os.Stderr, "resolve helper executable: %v\n", err)
			os.Exit(3)
		}
		child := exec.Command(selfExe, "-test.run=^TestTrayBoundProcessHelper$", "--", "tray-bound-helper", "descendant", args[0])
		child.Stderr = os.Stderr
		if mode == "spawn-and-exit" {
			if err := writeMarkerAtomically(args[0]+".broker", strconv.Itoa(os.Getpid())); err != nil {
				os.Exit(3)
			}
			if err := child.Start(); err != nil {
				os.Exit(4)
			}
			_ = child.Process.Release()
			os.Exit(0)
		}
		if err := child.Run(); err != nil {
			fmt.Fprintf(os.Stderr, "run descendant helper: %v\n", err)
			os.Exit(4)
		}
		os.Exit(0)
	case "descendant":
		if len(args) != 1 {
			os.Exit(2)
		}
		// 由后代报告自己的 PID，确保握手完成时真实子进程已开始运行。
		if err := writeMarkerAtomically(args[0], strconv.Itoa(os.Getpid())); err != nil {
			fmt.Fprintf(os.Stderr, "write descendant PID marker: %v\n", err)
			os.Exit(3)
		}
		time.Sleep(time.Minute)
		os.Exit(0)
	case "modify":
		if len(args) != 3 {
			os.Exit(2)
		}
		startedMarker, proceedMarker, finishedMarker := args[0], args[1], args[2]
		if err := writeMarkerAtomically(startedMarker, "started"); err != nil {
			os.Exit(3)
		}
		deadline := time.Now().Add(15 * time.Second)
		for time.Now().Before(deadline) {
			if _, err := os.Stat(proceedMarker); err == nil {
				if err := writeMarkerAtomically(finishedMarker, "done"); err != nil {
					os.Exit(4)
				}
				os.Exit(0)
			}
			time.Sleep(25 * time.Millisecond)
		}
		os.Exit(5)
	default:
		os.Exit(2)
	}
}

func inspectNativeBrokerImage(t *testing.T, exePath string) pinnedBrokerImage {
	t.Helper()
	p, err := windows.UTF16PtrFromString(exePath)
	if err != nil {
		t.Fatal(err)
	}
	h, err := windows.CreateFile(
		p,
		windows.FILE_READ_ATTRIBUTES,
		windows.FILE_SHARE_READ,
		nil,
		windows.OPEN_EXISTING,
		windows.FILE_FLAG_OPEN_REPARSE_POINT,
		0,
	)
	if err != nil {
		t.Fatal(err)
	}
	defer windows.CloseHandle(h)
	var info windows.ByHandleFileInformation
	if err := windows.GetFileInformationByHandle(h, &info); err != nil {
		t.Fatal(err)
	}
	nativePath, err := trayFinalNativePathByHandle(h)
	if err != nil {
		t.Fatal(err)
	}
	return pinnedBrokerImage{
		Path:            exePath,
		NativeImagePath: nativePath,
		VolumeSerial:    info.VolumeSerialNumber,
		FileIndexHigh:   info.FileIndexHigh,
		FileIndexLow:    info.FileIndexLow,
	}
}

func TestBoundTrayBrokerVerifiesImageIdentityBeforeResume(t *testing.T) {
	selfExe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	workDir := t.TempDir()
	valid := inspectNativeBrokerImage(t, selfExe)

	stdout, _, exitCode, err := runBoundTrayProcess(
		context.Background(),
		valid,
		[]string{"-test.run=^TestTrayBoundProcessHelper$", "--", "tray-bound-helper", "echo", "bound-ok"},
		workDir,
		4096,
		4096,
	)
	if err != nil || exitCode != 0 || !strings.Contains(string(stdout), "bound-ok") {
		t.Fatalf("valid bound broker failed: exit=%d err=%v stdout=%q", exitCode, err, string(stdout))
	}

	allowedMarker := filepath.Join(workDir, "allowed marker.txt")
	_, _, exitCode, err = runBoundTrayProcess(
		context.Background(),
		valid,
		[]string{"-test.run=^TestTrayBoundProcessHelper$", "--", "tray-bound-helper", "touch", allowedMarker},
		workDir,
		4096,
		4096,
	)
	if err != nil || exitCode != 0 {
		t.Fatalf("valid bound helper touch failed: exit=%d err=%v", exitCode, err)
	}
	if _, statErr := os.Stat(allowedMarker); statErr != nil {
		t.Fatalf("valid bound helper did not create marker: %v", statErr)
	}

	// Mismatched file index must terminate suspended process BEFORE code runs.
	tampered := valid
	tampered.FileIndexLow ^= 1
	blockedMarker := filepath.Join(workDir, "should not exist.txt")
	_, _, _, err = runBoundTrayProcess(
		context.Background(),
		tampered,
		[]string{"-test.run=^TestTrayBoundProcessHelper$", "--", "tray-bound-helper", "touch", blockedMarker},
		workDir,
		4096,
		4096,
	)
	var maintErr *maintenanceError
	if !errors.As(err, &maintErr) || maintErr.Kind != maintenanceFailureIdentityMismatch {
		t.Fatalf("expected identity_mismatch for tampered file ID, got %v", err)
	}
	if _, statErr := os.Stat(blockedMarker); !errors.Is(statErr, os.ErrNotExist) {
		t.Fatalf("tampered suspended broker ran before identity rejection: statErr=%v", statErr)
	}

	// Mismatched native NT path must also fail closed before resume.
	tamperedPath := valid
	tamperedPath.NativeImagePath = `\Device\HarddiskVolume99\fake\agentd.exe`
	_, _, _, err = runBoundTrayProcess(
		context.Background(),
		tamperedPath,
		[]string{"-test.run=^TestTrayBoundProcessHelper$", "--", "tray-bound-helper", "touch", blockedMarker},
		workDir,
		4096,
		4096,
	)
	if !errors.As(err, &maintErr) || maintErr.Kind != maintenanceFailureIdentityMismatch {
		t.Fatalf("expected identity_mismatch for tampered native path, got %v", err)
	}
	if _, statErr := os.Stat(blockedMarker); !errors.Is(statErr, os.ErrNotExist) {
		t.Fatalf("tampered native path broker ran before identity rejection: statErr=%v", statErr)
	}
}

func TestBoundTrayBrokerTimeoutTerminatesEntireJobTreeBeforeReturning(t *testing.T) {
	checkTrayBrokerCancellation(t, "spawn-descendant")
}

func TestBoundTrayCancellationAfterBrokerExitWaitsForDescendant(t *testing.T) {
	checkTrayBrokerCancellation(t, "spawn-and-exit")
}

func checkTrayBrokerCancellation(t *testing.T, mode string) {
	t.Helper()
	selfExe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	valid := inspectNativeBrokerImage(t, selfExe)

	tempDir := t.TempDir()
	pidFile := filepath.Join(tempDir, "descendant.pid")

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	type runOutcome struct {
		exitCode int
		err      error
		stderr   []byte
	}
	done := make(chan runOutcome, 1)
	go func() {
		_, stderr, code, runErr := runBoundTrayProcess(
			ctx,
			valid,
			[]string{"-test.run=^TestTrayBoundProcessHelper$", "--", "tray-bound-helper", mode, pidFile},
			tempDir,
			4096,
			4096,
		)
		done <- runOutcome{exitCode: code, err: runErr, stderr: stderr}
	}()

	var descendantPID int
	waitDeadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(waitDeadline) {
		if raw, readErr := os.ReadFile(pidFile); readErr == nil {
			if parsed, parseErr := strconv.Atoi(strings.TrimSpace(string(raw))); parseErr == nil && parsed > 0 {
				descendantPID = parsed
				break
			}
		}
		select {
		case res := <-done:
			t.Fatalf("bound process exited before descendant PID handshake: code=%d err=%v stderr=%q", res.exitCode, res.err, res.stderr)
		case <-time.After(50 * time.Millisecond):
		}
	}
	if descendantPID <= 0 {
		cancel()
		res := <-done
		t.Fatalf("timed out waiting for descendant PID file: code=%d err=%v stderr=%q", res.exitCode, res.err, res.stderr)
	}

	if mode == "spawn-and-exit" {
		// Prove the broker has exited before cancellation. Its process object
		// stays referenced by the bound runner until the job is drained.
		raw, readErr := os.ReadFile(pidFile + ".broker")
		brokerPID, parseErr := strconv.ParseUint(string(raw), 10, 32)
		if readErr != nil || parseErr != nil || brokerPID == 0 {
			cancel()
			<-done
			t.Fatal("invalid broker handshake")
		}
		broker, openErr := windows.OpenProcess(windows.SYNCHRONIZE, false, uint32(brokerPID))
		if openErr != nil {
			cancel()
			<-done
			t.Fatalf("open broker: %v", openErr)
		}
		wait, waitErr := windows.WaitForSingleObject(broker, 5000)
		windows.CloseHandle(broker)
		if waitErr != nil || wait != windows.WAIT_OBJECT_0 {
			cancel()
			<-done
			t.Fatalf("broker did not exit first: wait=%d err=%v", wait, waitErr)
		}
	}

	// Open a handle to the live descendant BEFORE cancelling so Windows cannot
	// recycle the PID and we can assert it has already exited upon return.
	descendantHandle, err := windows.OpenProcess(windows.SYNCHRONIZE|windows.PROCESS_QUERY_LIMITED_INFORMATION|windows.PROCESS_TERMINATE, false, uint32(descendantPID))
	if err != nil {
		cancel()
		res := <-done
		t.Fatalf("open descendant PID %d: %v (broker code=%d err=%v stderr=%q)", descendantPID, err, res.exitCode, res.err, res.stderr)
	}
	defer func() {
		if res, _ := windows.WaitForSingleObject(descendantHandle, 0); res != windows.WAIT_OBJECT_0 {
			_ = windows.TerminateProcess(descendantHandle, 1)
		}
		_ = windows.CloseHandle(descendantHandle)
	}()
	if res, waitErr := windows.WaitForSingleObject(descendantHandle, 0); waitErr != nil || res != uint32(windows.WAIT_TIMEOUT) {
		cancel()
		outcome := <-done
		t.Fatalf("descendant PID %d was not alive before cancellation (wait=%d err=%v, broker code=%d err=%v stderr=%q)", descendantPID, res, waitErr, outcome.exitCode, outcome.err, outcome.stderr)
	}

	cancelStart := time.Now()
	cancel()
	res := <-done
	if !errors.Is(res.err, context.Canceled) {
		t.Fatalf("expected context.Canceled, got %v", res.err)
	}
	if res.err != context.Canceled {
		t.Fatalf("unexpected cleanup error alongside cancellation: %v", res.err)
	}
	if elapsed := time.Since(cancelStart); elapsed > 10*time.Second {
		t.Fatalf("job tree cancellation took too long: %v", elapsed)
	}
	if waitRes, waitErr := windows.WaitForSingleObject(descendantHandle, 0); waitErr != nil || waitRes != windows.WAIT_OBJECT_0 {
		t.Fatalf("descendant PID %d was still running after bound runner returned (wait=%d err=%v)", descendantPID, waitRes, waitErr)
	}
}

func TestBoundTrayModifyModeCompletesDespiteContextCancellation(t *testing.T) {
	selfExe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	valid := inspectNativeBrokerImage(t, selfExe)

	tempDir := filepath.Join(t.TempDir(), "modify handshake dir")
	if err := os.MkdirAll(tempDir, 0o700); err != nil {
		t.Fatal(err)
	}
	startedMarker := filepath.Join(tempDir, "started marker.txt")
	proceedMarker := filepath.Join(tempDir, "proceed marker.txt")
	finishedMarker := filepath.Join(tempDir, "finished marker.txt")

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	type runOutcome struct {
		exitCode int
		err      error
	}
	done := make(chan runOutcome, 1)
	go func() {
		_, _, code, runErr := runBoundTrayProcessWithMode(
			ctx,
			valid,
			[]string{"-test.run=^TestTrayBoundProcessHelper$", "--", "tray-bound-helper", "modify", startedMarker, proceedMarker, finishedMarker},
			tempDir,
			4096,
			4096,
			false,
		)
		done <- runOutcome{exitCode: code, err: runErr}
	}()

	startedFound := false
	waitDeadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(waitDeadline) {
		if _, statErr := os.Stat(startedMarker); statErr == nil {
			startedFound = true
			break
		}
		select {
		case res := <-done:
			t.Fatalf("modify-mode helper exited before start handshake: code=%d err=%v", res.exitCode, res.err)
		case <-time.After(25 * time.Millisecond):
		}
	}
	if !startedFound {
		_ = writeMarkerAtomically(proceedMarker, "abort")
		cancel()
		<-done
		t.Fatal("timed out waiting for modify-mode helper start handshake")
	}

	// Cancel caller context AFTER the start handshake; modify mode must keep
	// the helper alive until we explicitly signal it to proceed and finish.
	cancel()
	select {
	case res := <-done:
		t.Fatalf("modify mode aborted on post-launch cancel: code=%d err=%v", res.exitCode, res.err)
	case <-time.After(150 * time.Millisecond):
	}
	if err := writeMarkerAtomically(proceedMarker, "go"); err != nil {
		t.Fatal(err)
	}
	res := <-done
	if res.err != nil || res.exitCode != 0 {
		t.Fatalf("modify mode did not finish cleanly after cancel: code=%d err=%v", res.exitCode, res.err)
	}
	if _, statErr := os.Stat(finishedMarker); statErr != nil {
		t.Fatalf("modify mode process did not write finished marker: %v", statErr)
	}
}

func TestTrayJobMemberWaitRequiresEverySignal(t *testing.T) {
	var handles []windows.Handle
	for _, signaled := range []uint32{1, 0} {
		h, err := windows.CreateEvent(nil, 1, signaled, nil)
		if err != nil {
			t.Fatal(err)
		}
		defer windows.CloseHandle(h)
		handles = append(handles, h)
	}
	deadline := time.Now()
	if err := waitForTrayJobMembers(handles, deadline); err == nil {
		t.Fatal("a signaled broker must not hide an unsignaled child")
	}
	if err := windows.SetEvent(handles[1]); err != nil {
		t.Fatal(err)
	}
	if err := waitForTrayJobMembers(handles, deadline); err != nil {
		t.Fatalf("all signals are visible even at the deadline: %v", err)
	}
}

func TestTrayJobMemberRejectsProcessOutsideJob(t *testing.T) {
	empty, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer windows.CloseHandle(empty)
	h, err := openTrayJobMember(empty, uint32(os.Getpid()))
	if h != 0 {
		windows.CloseHandle(h)
		t.Fatal("unrelated process should never be waited on")
	}
	if err != nil {
		t.Fatal(err)
	}
}
