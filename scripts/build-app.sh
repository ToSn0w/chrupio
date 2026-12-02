#!/usr/bin/env bash
# Builds dist/Chrupio.app (release, or debug with --debug). By default it signs ad hoc (codesign --sign -) and leaves
# your keychain alone; macOS then asks for the microphone and screen-recording permissions again after each rebuild.
# CHRUPIO_DEV_IDENTITY=1 signs with a trusted identity instead, so macOS keeps those permissions across rebuilds: the
# first Apple Development or Developer ID identity, else a self-signed "Chrupio Dev" one that it creates once in your
# login keychain and trusts for code signing. CHRUPIO_SIGN_IDENTITY=<name> signs with that identity and skips both.
# The version comes from VERSION.txt and the build number from BUILD.txt; no other variable changes them or the signature.
# The app is built, signed and verified in dist/staging; an earlier dist/Chrupio.app is replaced only after that.
# The bundle holds whisper-cli and whisper-server in Contents/Helpers (scripts/build-whisper.sh, needs cmake).
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG=release
for arg in "$@"; do
  case "$arg" in
    --debug) CONFIG=debug ;;
    *) echo "usage: $0 [--debug]" >&2; exit 2 ;;
  esac
done

VERSION="$(cat VERSION.txt)"
[[ "$VERSION" =~ ^[0-9]{1,4}\.[0-9]{1,2}\.[0-9]{1,2}$ ]] \
  || { echo "error: version '$VERSION' must look like 1.2.3 (each of the last two at most 99)" >&2; exit 1; }
# Releases can share a version, so the app's update check compares build numbers. BUILD.txt goes up with every public
# release, whose tag is v<version>-b<build>, and a number is never used again. The signed 1.0.0 was build 306.
BUILD="$(cat BUILD.txt)"
[[ "$BUILD" =~ ^[1-9][0-9]{4,7}$ ]] \
  || { echo "error: build '$BUILD' must be a whole number of 5 to 8 digits that doesn't start with 0" >&2; exit 1; }
OUT="dist/Chrupio.app"
STAGING="dist/staging"
APP="$STAGING/Chrupio.app"

# Puts the earlier copy back if the new one never took its place (also after a run that was killed).
# Set up before anything is built, so a build that fails early puts it back too.
cleanup() {
  [[ -e "$OUT" || ! -e "$STAGING/previous.app" ]] || mv "$STAGING/previous.app" "$OUT"
  rm -rf "$STAGING"
}
trap cleanup EXIT
cleanup

# Static whisper-cli and whisper-server, built once and cached in .build/whisper.cpp/.
WHISPER_BIN="$(scripts/build-whisper.sh | tail -1)"

# One build for both products; --product would build them one at a time.
swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers"
cp "$BIN_DIR/Chrupio" "$APP/Contents/MacOS/Chrupio"
# SwiftPM can add rpaths into the build tree; the installed app must not load anything from there.
otool -l "$APP/Contents/MacOS/Chrupio" | sed -n '/LC_RPATH/,/ path /s/^ *path \(.*\) (offset [0-9]*)$/\1/p' | while IFS= read -r rpath; do
  case "$rpath" in "$PWD"/*) install_name_tool -delete_rpath "$rpath" "$APP/Contents/MacOS/Chrupio" ;; esac
done
cp "$WHISPER_BIN/whisper-cli" "$WHISPER_BIN/whisper-server" "$APP/Contents/Helpers/"
# Read-only MCP server for Claude Code; runs on its own, without the app.
cp "$BIN_DIR/chrupio-mcp" "$APP/Contents/MacOS/chrupio-mcp"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp LICENSE THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"
cp -R Sources/Chrupio/Fonts "$APP/Contents/Resources/Fonts"
rsync -a --exclude tests --exclude '*.test.mjs' --exclude README.md extension/ "$APP/Contents/Resources/ChromeExtension/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.chrupio.app</string>
  <key>CFBundleName</key><string>Chrupio</string>
  <key>CFBundleDisplayName</key><string>Chrupio</string>
  <key>CFBundleExecutable</key><string>Chrupio</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD}</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppSleepDisabled</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Chrupio records your voice in meetings to transcribe them on this Mac.</string>
  <key>NSDocumentsFolderUsageDescription</key><string>Chrupio keeps its Chrome extension in Documents/Chrupio so you can find it when loading it in Chrome.</string>
  <key>NSAudioCaptureUsageDescription</key><string>Chrupio records the other meeting participants to transcribe them on this Mac.</string>
</dict>
</plist>
PLIST

DEV_IDENTITY="Chrupio Dev"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

# A self-signed code-signing certificate, made once. Its identity stays the same across rebuilds, so macOS
# keeps the permissions it granted. The private key is allowed for codesign only.
make_dev_identity() {
  echo "CHRUPIO_DEV_IDENTITY=1: adding a self-signed code-signing certificate \"$DEV_IDENTITY\" to your login keychain and trusting it for code signing." >&2
  echo "Creating the self-signed code-signing identity \"$DEV_IDENTITY\" in your login keychain (one time)." >&2
  echo "macOS may ask for your login password to trust it for code signing." >&2
  local tmp; tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  cat > "$tmp/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $DEV_IDENTITY
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$tmp/cert.cnf" \
    -keyout "$tmp/key.pem" -out "$tmp/cert.pem" 2>/dev/null
  openssl pkcs12 -export -legacy -inkey "$tmp/key.pem" -in "$tmp/cert.pem" -out "$tmp/id.p12" -passout pass:chrupio 2>/dev/null \
    || openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" -out "$tmp/id.p12" -passout pass:chrupio
  security import "$tmp/id.p12" -k "$KEYCHAIN" -P chrupio -T /usr/bin/codesign >/dev/null
  security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$tmp/cert.pem"
}

if [[ -n "${CHRUPIO_SIGN_IDENTITY:-}" ]]; then
  IDENTITY="$CHRUPIO_SIGN_IDENTITY"
elif [[ "${CHRUPIO_DEV_IDENTITY:-}" == 1 ]]; then
  IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')"
  if [[ -z "$IDENTITY" ]]; then
    if ! security find-identity -v -p codesigning 2>/dev/null | grep -q "\"$DEV_IDENTITY\""; then
      make_dev_identity
    fi
    IDENTITY="$DEV_IDENTITY"
  fi
else
  IDENTITY="-"
fi
if [[ "$IDENTITY" != "-" ]] && ! security find-identity -v -p codesigning 2>/dev/null | grep -qF "$IDENTITY"; then
  echo "error: signing identity \"$IDENTITY\" not found or not valid for code signing (security find-identity -v -p codesigning)." >&2
  exit 1
fi

scripts/sign-app.sh "$APP" "$IDENTITY" >/dev/null
codesign --verify --deep --strict "$APP"

[[ ! -e "$OUT" ]] || mv "$OUT" "$STAGING/previous.app"
mv "$APP" "$OUT"
echo "Built $OUT ($CONFIG, signed with: $([[ $IDENTITY == - ]] && echo "ad hoc" || echo "$IDENTITY"))"
