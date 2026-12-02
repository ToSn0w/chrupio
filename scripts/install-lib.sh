# Sourced by scripts/install.sh; tested by scripts/tests/install.test.sh.

# Where to install: over the copy already in /Applications, so Claude Code's and Chrome's stored paths keep
# working, otherwise the user's Applications folder. If an interrupted run left only a backup in /Applications, go
# there, and it is put back first. An app that is there always wins over a backup, which may be older.
# Arguments: /Applications, ~/Applications.
choose_app_path() {
  if [[ -d "$1/Chrupio.app" ]]; then echo "$1/Chrupio.app"
  elif [[ -d "$2/Chrupio.app" ]]; then echo "$2/Chrupio.app"
  elif [[ -d "$1/.Chrupio.app.old" ]]; then echo "$1/Chrupio.app"
  else echo "$2/Chrupio.app"; fi
}

# Where the previous app is kept while it is out of the way. Argument: target path.
backup_path() { echo "$(dirname "$1")/.Chrupio.app.old"; }

# Puts the backup back, but only when there is no app at the target. Argument: target path.
restore_app() {
  local old; old="$(backup_path "$1")"
  if [[ -e "$old" && ! -e "$1" ]]; then mv "$old" "$1" || return 1; fi
}

app_is_fixed() { local build; build="$(app_build "$1")" && (( 10#$build >= 10000 )); }

# Names the backup, if it is still there after a failed install. Next to an app, it is safe to delete only if it is
# older than build 10000 and the app isn't: after a forced kill, the app may be one that was never checked.
# Argument: target path.
describe_backup() {
  local old where; old="$(backup_path "$1")"
  [[ -e "$old" ]] || return 0
  where="$old (hidden; Cmd+Shift+. shows it in Finder)"
  if [[ ! -e "$1" ]]; then
    echo "The previous app couldn't be put back. It's kept at $where. Keep it until an install succeeds."
  elif [[ $KEEP_BACKUP == 1 ]]; then
    echo "The new app at $1 wasn't confirmed and couldn't be moved aside, so don't open it. The previous app is kept at $where. Copy the previous app somewhere safe before running this again, because the next run may replace it."
  elif app_is_fixed "$1" && app_build "$old" >/dev/null && ! app_is_fixed "$old"; then
    echo "An older copy is at $where. If it stops an install, delete it yourself."
  else
    echo "There is also a copy at $where. This script can't tell which copy was checked, so don't delete either. The next run may replace the hidden one, so copy it somewhere safe first. If it stops an install, move it to another folder."
  fi
}

# After an install that didn't finish: puts the previous app back, also in place of a new app that wasn't confirmed,
# and says which copies are left. The new app is deleted only once the previous one is back. Argument: target path.
undo_install() {
  local staged aside=0; staged="$(dirname "$1")/.Chrupio.app.new"
  if [[ $MOVED == 1 && -e "$1" && -e "$(backup_path "$1")" ]]; then
    # Deleted first: mv would put the app inside a folder that is already there.
    if rm -rf "$staged" && mv "$1" "$staged"; then aside=1; else KEEP_BACKUP=1; fi
  fi
  restore_app "$1"
  if [[ $aside == 1 && -e "$1" ]]; then
    rm -rf "$staged"
    echo "The previous app is back at $1. The new app is still at $PWD/dist/Chrupio.app."
  fi
  if [[ -e "$staged" ]]; then
    echo "A new app that wasn't confirmed is still at $staged (hidden; Cmd+Shift+. shows it in Finder). If it stops an install, delete it yourself."
  fi
  describe_backup "$1"
  if [[ $FIRST_INSTALL == 1 && -e "$1" ]]; then
    echo "The app at $1 is the new one, but its build wasn't confirmed, so don't open it. The new app is also at $PWD/dist/Chrupio.app. Run this again."
  fi
}

# The next five functions are the same in get.sh, and the tests check that they stay the same.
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

# From here on, HUP, INT and TERM take effect only after the command that is running has ended. Otherwise TERM or HUP
# would end this script while Homebrew still runs, and Homebrew could delete the app after the EXIT trap puts it back.
# Bash only waits for a command it runs itself: never run "brew uninstall" in $(...), ( ) or a pipe.
hold_signals() { trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM; }

cask_installed() { command -v brew >/dev/null && brew list --cask chrupio >/dev/null 2>&1; }

# Prints the path of the app that "brew uninstall" would delete, or fails if that isn't certain. Homebrew saves the
# folder in the cask's config.json (explicit, then env, then default) and what to remove in INSTALL_RECEIPT.json. The
# published cask has one app with its usual name, and a zap, which an uninstall doesn't run. Anything else is
# treated as unknown. A missing explicit or env section is empty, as in Homebrew. Homebrew never writes null for one,
# and null for env would make it use the current HOMEBREW_CASK_OPTS. Every x keeps newlines that $(...) would drop.
cask_app_path() {
  local meta count i found=0 key keys dir=""
  meta="$(brew --caskroom 2>/dev/null)" && [[ "$meta" == /* ]] || return 1
  meta="$meta/chrupio/.metadata"
  count="$(plutil -extract uninstall_artifacts raw -expect array "$meta/INSTALL_RECEIPT.json" 2>/dev/null)" || return 1
  for ((i = 0; i < count; i++)); do
    case "$(plutil -extract "uninstall_artifacts.$i" raw -expect dictionary "$meta/INSTALL_RECEIPT.json" 2>/dev/null && echo x)" in
      $'app\nx')
        [[ "$(plutil -extract "uninstall_artifacts.$i.app" json -o - "$meta/INSTALL_RECEIPT.json" 2>/dev/null)" == '["Chrupio.app"]' ]] || return 1
        found=$((found + 1)) ;;
      $'zap\nx') ;;
      *) return 1 ;;
    esac
  done
  [[ $found == 1 ]] || return 1
  # Shows that the file can be read, so a section that isn't found below really is missing.
  plutil -extract default raw -expect dictionary "$meta/config.json" >/dev/null 2>&1 || return 1
  for key in explicit env default; do
    plutil -type "$key" "$meta/config.json" >/dev/null 2>&1 || continue
    keys="$(plutil -extract "$key" raw -expect dictionary "$meta/config.json" 2>/dev/null)" || return 1
    [[ $'\n'"$keys"$'\n' == *$'\nappdir\n'* ]] || continue
    dir="$(plutil -extract "$key.appdir" raw -expect string "$meta/config.json" 2>/dev/null && echo x)" || return 1
    dir="${dir%$'\n'x}"
    break
  done
  [[ "$dir" == /* && "$dir" != *$'\n'* ]] || return 1
  echo "$dir/Chrupio.app"
}

# True when uninstalling the cask can delete only the app that remove_cask sets aside, or no app at all. Otherwise
# explains what to do. A folder that isn't there may be on an unplugged disk, so it doesn't count as a missing app.
# Argument: target path.
check_cask() {
  local path dir target_dir; target_dir="$(dirname "$1")"
  if path="$(cask_app_path)"; then
    dir="$(dirname "$path")"
    if [[ "$dir" -ef "$target_dir" || "$dir" == "$target_dir" ]]; then return 0; fi
    if [[ -d "$dir" && ! -e "$path" && ! -L "$path" ]]; then return 0; fi
    echo "error: Homebrew's Chrupio belongs at $path, not $1, so removing the Homebrew version could delete that app."
  else
    path="Homebrew's Chrupio.app, wherever you chose to install it (if you aren't sure, every Chrupio.app you find)"
    echo "error: couldn't tell which app Homebrew would delete when its version is removed."
  fi
  # With only a backup, install.sh puts it back when it exits.
  if [[ -e "$1" || ! -e "$(backup_path "$1")" ]]; then
    echo "Chrupio and its Homebrew cask weren't moved or removed. Your meetings are safe. To continue:"
  else
    echo "Chrupio's Homebrew cask wasn't removed. Your meetings are safe. To continue:"
  fi
  echo "  1. Quit Chrupio. If the app is on another disk, connect it. In Finder, move this to the Trash, and don't"
  echo "     empty the Trash until the install succeeds: $path"
  echo "  2. Run: HOMEBREW_NO_AUTOREMOVE=1 brew uninstall --cask chrupio"
  echo "     (without --zap, which deletes meetings)"
  echo "  3. Run this again."
  echo "If Chrupio's folder changes, connect Claude Code again: answer Yes when asked, or use Settings > Claude Code > Connect to Claude Code (or Repair connection, if shown)."
  return 1
} >&2

# Removes the 1.0.0 cask, if installed. It would otherwise still own the app's path, and a later "brew uninstall"
# would delete the new app. Homebrew deletes whatever is at that path, so the app is moved aside first and put back
# afterwards; Homebrew skips an app that isn't there. Call check_cask first. If this is interrupted, the backup shows the next run where
# the app was. Never --zap: that deletes meetings. Argument: target path.
remove_cask() {
  local target=$1 old status=0
  old="$(backup_path "$target")"
  cask_installed || return 0
  echo "Removing the old Homebrew version. Your meetings and settings stay."
  restore_app "$target" || return 1
  if [[ -e "$target" ]]; then
    rm -rf "$old" || return 1
    mv "$target" "$old" || return 1
  fi
  # Without NO_AUTOREMOVE, Homebrew would also remove unrelated packages that nothing needs any more.
  HOMEBREW_NO_AUTOREMOVE=1 brew uninstall --cask chrupio || status=1
  # A pinned cask stays installed although brew exits with 0.
  if cask_installed; then status=1; fi
  restore_app "$target" || return 1
  return $status
}

# True when the app's build number is the expected one. Arguments: app, build.
app_has_build() { local build; build="$(app_build "$1")" && [[ "$build" == "$2" ]]; }

# Puts a built app at the target. The old copy comes back if that fails. Otherwise it stays as the backup, which
# install.sh deletes once it has checked the new app. MOVED and FIRST_INSTALL tell undo_install what was there. A
# signal between the first move and MOVED=1 is safe: there is no app at the target yet, so the backup just goes back. Arguments: built app, target path.
replace_app() {
  local built=$1 target=$2 dir staged old
  dir="$(dirname "$target")"; staged="$dir/.Chrupio.app.new"; old="$(backup_path "$target")"
  mkdir -p "$dir" || return 1
  restore_app "$target" || return 1
  rm -rf "$staged" || return 1
  ditto "$built" "$staged" || { rm -rf "$staged"; return 1; }
  if [[ -e "$target" ]]; then
    { rm -rf "$old" && mv "$target" "$old"; } || { rm -rf "$staged"; return 1; }
    MOVED=1
  else
    FIRST_INSTALL=1
  fi
  if ! mv "$staged" "$target"; then
    restore_app "$target" || true
    rm -rf "$staged"
    return 1
  fi
}
