#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT="$ROOT_DIR/ios/MimiRemote/MimiRemote.xcodeproj"
SCHEME="MimiRemote"
IOS_BUNDLE_ID="${IOS_BUNDLE_ID:-com.gaixianggeng.mimi}"
IOS_WIDGET_BUNDLE_ID="${IOS_WIDGET_BUNDLE_ID:-com.gaixianggeng.mimi.carstatuswidget}"
IOS_NOTIFICATION_BUNDLE_ID="${IOS_NOTIFICATION_BUNDLE_ID:-com.gaixianggeng.mimi.notificationservice}"
IOS_TESTFLIGHT_UPLOAD="${IOS_TESTFLIGHT_UPLOAD:-1}"
IOS_TESTFLIGHT_VALIDATE="${IOS_TESTFLIGHT_VALIDATE:-0}"
TESTFLIGHT_WHATS_NEW="${TESTFLIGHT_WHATS_NEW:-}"
IOS_ASC_BUILD_NUMBER_MODE="${IOS_ASC_BUILD_NUMBER_MODE:-off}"

fail() {
  echo "ios-testflight-ci: $1" >&2
  exit 1
}

require_env() {
  [[ -n "${!1:-}" ]] || fail "$1 is required"
}

case "$IOS_ASC_BUILD_NUMBER_MODE" in
  off|shadow|enforce) ;;
  *) fail "IOS_ASC_BUILD_NUMBER_MODE must be off, shadow or enforce" ;;
esac

run_asc_build_number_shadow() {
  local phase="$1"
  local local_build="$2"
  local expected_build="$3"
  local shadow_output
  local shadow_suggested

  [[ "$IOS_ASC_BUILD_NUMBER_MODE" != "off" ]] || return 0

  # 第一阶段只做影子核对：Ruby 仍是实际构建号的唯一来源。shadow 模式下
  # asc 不可用、查询失败或结果不一致都会写日志但不改变 Archive/上传行为；
  # 稳定后可切 enforce，把同一检查升级为发布门禁。
  if shadow_output="$(
    bash "$ROOT_DIR/scripts/ios_asc_cli.sh" next-build-number \
      --bundle-id "$IOS_BUNDLE_ID" \
      --version "$marketing_version" \
      --build "$local_build"
  )"; then
    printf '%s\n' "$shadow_output"
  else
    printf 'ASC_CLI_SHADOW_PHASE=%s\n' "$phase"
    printf 'ASC_CLI_SHADOW_STATUS=error\n'
    if [[ "$IOS_ASC_BUILD_NUMBER_MODE" == "enforce" ]]; then
      fail "asc shadow query failed during $phase"
    fi
    echo "ios-testflight-ci: warning: asc shadow query failed during $phase; keep Ruby preflight result" >&2
    return 0
  fi

  shadow_suggested="$(
    printf '%s\n' "$shadow_output" \
      | awk -F= '/^ASC_CLI_SUGGESTED_BUILD_NUMBER=/{print $2; exit}'
  )"
  if [[ ! "$shadow_suggested" =~ ^[0-9]+$ ]]; then
    printf 'ASC_CLI_SHADOW_PHASE=%s\n' "$phase"
    printf 'ASC_CLI_SHADOW_STATUS=invalid-output\n'
    if [[ "$IOS_ASC_BUILD_NUMBER_MODE" == "enforce" ]]; then
      fail "asc shadow output is invalid during $phase"
    fi
    echo "ios-testflight-ci: warning: asc shadow output is invalid during $phase; keep Ruby preflight result" >&2
    return 0
  fi

  printf 'ASC_CLI_SHADOW_PHASE=%s\n' "$phase"
  printf 'ASC_CLI_SHADOW_EXPECTED_BUILD_NUMBER=%s\n' "$expected_build"
  if [[ "$shadow_suggested" == "$expected_build" ]]; then
    printf 'ASC_CLI_SHADOW_STATUS=match\n'
    return 0
  fi

  printf 'ASC_CLI_SHADOW_STATUS=mismatch\n'
  if [[ "$IOS_ASC_BUILD_NUMBER_MODE" == "enforce" ]]; then
    fail "asc shadow mismatch during $phase: ruby=$expected_build asc=$shadow_suggested"
  fi
  echo "ios-testflight-ci: warning: asc shadow mismatch during $phase: ruby=$expected_build asc=$shadow_suggested; keep Ruby preflight result" >&2
}

