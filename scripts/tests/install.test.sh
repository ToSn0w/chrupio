#!/usr/bin/env bash
# Tests for scripts/get.sh and scripts/install-lib.sh. Touches only a temporary folder.
set -euo pipefail
cd "$(dirname "$0")/.."
CHRUPIO_GET_TEST=1 source ./get.sh
source ./install-lib.sh
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

tags_are_checked() {
  local t
  for t in v1.0.0-b10000 v1.0.0-b10001 v0.9.0-b99999999 v1234.99.08-b12345; do tag_allowed "$t" || fail "$t should be allowed"; done
  for t in v1.0.0 v1.1.0 v1.0.0-b306 v1.0.0-b9999 v1.0.0-b010000 v1.0.0-b100000000 v1.0.0-b v1.0.0-b10000-beta \
    v1.0.0-b10000.1 'v1.0.0-b10000;id' v1.0.0-B10000 1.0.0-b10000 v1.0-b10000 v12345.0.0-b10000 v1.100.0-b10000 \
    ' v1.0.0-b10000' 'v1.0.0-b10000 ' 'v1.0.0 -b10000' $'v1.0.0-b10000\n' $'v1.0.0-b10000\nv1.0.0-b10001' $'x\nv1.0.0-b10000' \
    $'v1.0.0-b\xd9\xa1\xd9\xa0\xd9\xa0\xd9\xa0\xd9\xa0' $'v\xd9\xa1.0.0-b10000' $'v1.0.0-b\xef\xbc\x910000' \
    $'v1.0.0-b10000\xcc\x81' $'v1.0.0-b1\xcc\x810000' releases latest ''; do
    if tag_allowed "$t"; then fail "'$t' should be refused"; fi
  done
}
tags_are_checked
(export LC_ALL=en_US.UTF-8; tags_are_checked) # the user's language must not change what [0-9] matches
[[ "$(release_name v1.0.0-b10000)" == "Chrupio 1.0.0 (build 10000)" ]] || fail "the release name shows the version and build"

# A local repository whose tags match, or don't match, the VERSION.txt and BUILD.txt they point to.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
repo="$tmp/repo"; git init --quiet "$repo"
release() { # tag version build; "-" leaves that file out
  rm -f "$repo/VERSION.txt" "$repo/BUILD.txt"
  [[ "$2" == - ]] || printf '%s\n' "$2" > "$repo/VERSION.txt"
  [[ "$3" == - ]] || printf '%s\n' "$3" > "$repo/BUILD.txt"
  git -C "$repo" add -A
  git -C "$repo" -c user.name=Test -c user.email=test@example.invalid commit --quiet --allow-empty -m "$1"
  git -C "$repo" tag "$1"
}
printf '.build/\ndist/\n' > "$repo/.gitignore"; mkdir "$repo/Sources"; echo ok > "$repo/Sources/app.swift"
release v1.0.0-b10000 1.0.0 10000
release v1.0.0-b10001 1.0.0 10001
release v1.0.0-b10002 1.0.0 10001
release v1.0.1-b10003 1.0.0 10003
release v1.0.0-b10004 1.0.0 -
release v1.0.0-b10005 - 10005
release v1.0.0-b10006 "1.0.0; touch $tmp/ran" 10006
release v1.0.0-b10007 1.0.0 "\$(touch $tmp/ran)"
src="$tmp/source"
for t in v1.0.0-b10000 v1.0.0-b10001; do
  (get_source "file://$repo" "$t" "$src") || fail "$t matches its files"
  [[ "v1.0.0-b$(cat "$src/BUILD.txt")" == "$t" ]] || fail "$t should be checked out"
done
for t in v1.0.0-b10002 v1.0.1-b10003 v1.0.0-b10004 v1.0.0-b10005 v1.0.0-b10006 v1.0.0-b10007; do
  if out="$(get_source "file://$repo" "$t" "$src" 2>&1)"; then fail "$t doesn't match its files"; fi
  [[ "$out" == *"error: $t doesn't match its VERSION.txt and BUILD.txt"* ]] || fail "$t needs a clear error, got: $out"
done
[[ ! -e "$tmp/ran" ]] || fail "VERSION.txt and BUILD.txt must never be run"
if out="$(get_source "file://$repo" v1.0.0-b99999 "$src" 2>&1)"; then fail "a missing tag must fail"; fi
[[ "$out" == *"error: couldn't download v1.0.0-b99999."* ]] || fail "a missing tag needs a clear error, got: $out"
mkdir "$tmp/other"
if (get_source "file://$repo" v1.0.0-b10000 "$tmp/other" 2>/dev/null); then fail "a folder that isn't the source must be left alone"; fi

for v in 'Apple Swift version 6.2 (x)' 'swift-driver version: 1.1 Apple Swift version 6.4.2 (x)' 'Swift version 7.0'; do
  swift_supported "$v" || fail "'$v' should be supported"
done
for v in 'Apple Swift version 6.1.2 (x)' 'Apple Swift version 5.10' 'swift-driver version: 9.9' ''; do
  if swift_supported "$v"; then fail "'$v' should be refused"; fi
done

mkdir -p "$tmp/system" "$tmp/user"
[[ "$(choose_app_path "$tmp/system" "$tmp/user")" == "$tmp/user/Chrupio.app" ]] || fail "new install goes to the user folder"
mkdir -p "$tmp/system/Chrupio.app"
[[ "$(choose_app_path "$tmp/system" "$tmp/user")" == "$tmp/system/Chrupio.app" ]] || fail "an existing copy is replaced in place"

mkdir -p "$tmp/built/Chrupio.app"; echo new > "$tmp/built/Chrupio.app/v"; echo old > "$tmp/system/Chrupio.app/v"
touch "$tmp/system/Chrupio.app/only-in-old"
replace_app "$tmp/built/Chrupio.app" "$tmp/system/Chrupio.app"
[[ "$(cat "$tmp/system/Chrupio.app/v")" == new && ! -e "$tmp/system/Chrupio.app/only-in-old" ]] || fail "the old copy must be replaced, not merged"
[[ "$(ls -A "$tmp/system")" == $'.Chrupio.app.old\nChrupio.app' ]] || fail "only the new app and the previous one may be left"
[[ -e "$tmp/system/.Chrupio.app.old/only-in-old" ]] || fail "the previous app is kept until the new one is checked"
rm -rf "$tmp/system/.Chrupio.app.old"

if replace_app "$tmp/missing.app" "$tmp/system/Chrupio.app" 2>/dev/null; then fail "a missing build must fail"; fi
[[ "$(cat "$tmp/system/Chrupio.app/v")" == new ]] || fail "a failed install must keep the old copy"
mv "$tmp/system/Chrupio.app" "$tmp/system/.Chrupio.app.old"
if replace_app "$tmp/missing.app" "$tmp/system/Chrupio.app" 2>/dev/null; then fail "a missing build must fail"; fi
[[ "$(cat "$tmp/system/Chrupio.app/v")" == new ]] || fail "an interrupted swap must be recovered"

# From here on, the target always comes from choose_app_path, as in install.sh.
sys="$tmp/Applications"; user="$tmp/home/Applications"
put() { rm -rf "$1"; mkdir -p "$1"; echo "$2" > "$1/v"; } # app path, contents
is() { [[ "$(cat "$1/v" 2>/dev/null)" == "$2" ]] || fail "$3"; }
fresh() { rm -rf "$sys" "$user"; mkdir -p "$sys" "$user"; }
install() { replace_app "$1" "$(choose_app_path "$sys" "$user")"; }
for dir in "$sys" "$user"; do
  fresh; put "$dir/.Chrupio.app.old" old
  if install "$tmp/missing.app" 2>/dev/null; then fail "a missing build must fail"; fi
  is "$dir/Chrupio.app" old "the only copy left comes back where it was ($dir)"
  mv "$dir/Chrupio.app" "$dir/.Chrupio.app.old"
  install "$tmp/built/Chrupio.app"
  is "$dir/Chrupio.app" new "the next run installs in the same folder ($dir)"
  is "$dir/.Chrupio.app.old" old "the previous app is kept until the new one is checked ($dir)"
done
for dirs in "$sys:$user" "$user:$sys"; do
  a="${dirs%%:*}"; b="${dirs#*:}"
  fresh; put "$a/.Chrupio.app.old" old; put "$b/Chrupio.app" newer
  if install "$tmp/missing.app" 2>/dev/null; then fail "a missing build must fail"; fi
  is "$b/Chrupio.app" newer "an app that is there wins over a backup in the other folder"
  [[ ! -e "$a/Chrupio.app" ]] || fail "that backup must not come back"
