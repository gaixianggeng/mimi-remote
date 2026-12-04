package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"path/filepath"

	"github.com/gaixianggeng/mimi-remote/internal/config"
)

func validateBootstrapFlags(fs *flag.FlagSet, platform string, bootstrap, noPair, asJSON bool, root string) error {
	if !bootstrap && !flagSetByCaller(fs, "lan-enabled") && !flagSetByCaller(fs, "require-existing") {
		return nil
	}
	if !bootstrap || platform != "windows" || !noPair || !asJSON || !flagSetByCaller(fs, "lan-enabled") {
		return invalidOnboardingRequest(errors.New("安装器必须显式选择局域网策略并使用安全启动模式"))
	}
	allowed := map[string]bool{"installer-bootstrap": true, "lan-enabled": true, "no-pair": true, "json": true, "wait": true, "scan-root": true, "require-existing": true}
	valid := true
	fs.Visit(func(f *flag.Flag) { valid = valid && allowed[f.Name] })
	if !valid || (flagSetByCaller(fs, "scan-root") && !filepath.IsAbs(root)) {
		return invalidOnboardingRequest(errors.New("安装器只能确认一个明确选择的绝对目录"))
	}
	return nil
}

func installerWorkspaceConfirmed(path, legacy string) bool {
	snapshot := readInstallerConfigSnapshot(path, legacy)
	return snapshot.Configured && snapshot.Confirmed && snapshot.Code == ""
}

func writeInstallerLANChoice(path, legacy string, out io.Writer) error {
	snapshot := readInstallerConfigSnapshot(path, legacy)
	if !snapshot.Configured || snapshot.Code != "" {
		return errors.New("无法读取已保存的局域网设置")
	}
	_, err := fmt.Fprintln(out, snapshot.Config.Network.AllowLAN)
	return err
}

func readInstallerConfigSnapshot(path, legacy string) config.PreflightSnapshot {
	snapshot := config.ReadPreflightSnapshot(path)
	// 新配置只有确实缺失且没有诊断时，才允许只读回退到旧默认配置。
	if !snapshot.Configured && snapshot.Code == "" {
		return config.ReadPreflightSnapshot(legacy)
	}
	return snapshot
}
