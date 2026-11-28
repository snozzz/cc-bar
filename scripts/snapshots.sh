#!/usr/bin/env bash
# 用演示数据离屏渲染界面截图到 docs/images（不包含任何真实账号信息）
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release >/dev/null
OUT="$(mktemp -d)"
CCBAR_DEMO=1 CCBAR_SNAPSHOT="$OUT" "$(swift build -c release --show-bin-path)/CCBar"
mkdir -p docs/images
for f in claude-light claude-dark codex-light antigravity-dark settings-light add-claude-light manage-light; do
  cp "$OUT/$f.png" "docs/images/$f.png"
done
rm -rf "$OUT"
echo "✓ docs/images 已更新"