done
fresh; put "$sys/.Chrupio.app.old" old; put "$sys/Chrupio.app" newer
if install "$tmp/missing.app" 2>/dev/null; then fail "a missing build must fail"; fi
is "$sys/Chrupio.app" newer "a backup must not replace the app next to it"
fresh; put "$sys/Chrupio.app" a; put "$user/Chrupio.app" b
[[ "$(choose_app_path "$sys" "$user")" == "$sys/Chrupio.app" ]] || fail "/Applications comes first when both have an app"
fresh; put "$sys/.Chrupio.app.old" a; put "$user/.Chrupio.app.old" b
[[ "$(choose_app_path "$sys" "$user")" == "$sys/Chrupio.app" ]] || fail "/Applications comes first when both have only a backup"

fresh; target="$sys/Chrupio.app"
# A stand-in for Homebrew that deletes whatever is at the app's path, as the real one does. Never the real brew.
mkdir -p "$tmp/bin"
meta="$tmp/Caskroom/chrupio/.metadata"; mkdir -p "$meta"
artifacts='[{"app":["Chrupio.app"]},{"zap":[{"trash":["~/Library/Application Support/Chrupio"]}]}]'
record() { # config.json's contents, uninstall_artifacts (by default those of the published cask)
  echo "$1" > "$meta/config.json"
  echo "{\"uninstall_artifacts\":${2:-$artifacts}}" > "$meta/INSTALL_RECEIPT.json"
}
record "{\"default\":{\"appdir\":\"$sys\"},\"env\":{},\"explicit\":{}}"
cat > "$tmp/bin/brew" <<'BREW'
#!/bin/bash
echo "${HOMEBREW_NO_AUTOREMOVE:-unset} $*" >> "$FAKE/log"
case "$1" in
  --caskroom) echo "$FAKE/Caskroom" ;;
  list) [[ -e "$FAKE/cask" ]] ;;
  uninstall)
    [[ "$FAKE_MODE" != fail ]] || exit 1
    [[ "$FAKE_MODE" != pinned ]] || exit 0
    rm -rf "$FAKE_APP"; rm -f "$FAKE/cask" ;;
esac
BREW
chmod +x "$tmp/bin/brew"
# Never the real ones, which could find a Chrupio that is running on this Mac.
printf '#!/bin/bash\n[[ -n "${FAKE_RUNNING:-}" ]] && echo 999999\n' > "$tmp/bin/pgrep"
printf '#!/bin/bash\necho "${FAKE_RUNNING:-}"\n' > "$tmp/bin/ps"
chmod +x "$tmp/bin/pgrep" "$tmp/bin/ps"
PATH="$tmp/bin:$PATH"; hash -r
[[ "$(command -v pgrep) $(command -v ps)" == "$tmp/bin/pgrep $tmp/bin/ps" ]] || fail "pgrep and ps must be the stand-ins"
[[ "$(command -v brew)" == "$tmp/bin/brew" ]] || fail "brew must be the stand-in"
export FAKE="$tmp" FAKE_APP="$target" FAKE_MODE=ok
fresh; put "$target" old; rm -f "$tmp/cask" "$tmp/log"
remove_cask "$target" || fail "no cask is fine"
[[ "$(cat "$tmp/log")" == "unset list --cask chrupio" ]] || fail "without the cask nothing is uninstalled"
touch "$tmp/cask"; rm -f "$tmp/log"
remove_cask "$target" || fail "the cask should be removed"
is "$target" old "Homebrew must not delete the app"
grep -qx '1 uninstall --cask chrupio' "$tmp/log" || fail "the uninstall must not remove other packages"
if grep list "$tmp/log" | grep -qv '^unset '; then fail "only the uninstall gets HOMEBREW_NO_AUTOREMOVE"; fi
for FAKE_MODE in fail pinned; do # a pinned cask stays, but brew still exits with 0
  touch "$tmp/cask"
  if remove_cask "$target"; then fail "a cask that stays must be an error ($FAKE_MODE)"; fi
  is "$target" old "the app must be put back ($FAKE_MODE)"
done

mkdir -p "$target/Contents"
plutil -create xml1 "$target/Contents/Info.plist"
plutil -insert CFBundleVersion -string 10000 "$target/Contents/Info.plist"
app_has_build "$target" 10000 || fail "the build matches"
if app_has_build "$target" 10001; then fail "another build must not match"; fi
if app_has_build "$tmp/missing.app" 10000; then fail "a missing app has no build"; fi

# The real steps of install.sh that choose the folder, remove the cask and swap the app, run with throwaway folders:
# every /Applications becomes $sys, and HOME is inside $tmp. Building, downloading and quitting are left out.
# Prints a part of a script, without its end line. Each marker must start exactly one line, in this order, or the part
# could run on into steps that must never run here. Arguments: start, end, script.
section() {
  awk -v a="$1" -v b="$2" 'index($0, a) == 1 { starts++; on = 1 } index($0, b) == 1 { ends++; if (on) ok = 1; on = 0 } on
    END { exit !(starts == 1 && ends == 1 && ok) }' "$3"
}
copy_is_safe() { [[ -s "$1" ]] && ! grep -qE 'osascript|curl|build-app\.sh|open "\$TARGET"' "$1"; }
throwaway() { # reads a script, and makes it use the throwaway folders and FAKE_UID as the user
  sed -e 's#$HOME/Applications#@USER@#g' -e "s#/Applications#$sys#g" -e 's#@USER@#$HOME/Applications#g' -e 's#"$EUID"#"${FAKE_UID:-501}"#'
}
run="$tmp/run"; mkdir -p "$run/scripts" "$run/dist" "$tmp/home"
cp install-lib.sh "$run/scripts/"
section 'source scripts/install-lib.sh' 'if ! command -v cmake' install.sh > "$tmp/part1" || fail "the first steps of install.sh weren't found"
section '# How to finish by hand' '# One copy only' install.sh > "$tmp/part2" || fail "the last steps of install.sh weren't found"
{
  echo 'set -euo pipefail; cd "$(dirname "$0")/.."'
  cat "$tmp/part1"
  echo 'EXPECTED_BUILD=10000; ${STOP_EARLY:+exit $STOP_EARLY}'
  cat "$tmp/part2"
} | throwaway > "$run/scripts/run.sh"
copy_is_safe "$run/scripts/run.sh" || fail "the copied steps must not quit, download, build or open anything"
grep -q 'remove_cask' "$run/scripts/run.sh" && grep -q 'choose_app_path' "$run/scripts/run.sh" || fail "the steps of install.sh weren't found"
app() { # app path, build
  rm -rf "$1"; mkdir -p "$1/Contents"
  plutil -create xml1 "$1/Contents/Info.plist"
  plutil -insert CFBundleVersion -string "$2" "$1/Contents/Info.plist"
}
build_of() { plutil -extract CFBundleVersion raw "$1/Contents/Info.plist" 2>/dev/null || echo none; }
steps() { HOME="$tmp/home" /bin/bash "$run/scripts/run.sh" 2>&1; }
# Runs the steps in their own process group, signals them once a stand-in has started, and waits for both to end.
# INT is reset first: shells start background jobs with it ignored. Arguments: signal, script|group, [second signal].
interrupted() {
  local pid i
  rm -f "$tmp/started" "$tmp/sent" "$tmp/finished"; status=0; early=0
  HOME="$tmp/home" perl -e '$SIG{$_} = "DEFAULT" for qw(HUP INT TERM); setpgrp(0, 0); exec @ARGV' \
    /bin/bash "$run/scripts/run.sh" > "$tmp/out" 2>&1 & pid=$!
  group=$pid
  for ((i = 0; i < 200; i++)); do [[ ! -e "$tmp/started" ]] || break; sleep 0.05; done
  [[ -e "$tmp/started" ]] || fail "the stand-in never started: $(cat "$tmp/out")"
  if [[ "$2" == group ]]; then kill "-$1" -- "-$pid"; else kill "-$1" "$pid"; fi
  if [[ -n "${3:-}" ]]; then sleep 0.1; kill "-$3" "$pid" 2>/dev/null || true; fi
  touch "$tmp/sent"
  wait "$pid" 2>/dev/null || status=$?
  [[ -e "$tmp/finished" ]] || early=1
  for ((i = 0; i < 200; i++)); do [[ ! -e "$tmp/finished" ]] || break; sleep 0.05; done
  kill -KILL -- "-$pid" 2>/dev/null || true
  group=""
}
# What a stand-in does while it is signalled: it ignores signals and waits until the last one was sent, for a limited
# time. The short wait after that lets a script that doesn't wait for its command show it, by ending first.
cat > "$tmp/held" <<'HELD'
trap '' HUP INT TERM; touch "$FAKE/started"
for ((i = 0; i < 400; i++)); do [[ ! -e "$FAKE/sent" ]] || break; sleep 0.05; done
sleep 0.5
HELD
group=""
trap '[[ -z "$group" ]] || kill -KILL -- "-$group" 2>/dev/null; chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT

