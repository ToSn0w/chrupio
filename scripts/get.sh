#!/usr/bin/env bash
# Installs or updates Chrupio from source: checks this Mac, checks out the newest release in ~/.chrupio/source and
# runs its scripts/install.sh. Nothing prebuilt is downloaded for the app itself. Run it as:
#   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/ToSn0w/chrupio/main/scripts/get.sh)"
# Not "curl | bash": the installer asks a question, so it needs the terminal on stdin.
# ~/.chrupio/source belongs to this script. Changes to tracked files and new files there are discarded; ignored files,
# such as the build cache, and other Git repositories inside it stay.
# For rehearsals only, together or alone: CHRUPIO_REPO_URL is the Git URL to use instead of Chrupio's, and CHRUPIO_TAG
# is the release to install, which must look like any release tag. Without CHRUPIO_TAG, the newest release is looked up
# at <URL>/releases/latest, so the URL must then be a GitHub page.
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

# True for release tags: v<version>-b<build>, the same rule as the app's update check (ReleaseCheck.swift). The first
# 1.0.0 (tag v1.0.0, build 306) has a known security problem. Its tag has no build and builds start at 10000, so it
# is never built. In a subshell with LC_ALL=C, so [0-9] means only those ten digits whatever the user's language is.
tag_allowed() (
  LC_ALL=C
  [[ "$1" =~ ^v[0-9]{1,4}\.[0-9]{1,2}\.[0-9]{1,2}-b([1-9][0-9]{4,7})$ ]]
)

# "Chrupio 1.0.0 (build 10000)". Argument: an allowed tag.
release_name() { local version="${1%-b*}"; echo "Chrupio ${version#v} (build ${1##*-b})"; }

# True when the checked-out files name the same release as its tag. They are only read, never run. Arguments: source, tag.
source_matches_tag() {
  local version build
  version="$(cat "$1/VERSION.txt" 2>/dev/null)" && build="$(cat "$1/BUILD.txt" 2>/dev/null)" || return 1
  [[ "$2" == "v$version-b$build" ]]
}

# Runs Git on exactly this folder, never on a repository found some other way. -C also keeps clean from looking only at
# the current folder. Arguments: source folder, Git arguments.
source_git() { git -c submodule.recurse=false -c fetch.recurseSubmodules=false -C "$1" --git-dir="$1/.git" --work-tree="$1" "${@:2}"; }

# True when the folder is a Git repository of its own. Links, commondir, core.worktree and a refStorage with a path can
# lead to another repository, even with the paths above. Only reads. Argument: source folder.
source_is_own() {
  local config
  [[ -d "$1" && ! -L "$1" && -d "$1/.git" && ! -e "$1/.git/commondir" ]] || return 1
  [[ -z "$(find "$1/.git" -type l 2>&1)" ]] || return 1
  source_git "$1" rev-parse --git-dir >/dev/null 2>&1 || return 1
  config="$(source_git "$1" config --local --includes --list 2>/dev/null)" || return 1
  ! grep -qE '^(core\.worktree=|extensions\.refstorage=.*:)' <<<"$config"
}

# Stops after a failed download or checkout. A lock may still be in use, so it is never deleted. Arguments: source
# folder, message.
source_failed() {
  echo "error: $2" >&2
  [[ -z "$(find "$1/.git" -name '*.lock' 2>/dev/null)" ]] \
    || echo "If the error above mentions a .lock file and no other installer or Git is running, move $1 to another folder and run this again." >&2
  exit 1
}

# Checks out a release; nothing from it runs. Arguments: repository URL, allowed tag, source folder.
get_source() {
  local repo=$1 tag=$2 src=$3 vars
  # These can point Git to another repository. Git's own list leaves out GIT_REFERENCE_BACKEND, which can too, and
  # GIT_ATTR_SOURCE, which can make the checkout fail.
  vars="$(git rev-parse --local-env-vars)" || die "couldn't run Git."
  unset $vars GIT_REFERENCE_BACKEND GIT_ATTR_SOURCE
  if [[ ! -e "$src" && ! -L "$src" ]]; then
    # Without the user's template and hash format, which could change the files or make the download fail.
    { mkdir -p "$src" && source_git "$src" init --quiet --template= --object-format=sha1; } || die "couldn't create $src."
  fi
  source_is_own "$src" || die "$src exists but isn't Chrupio's source. Move it away, then run this again."
  # Fetching by URL, not through a stored remote, so a changed remote can't redirect an update.
  source_git "$src" fetch --quiet --depth 1 "$repo" "refs/tags/$tag" || source_failed "$src" "couldn't download $tag."
  # The user's settings must not change line endings, or VERSION.txt wouldn't match.
  source_git "$src" -c advice.detachedHead=false -c core.autocrlf=false -c core.attributesFile=/dev/null \
    checkout --quiet --force --detach FETCH_HEAD || source_failed "$src" "couldn't check out $tag."
  source_matches_tag "$src" "$tag" || die "$tag doesn't match its VERSION.txt and BUILD.txt, so nothing was built."
  # A stray source file would be built too. Never -x, which would also delete the build cache. Links are removed, but
  # not what they point to.
  source_git "$src" clean -fdq || die "couldn't remove extra files from $src."
}