toolchain_swift_lib_root() {
  local swiftc_path
  swiftc_path="$(xcrun --find swiftc)"
  [[ -n "$swiftc_path" && -x "$swiftc_path" ]] \
    || fail "unable to resolve active Xcode toolchain swiftc"
  printf '%s/lib\n' "$(dirname "$(dirname "$swiftc_path")")"
}

macho_arch_uuids() {
  xcrun dwarfdump --uuid "$1" \
    | awk '$1 == "UUID:" && $2 ~ /^[0-9A-Fa-f-]+$/ && $3 ~ /^\([A-Za-z0-9_]+\)$/ {
        arch = $3
        gsub(/^\(|\)$/, "", arch)
        print arch " " toupper($2)
      }' \
    | sort -u
}

macho_arch_build_fingerprint() {
  local binary="$1"
  local arch="$2"
  xcrun vtool -arch "$arch" -show-build "$binary" \
    | awk '
        $1 == "cmd" { cmd = $2; platform = "" }
        $1 == "platform" { platform = $2 }
        $1 == "sdk" { print (cmd ? cmd : "UNKNOWN") " " (platform ? platform : "NONE") " " $2 }
      ' \
    | sort -u
}

# Xcode 随附的 Swift 向后兼容运行库（例如 Swift 6.2 的 libswiftCompatibilitySpan.dylib）
# 由 Apple 预编译打包在工具链内，其 LC_BUILD_VERSION SDK 可能滞后于同版 Xcode 的最新
# iOS SDK（如 Xcode 27.3 / SDK 27.3 内置的该库为 sdk 27.0）。
# 这里不放宽普通框架或业务二进制校验，仅在同时满足以下条件时放行：
# 1. 归档内文件不是符号链接，且路径严格位于主 App 或其 PlugIns 扩展的 Frameworks/libswift*.dylib；
# 2. 能在当前已校验 Xcode 工具链的 usr/lib/swift{,-*}/iphoneos/ 找到同名原文件；
# 3. 归档内每个架构切片都具备 LC_UUID，且每个切片的 (arch, LC_UUID) 与
#    (cmd, platform, sdk) 都与该工具链原文件精确一致（仅允许 iOS 平台切片）。
verify_xcode_swift_runtime_dylib() {
  local candidate="$1"
  local relative_binary="$2"
  local toolchain_lib_root="$3"
  local dylib_name
  local candidate_archs
  local candidate_uuids
  local uuid_archs
  local toolchain_dir
  local toolchain_dylib
  local toolchain_uuids
  local arch
  local uuid
  local candidate_fp
  local toolchain_fp
  local fp_line
  local slice_count
  local matched

  [[ ! -L "$candidate" ]] || return 1
  if [[ ! "$relative_binary" =~ ^Products/Applications/MimiRemote\.app/(PlugIns/[^/]+\.appex/)?Frameworks/libswift[A-Za-z0-9_]+\.dylib$ ]]; then
    return 1
  fi
  dylib_name="$(basename "$relative_binary")"

  candidate_archs="$(xcrun lipo -archs "$candidate" | tr ' ' '\n' | awk 'NF' | sort -u)"
  [[ -n "$candidate_archs" ]] || return 1
  candidate_uuids="$(macho_arch_uuids "$candidate")"
  [[ -n "$candidate_uuids" ]] || return 1
  uuid_archs="$(printf '%s\n' "$candidate_uuids" | awk '{ print $1 }' | sort)"
  [[ "$candidate_archs" == "$uuid_archs" ]] || return 1

  for toolchain_dir in "$toolchain_lib_root"/swift/iphoneos "$toolchain_lib_root"/swift-*/iphoneos; do
    [[ -d "$toolchain_dir" ]] || continue
    toolchain_dylib="$toolchain_dir/$dylib_name"
    [[ -f "$toolchain_dylib" ]] || continue

    toolchain_uuids="$(macho_arch_uuids "$toolchain_dylib")"
    [[ -n "$toolchain_uuids" ]] || continue

    slice_count=0
    matched=1
    while IFS=' ' read -r arch uuid; do
      [[ -n "$arch" && -n "$uuid" ]] || continue
      slice_count=$((slice_count + 1))
      if ! printf '%s\n' "$toolchain_uuids" | grep -Fqx -- "$arch $uuid"; then
        matched=0
        break
      fi
      candidate_fp="$(macho_arch_build_fingerprint "$candidate" "$arch")"
      toolchain_fp="$(macho_arch_build_fingerprint "$toolchain_dylib" "$arch")"
      if [[ -z "$candidate_fp" || "$candidate_fp" != "$toolchain_fp" ]]; then
        matched=0
        break
      fi
      while IFS= read -r fp_line; do
        case "$fp_line" in
          "LC_BUILD_VERSION IOS "*|"LC_VERSION_MIN_IPHONEOS NONE "*) ;;
          *)
            matched=0
            break
            ;;
        esac
      done <<< "$candidate_fp"
      [[ "$matched" == "1" ]] || break
    done <<< "$candidate_uuids"

    if [[ "$matched" == "1" ]] && (( slice_count > 0 )); then
      printf '%s\n' "${toolchain_dylib#"$toolchain_lib_root/"}"
      return 0
    fi
  done

  return 1
}