# A Homebrew that ignores signals and then deletes whatever app it finds.
cat > "$tmp/bin/brew" <<'BREW'
#!/bin/bash
case "$1" in
  --caskroom) echo "$FAKE/Caskroom" ;;
  list) [[ -e "$FAKE/cask" ]] ;;
  uninstall)
    source "$FAKE/held"
    rm -rf "$FAKE_APP"; rm -f "$FAKE/cask"; touch "$FAKE/finished" ;;
esac
BREW
bad=""
for case in "HUP script 129" "HUP group 129" "INT script 130" "INT group 130" "TERM script 143" "TERM group 143" \
  "TERM script 143 TERM" "HUP group 129 HUP" "INT group 130 INT"; do
  read -r sig where want second <<<"$case"
  fresh; app "$target" 306; app "$run/dist/Chrupio.app" 10000; touch "$tmp/cask"
  interrupted "$sig" "$where" "$second"
  if [[ "$early" != 0 || "$status" != "$want" || "$(build_of "$target")" != 306 || -e "$sys/.Chrupio.app.old" ]]; then
    bad+=" [$case: status=$status app=$(build_of "$target") stopped-before-brew=$early]"
  fi
done
[[ -z "$bad" ]] || fail "a signal during the uninstall must wait for Homebrew, keep the app and stop:$bad"

# Signals during the swap. The stand-ins wait before the copy, or before the new app is moved into place.
rm -f "$tmp/cask"
for tool in ditto mv; do
  real="$(PATH=/usr/bin:/bin command -v "$tool")"
  cat > "$tmp/bin/$tool" <<TOOL
#!/bin/bash
if [[ "$tool" == ditto || "\$1" == */.Chrupio.app.new ]]; then
  source "\$FAKE/held"; "$real" "\$@"; code=\$?; touch "\$FAKE/finished"; exit \$code
fi
exec "$real" "\$@"
TOOL
  chmod +x "$tmp/bin/$tool"; hash -r
  for case in "HUP script 129" "TERM group 143" "INT group 130" "TERM script 143 INT"; do
    read -r sig where want second <<<"$case"
    fresh; app "$target" 10000; app "$run/dist/Chrupio.app" 10000; echo new > "$run/dist/Chrupio.app/v"
    interrupted "$sig" "$where" "$second"
    [[ "$early" == 0 && "$(build_of "$target")" == 10000 ]] || fail "a signal during $tool must leave an app ($case): status=$status early=$early"
    [[ -n "$second" || "$status" == "$want" ]] || fail "a signal during $tool must stop the install ($case): status=$status"
  done
  rm -f "$tmp/bin/$tool"; hash -r
done

# Builds are read without running anything, and the raw value is never shown.
warned() { grep -c "^The app at $1 is\|^Couldn't read the build of the app at $1\." <<<"$2" || true; }
advice="If it's running, finish any recording, then quit it. Install build 10000 or newer. Installing the update doesn't delete your meetings."
known() { echo "The app at $1 is Chrupio 1.0.0 (build 306), which has a known security problem that can let another program on this Mac start a recording. Don't open it. $advice"; }
older() { echo "The app at $1 is build $2, older than the first fixed public release, so treat it as vulnerable. Don't open it. $advice"; }
unknown() { echo "Couldn't read the build of the app at $1. It may be the vulnerable build 306, so don't open it. $advice"; }
builds_are_read() {
  local v out
  fresh
  for v in 10000 10001 99999999; do
    app "$target" "$v"
    [[ "$(app_build "$target")" == "$v" && -z "$(warn_unsafe_apps "$target")" ]] || fail "build $v is fixed"
  done
  app "$target" 306; [[ "$(warn_unsafe_apps "$target")" == "$(known "$target")" ]] || fail "build 306 needs its warning"
  app "$target" 9999; [[ "$(warn_unsafe_apps "$target")" == "$(older "$target" 9999)" ]] || fail "build 9999 needs its warning"
  for v in '' 010000 0 100000000 10000.1 ' 10000' -10000 $'10000\n' $'10000\n\n' $'10000\nx' $'\n10000' \
    $'\xd9\xa1\xd9\xa0\xd9\xa0\xd9\xa0\xd9\xa0' $'\xef\xbc\x910000' $'10000\xcc\x81' \
    "x[\$(touch $tmp/ran)]" "\$(touch $tmp/ran)" "10000;touch $tmp/ran" '10000 + 1'; do
    app "$target" "$v"
    if out="$(app_build "$target")" || [[ -n "$out" ]]; then fail "'$v' isn't a build"; fi
    [[ "$(warn_unsafe_apps "$target" 2>&1)" == "$(unknown "$target")" ]] || fail "'$v' must count as unreadable, without being shown"
  done
  plutil -remove CFBundleVersion "$target/Contents/Info.plist"
  [[ "$(warn_unsafe_apps "$target" 2>&1)" == "$(unknown "$target")" ]] || fail "a missing build is unreadable"
  rm -rf "$target/Contents"
  [[ "$(warn_unsafe_apps "$target" 2>&1)" == "$(unknown "$target")" ]] || fail "a missing Info.plist is unreadable"
  [[ ! -e "$tmp/ran" ]] || fail "a build must never be run"
}
builds_are_read
(export LC_ALL=en_US.UTF-8; builds_are_read)
fresh; app "$sys/.Chrupio.app.old" 306
[[ "$(warn_unsafe_apps "$sys/.Chrupio.app.old")" == "$(known "$sys/.Chrupio.app.old (hidden; Cmd+Shift+. shows it in Finder)")" ]] || fail "a hidden copy is called hidden"
app "$target" 9999; rm -rf "$user"; ln -s "$sys" "$user"
[[ "$(warn_unsafe_apps "$target" "$sys/.Chrupio.app.old" "$user/Chrupio.app" "$user/.Chrupio.app.old" "" "$target" | wc -l | tr -d ' ')" == 2 ]] \
  || fail "a copy reached through a linked folder is reported once"
rm -f "$user"
# get.sh can't use install-lib.sh, so it has its own copy of these functions. They must stay the same.
shared() { /bin/bash -c 'CHRUPIO_GET_TEST=1 source "$1"; declare -f check_not_root app_build warn_unsafe_apps chrupio_pid running_app' - "$1"; }
[[ -n "$(shared ./get.sh)" && "$(shared ./get.sh)" == "$(shared ./install-lib.sh)" ]] || fail "get.sh and install-lib.sh must read and report builds the same way"

# Early exits put the only copy back, or say where it is hidden. The exit status stays.
fresh; app "$sys/.Chrupio.app.old" 10000; status=0
out="$(STOP_EARLY=7 steps)" || status=$?
[[ $status == 7 && "$(build_of "$target")" == 10000 && -z "$out" ]] || fail "an early exit must put the app back quietly: $status $out"
if [[ $EUID != 0 ]]; then
  fresh; app "$sys/.Chrupio.app.old" 306; chmod 555 "$sys"; status=0
  out="$(steps)" || status=$?; chmod 755 "$sys"
  [[ $status == 1 && "$out" == *"The previous app couldn't be put back. It's kept at $sys/.Chrupio.app.old (hidden; Cmd+Shift+. shows it in Finder)."* ]] || fail "a hidden app must be named: $status $out"
  [[ "$(warned "$sys/.Chrupio.app.old (hidden.*)" "$out")" == 1 ]] || fail "the hidden app needs one warning: $out"
  for backup in no yes; do
    fresh; app "$target" 306; [[ $backup == no ]] || app "$sys/.Chrupio.app.old" 10000
    chmod 555 "$sys"; status=0; out="$(steps)" || status=$?; chmod 755 "$sys"
    [[ $status == 1 && "$(build_of "$target")" == 306 && "$(warned "$target" "$out")" == 1 ]] || fail "a locked app is warned about: $out"
    if [[ $backup == no ]]; then [[ "$out" == *Trash* && "$out" == *"$tmp/home/Applications"* ]] || fail "the Trash advice says where the app goes next: $out"
    else [[ "$out" != *Trash* ]] || fail "with a backup there, the next run would still use /Applications: $out"; fi
  done