# True for macOS 15.6 or newer, which Xcode 26 needs. The app itself runs on 15.0. Argument: macOS version.
macos_supported() (
  LC_ALL=C
  [[ "$1" =~ ^([0-9]{1,4})(\.([0-9]{1,4}))?(\.[0-9]{1,4})?$ ]] || exit 1
  major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[3]:-0}"
  (( 10#$major > 15 || (10#$major == 15 && 10#$minor >= 6) ))
)

# True when `swift --version` output names Swift 6.2 or newer.
swift_supported() {
  [[ "$1" =~ Swift\ version\ ([0-9]+)\.([0-9]+) ]] || return 1
  (( BASH_REMATCH[1] > 6 || (BASH_REMATCH[1] == 6 && BASH_REMATCH[2] >= 2) ))
}

# True when the selected tools can compile SwiftUI macros. Apple's standalone command-line tools can't: the macro
# plugin ships only with Xcode. Found out here, in seconds, instead of at the end of a long build.
swiftui_supported() {
  printf '%s\n' 'import SwiftUI' 'extension EnvironmentValues { @Entry var chrupioProbe = 0 }' \
    'struct ChrupioProbe: View { @State private var n = 0; var body: some View { Text("\(n)") } }' \
    | xcrun --sdk macosx swiftc -typecheck -target arm64-apple-macos15.0 - >/dev/null 2>&1
}

toolchain_supported() { swift_supported "$(xcrun swift --version 2>&1)" && swiftui_supported; }

# The next five functions are the same in install-lib.sh, which can't be used before the checkout is verified. The
# tests check that they stay the same.
# Stops when run as root: the files it made would belong to root. Argument: user ID.
check_not_root() {
  [[ "$1" != 0 ]] || { echo "error: don't run this with sudo or as root. Run it again without sudo." >&2; exit 1; }
}

# Prints an app's build if it is a plain number, otherwise fails. Nothing in the app runs, and the raw value is never
# shown or used in arithmetic, which could run commands in it. The x keeps newlines at the end, which $(...) drops.
# In a subshell with LC_ALL=C, so [0-9] means only those ten digits whatever the user's language is. Argument: app.
app_build() (
  LC_ALL=C
  raw="$(plutil -extract CFBundleVersion raw "$1/Contents/Info.plist" 2>/dev/null && echo x)" || exit 1
  raw="${raw%$'\n'x}"
  [[ "$raw" =~ ^[1-9][0-9]{0,7}$ ]] && echo "$raw"
)

# Warns about each app that is older than build 10000 or whose build can't be read, once even if two paths lead to
# it. Arguments: app paths; missing ones are skipped.
warn_unsafe_apps() {
  local i j app build start
  for ((i = 1; i <= $#; i++)); do
    app="${!i}"
    [[ -e "$app" ]] || continue
    for ((j = 1; j < i; j++)); do [[ ! "$app" -ef "${!j}" ]] || continue 2; done
    build="$(app_build "$app")" || build=""
    if [[ -n "$build" ]] && (( 10#$build >= 10000 )); then continue; fi
    [[ "${app##*/}" != .* ]] || app="$app (hidden; Cmd+Shift+. shows it in Finder)"
    case "$build" in
      "") start="Couldn't read the build of the app at $app. It may be the vulnerable build 306, so don't open it." ;;
      306) start="The app at $app is Chrupio 1.0.0 (build 306), which has a known security problem that can let another program on this Mac start a recording. Don't open it." ;;
      *) start="The app at $app is build $build, older than the first fixed public release, so treat it as vulnerable. Don't open it." ;;
    esac
    echo "$start If it's running, finish any recording, then quit it. Install build 10000 or newer. Installing the update doesn't delete your meetings."
  done
}

# The app's own process, in whichever Chrupio.app it runs from (/Applications, ~/Applications, dist). Matching the
# name alone (pgrep -x Chrupio) would also find a development binary started outside a bundle, which the quit
# request in install.sh can't reach, and the install would stop for an app that isn't in the way.
chrupio_pid() { pgrep -f '/Chrupio\.app/Contents/MacOS/Chrupio( |$)' 2>/dev/null | head -1 || true; }

# Prints the path of the Chrupio.app that is running, if it is an absolute path to an app that exists. Never fails,
# and runs nothing from the app.
running_app() {
  local pid app
  pid="$(chrupio_pid)"
  [[ -n "$pid" ]] || return 0
  app="$(ps -o command= -p "$pid" 2>/dev/null | sed -E 's|(/Chrupio\.app)/Contents/MacOS/Chrupio( .*)?$|\1|')" || return 0
  if [[ "$app" == /*/Chrupio.app && -d "$app" ]]; then echo "$app"; fi
}

# When this script stops by itself, warns about unsafe copies. install.sh has its own warning: starting it ends this
# script without running this trap.
warn_on_exit() {
  local status=$?
  trap '' HUP INT TERM
  set +e
  warn_unsafe_apps /Applications/Chrupio.app /Applications/.Chrupio.app.old \
    "$HOME/Applications/Chrupio.app" "$HOME/Applications/.Chrupio.app.old" "$(running_app)"
  exit "$status"
} >&2

main() {
  check_not_root "$EUID"
  trap warn_on_exit EXIT
  local repo="${CHRUPIO_REPO_URL:-https://github.com/ToSn0w/chrupio}" tag="${CHRUPIO_TAG:-}" src="$HOME/.chrupio/source" macos latest
  [[ "$(uname -s)" == Darwin ]] || die "Chrupio runs only on macOS."
  [[ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" == 1 ]] || die "Chrupio needs a Mac with Apple Silicon."
  macos="$(sw_vers -productVersion)"
  macos_supported "$macos" || die "Chrupio needs macOS 15.6 or later, because building it needs Xcode 26; this Mac has $macos."
  local xcode=/Applications/Xcode.app/Contents/Developer
  local need="Chrupio needs Xcode 26 or newer; Apple's command-line tools alone can't build it. Install Xcode from the App Store, open it once to finish its setup, then run this again. If the App Store version doesn't support your macOS, download a compatible Xcode 26 from developer.apple.com/download/all, and move it to /Applications/Xcode.app."
  # Before any xcrun or git: without developer tools, those open Apple's offer to install the command-line tools.
  xcode-select -p >/dev/null 2>&1 || [[ -d "$xcode" ]] || die "$need"
  echo "Checking the build tools"
  if ! xcode-select -p >/dev/null 2>&1 || ! toolchain_supported; then
    # Xcode may be installed but not selected. Use it for this run only; the system setting stays as it is.
    [[ -d "$xcode" ]] || die "$need"
    export DEVELOPER_DIR="$xcode"
    toolchain_supported || die "$need"
  fi
  command -v cmake >/dev/null || command -v brew >/dev/null \
    || die "CMake is missing, and so is Homebrew to install it. Install Homebrew from https://brew.sh, then run this again."

  if [[ -z "$tag" ]]; then
    latest="$(curl -fsSL -o /dev/null -w '%{url_effective}' "$repo/releases/latest")" || die "couldn't reach $repo."
    tag="${latest##*/}"
  fi
  tag_allowed "$tag" || die "no release that can be installed was found (got '$tag')."

  echo "Getting $(release_name "$tag") into $src"
  get_source "$repo" "$tag" "$src"
  echo "Building on this Mac. The first build takes several minutes."
  # A failed exec would skip the warning.
  [[ -f "$src/scripts/install.sh" && -r "$src/scripts/install.sh" ]] || die "$src/scripts/install.sh can't be run."
  exec /bin/bash "$src/scripts/install.sh" "$@"
}

# Last line, so a download that was cut off runs nothing. Tests source this file with CHRUPIO_GET_TEST=1.
[[ "${CHRUPIO_GET_TEST:-}" == 1 ]] || main "$@"
