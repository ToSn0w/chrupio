#!/bin/bash
# Builds Chrupio, installs dependencies and models, and installs the app over an existing copy in /Applications,
# otherwise into ~/Applications.
set -euo pipefail
cd "$(dirname "$0")/.."

usage() {
  cat <<'USAGE'
Usage: scripts/install.sh [--yes]

Builds Chrupio, downloads the whisper and voice-activity models, and installs Chrupio.app over an existing copy
in /Applications, otherwise into ~/Applications.

  --yes    Add Chrupio's meeting tools to Claude Code without asking (needed when stdin is not a terminal).
  -h, --help
           Show this help.

Don't run two installers at once. If one is force-quit or its Terminal window closes, wait until both the installer
and Homebrew have stopped before running it again.
USAGE
}

ASSUME_YES=0
for arg in "$@"; do
  case "$arg" in
    --yes) ASSUME_YES=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown option: $arg" >&2; usage >&2; exit 2 ;;
  esac
done

# Asks before install.sh changes Claude Code's configuration. Default No. Without a terminal on stdin it answers
# No unless --yes was passed. Returns 0 to go ahead. Arguments: assume-yes (0|1), stdin-is-a-terminal (0|1).
confirm_claude_setup() {
  local assume_yes=$1 interactive=$2 answer
  echo "Claude Code setup: registers Chrupio's MCP server (the meeting tools) at user scope in each Claude Code"
  echo "configuration (~/.claude.json, and \$CLAUDE_CONFIG_DIR/.claude.json for other config homes). It adds no hooks;"
  echo "the session digest and meeting updates stay off until you turn them on in Settings > Claude Code."
  if [[ $assume_yes == 1 ]]; then
    echo "--yes given: adding the meeting tools."
    return 0
  fi
  if [[ $interactive != 1 ]]; then
    echo "Skipped: stdin is not a terminal, so nothing was asked. Pass --yes to add them during install."
    return 1
  fi
  read -r -p "Add Chrupio's meeting tools to Claude Code? [y/N] " answer || answer=""
  case "$answer" in
    [yY]|[yY][eE][sS]) return 0 ;;
    *) echo "Skipped."; return 1 ;;
  esac
}