fi
# Copies in both folders, each reported once, also when an install fails.
fresh; app "$target" 306; app "$user/Chrupio.app" 9999; app "$user/.Chrupio.app.old" ""; status=0
out="$(STOP_EARLY=5 steps)" || status=$?
[[ $status == 5 && "$(grep -c "Install build 10000 or newer" <<<"$out")" == 3 ]] || fail "each unsafe copy is reported once: $out"

# The check after the swap. A stand-in spoils the new app's build while copying it.
cat > "$tmp/bin/ditto" <<'DITTO'
#!/bin/bash
/usr/bin/ditto "$@" || exit 1
[[ -z "${SPOIL:-}" ]] || plutil -replace CFBundleVersion -string 10001 "$2/Contents/Info.plist"
[[ -z "${LOCK_OLD:-}" ]] || chmod 555 "$LOCK_OLD"
DITTO
chmod +x "$tmp/bin/ditto"; hash -r
if [[ $EUID != 0 ]]; then
  fresh; app "$target" 306; app "$run/dist/Chrupio.app" 10000; status=0
  out="$(LOCK_OLD="$target/Contents" steps)" || status=$?
  chmod 755 "$sys/.Chrupio.app.old/Contents"
  [[ $status == 0 && "$out" == *"couldn't delete the old copy at $sys/.Chrupio.app.old"* ]] || fail "a copy that stays doesn't fail the install: $status $out"
  [[ "$(warned "$sys/.Chrupio.app.old (hidden.*)" "$out")" == 1 && "$out" != *"Keep it until"* ]] || fail "that copy needs one warning and no advice to keep it: $out"
fi
rm -f "$tmp/bin/ditto"; hash -r
fresh; app "$target" 10000; app "$user/.Chrupio.app.old" 306; out="$(steps)" || fail "a backup elsewhere doesn't fail the install"
[[ "$(warned "$user/.Chrupio.app.old (hidden.*)" "$out")" == 1 ]] || fail "a backup in the other folder is reported: $out"

# get.sh: a warning when it stops by itself, and none when it hands over to install.sh.
throwaway < get.sh > "$tmp/get.sh"
for c in uname:Darwin sysctl:1 sw_vers:15.6 xcode-select:/ xcrun:'Apple Swift version 6.2' cmake:; do
  printf '#!/bin/bash\necho "${FAKE_%s:-%s}"\n' "$(tr -- - _ <<<"${c%%:*}")" "${c#*:}" > "$tmp/bin/${c%%:*}"; chmod +x "$tmp/bin/${c%%:*}"
done
hash -r
mkdir -p "$repo/scripts"
printf '#!/bin/bash\necho "handed over: $*"; exit 3\n' > "$repo/scripts/install.sh"; chmod +x "$repo/scripts/install.sh"
release v1.0.0-b10010 1.0.0 10010
chmod -x "$repo/scripts/install.sh"; release v1.0.0-b10011 1.0.0 10011
rm "$repo/scripts/install.sh"; release v1.0.0-b10013 1.0.0 10013
mkdir "$repo/scripts/install.sh"; touch "$repo/scripts/install.sh/x"; release v1.0.0-b10014 1.0.0 10014
get() { CHRUPIO_REPO_URL="file://$repo" HOME="$tmp/home" /bin/bash "$tmp/get.sh" --yes 2>&1; }
fresh; app "$target" 306; app "$user/.Chrupio.app.old" 9999
status=0; out="$(FAKE_sw_vers=14.0 get)" || status=$?
[[ $status == 1 && "$out" == *"needs macOS 15"* && "$(grep -c 'Install build 10000 or newer' <<<"$out")" == 2 ]] || fail "get.sh must warn when it stops: $status $out"
status=0; out="$(CHRUPIO_TAG=v1.0.0-b10012 get)" || status=$?
[[ $status == 1 && "$(grep -c 'Install build 10000 or newer' <<<"$out")" == 2 ]] || fail "get.sh must warn when a download fails: $status $out"
status=0; out="$(CHRUPIO_TAG=v1.0.0-b10010 get)" || status=$?
[[ $status == 3 && "$out" == *"handed over: --yes"* && "$out" != *"Install build"* ]] || fail "after the handover only install.sh may warn: $status $out"

# The cask is uninstalled only if the app it would delete is the copy that is set aside, or is already gone.
cat > "$tmp/bin/brew" <<'BREW'
#!/bin/bash
case "$1" in
  --caskroom) [[ -z "${NO_CASKROOM:-}" ]] || exit 1; echo "$FAKE/Caskroom" ;;
  list) [[ -e "$FAKE/cask" ]] ;;
  uninstall) touch "$FAKE/uninstalled"; rm -rf "$FAKE_APP"; rm -f "$FAKE/cask" ;;
esac
BREW
hash -r
other="$tmp/Other Apps"; linked="$tmp/linked"; ln -s "$sys" "$linked"
config() { echo "{\"default\":{\"appdir\":\"$1\"},\"env\":{${2:+\"appdir\":\"$2\"}},\"explicit\":{${3:+\"appdir\":\"$3\"}}}"; }
cask_case() { # ok|stop, what is tested
  rm -f "$tmp/uninstalled"; touch "$tmp/cask"; app "$run/dist/Chrupio.app" 10000; status=0
  out="$(steps)" || status=$?
  if [[ "$1" == ok ]]; then
    [[ $status == 0 && -e "$tmp/uninstalled" && "$(build_of "$(choose_app_path "$sys" "$user")")" == 10000 ]] || fail "$2 should install: $status $out"
  else
    [[ $status == 1 && ! -e "$tmp/uninstalled" && -e "$tmp/cask" ]] || fail "$2 must stop before the uninstall: $status $out"
    [[ "$out" == *"Trash"*"HOMEBREW_NO_AUTOREMOVE=1 brew uninstall --cask chrupio"*"--zap"* ]] || fail "$2 needs safe steps: $out"
  fi
}
FAKE_APP="$target"
record "$(config "$sys")"
fresh; app "$target" 306; cask_case ok "the usual folder"
fresh; cask_case ok "an app that is already missing"
fresh; app "$sys/.Chrupio.app.old" 306; cask_case ok "an app of which only the backup is left"
fresh; app "$user/Chrupio.app" 306; cask_case ok "a missing app with another copy in the user folder"
record "$(config "$linked")"; fresh; app "$target" 306; cask_case ok "a linked folder"
record "$(config "$other" "" "$sys")"; fresh; app "$target" 306; cask_case ok "--appdir naming the usual folder"
rm -rf "$user"; mkdir -p "$user"
for c in "$(config "$other")" "$(config "$sys" "$other")" "$(config "$sys" "$sys" "$other")"; do
  record "$c"; fresh; rm -rf "$other"; mkdir -p "$other"; app "$target" 306; app "$other/Chrupio.app" 306; FAKE_APP="$other/Chrupio.app"
  cask_case stop "another folder ($c)"
  [[ "$(build_of "$target")" == 306 && "$(build_of "$other/Chrupio.app")" == 306 && "$out" == *"$other/Chrupio.app"* ]] || fail "both apps must stay and Homebrew's be named: $out"
  rm -rf "$other/Chrupio.app"
  cask_case ok "another folder once its app is in the Trash"
done
rm -rf "$other"; fresh; app "$target" 306; cask_case stop "a folder that isn't there, such as an unplugged disk"
FAKE_APP="$target"
for c in '' 'not json' '{}' '{"default":{}}' '{"default":{"appdir":""}}' '{"default":{"appdir":"Applications"}}' '{"default":{"appdir":["/x"]}}' \
  "{\"explicit\":{\"appdir\":[\"x\"]},\"default\":{\"appdir\":\"$sys\"}}" "{\"env\":{\"appdir\":\"\"},\"default\":{\"appdir\":\"$sys\"}}"; do
  record "$c"; fresh; app "$target" 306; cask_case stop "config '$c'"; [[ "$(build_of "$target")" == 306 ]] || fail "the app must stay"