audit_archive_macho_binaries() {
  local archive="$1"
  local sdk_version="$2"
  local toolchain_lib_root="${3:-}"
  local macho_count=0
  local candidate
  local file_type
  local relative_binary
  local macho_sdks
  local macho_sdk
  local mismatched_sdk
  local matched_toolchain_rel

  while IFS= read -r -d '' candidate; do
    file_type="$(file -b "$candidate")"
    [[ "$file_type" == *"Mach-O"* ]] || continue
    macho_count=$((macho_count + 1))
    relative_binary="${candidate#"$archive/"}"
    macho_sdks="$(
      xcrun vtool -show-build "$candidate" \
        | awk '$1 == "sdk" { print $2 }' \
        | sort -u
    )"
    [[ -n "$macho_sdks" ]] || fail "$relative_binary has no LC_BUILD_VERSION SDK"
    mismatched_sdk=""
    while IFS= read -r macho_sdk; do
      if [[ "$macho_sdk" != "$sdk_version" ]]; then
        mismatched_sdk="$macho_sdk"
        break
      fi
    done <<< "$macho_sdks"
    if [[ -n "$mismatched_sdk" ]]; then
      if [[ -z "$toolchain_lib_root" ]]; then
        toolchain_lib_root="$(toolchain_swift_lib_root)"
      fi
      if matched_toolchain_rel="$(verify_xcode_swift_runtime_dylib "$candidate" "$relative_binary" "$toolchain_lib_root")"; then
        echo "ios-testflight-ci: audited Mach-O $relative_binary sdk=$macho_sdks (verified Xcode Swift runtime: $matched_toolchain_rel)"
        continue
      fi
      fail "$relative_binary SDK mismatch: expected=$sdk_version actual=$mismatched_sdk"
    fi
    echo "ios-testflight-ci: audited Mach-O $relative_binary sdk=$macho_sdks"
  done < <(find "$archive/Products/Applications" -type f -perm -111 -print0)
  (( macho_count > 0 )) || fail "no Mach-O binaries found in archive"
}