source scripts/install-lib.sh
check_not_root "$EUID"
TARGET="$(choose_app_path /Applications "$HOME/Applications")"
INSTALLED=0 # 1 once the new app is in place and checked
MOVED=0 # 1 once the previous app is the backup; set by replace_app
FIRST_INSTALL=0 # 1 if there was no previous app; set by replace_app
KEEP_BACKUP=0 # 1 if a new app that wasn't confirmed couldn't be moved aside; set by undo_install
RUNNING_APP=""
# On every exit: first undoes an install that didn't finish or says where the copies are, then warns about every
# unsafe copy. Signals are ignored meanwhile, and the exit status stays the same. After a forced
# kill, the next run puts the app back.
on_exit() {
  local status=$?
  trap '' HUP INT TERM
  set +e
  [[ $INSTALLED == 1 ]] || undo_install "$TARGET"
  [[ -n "$RUNNING_APP" ]] || RUNNING_APP="$(running_app)"
  warn_unsafe_apps /Applications/Chrupio.app /Applications/.Chrupio.app.old \
    "$HOME/Applications/Chrupio.app" "$HOME/Applications/.Chrupio.app.old" "$RUNNING_APP" \
    "$(dirname "$TARGET")/.Chrupio.app.new"
  exit "$status"
} >&2
trap on_exit EXIT
if [[ "$TARGET" == /Applications/* && ! -e "$TARGET" && ! -w /Applications ]]; then
  echo "error: this account can't change /Applications, where the previous app was. Run this from an administrator account." >&2
  exit 1
fi
if [[ "$TARGET" == /Applications/* && -e "$TARGET" && ( ! -w /Applications || ! -w "$TARGET" ) ]]; then
  echo "error: this account can't replace $TARGET. Run this from the administrator account that installed it." >&2
  # With a backup left in /Applications, the next run would still choose that folder.
  [[ -e "$(backup_path "$TARGET")" ]] \
    || echo "Or quit Chrupio, move that app to the Trash in Finder (your meetings stay) and run this again. Chrupio then goes to $HOME/Applications, and Claude Code needs to be connected again." >&2
  exit 1
fi
# Checked before anything is changed, and again just before the cask is removed.
if cask_installed && ! check_cask "$TARGET"; then exit 1; fi
if ! command -v cmake >/dev/null && ! command -v brew >/dev/null; then
  echo "error: CMake is missing, and so is Homebrew to install it. Install Homebrew from https://brew.sh, then run this again." >&2
  exit 1
fi
# Replaces an OpenKrisp install: quit it, drop its login item, remove the app and its Desktop extension copy.
# Runs before anything launches Chrupio, so the old app and its MCP helpers stop writing to the old data folder first.
# Its data folder is renamed below; Settings move on Chrupio's first launch.
if [[ -d "$HOME/Applications/OpenKrisp.app" ]]; then
  osascript -e 'quit app id "dev.openkrisp.app"' 2>/dev/null || true
  for _ in {1..60}; do pgrep -x OpenKrisp >/dev/null || break; sleep 0.25; done
  if pgrep -x OpenKrisp >/dev/null; then
    echo "OpenKrisp is still running (it may be saving a meeting). Quit it, then run this script again. Nothing was changed." >&2
    exit 1
  fi
  pkill -f 'OpenKrisp.app/Contents/MacOS/openkrisp-mcp' || true
  for _ in {1..20}; do pgrep -f 'OpenKrisp.app/Contents/MacOS/openkrisp-mcp' >/dev/null || break; sleep 0.25; done
  # The login item is an SMAppService one; macOS drops it once the bundle is gone. This line is a harmless fallback.
  osascript -e 'tell application "System Events" to delete login item "OpenKrisp"' 2>/dev/null || true
  rm -rf "$HOME/Applications/OpenKrisp.app" "$HOME/Desktop/OpenKrisp Chrome Extension"
  echo "Removed OpenKrisp.app; macOS removes its login item with the app. In chrome://extensions remove 'OpenKrisp Companion', then add the Chrupio extension from the app (setup step 2 or Settings > Meetings)."
  echo "Restart open Claude Code sessions so they stop using the old openkrisp MCP server."
fi

# Rename the OpenKrisp library to Chrupio before anything creates a Chrupio folder (the model downloads below do), so the
# app's migration never finds an early folder and sets it aside. Only a rename, and only when Chrupio does not exist yet.
SUPPORT="$HOME/Library/Application Support"
if [[ -d "$SUPPORT/OpenKrisp" && ! -e "$SUPPORT/Chrupio" ]]; then
  if pgrep -x OpenKrisp >/dev/null; then
    echo "OpenKrisp is running. Quit it, then run this script again." >&2
    exit 1
  fi
  mv "$SUPPORT/OpenKrisp" "$SUPPORT/Chrupio"
  echo "Moved your OpenKrisp library to $SUPPORT/Chrupio."
fi

# scripts/build-app.sh builds whisper.cpp from source into the app; that needs CMake.
command -v cmake >/dev/null || brew install cmake

# Models come from fixed commits and must match these checksums (the same pins as Transcriber.swift).
WHISPER_REV=5359861c739e955e79d9a303bcbc70fb988958b1
VAD_REV=9ffd54a1e1ee413ddf265af9913beaf518d1639b
verify_sha256() { # file expected-sha256
  [[ "$(shasum -a 256 "$1" | cut -d' ' -f1)" == "$2" ]] && return 0
  echo "error: $(basename "$1") doesn't match its checksum; deleted it. Run scripts/install.sh again." >&2
  rm -f "$1"
  return 1
}

MODELS="$HOME/Library/Application Support/Chrupio/models"
mkdir -p "$MODELS"
if [[ ! -f "$MODELS/ggml-small.bin" ]]; then
  # A failed download leaves no .part behind; the script still stops here.
  curl -L --fail -o "$MODELS/ggml-small.bin.part" "https://huggingface.co/ggerganov/whisper.cpp/resolve/$WHISPER_REV/ggml-small.bin" \
    || { rm -f "$MODELS/ggml-small.bin.part"; exit 1; }
  verify_sha256 "$MODELS/ggml-small.bin.part" 1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b || exit 1
  mv "$MODELS/ggml-small.bin.part" "$MODELS/ggml-small.bin"
fi

# Summaries are written by Claude Haiku through Claude Code; transcripts work without it.
command -v claude >/dev/null || [[ -x "$HOME/.local/bin/claude" ]] \
  || echo "warning: Claude Code isn't installed; summaries wait until it is (curl -fsSL https://claude.ai/install.sh | bash, then claude /login)." >&2

# Voice-activity model: whisper skips silence instead of inventing text for it. The app also fetches it on launch.
MODELS="$HOME/Library/Application Support/Chrupio/models"
mkdir -p "$MODELS"
if [[ ! -f "$MODELS/ggml-silero-v5.1.2.bin" ]]; then
  if curl -fsSL -o "$MODELS/ggml-silero-v5.1.2.bin.part" "https://huggingface.co/ggml-org/whisper-vad/resolve/$VAD_REV/ggml-silero-v5.1.2.bin" \
     && verify_sha256 "$MODELS/ggml-silero-v5.1.2.bin.part" 29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf; then
    mv "$MODELS/ggml-silero-v5.1.2.bin.part" "$MODELS/ggml-silero-v5.1.2.bin"
  else
    rm -f "$MODELS/ggml-silero-v5.1.2.bin.part"
    echo "warning: couldn't download the VAD model; the app retries on launch." >&2
  fi
fi

echo "Chrupio will quit after the build, which also stops any recording. Don't record a meeting until this finishes."
scripts/build-app.sh
# Checked before the installed app is touched, and again after the swap.
EXPECTED_BUILD="$(cat BUILD.txt)"
if ! app_has_build dist/Chrupio.app "$EXPECTED_BUILD"; then
  echo "error: the new app isn't build $EXPECTED_BUILD, the number in BUILD.txt. Nothing was installed. Run this again." >&2
  exit 1
fi
# Parakeet (Polish calls, about 0.7 GB) is not downloaded here: the app fetches it the first time a Polish call needs it,
# and whisper transcribes that call meanwhile.
RUNNING_APP="$(running_app)" # before it quits
osascript -e 'quit app id "com.chrupio.app"' 2>/dev/null || true
# The app gives itself 10 s to finish saving before it quits; a new copy started while the old one runs sees it and exits.
for _ in {1..60}; do [[ -n "$(chrupio_pid)" ]] || break; sleep 0.25; done
if [[ -n "$(chrupio_pid)" ]]; then
  {
    echo "Chrupio was asked to quit but is still running after 15 seconds (it may be saving a meeting)."
    echo "The installed app was not replaced. Chrupio may still quit by itself once it has finished saving."
    if [[ -n "$RUNNING_APP" ]] && app_is_fixed "$RUNNING_APP"; then
      echo "If it does, open it again with:"
      echo "  open \"$RUNNING_APP\""
    fi
    echo "When no meeting is being recorded, quit Chrupio and run this script again."
  } >&2
  exit 1
fi
# How to finish by hand without moving the app to another folder, which would break stored paths.
finish_by_hand() {
  [[ -e "$TARGET" || -e "$(backup_path "$TARGET")" ]] || echo "There is no Chrupio at $TARGET now."
  echo "If macOS blocked the change, allow your terminal in System Settings > Privacy & Security > App Management."
  echo "Then run this again. If it still fails, quit Chrupio and use Finder to move the new app to"
  echo "$TARGET, replacing any copy there, then run this again."
}
if cask_installed && ! check_cask "$TARGET"; then exit 1; fi
hold_signals # not earlier: a signal during the build should stop it at once
if ! remove_cask "$TARGET"; then
  {
    echo "error: couldn't finish removing the Homebrew version, so the new app wasn't installed. Your meetings are safe."
    echo "The new app is kept at $PWD/dist/Chrupio.app."
    echo "If Homebrew shows an error above, fix that first. If it still refuses, run:"
    echo "  HOMEBREW_NO_AUTOREMOVE=1 brew uninstall --cask chrupio"
    echo "(without --zap, which deletes meetings). That also deletes the app, so then move the new app to $TARGET."
    finish_by_hand
  } >&2
  exit 1
fi
if [[ -n "$(chrupio_pid)" ]]; then
  REOPENED="$(running_app)"
  RUNNING_APP="${REOPENED:-$RUNNING_APP}"
  echo "error: Chrupio was opened again, so the new app wasn't installed. When no meeting is being recorded, quit Chrupio and run this again. The new app is kept at $PWD/dist/Chrupio.app." >&2
  exit 1
fi
if ! replace_app dist/Chrupio.app "$TARGET"; then
  {
    echo "error: couldn't install $TARGET. Your meetings are safe. The new app is kept at $PWD/dist/Chrupio.app."
    finish_by_hand
  } >&2
  exit 1
fi
if ! app_has_build "$TARGET" "$EXPECTED_BUILD"; then
  echo "error: $TARGET wasn't build $EXPECTED_BUILD after the install. Your meetings are safe." >&2
  exit 1
fi
INSTALLED=1
OLD="$(backup_path "$TARGET")"
rm -rf "$OLD" || echo "warning: couldn't delete the old copy at $OLD; delete it yourself." >&2
# One copy only: two would compete for the local port, and Spotlight could open the old or the build copy.
# -ef compares the folders themselves: ~/Applications can be a link to /Applications, and then this is the new app.
[[ "$TARGET" -ef "$HOME/Applications/Chrupio.app" ]] || rm -rf "$HOME/Applications/Chrupio.app" \
  || echo "warning: couldn't delete the second copy at $HOME/Applications/Chrupio.app; delete it yourself." >&2
rm -rf dist/Chrupio.app
trap - HUP INT TERM
# The app writes the unpacked Chrome extension to Documents/Chrupio/Chrome Extension at every launch;
# setup step 2 and Settings > Meetings show how to load it in chrome://extensions.
open "$TARGET" || echo "warning: Chrupio was installed but couldn't be opened; open it from Finder." >&2
echo "Installed $TARGET"
echo "If you updated: reload the Chrupio extension in chrome://extensions, or calls won't be detected."
echo "macOS may ask for permissions again. If one is on but doesn't work, quit Chrupio, run"
echo "  tccutil reset All com.chrupio.app"
echo "then open Chrupio and allow them again."

# Give Claude Code (every project, every config home) the meeting tools. Like Connect in the app, no hooks
# (a hook an earlier install added stays); the session digest and meeting updates are switched on in Settings.
MCP="$TARGET/Contents/MacOS/chrupio-mcp"
# setup prints "Hooks in <file>: session digest on|off, prompt updates on|off"; the note below says what it kept.
[[ -t 0 ]] && INTERACTIVE=1 || INTERACTIVE=0
if confirm_claude_setup "$ASSUME_YES" "$INTERACTIVE"; then
  if SETUP_OUTPUT=$("$MCP" setup); then
    printf '%s\n' "$SETUP_OUTPUT"
    if grep -qE 'session digest on|prompt updates on' <<<"$SETUP_OUTPUT"; then
      echo "Adds the meeting tools and keeps the hooks an earlier install added. Change them in Settings > Claude Code."
    else
      echo "Adds the meeting tools only. Turn on the session digest and meeting updates in Settings > Claude Code."
    fi
  else
    printf '%s\n' "$SETUP_OUTPUT"
    echo "warning: Claude Code setup incomplete; use Settings > Claude Code > Connect to Claude Code (or Repair connection, if shown), or run: \"$MCP\" setup" >&2
  fi
else
  echo "To add them later: Settings > Claude Code > Connect to Claude Code (or Repair connection, if shown), or run: \"$MCP\" setup"
fi
echo "To give a project its meeting notes as files, run inside it: \"$MCP\" link"