done
for a in '[]' '{}' 'null' '"x"' '[{"zap":[]}]' '[{"app":["Other.app"]}]' '[{"app":["Chrupio.app",{"target":"Other.app"}]}]' \
  '[{"app":["Chrupio.app"]},{"app":["Chrupio.app"]}]' '[{"app":["Chrupio.app"]},{"uninstall":[{"delete":"/x"}]}]'; do
  record "$(config "$sys")" "$a"; fresh; app "$target" 306; cask_case stop "artifacts $a"
done
record "$(config "$sys")"; rm "$meta/config.json"; fresh; app "$target" 306; cask_case stop "a missing config"
record "$(config "$sys")"; rm "$meta/INSTALL_RECEIPT.json"; cask_case stop "a missing receipt"
record "$(config "$sys")"; export NO_CASKROOM=1; cask_case stop "a Homebrew that can't name its folder"; unset NO_CASKROOM

# The tests below can each run alone: ONLY="name" runs just that one after the ones above.
hidden="(hidden; Cmd+Shift+. shows it in Finder)"
previous() { fresh; rm -f "$tmp/cask"; app "$target" 10000; echo good > "$target/v"; app "$run/dist/Chrupio.app" 10000; echo new > "$run/dist/Chrupio.app/v"; }
good_is_back() { # status, what is tested
  [[ "$status" == "$1" && "$(cat "$target/v" 2>/dev/null)" == good && "$(ls -A "$sys")" == Chrupio.app ]] || fail "$2: status=$status files=$(ls -A "$sys" | tr '\n' ' ') $out"
  [[ "$out" == *"The previous app is back at $target. The new app is still at"*"dist/Chrupio.app"* ]] || fail "$2 must say what happened: $out"
}
stand_in() { printf '#!/bin/bash\n%s\n' "$2" > "$tmp/bin/$1"; chmod +x "$tmp/bin/$1"; hash -r; } # tool, script
spoil='/usr/bin/ditto "$@" || exit 1; /usr/bin/plutil -replace CFBundleVersion -string 10001 "$2/Contents/Info.plist"'
pause='source "$FAKE/held"; touch "$FAKE/finished"'