if [[ "${IOS_TESTFLIGHT_CI_LIB_ONLY:-0}" == "1" ]]; then
  return 0 2>/dev/null || exit 0
fi

for command in git ruby bash go xcodebuild xcrun plutil find file sw_vers awk sort grep tr codesign; do
  command -v "$command" >/dev/null 2>&1 || fail "missing command: $command"
done
for key in RUNNER_TEMP DEVELOPMENT_TEAM APP_STORE_CONNECT_API_KEY_ID APP_STORE_CONNECT_API_ISSUER_ID APP_STORE_CONNECT_API_KEY_PATH IOS_SIGNING_KEYCHAIN_PATH IOS_CODE_SIGN_IDENTITY IOS_PROVISIONING_PROFILE_SPECIFIER IOS_WIDGET_PROVISIONING_PROFILE_SPECIFIER IOS_NOTIFICATION_PROVISIONING_PROFILE_SPECIFIER; do
  require_env "$key"
done
case "$IOS_TESTFLIGHT_UPLOAD:$IOS_TESTFLIGHT_VALIDATE" in
  1:0|0:1) ;;
  *) fail "choose exactly one mode: upload or validate" ;;
esac
if [[ "$IOS_TESTFLIGHT_UPLOAD" == "1" ]]; then
  require_env TESTFLIGHT_BETA_GROUP_ID
  [[ -n "$TESTFLIGHT_WHATS_NEW" ]] || fail "TESTFLIGHT_WHATS_NEW is required"
fi
[[ -f "$PROJECT/project.pbxproj" ]] || fail "Xcode project not found: $PROJECT"
[[ -f "$ROOT_DIR/scripts/ios_asc_build_number_preflight.rb" ]] || fail "missing build-number preflight"
[[ -f "$ROOT_DIR/scripts/distribute_internal_build.rb" ]] || fail "missing distribution script"

# 正式发布必须记录并校验“宿主系统 + Xcode + SDK”完整组合。只检查
# xcodebuild -version 不够，因为 Beta macOS 也会写入归档的 BuildMachineOSBuild。
host_os_version="$(sw_vers -productVersion)"
host_os_build="$(sw_vers -buildVersion)"
xcode_version="$(xcodebuild -version | sed -n '1s/^Xcode //p')"
xcode_build="$(xcodebuild -version | sed -n '2s/^Build version //p')"
sdk_version="$(xcrun --sdk iphoneos --show-sdk-version)"
sdk_build="$(xcrun --sdk iphoneos --show-sdk-build-version)"

check_expected() {
  local variable_name="$1"
  local actual="$2"
  local label="$3"
  local expected="${!variable_name:-}"
  [[ -z "$expected" || "$actual" == "$expected" ]] \
    || fail "$label mismatch: expected=$expected actual=$actual"
}

check_expected IOS_RELEASE_EXPECTED_MACOS_VERSION "$host_os_version" "macOS version"
check_expected IOS_RELEASE_EXPECTED_MACOS_BUILD "$host_os_build" "macOS build"
check_expected IOS_RELEASE_EXPECTED_XCODE_VERSION "$xcode_version" "Xcode version"
check_expected IOS_RELEASE_EXPECTED_XCODE_BUILD "$xcode_build" "Xcode build"
check_expected IOS_RELEASE_EXPECTED_SDK_VERSION "$sdk_version" "iOS SDK version"
check_expected IOS_RELEASE_EXPECTED_SDK_BUILD "$sdk_build" "iOS SDK build"
if [[ -n "${IOS_RELEASE_EXPECTED_MACOS_MAJOR:-}" ]]; then
  [[ "$host_os_version" == "$IOS_RELEASE_EXPECTED_MACOS_MAJOR".* ]] \
    || fail "macOS major mismatch: expected=$IOS_RELEASE_EXPECTED_MACOS_MAJOR actual=$host_os_version"
