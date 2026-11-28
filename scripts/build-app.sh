#!/usr/bin/env bash
# 构建 cc-bar.app（ad-hoc 签名）。用法：
#   scripts/build-app.sh            # 本机架构 release
#   UNIVERSAL=1 scripts/build-app.sh  # arm64 + x86_64 通用包
#   INSTALL=1 scripts/build-app.sh    # 构建后复制到 /Applications
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${VERSION:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)}"
VERSION="${VERSION:-0.1.0}"
BUILD="$(git rev-list --count HEAD 2>/dev/null || echo 1)"

ARCH_FLAGS=()
if [[ "${UNIVERSAL:-0}" == "1" ]]; then
  ARCH_FLAGS=(--arch arm64 --arch x86_64)
fi

swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"}
BIN_DIR="$(swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)"

APP="build/cc-bar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/CCBar" "$APP/Contents/MacOS/CCBar"
strip -x "$APP/Contents/MacOS/CCBar" 2>/dev/null || true
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" \
  Sources/CCBar/Resources/Info.plist > "$APP/Contents/Info.plist"
if [[ -f Sources/CCBar/Resources/AppIcon.icns ]]; then
  cp Sources/CCBar/Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
fi

codesign --force --deep --sign - "$APP" >/dev/null
echo "✓ 已生成 $APP ($(du -sh "$APP" | cut -f1))"

if [[ "${INSTALL:-0}" == "1" ]]; then
  pkill -x CCBar 2>/dev/null || true
  for _ in {1..50}; do pgrep -x CCBar >/dev/null || break; sleep 0.1; done
  rm -rf /Applications/cc-bar.app
  cp -R "$APP" /Applications/
  echo "✓ 已安装到 /Applications/cc-bar.app"
  open /Applications/cc-bar.app
fi
