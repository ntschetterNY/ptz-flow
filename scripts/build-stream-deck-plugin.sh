#!/usr/bin/env bash
# Builds the PTZ Flow Stream Deck plugin into build/io.github.ntschetterny.ptzflow.streamDeckPlugin.
# Usage: scripts/build-stream-deck-plugin.sh [version] [--install]
#   version    e.g. 0.6.0 or v0.6.0 (default: AppVersion.current), written into the plugin's manifest
#   --install  open the finished file, so Stream Deck offers to install it
# Needs Node.js 20 or later (brew install node). No Elgato account or Marketplace needed.
set -euo pipefail
cd "$(dirname "$0")/.."

INSTALL=0
VERSION=""
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
    *) VERSION="$arg" ;;
  esac
done
VERSION="${VERSION:-$(sed -n 's/.*static let current = "\(.*\)".*/\1/p' Sources/PTZFlowCore/AppVersion.swift)}"
VERSION="${VERSION#v}"
# Stream Deck wants four numbers: 0.6.0 -> 0.6.0.0
PLUGIN_VERSION="$VERSION"
while [ "$(echo "$PLUGIN_VERSION" | tr -cd '.' | wc -c | tr -d ' ')" -lt 3 ]; do PLUGIN_VERSION="$PLUGIN_VERSION.0"; done

cd stream-deck
npm ci --no-audit --no-fund
npm run build
mkdir -p ../build
npx streamdeck pack io.github.ntschetterny.ptzflow.sdPlugin --output ../build --force --version "$PLUGIN_VERSION" --no-update-check
cd ..

OUT="build/io.github.ntschetterny.ptzflow.streamDeckPlugin"
echo "Built $OUT (version $PLUGIN_VERSION)"
if [ "$INSTALL" = 1 ]; then open "$OUT"; fi