fi
echo "ios-testflight-ci: host macOS=$host_os_version ($host_os_build)"
echo "ios-testflight-ci: toolchain Xcode=$xcode_version ($xcode_build) SDK=$sdk_version ($sdk_build)"

# 本地执行器会提供干净 worktree；入口再检查一次，避免发布时混入临时改动。
git -C "$ROOT_DIR" diff --quiet
git -C "$ROOT_DIR" diff --cached --quiet
bash "$ROOT_DIR/scripts/check-ios-privacy-manifest.sh"

# Tailcat XCFramework 是本地生成产物，不进入 Git。发布时必须从仓库固定的
# Tailcat 版本重新生成；否则 App 虽能安装，但实验开关会因缺少桥接库而不可用。
GOTOOLCHAIN=auto bash "$ROOT_DIR/scripts/build-tailcat-mobile.sh"

settings="$(
  xcodebuild \
    -project "$PROJECT" \
    -target MimiRemote \
    -configuration Release \
    -showBuildSettings
)"
# 不能在首个匹配后退出 awk。settings 较大且 pipefail 开启时，提前关闭管道会让
# printf 收到 SIGPIPE，使发布在归档前误判失败。
marketing_version="$(printf '%s\n' "$settings" | awk -F= '!found && /^[[:space:]]*MARKETING_VERSION[[:space:]]*=/{gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2; found=1}')"
current_build="$(printf '%s\n' "$settings" | awk -F= '!found && /^[[:space:]]*CURRENT_PROJECT_VERSION[[:space:]]*=/{gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2; found=1}')"
[[ -n "$marketing_version" ]] || fail "MARKETING_VERSION not found"
[[ "$current_build" =~ ^[0-9]+$ ]] || fail "CURRENT_PROJECT_VERSION must be an integer"

# 构建前先问 ASC，避免沿用 GitHub run number 号段或归档后才发现重复号。
preflight="$(
  ruby "$ROOT_DIR/scripts/ios_asc_build_number_preflight.rb" \
    --bundle-id "$IOS_BUNDLE_ID" \
    --version "$marketing_version" \
    --build "$current_build"
)"
printf '%s\n' "$preflight"
build_number="$(printf '%s\n' "$preflight" | awk -F= '/^ASC_SUGGESTED_BUILD_NUMBER=/{print $2; exit}')"
[[ "$build_number" =~ ^[0-9]+$ ]] || fail "suggested build number must be an integer"
run_asc_build_number_shadow "before-archive" "$current_build" "$build_number"

output="$RUNNER_TEMP/mimi-testflight/$marketing_version-$build_number"
archive="$output/MimiRemote.xcarchive"
export_path="$output/export"
export_options="$output/ExportOptions.plist"
rm -rf "$output"
mkdir -p "$output"

cat > "$export_options" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>signingStyle</key><string>manual</string>
  <key>teamID</key><string>$DEVELOPMENT_TEAM</string>
  <key>provisioningProfiles</key>
  <dict>
    <key>$IOS_BUNDLE_ID</key><string>$IOS_PROVISIONING_PROFILE_SPECIFIER</string>
    <key>$IOS_WIDGET_BUNDLE_ID</key><string>$IOS_WIDGET_PROVISIONING_PROFILE_SPECIFIER</string>
    <key>$IOS_NOTIFICATION_BUNDLE_ID</key><string>$IOS_NOTIFICATION_PROVISIONING_PROFILE_SPECIFIER</string>
  </dict>
</dict>
</plist>
PLIST

