#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# 保留无参和成对 PNG 的入口。仅在明确指定时从曲线重建母图。
if [[ "$#" -eq 1 && "$1" == "--from-formula" ]]; then
  from_formula=true
elif [[ "$#" -eq 0 || "$#" -eq 2 ]]; then
  from_formula=false
else
  echo "用法：bash ./scripts/generate-app-icons.sh [--from-formula | <浅色母图> <深色母图>]" >&2
  exit 2
fi

DEFAULT_MASTER="$ROOT_DIR/ios/MimiRemote/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-ios-marketing-1024x1024@1x.png"
DEFAULT_DARK_MASTER="$ROOT_DIR/ios/MimiRemote/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-ios-dark-1024x1024.png"
MASTER_PATH="${1-$DEFAULT_MASTER}"
DARK_MASTER_PATH="${2-$DEFAULT_DARK_MASTER}"

if ! command -v sips >/dev/null 2>&1; then
  echo "缺少 macOS 系统命令：sips" >&2
  exit 1
fi

validate_master() {
  local master_path="$1"
  local metadata

  if [[ ! -f "$master_path" ]]; then
    echo "找不到 AppIcon 母图：$master_path" >&2
    exit 1
  fi
  metadata="$(sips -g pixelWidth -g pixelHeight -g hasAlpha "$master_path")"
  if [[ "$metadata" != *"pixelWidth: 1024"* || "$metadata" != *"pixelHeight: 1024"* ]]; then
    echo "AppIcon 母图必须是 1024×1024：$master_path" >&2
    exit 1
  fi
  if [[ "$metadata" != *"hasAlpha: no"* ]]; then
    echo "AppIcon 母图不能包含 Alpha 通道：$master_path" >&2
    exit 1
  fi
}

temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/mimi-app-icons.XXXXXX")"
trap 'rm -rf -- "$temp_dir"' EXIT
if [[ "$from_formula" == true ]]; then
  design="$ROOT_DIR/artifacts/designs/mi-loop"
  node "$design/draw.cjs" --check
  swift "$design/render.swift" "$temp_dir"
  MASTER_PATH="$temp_dir/light.png"
  DARK_MASTER_PATH="$temp_dir/dark.png"
fi

# 两版先同时校验，再写入资源，避免无效深色母图留下只更新了一半的图标。
validate_master "$MASTER_PATH"
validate_master "$DARK_MASTER_PATH"
cp "$MASTER_PATH" "$temp_dir/master.png"
cp "$DARK_MASTER_PATH" "$temp_dir/dark-master.png"

generate_icon() {
  local target_path="$1"
  local pixel_size="$2"

  mkdir -p "$(dirname "$target_path")"
  sips --resampleHeightWidth "$pixel_size" "$pixel_size" "$temp_dir/master.png" \
    --out "$target_path" >/dev/null
}

# 先完成需要额外编码器的两种格式，失败时不触碰已有应用资源。
if [[ "$from_formula" == true ]]; then
  generate_icon "$temp_dir/web.png" 256
  python3 -B - "$temp_dir" <<'PY'
from pathlib import Path
import sys

from PIL import Image

folder = Path(sys.argv[1])
with Image.open(folder / "web.png") as image:
    image.save(folder / "app-icon-256.webp", lossless=True)
with Image.open(folder / "master.png") as image:
    sizes = [(n, n) for n in (16, 20, 24, 32, 40, 48, 64, 128, 256)]
    image.convert("RGBA").save(folder / "mimi-remote.ico", sizes=sizes)
for tray_icon in ("mimi-remote-tray-white", "mimi-remote-tray-black"):
    with Image.open(folder / f"{tray_icon}-master.png") as image:
        image.save(folder / f"{tray_icon}.ico", sizes=[(n, n) for n in (16, 20, 24, 32, 40, 48, 64, 128, 256)])
PY
fi

# iOS 18+ 由系统从两张 1024 母图生成所需尺寸，并按桌面图标外观选择深浅色。
ios_icon_dir="$ROOT_DIR/ios/MimiRemote/Resources/Assets.xcassets/AppIcon.appiconset"
cp "$temp_dir/master.png" "$ios_icon_dir/AppIcon-ios-marketing-1024x1024@1x.png"
cp "$temp_dir/dark-master.png" "$ios_icon_dir/AppIcon-ios-dark-1024x1024.png"

mac_targets=(
  "AppIconMac-16x16.png:16"
  "AppIconMac-16x16@2x.png:32"
  "AppIconMac-32x32.png:32"
  "AppIconMac-32x32@2x.png:64"
  "AppIconMac-128x128.png:128"
  "AppIconMac-128x128@2x.png:256"
  "AppIconMac-256x256.png:256"
  "AppIconMac-256x256@2x.png:512"
  "AppIconMac-512x512.png:512"
  "AppIconMac-512x512@2x.png:1024"
)
mac_icon_dirs=(
  "$ROOT_DIR/ios/MimiRemote/Resources/Assets.xcassets/AppIconMac.appiconset"
  "$ROOT_DIR/macos/MimiRemoteMac/Resources/Assets.xcassets/AppIcon.appiconset"
)
for mac_icon_dir in "${mac_icon_dirs[@]}"; do
  for target in "${mac_targets[@]}"; do
    IFS=: read -r filename pixel_size <<<"$target"
    generate_icon "$mac_icon_dir/$filename" "$pixel_size"
  done
done

# Web 安装图标与原生 AppIcon 共用品牌母图，避免不同入口继续展示旧版本。
cp "$temp_dir/master.png" "$ROOT_DIR/web/assets/app-icon.png"
generate_icon "$ROOT_DIR/web/assets/apple-touch-icon.png" 180
generate_icon "$ROOT_DIR/web/assets/favicon.png" 64
if [[ "$from_formula" == true ]]; then
  # PNG 旧入口带方底，不能覆盖连接页和 Widget 的透明模板。
  activity_dir="$ROOT_DIR/ios/MimiRemote/WidgetExtension/WidgetAssets.xcassets/LiveActivityAppIcon.imageset"
  cp "$temp_dir/LiveActivityAppIcon@2x.png" "$temp_dir/LiveActivityAppIcon@3x.png" "$activity_dir/"
  # 开屏会放大到 196 pt，直接沿用相同轮廓的矢量模板。
  cp "$design/Mimi-MenuBar.svg" "$ROOT_DIR/ios/MimiRemote/Resources/Assets.xcassets/LaunchLoop.imageset/LaunchLoop.svg"
  cp "$temp_dir/dmg-background.png" "$ROOT_DIR/scripts/assets/macos-installer/"
  cp "$temp_dir/app-icon-256.webp" "$ROOT_DIR/web/assets/"
  cp "$temp_dir/mimi-remote.ico" "$ROOT_DIR/packaging/windows/"
  cp "$temp_dir/mimi-remote-tray-white.ico" "$ROOT_DIR/packaging/windows/"
  cp "$temp_dir/mimi-remote-tray-black.ico" "$ROOT_DIR/packaging/windows/"
  # 菜单栏模板与 Linux 回退图共用同一回环轮廓；无参旧入口不覆盖它们。
  menubar_dir="$ROOT_DIR/macos/MimiRemoteMac/Resources/Assets.xcassets/MimiMenuBarIcon.imageset"
  for suffix in "" "@2x" "@3x"; do
    cp "$temp_dir/MimiMenuBarIcon$suffix.png" "$menubar_dir/MimiMenuBarIcon$suffix.png"
  done
  cp "$temp_dir/mimi.png" "$ROOT_DIR/cmd/mimi-remote-tray/assets/mimi.png"
fi

echo "AppIcon 已生成。"
