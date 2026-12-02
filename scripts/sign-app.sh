#!/usr/bin/env bash
# Signs Chrupio.app with the hardened runtime: helper binaries first, then the app with scripts/Chrupio.entitlements.
# Used by scripts/build-app.sh.
#
# Usage: scripts/sign-app.sh <Chrupio.app> <identity>
#   <identity>  "-" for ad hoc (the default build), or a codesigning identity name.
set -euo pipefail
cd "$(dirname "$0")/.."

[[ $# -eq 2 ]] || { echo "usage: $0 <Chrupio.app> <identity>" >&2; exit 2; }
APP="${1%/}"; IDENTITY="$2"
OPTS=(--force --options runtime --sign "$IDENTITY")

for helper in MacOS/chrupio-mcp Helpers/whisper-cli Helpers/whisper-server; do
  echo "  signing Contents/$helper"
  codesign "${OPTS[@]}" "$APP/Contents/$helper"
done
echo "  signing $(basename "$APP") (with scripts/Chrupio.entitlements)"
codesign "${OPTS[@]}" --entitlements scripts/Chrupio.entitlements "$APP"