echo "ios-testflight-ci: archive $IOS_BUNDLE_ID $marketing_version ($build_number)"
# a2ui 的 A2UISchemaGeneratorPlugin 在无头归档环境需要跳过插件交互确认（依赖已按 commit 锁定）。
xcodebuild archive \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$archive" \
  -skipPackagePluginValidation \
  DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  MARKETING_VERSION="$marketing_version" \
  CURRENT_PROJECT_VERSION="$build_number" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="$IOS_CODE_SIGN_IDENTITY" \
  IOS_PROVISIONING_PROFILE_SPECIFIER="$IOS_PROVISIONING_PROFILE_SPECIFIER" \
  IOS_WIDGET_PROVISIONING_PROFILE_SPECIFIER="$IOS_WIDGET_PROVISIONING_PROFILE_SPECIFIER" \
  IOS_NOTIFICATION_PROVISIONING_PROFILE_SPECIFIER="$IOS_NOTIFICATION_PROVISIONING_PROFILE_SPECIFIER" \
  OTHER_CODE_SIGN_FLAGS="--keychain $IOS_SIGNING_KEYCHAIN_PATH" \
  -quiet

archive_info="$archive/Products/Applications/MimiRemote.app/Info.plist"
[[ -f "$archive_info" ]] || fail "archive app Info.plist not found"
[[ "$(plutil -extract CFBundleIdentifier raw -o - "$archive_info")" == "$IOS_BUNDLE_ID" ]] || fail "archive bundle id mismatch"
[[ "$(plutil -extract CFBundleShortVersionString raw -o - "$archive_info")" == "$marketing_version" ]] || fail "archive version mismatch"
[[ "$(plutil -extract CFBundleVersion raw -o - "$archive_info")" == "$build_number" ]] || fail "archive build mismatch"
[[ "$(plutil -extract ITSAppUsesNonExemptEncryption raw -o - "$archive_info")" == "false" ]] || fail "encryption declaration must be false"
# 入口已正式常显，不能再上传依赖旧开关的隐藏入口归档。
if plutil -extract MimiManagedConnectionEntry raw -o - "$archive_info" >/dev/null 2>&1; then
  fail "archive still contains the retired managed connection entry flag"
fi

widget_path="$archive/Products/Applications/MimiRemote.app/PlugIns/MimiCarStatusWidget.appex"
widget_info="$widget_path/Info.plist"
[[ -f "$widget_info" ]] || fail "archive widget Info.plist not found"
[[ "$(plutil -extract CFBundleIdentifier raw -o - "$widget_info")" == "$IOS_WIDGET_BUNDLE_ID" ]] || fail "archive widget bundle id mismatch"
[[ "$(plutil -extract CFBundleShortVersionString raw -o - "$widget_info")" == "$marketing_version" ]] || fail "archive widget version mismatch"
[[ "$(plutil -extract CFBundleVersion raw -o - "$widget_info")" == "$build_number" ]] || fail "archive widget build mismatch"

# 通知扩展（#418）在设备上把锁屏提醒改写成会话标题，标题只来自 App Group 缓存，
# 因此它和 Widget 一样必须进包、独立签名并共享 App Group。
notification_path="$archive/Products/Applications/MimiRemote.app/PlugIns/MimiNotificationService.appex"
notification_info="$notification_path/Info.plist"
[[ -f "$notification_info" ]] || fail "archive notification service Info.plist not found"
[[ "$(plutil -extract CFBundleIdentifier raw -o - "$notification_info")" == "$IOS_NOTIFICATION_BUNDLE_ID" ]] || fail "archive notification service bundle id mismatch"
[[ "$(plutil -extract CFBundleShortVersionString raw -o - "$notification_info")" == "$marketing_version" ]] || fail "archive notification service version mismatch"
[[ "$(plutil -extract CFBundleVersion raw -o - "$notification_info")" == "$build_number" ]] || fail "archive notification service build mismatch"

