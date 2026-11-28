#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
TMP="$(mktemp -d)/AppIcon.iconset"
swift scripts/dev/make-icon.swift "$TMP"
iconutil -c icns "$TMP" -o Sources/CCBar/Resources/AppIcon.icns
cp "$TMP/icon_256x256@2x.png" docs/images/icon.png
echo "✓ Sources/CCBar/Resources/AppIcon.icns"
