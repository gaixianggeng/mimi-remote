//go:build windows

package main

import (
	"context"
	"errors"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var trayIsProcessInJob = windows.NewLazySystemDLL("kernel32.dll").NewProc("IsProcessInJob")

// JOBOBJECT_BASIC_PROCESS_ID_LIST starts with two DWORDs followed by ULONG_PTRs.
// Grow the snapshot if the broker starts more children while it is being read.
func trayJobProcessIDs(job windows.Handle) ([]uintptr, error) {
	const word = unsafe.Sizeof(uintptr(0))
	type header struct{ assigned, listed uint32 }
	const offset = unsafe.Sizeof(header{}) / word
	for capacity := uintptr(8); capacity <= 65536; capacity *= 2 {
		buf := make([]uintptr, offset+capacity)
		ptr := unsafe.Pointer(&buf[0])
		err := windows.QueryInformationJobObject(job, windows.JobObjectBasicProcessIdList,
			uintptr(ptr), uint32(uintptr(len(buf))*word), nil)
		if errors.Is(err, windows.ERROR_MORE_DATA) || errors.Is(err, windows.ERROR_INSUFFICIENT_BUFFER) {
			continue
		}
		if err != nil {
			return nil, err
		}
		info := (*header)(ptr)
		if info.listed == info.assigned && uintptr(info.listed) <= capacity {
			return buf[offset : offset+uintptr(info.listed)], nil
		}
	}
	return nil, errors.New("tray job process list too large")
}

func openTrayJobMember(job windows.Handle, pid uint32) (windows.Handle, error) {
	process, err := windows.OpenProcess(windows.SYNCHRONIZE|windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if errors.Is(err, windows.ERROR_INVALID_PARAMETER) {
		return 0, nil // The process exited before OpenProcess.
	}
	if err != nil {
		return 0, err
	}
	// Reject a recycled PID. Only the job itself is ever terminated.
	var member uint32
	ok, _, callErr := trayIsProcessInJob.Call(uintptr(process), uintptr(job), uintptr(unsafe.Pointer(&member)))
	if ok == 0 || member == 0 {
		windows.CloseHandle(process)
		if ok == 0 {
			return 0, callErr
		}
		return 0, nil
	}
	return process, nil
}

func waitForTrayJobMembers(members []windows.Handle, deadline time.Time) error {
	for _, process := range members {
		remaining := max(time.Until(deadline), 0)
		ms := uint32((remaining + time.Millisecond - 1) / time.Millisecond)
		res, err := windows.WaitForSingleObject(process, ms)
		if err != nil {
			return err
		}
		if res != windows.WAIT_OBJECT_0 {
			return errors.New("tray job member did not signal exit before deadline")
		}
	}
	return nil
}

// TerminateJobObject initiates asynchronous termination. The active count can
// reach zero before the last child handle signals. Pin the live members before
// requesting termination, then check both accounting and the actual handles.
func terminateTrayJob(job, iocp windows.Handle, key uintptr, deadline time.Time) error {
	pids, snapshotErr := trayJobProcessIDs(job)
	members := make([]windows.Handle, 0, len(pids))
	for _, pid := range pids {
		process, err := openTrayJobMember(job, uint32(pid))
		if err != nil {
			snapshotErr = err
			continue
		}
		if process != 0 {
			members = append(members, process)
		}
	}
	killErr := windows.TerminateJobObject(job, 1)
	drainErr := waitForTrayJobEmpty(context.Background(), job, iocp, key, deadline)
	waitErr := waitForTrayJobMembers(members, deadline)
	for _, process := range members {
		windows.CloseHandle(process)
	}
	return errors.Join(snapshotErr, killErr, drainErr, waitErr)
}