# 主 App、Widget 与通知扩展必须分别由各自 profile 签名，同时共享同一个 App Group。
# 这里审计最终归档签名，而不是只相信构建参数，防止 extension 被主 App profile 误签。
for signed_bundle in "$archive/Products/Applications/MimiRemote.app" "$widget_path" "$notification_path"; do
  entitlements_plist="$output/$(basename "$signed_bundle").entitlements.plist"
  codesign -d --entitlements :- "$signed_bundle" > "$entitlements_plist" 2>/dev/null
  app_groups="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.application-groups' "$entitlements_plist" 2>/dev/null || true)"
  [[ "$app_groups" == *"group.com.gaixianggeng.mimi"* ]] \
    || fail "$(basename "$signed_bundle") missing shared App Group entitlement"
done
echo "ios-testflight-ci: archive toolchain BuildMachineOSBuild=$(plutil -extract BuildMachineOSBuild raw -o - "$archive_info") DTXcodeBuild=$(plutil -extract DTXcodeBuild raw -o - "$archive_info") DTSDKName=$(plutil -extract DTSDKName raw -o - "$archive_info")"

# 递归检查归档内所有 bundle 和 Mach-O，避免主 App 已切换正式 Xcode，
# 但 Frameworks、PlugIns 或复制进包的预编译二进制仍来自 Beta SDK。
bundle_count=0
while IFS= read -r -d '' plist; do
  bundle_xcode_build="$(plutil -extract DTXcodeBuild raw -o - "$plist" 2>/dev/null || true)"
  [[ -n "$bundle_xcode_build" ]] || continue
  bundle_count=$((bundle_count + 1))
  relative_plist="${plist#"$archive/"}"
  bundle_machine_build="$(plutil -extract BuildMachineOSBuild raw -o - "$plist" 2>/dev/null || true)"
  bundle_sdk_name="$(plutil -extract DTSDKName raw -o - "$plist" 2>/dev/null || true)"
  bundle_sdk_build="$(plutil -extract DTSDKBuild raw -o - "$plist" 2>/dev/null || true)"
  bundle_platform_build="$(plutil -extract DTPlatformBuild raw -o - "$plist" 2>/dev/null || true)"
  [[ "$bundle_machine_build" == "$host_os_build" ]] \
    || fail "$relative_plist BuildMachineOSBuild mismatch: $bundle_machine_build"
  [[ "$bundle_xcode_build" == "$xcode_build" ]] \
    || fail "$relative_plist DTXcodeBuild mismatch: $bundle_xcode_build"
  [[ "$bundle_sdk_name" == "iphoneos$sdk_version" ]] \
    || fail "$relative_plist DTSDKName mismatch: $bundle_sdk_name"
  [[ "$bundle_sdk_build" == "$sdk_build" ]] \
    || fail "$relative_plist DTSDKBuild mismatch: $bundle_sdk_build"
  [[ "$bundle_platform_build" == "$sdk_build" ]] \
    || fail "$relative_plist DTPlatformBuild mismatch: $bundle_platform_build"
  echo "ios-testflight-ci: audited bundle $relative_plist"
done < <(find "$archive/Products/Applications" -name Info.plist -type f -print0)
(( bundle_count > 0 )) || fail "no bundle toolchain metadata found in archive"

audit_archive_macho_binaries "$archive" "$sdk_version"

xcodebuild -exportArchive \
  -archivePath "$archive" \
  -exportPath "$export_path" \
  -exportOptionsPlist "$export_options" \
  -quiet

ipa_candidates=()
while IFS= read -r ipa; do
  ipa_candidates+=("$ipa")
done < <(find "$export_path" -maxdepth 1 -name '*.ipa' -type f -print)
[[ "${#ipa_candidates[@]}" == "1" ]] || fail "expected exactly one IPA"
ipa="${ipa_candidates[0]}"

# 上传前再次检查远端 build，发现竞争发布就停止并要求重新归档。
final_preflight="$(
  ruby "$ROOT_DIR/scripts/ios_asc_build_number_preflight.rb" \
    --bundle-id "$IOS_BUNDLE_ID" \
    --version "$marketing_version" \
    --build "$build_number"
)"
final_suggested="$(printf '%s\n' "$final_preflight" | awk -F= '/^ASC_SUGGESTED_BUILD_NUMBER=/{print $2; exit}')"
[[ "$final_suggested" == "$build_number" ]] || fail "remote build number changed during archive; rebuild with $final_suggested"
run_asc_build_number_shadow "before-upload" "$build_number" "$final_suggested"