failed_checks() {
  local i
  previous; stand_in ditto "$spoil"
  for i in 1 2; do status=0; out="$(steps)" || status=$?; good_is_back 1 "failed check $i"; done
  rm "$tmp/bin/ditto"; hash -r; status=0; out="$(steps)" || status=$?
  [[ $status == 0 && "$(cat "$target/v")" == new && "$(ls -A "$sys")" == Chrupio.app ]] || fail "a good run should then install: $status $out"
}
swap_signals() { # during the first move, during the final move, and during the check after it
  local when tool script case sig where want
  for when in first final check; do
    case "$when" in
      first) tool=mv; script='/bin/mv "$@"; code=$?; if [[ "$2" == */.Chrupio.app.old ]]; then '"$pause"'; fi; exit $code' ;;
      final) tool=mv; script='/bin/mv "$@"; code=$?; if [[ "$1" == */.Chrupio.app.new ]]; then '"$pause"'; fi; exit $code' ;;
      check) tool=plutil; script='if [[ "$*" == *"$FAKE_APP/Contents/Info.plist" && ! -e "$FAKE/started" ]]; then '"$pause"'; fi; exec /usr/bin/plutil "$@"' ;;
    esac
    for case in "TERM script 143" "TERM group 143" "HUP script 129" "HUP group 129" "INT script 130" "INT group 130"; do
      read -r sig where want <<<"$case"
      previous; stand_in "$tool" "$script"; interrupted "$sig" "$where"; rm "$tmp/bin/$tool"; hash -r; out="$(cat "$tmp/out")"
      if [[ $when == first ]]; then
        [[ $status == "$want" && "$(cat "$target/v" 2>/dev/null)" == good && ! -e "$sys/.Chrupio.app.old" ]] || fail "$case during the first move: $status $out"
      else good_is_back "$want" "$case ($when)"; fi
    done
  done
}
aside_fails() {
  previous; stand_in ditto "$spoil"
  stand_in mv '[[ "$2" != */.Chrupio.app.new ]] || exit 1; exec /bin/mv "$@"'
  status=0; out="$(steps)" || status=$?; rm "$tmp/bin/mv" "$tmp/bin/ditto"; hash -r
  [[ $status == 1 && "$(cat "$target/v")" == new && "$(cat "$sys/.Chrupio.app.old/v")" == good ]] || fail "both copies must stay: $status $out"
  [[ "$out" == *"$sys/.Chrupio.app.old $hidden. Copy the previous app somewhere safe before running this again, because the next run may replace it."* ]] || fail "the backup must be protected: $out"
}
restore_fails() {
  previous; stand_in ditto "$spoil"
  stand_in mv '[[ "$1" != */.Chrupio.app.old ]] || exit 1; exec /bin/mv "$@"'
  status=0; out="$(steps)" || status=$?; rm "$tmp/bin/mv" "$tmp/bin/ditto"; hash -r
  [[ $status == 1 && ! -e "$target" && "$(cat "$sys/.Chrupio.app.old/v")" == good && "$(cat "$sys/.Chrupio.app.new/v")" == new ]] || fail "nothing may be deleted before the previous app is back: $status $out"
  [[ "$out" == *"couldn't be put back. It's kept at $sys/.Chrupio.app.old $hidden."* && "$out" == *"$sys/.Chrupio.app.new $hidden"* ]] || fail "both hidden copies must be named: $out"
}
staged_exists() {
  previous; stand_in ditto "$spoil"
  stand_in mv '/bin/mv "$@" || exit 1; [[ "$1" != */.Chrupio.app.new ]] || mkdir -p "$1/Contents"'
  status=0; out="$(steps)" || status=$?; rm "$tmp/bin/mv" "$tmp/bin/ditto"; hash -r
  good_is_back 1 "an existing .Chrupio.app.new"
}
staged_stays() {
  local i
  [[ $EUID != 0 ]] || return 0
  previous; stand_in ditto "/usr/bin/ditto \"\$@\" || exit 1; /usr/bin/plutil -replace CFBundleVersion -string 306 \"\$2/Contents/Info.plist\"; chmod 555 \"\$2/Contents\""
  for i in 1 2; do # the next run stops because of that copy, so it must name it too
    status=0; out="$(steps)" || status=$?; rm -f "$tmp/bin/ditto"; hash -r
    [[ $status == 1 && "$(cat "$target/v")" == good && -e "$sys/.Chrupio.app.new" ]] || fail "the previous app must be there (run $i): $status $out"
    [[ "$out" == *"still at $sys/.Chrupio.app.new $hidden. If it stops an install, delete it yourself."* && "$(warned "$sys/.Chrupio.app.new (hidden.*)" "$out")" == 1 ]] || fail "the leftover must be named and warned about once (run $i): $out"
  done
  chmod -R u+w "$sys"
}
first_install() {
  fresh; rm -f "$tmp/cask"; app "$run/dist/Chrupio.app" 10000; stand_in ditto "$spoil"
  status=0; out="$(steps)" || status=$?; rm "$tmp/bin/ditto"; hash -r
  [[ $status == 1 && "$(build_of "$user/Chrupio.app")" == 10001 && "$out" == *"The app at $user/Chrupio.app is the new one, but its build wasn't confirmed, so don't open it."* ]] || fail "an unconfirmed first install must be described: $status $out"
  [[ "$out" != *"previous app"* && "$out" != *"Installed"* ]] || fail "there is no previous app: $out"
}
checked_install_stays() {
  previous
  stand_in rm 'if [[ "$2" == */.Chrupio.app.old && -e "$2" ]]; then '"$pause"'; fi; exec /bin/rm "$@"'
  interrupted TERM script; /bin/rm "$tmp/bin/rm"; hash -r
  [[ $status == 143 && "$(cat "$target/v")" == new ]] || fail "a checked install must not be rolled back: $status $(cat "$tmp/out")"
}
old_backup_advice() {
  local pair
  [[ $EUID != 0 ]] || return 0
  previous; app "$sys/.Chrupio.app.old" 306; chmod 555 "$sys/.Chrupio.app.old/Contents"
  status=0; out="$(steps)" || status=$?; chmod 755 "$sys/.Chrupio.app.old/Contents"
  [[ $status == 1 && "$(cat "$target/v")" == good && "$out" == *"An older copy is at $sys/.Chrupio.app.old $hidden. If it stops an install, delete it yourself."* ]] || fail "a blocking old copy may be deleted: $status $out"
  [[ "$out" != *"Keep it"* && "$out" != *"previous app"* && "$(warned "$sys/.Chrupio.app.old (hidden.*)" "$out")" == 1 ]] || fail "306 must not be kept: $out"
  for pair in "10001 10000" "10000 10000" "10000 x" "x 306" "306 306" "306 10000"; do # after a forced kill, either copy may be the good one
    fresh; app "$target" "${pair% *}"; app "$sys/.Chrupio.app.old" "${pair#* }"; status=0; out="$(STOP_EARLY=6 steps)" || status=$?
    [[ $status == 6 && "$out" == *"can't tell which copy was checked, so don't delete either"* && "$out" != *"delete it yourself"* ]] || fail "unclear copies must both be kept ($pair): $out"
  done
}
config_values() {
  local c
  FAKE_APP="$target"
  for c in "{\"default\":{\"appdir\":\"$sys\\n\"}}" "{\"default\":{\"appdir\":\"$sys\\n\\n\"}}" "{\"default\":{\"appdir\":\"$sys\\nx\"}}" \
    "{\"default\":{\"appdir\":\"$sys\"},\"explicit\":{\"appdir\":null}}" "{\"default\":{\"appdir\":\"$sys\"},\"env\":{\"appdir\":null}}" \
    "{\"default\":{\"appdir\":\"$sys\"},\"explicit\":null}" "{\"default\":{\"appdir\":\"$sys\"},\"env\":null}" \
    "{\"default\":{\"appdir\":\"$sys\"},\"env\":[]}" '{"default":null}' "{\"explicit\":{\"appdir\":\"$sys\"}}"; do
    record "$c"; fresh; app "$target" 306; cask_case stop "config '$c'"
  done
  record "$(config "$sys")" '[{"app":["Chrupio.app"]},{"zap\n":[]}]'; fresh; app "$target" 306; cask_case stop "a newline in an artifact's name"
  record "$(config "$sys")" '[{"app":["Chrupio.app\n"]}]'; fresh; app "$target" 306; cask_case stop "a newline in the app's name"
  for c in "{\"default\":{\"appdir\":\"$sys\"}}" "{\"default\":{\"appdir\":\"$sys\"},\"env\":{}}" "{\"default\":{\"appdir\":\"$sys\"},\"explicit\":{}}" \
    "{\"default\":{\"languages\":[\"en-GB\",\"pl-TH\"],\"appdir\":\"$sys\",\"appimagedir\":\"/x\",\"keyboard_layoutdir\":\"/Library/Keyboard Layouts\"},\"env\":{},\"explicit\":{\"languages\":[\"pl\"]}}"; do
    record "$c"; fresh; app "$target" 306; cask_case ok "config '$c'"
  done
}
running_elsewhere() {
  local apps="$tmp/Third Place" real
  fresh; rm -rf "$apps"; mkdir -p "$apps"; app "$apps/Chrupio.app" 306
  export FAKE_RUNNING="$apps/Chrupio.app/Contents/MacOS/Chrupio --flag"
  status=0; out="$(STOP_EARLY=8 steps)" || status=$?
  [[ $status == 8 && "$(warned "$apps/Chrupio.app" "$out")" == 1 ]] || fail "install.sh must warn about a running app elsewhere: $status $out"
  status=0; out="$(FAKE_sw_vers=14.0 get)" || status=$?
  [[ $status == 1 && "$(warned "$apps/Chrupio.app" "$out")" == 1 ]] || fail "get.sh must warn about a running app elsewhere: $status $out"
  app "$target" 306; FAKE_RUNNING="$target/Contents/MacOS/Chrupio"
  status=0; out="$(STOP_EARLY=8 steps)" || status=$?
  [[ $status == 8 && "$(warned "$target" "$out")" == 1 && "$(grep -c 'Install build' <<<"$out")" == 1 ]] || fail "the same app is reported once: $out"
  for FAKE_RUNNING in "Third Place/Chrupio.app/Contents/MacOS/Chrupio" "/bin/sh -c $apps/Chrupio.app/Contents/MacOS/Chrupio" "/gone/Chrupio.app/Contents/MacOS/Chrupio" "\$(touch $tmp/ran)"; do
    [[ -z "$(cd "$tmp" && running_app)" ]] || fail "'$FAKE_RUNNING' isn't an absolute path to an app"
  done
  [[ ! -e "$tmp/ran" ]] || fail "nothing from the lookup may run"
  unset FAKE_RUNNING
  for real in pgrep ps; do
    cp "$tmp/bin/$real" "$tmp/$real.saved"; stand_in "$real" 'exit 3'
    status=0; out="$(FAKE_RUNNING=x STOP_EARLY=8 steps)" || status=$?
    [[ $status == 8 ]] || fail "a failed $real must not change the exit status: $status $out"
    status=0; out="$(FAKE_RUNNING=x FAKE_sw_vers=14.0 get)" || status=$?
    [[ $status == 1 ]] || fail "a failed $real must not change get.sh's exit status: $status $out"
    mv "$tmp/$real.saved" "$tmp/bin/$real"; hash -r
  done
}
cask_stop_text() {
  local label place="Settings > Claude Code > Connect to Claude Code (or Repair connection, if shown)"
  local connect="If Chrupio's folder changes, connect Claude Code again: answer Yes when asked, or use $place."
  record '{}'; touch "$tmp/cask"; fresh; app "$target" 306; status=0; out="$(steps)" || status=$?
  [[ $status == 1 && "$out" == *"Chrupio and its Homebrew cask weren't moved or removed."* && "$out" == *"$connect"* && "$out" != *"Nothing was"* ]] || fail "what was left alone: $out"
  fresh; app "$sys/.Chrupio.app.old" 306; status=0; out="$(steps)" || status=$?
  [[ $status == 1 && "$(build_of "$target")" == 306 && "$out" == *"Chrupio's Homebrew cask wasn't removed."* && "$out" != *"weren't moved"* ]] || fail "a backup that is put back is moved: $out"
  rm -f "$tmp/cask"; record "$(config "$sys")"
  for label in "Connect to Claude Code" "Repair connection"; do
    grep -qF "Button(\"$label\")" ../Sources/Chrupio/SettingsView.swift || fail "Settings has no $label button"
  done
  grep -qF "setup incomplete; use $place, or run:" install.sh || fail "the failed setup message names another button"
  grep -qF "To add them later: $place, or run:" install.sh || fail "the skipped setup message names another button"
}
help_text() {
  local text; text="$(eval "$(sed -n '/^usage() {/,/^}/p' install.sh)"; usage | tr '\n' ' ' | tr -s ' ')"
  [[ "$text" == *"Don't run two installers at once. If one is force-quit or its Terminal window closes, wait until both the installer and Homebrew have stopped before running it again."* ]] || fail "--help must warn about two installers"
}
source_stays_apart() { # get_source must never change another repository, whatever the environment or a damaged .git says
  local victim="$tmp/victim" here c before own vars
  git init --quiet "$victim"; echo one > "$victim/kept"; echo one > "$victim/edited"
  git -C "$victim" add -A; git -C "$victim" -c user.name=Test -c user.email=test@example.invalid commit --quiet -m x
  # Its remote has a commit that it hasn't fetched yet.
  git clone --quiet "file://$victim" "$victim.remote"; git -C "$victim" remote add origin "file://$victim.remote"; git -C "$victim" fetch --quiet origin
  git -C "$victim.remote" -c user.name=Test -c user.email=test@example.invalid commit --quiet --allow-empty -m y
  echo "not committed" > "$victim/edited"; echo new > "$victim/untracked"
  seen() { (cd "$victim" && find . -path ./nested -prune -o -type f -print | sort | while IFS= read -r f; do shasum "$f"; done); }
  rm -rf "$victim.saved"; cp -Rp "$victim" "$victim.saved"; before="$(seen)"; bad=""
  for c in GIT_DIR GIT_DIR+GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_REFERENCE_BACKEND; do
    here="$tmp/apart"; rm -rf "$here"; status=0
    case "$c" in
      GIT_DIR) vars=("GIT_DIR=$victim/.git") ;;
      GIT_DIR+GIT_WORK_TREE) vars=("GIT_DIR=$victim/.git" "GIT_WORK_TREE=$victim") ;;
      GIT_INDEX_FILE) vars=("GIT_INDEX_FILE=$victim/.git/index") ;;
      GIT_COMMON_DIR) vars=("GIT_COMMON_DIR=$victim/.git") ;;
      GIT_OBJECT_DIRECTORY) vars=("GIT_OBJECT_DIRECTORY=$victim/.git/objects") ;;
      GIT_REFERENCE_BACKEND) vars=("GIT_REFERENCE_BACKEND=files://$victim/.git") ;;
    esac
    for t in v1.0.0-b10000 v1.0.0-b10001; do # a first run and an update
      out="$(export "${vars[@]}"; get_source "file://$repo" "$t" "$here" 2>&1)" || status=1
    done
    own="$(cat "$here/BUILD.txt" 2>/dev/null)" || own=none
    [[ $status == 0 && "$own" == 10001 ]] || bad+=" [$c: status=$status build=$own]"
    [[ "$(seen)" == "$before" ]] || bad+=" [$c: CHANGED the other repository]"
    rm -rf "$victim"; restore_victim
  done
  for c in invalid file link commondir worktree included refstorage refs-link source-link; do
    here="$tmp/apart"; rm -rf "$here"
    if [[ $c == invalid ]]; then here="$victim/nested"; mkdir -p "$here/.git"
    elif [[ $c == source-link ]]; then ln -s "$victim" "$here"
    else (get_source "file://$repo" v1.0.0-b10000 "$here") || fail "a normal first run must work"; fi
    case "$c" in
      file) rm -rf "$here/.git"; echo "gitdir: $victim/.git" > "$here/.git" ;;
      link) rm -rf "$here/.git"; ln -s "$victim/.git" "$here/.git" ;;
      commondir) echo "$victim/.git" > "$here/.git/commondir" ;;
      worktree) git -C "$here" config core.worktree "$victim" ;;
      included) printf '[core]\n\tworktree = %s\n' "$victim" > "$tmp/included"; git -C "$here" config include.path "$tmp/included" ;;
      refstorage) git -C "$here" config core.repositoryformatversion 1; git -C "$here" config extensions.refStorage "files://$victim/.git" ;;
      refs-link) rm -rf "$here/.git/refs"; ln -s "$victim/.git/refs" "$here/.git/refs" ;;
    esac
    status=0; out="$(get_source "file://$repo" v1.0.0-b10001 "$here" 2>&1)" || status=$?
    [[ $status == 1 && "$out" == "error: $here exists but isn't Chrupio's source. Move it away, then run this again." ]] || bad+=" [$c: status=$status $out]"
    [[ "$(seen)" == "$before" ]] || bad+=" [$c: CHANGED the other repository]"
    rm -rf "$here" "$victim"; restore_victim
  done
  for c in submodule.recurse fetch.recurseSubmodules; do # a submodule entry whose .git file leads to the other repository
    here="$tmp/apart"; (get_source "file://$repo" v1.0.0-b10000 "$here") || fail "a normal first run must work"
    mkdir "$here/module"; echo "gitdir: $victim/.git" > "$here/module/.git"
    git -C "$here" update-index --add --cacheinfo "160000,$(git -C "$victim" rev-parse HEAD),module"
    rm -f "$tmp/gitconfig"; git config --file "$tmp/gitconfig" "$c" true
    status=0; out="$(GIT_CONFIG_GLOBAL="$tmp/gitconfig" get_source "file://$repo" v1.0.0-b10001 "$here" 2>&1)" || status=$?
    [[ $status == 0 && "$(cat "$here/BUILD.txt")" == 10001 ]] || bad+=" [$c: status=$status $out]"
    [[ "$(seen)" == "$before" ]] || bad+=" [$c: CHANGED the other repository:$(diff <(echo "$before") <(seen) | sed -n 's/^> [0-9a-f]* //p' | tr '\n' ' ' || true)]"
    rm -rf "$here" "$victim"; restore_victim
  done
  out="$(git() { return 1; }; get_source "file://$repo" v1.0.0-b10000 "$tmp/apart" 2>&1)" && bad+=" [a failed list of variables must stop]"
  [[ ! -e "$tmp/apart" ]] || bad+=" [a failed list of variables must stop before anything is created]"
  [[ -z "$bad" ]] || fail "another repository must stay as it is:$bad"
}
restore_victim() { cp -Rp "$tmp/victim.saved" "$tmp/victim"; }
source_settings() { # the user's Git settings must not change the files, or every install fails with a VERSION.txt error
  local c
  bad=""; echo '* text eol=crlf' > "$tmp/attributes"; mkdir -p "$tmp/template/info"; cp "$tmp/attributes" "$tmp/template/info/attributes"
  for c in "core.autocrlf true" "core.eol crlf" "core.attributesFile $tmp/attributes" "init.templateDir $tmp/template" \
    "init.defaultObjectFormat sha256" "init.defaultRefFormat reftable"; do
    rm -rf "$tmp/settings" "$tmp/gitconfig"; git config --file "$tmp/gitconfig" "${c%% *}" "${c#* }"
    for t in v1.0.0-b10000 v1.0.0-b10001; do
      out="$(GIT_CONFIG_GLOBAL="$tmp/gitconfig" get_source "file://$repo" "$t" "$tmp/settings" 2>&1)" || { bad+=" [$c: $out]"; break; }
    done
  done
  out="$(export GIT_ATTR_SOURCE=HEAD; rm -rf "$tmp/settings"; get_source "file://$repo" v1.0.0-b10000 "$tmp/settings" 2>&1)" || bad+=" [GIT_ATTR_SOURCE: $out]"
  [[ -z "$bad" ]] || fail "these settings must not stop an install:$bad"
}
source_clean() { # from outside the folder, inside it, in a subfolder, and through a linked parent
  local here="$tmp/clean/source" out_dir="$tmp/outside" from path
  bad=""
  for from in "$tmp" "$here" "$here/Sources" linked; do
    path="$here"; rm -rf "$tmp/clean" "$tmp/clean-link" "$out_dir"; mkdir -p "$out_dir"; echo keep > "$out_dir/kept"; echo keep > "$out_dir/app.swift"
    (get_source "file://$repo" v1.0.0-b10000 "$here") || fail "a normal first run must work"
    mkdir -p "$here/.build" "$here/dist" "$here/new" "$tmp/clean/next"; echo keep > "$here/.build/kept"; echo keep > "$here/dist/kept"; echo keep > "$tmp/clean/next/kept"
    echo stray > "$here/stray.swift"; echo stray > "$here/Sources/stray.swift"; echo edited > "$here/Sources/app.swift"
    ln -s "$out_dir" "$here/link"; ln -s "$out_dir" "$here/new/link"; ln -s "$out_dir/kept" "$here/new/file-link"
    if [[ "$from" == linked ]]; then ln -s "$tmp/clean" "$tmp/clean-link"; path="$tmp/clean-link/source"; from="$tmp"; fi
    (cd "$from"; get_source "file://$repo" v1.0.0-b10001 "$path") || fail "the update must work from $from"
    [[ "$(ls -A "$here" | tr '\n' ' ')" == ".build .git .gitignore BUILD.txt dist Sources VERSION.txt " && "$(ls -A "$here/Sources")" == app.swift && "$(cat "$here/Sources/app.swift")" == ok ]] \
      || bad+=" [from $from to $path: $(cd "$here"; find . -path ./.git -prune -o -print | tr '\n' ' ')]"
    [[ -e "$here/.build/kept" && -e "$here/dist/kept" && -e "$tmp/clean/next/kept" && "$(cat "$out_dir/kept" "$out_dir/app.swift" | tr '\n' ' ')" == "keep keep " ]] || bad+=" [from $from: something to keep is gone]"
  done
  rm -rf "$here/Sources" "$here/.build"; ln -s "$out_dir" "$here/Sources"; ln -s "$out_dir" "$here/.build"
  (get_source "file://$repo" v1.0.0-b10000 "$here") || fail "an update must work with a linked Sources"
  [[ ! -L "$here/Sources" && "$(cat "$out_dir/kept" "$out_dir/app.swift" | tr '\n' ' ')" == "keep keep " ]] || bad+=" [a linked folder: its files must stay]"
  echo stray > "$here/stray.swift"
  if (get_source "file://$repo" v1.0.0-b10002 "$here" 2>/dev/null); then fail "this tag doesn't match its files"; fi
  [[ -e "$here/stray.swift" ]] || bad+=" [cleaned before the tag check]"
  [[ -z "$bad" ]] || fail "the source must hold only the release and ignored files:$bad"
}
source_locks() {
  local lock here="$tmp/locks" advice="If the error above mentions a .lock file and no other installer or Git is running, move $tmp/locks to another folder and run this again."
  for lock in index shallow; do
    rm -rf "$here"; (get_source "file://$repo" v1.0.0-b10000 "$here") || fail "a normal first run must work"
    if out="$(get_source "file://$repo" v1.0.0-b99999 "$here" 2>&1)" || [[ "$out" == *"$advice"* ]]; then fail "without a lock there is no advice about it: $out"; fi
    touch "$here/.git/$lock.lock"
    if out="$(get_source "file://$repo" v1.0.0-b10001 "$here" 2>&1)"; then fail "$lock.lock should stop Git"; fi
    [[ "$out" == *"error: couldn't "*"$advice" && -e "$here/.git/$lock.lock" ]] || fail "a stale $lock.lock needs advice and must stay: $out"
  done
}
macos_versions() {
  local v
  fresh; bad=""
  for v in 15.6 15.10 15.6.1 26.0 26 16; do
    out="$(FAKE_sw_vers="$v" CHRUPIO_TAG=v1.0.0-b10010 get)" || true
    [[ "$out" == *"handed over"* ]] || bad+=" [$v refused]"
  done
  for v in 15.5 15 15.5.9 15.05 14.7 9.9 x '15.6;id' "a[\$(touch $tmp/ran)]" $'15.6\nx' $'\xd9\xa1\xd9\xa5.6'; do
    status=0; out="$(FAKE_sw_vers="$v" CHRUPIO_TAG=v1.0.0-b10010 get)" || status=$?
    [[ $status == 1 && "$out" == *"needs macOS 15.6 or later"*"Xcode 26"* ]] || bad+=" [$v: $status $out]"
  done
  [[ ! -e "$tmp/ran" ]] || bad+=" [a version was run]"
  out="$(FAKE_xcrun='Apple Swift version 6.1' get)" || true
  [[ "$out" == *"If the App Store version doesn't support your macOS, download a compatible Xcode 26 from developer.apple.com/download/all, and move it to $sys/Xcode.app."* ]] || bad+=" [Xcode advice: $out]"
  grep -q 'arm64-apple-macos15\.0 ' get.sh || bad+=" [the app's own minimum must stay 15.0]"
  [[ -z "$bad" ]] || fail "building needs macOS 15.6:$bad"
}
build_warning() { # the line right before the build, and not inside an if
  [[ "$(grep -B1 -x 'scripts/build-app.sh' install.sh)" == $'echo "Chrupio will quit after the build, which also stops any recording. Don\'t record a meeting until this finishes."\nscripts/build-app.sh' ]] \
    || fail "install.sh must say before the build that Chrupio will quit"
}
no_root() {
  local refused="error: don't run this with sudo or as root. Run it again without sudo."
  bad=""; fresh; app "$sys/.Chrupio.app.old" 306; rm -rf "$tmp/home/.chrupio"
  status=0; out="$(FAKE_UID=0 get)" || status=$?
  [[ $status == 1 && "$out" == "$refused" && ! -e "$tmp/home/.chrupio" ]] || bad+=" [get.sh: $status $out]"
  status=0; out="$(FAKE_UID=0 steps)" || status=$?
  [[ $status == 1 && "$out" == "$refused" && ! -e "$target" ]] || bad+=" [install.sh: $status $out]"
  section 'usage() {' 'TARGET="$(choose_app_path' install.sh > "$tmp/part3" || fail "the start of install.sh wasn't found"
  { echo 'set -euo pipefail'; cat "$tmp/part3"; } | throwaway > "$run/scripts/help.sh"
  copy_is_safe "$run/scripts/help.sh" || fail "the copied start must be safe"
  status=0; out="$(cd "$run" && FAKE_UID=0 /bin/bash scripts/help.sh --help 2>&1)" || status=$?
  [[ $status == 0 && "$out" == Usage:* ]] || bad+=" [--help: $status $out]"
  status=0; out="$(cd "$run" && FAKE_UID=0 /bin/bash scripts/help.sh 2>&1)" || status=$?
  [[ $status == 1 && "$out" == "$refused" ]] || bad+=" [install.sh without --help: $status $out]"
  [[ -z "$bad" ]] || fail "root must be refused before anything changes:$bad"
}
open_fails() { # a function takes the place of open, so nothing is opened
  local line; line="$(grep '^open "\$TARGET"' install.sh)"
  [[ -n "$line" && "$line" != *$'\n'* && "$line" == 'open "$TARGET"'* ]] || fail "install.sh should open the app in one line"
  out="$(/bin/bash -c 'set -euo pipefail; open() { return 1; }; TARGET=/nowhere/Chrupio.app; '"$line"$'\necho next' 2>&1)" || true
  [[ "$out" == $'warning: Chrupio was installed but couldn\'t be opened; open it from Finder.\nnext' ]] || fail "a failed open must not stop the install: $out"
}
reopened() { # just before the swap; also after the cask is gone, and with only a backup left
  local c place cask third="$tmp/Reopened"
  bad=""; FAKE_APP="$target"; record "$(config "$sys")"; rm -rf "$third"; mkdir -p "$third"; app "$third/Chrupio.app" 306
  for c in "app none" "app cask" "backup none" "backup cask"; do
    read -r place cask <<<"$c"
    fresh; rm -f "$tmp/cask" "$tmp/uninstalled"; [[ $cask == none ]] || touch "$tmp/cask"
    app "$run/dist/Chrupio.app" 10000
    if [[ $place == app ]]; then app "$target" 306; else app "$sys/.Chrupio.app.old" 306; fi
    status=0; out="$(FAKE_RUNNING="$third/Chrupio.app/Contents/MacOS/Chrupio" steps)" || status=$?
    [[ $status == 1 && "$(build_of "$target")" == 306 && "$(ls -A "$sys")" == Chrupio.app && -e "$run/dist/Chrupio.app" ]] || bad+=" [$c: status=$status files=$(ls -A "$sys" | tr '\n' ' ')]"
    [[ "$out" == *"Chrupio was opened again"* && "$out" != *"previous app is back"* && "$(warned "$target" "$out")" == 1 && "$(warned "$third/Chrupio.app" "$out")" == 1 ]] || bad+=" [$c: $out]"
    [[ ! -e "$tmp/cask" ]] || bad+=" [$c: the cask should be gone]"
  done
  [[ -z "$bad" ]] || fail "a reopened Chrupio must stop the swap and keep its app:$bad"
}
handover() { # install.sh runs with /bin/bash, also when it isn't executable
  local t
  bad=""; fresh; app "$target" 306
  status=0; out="$(CHRUPIO_TAG=v1.0.0-b10011 get)" || status=$?
  [[ $status == 3 && "$out" == *"handed over: --yes"* && "$out" != *"Install build"* ]] || bad+=" [not executable: $status $out]"
  for t in v1.0.0-b10013 v1.0.0-b10014; do # missing, and a folder
    status=0; out="$(CHRUPIO_TAG=$t get)" || status=$?
    [[ $status == 1 && "$out" == *"scripts/install.sh can't be run."* && "$(warned "$target" "$out")" == 1 ]] || bad+=" [$t: $status $out]"
  done
  grep -qxF '  exec /bin/bash "$src/scripts/install.sh" "$@"' get.sh || bad+=" [get.sh must use /bin/bash]"
  [[ "$(head -1 install.sh)" == '#!/bin/bash' ]] || bad+=" [install.sh must use /bin/bash]"
  [[ -z "$bad" ]] || fail "the handover:$bad"
}
copies_are_checked() {
  local c
  printf '%s\n' start one end > "$tmp/s"; [[ "$(section start end "$tmp/s")" == $'start\none' ]] || fail "a part ends before its end line"
  for c in 'start one' 'one end' 'end start' 'start start end' 'start end end'; do
    tr ' ' '\n' <<<"$c" > "$tmp/s"
    if section start end "$tmp/s" >/dev/null; then fail "'$c' has a wrong marker"; fi
  done
  for c in 'osascript -e x' 'curl x' 'scripts/build-app.sh' 'open "$TARGET"' ''; do
    printf '%s' "$c" > "$tmp/s"
    if copy_is_safe "$tmp/s"; then fail "'$c' must not be in a copy"; fi
  done
}
for t in ${ONLY:-failed_checks swap_signals aside_fails restore_fails staged_exists staged_stays first_install \
  checked_install_stays old_backup_advice config_values running_elsewhere cask_stop_text help_text \
  source_stays_apart source_settings source_clean source_locks macos_versions build_warning no_root open_fails \
  reopened handover copies_are_checked}; do "$t"; done
echo "install tests passed"