if [[ "$IOS_TESTFLIGHT_VALIDATE" == "1" ]]; then
  echo "ios-testflight-ci: validate $IOS_BUNDLE_ID $marketing_version ($build_number)"
  xcrun altool --validate-app \
    --file "$ipa" \
    --apiKey "$APP_STORE_CONNECT_API_KEY_ID" \
    --apiIssuer "$APP_STORE_CONNECT_API_ISSUER_ID" \
    --p8-file-path "$APP_STORE_CONNECT_API_KEY_PATH"
else
  echo "ios-testflight-ci: upload $IOS_BUNDLE_ID $marketing_version ($build_number)"
  if [[ -n "${MIMI_NIGHTLY_STATE:-}" ]]; then
    # A lost altool response is ambiguous. Never allocate a replacement build
    # automatically, even if launchd or the host is restarted.
    [[ ! -e "$MIMI_NIGHTLY_STATE/accepted" ]] || fail "upload already accepted"
    (set -C; printf '%s %s\n' "$marketing_version" "$build_number" > "$MIMI_NIGHTLY_STATE/attempt")
  fi
  xcrun altool --upload-app \
    --file "$ipa" \
    --apiKey "$APP_STORE_CONNECT_API_KEY_ID" \
    --apiIssuer "$APP_STORE_CONNECT_API_ISSUER_ID" \
    --p8-file-path "$APP_STORE_CONNECT_API_KEY_PATH"
  if [[ -n "${MIMI_NIGHTLY_STATE:-}" ]]; then
    mv "$MIMI_NIGHTLY_STATE/attempt" "$MIMI_NIGHTLY_STATE/accepted"
  fi
  IOS_BUNDLE_ID="$IOS_BUNDLE_ID" \
  TESTFLIGHT_BETA_GROUP_ID="$TESTFLIGHT_BETA_GROUP_ID" \
  TESTFLIGHT_WHATS_NEW="$TESTFLIGHT_WHATS_NEW" \
    ruby "$ROOT_DIR/scripts/distribute_internal_build.rb" "$ipa"

  # Only the official manual Nightly fallback. Studio has its own receipt
  # queue. Ordinary iOS dispatches and local uploads remain internal.
  if [[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_EVENT_NAME:-}" == workflow_dispatch &&
        "${GITHUB_REPOSITORY:-}" == gaixianggeng/mimi-remote && "${GITHUB_REF:-}" == refs/heads/main &&
        "${GITHUB_WORKFLOW_REF:-}" == gaixianggeng/mimi-remote/.github/workflows/nightly.yml@refs/heads/main ]]; then
    if ! TESTFLIGHT_BETA_GROUP_ID="$TESTFLIGHT_BETA_GROUP_ID" TESTFLIGHT_WHATS_NEW="$TESTFLIGHT_WHATS_NEW" \
      ruby "$ROOT_DIR/scripts/ios_testflight_external.rb" --submit "$marketing_version" "$build_number"; then
      # The following workflow steps persist the successful upload evidence.
      # Do not turn an external review issue into a duplicate binary upload.
      echo "::warning::Nightly external distribution needs attention. Resume the existing build only."
      echo "External TestFlight submission not confirmed for $marketing_version ($build_number). Check Apple before resuming." >> "$GITHUB_STEP_SUMMARY"
    fi
  fi
fi

echo "ios-testflight-ci ok: mode=$([[ "$IOS_TESTFLIGHT_UPLOAD" == "1" ]] && printf upload || printf validate) version=$marketing_version build=$build_number ipa=$ipa"
