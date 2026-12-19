#!/bin/bash
# Build the RoleBus release dylib and install it as a SpliceKit plugin.
#   tools/install.sh          build + install or update after quitting every copy of Final Cut Pro
#   tools/install.sh build    build only (safe any time) -> build/release/RoleBus.dylib
#   tools/install.sh --check-tools    check the compiler, SDK and nm without installing
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
check="$ROOT/../../Scripts/developer-tools.sh"
[ -f "$check" ] || {
  echo "Missing ../../Scripts/developer-tools.sh. Expand the complete SpliceKit 4.1.0-build-3 source ZIP and run tools/install.sh from Plugins/RolesBasedMixer." >&2
  echo "https://github.com/latenitefilms/SpliceKit/archive/refs/tags/4.1.0-build-3.zip" >&2
  exit 1
}
if [ "${1:-}" = --check-tools ]; then exec /bin/bash "$check" mixer; fi
DEST="$HOME/Library/Application Support/SpliceKit/plugins/com.innerparakeet.rolebus"

check_editor() {
  # macOS bash 3.2 reports a missing command as 1, pgrep's "no matches",
  # inside || or if under errexit. Read the real status with errexit off.
  local status flags=$-
  set +e
  pgrep -x "Final Cut Pro" >/dev/null
  status=$?
  [[ "$flags" == *e* ]] && set -e
  # A first install cannot replace a loaded binary. An upgrade requires
  # pgrep's specific "no matches" result, even when the command is missing.
  [[ -e "$DEST/RoleBus.dylib" || -L "$DEST/RoleBus.dylib" ]] || return 0
  case "$status" in
    1) return 0 ;;
    0) echo "Final Cut Pro is running and RoleBus.dylib is already installed. Quit every copy of Final Cut Pro before running tools/install.sh again." >&2 ;;
    *) echo "Could not check whether Final Cut Pro is running (pgrep status $status). Quit every editor, check that pgrep is available and retry tools/install.sh." >&2 ;;
  esac
  return 2
}

require_file() {
  [[ -f "$1" && -s "$1" && ! -L "$1" ]] || {
    echo "Missing or invalid $1. Use the complete SpliceKit source ZIP and retry." >&2
    return 1
  }
}

check_source() {
  local images image unexpected
  require_file plugin-release.json
  require_file README.md
  require_file manual/index.html
  unexpected=$(find manual ! -type f ! -type d -print)
  [[ -z "$unexpected" ]] || { echo "Unexpected link or special file in manual. Check the source ZIP." >&2; return 1; }
  # The HTML manual links to the images shipped alongside it.
  images=$(LC_ALL=C grep -Eo 'img/[[:alnum:]_.-]+' manual/index.html) || [[ $? == 1 ]]
  for image in $images; do require_file "manual/$image"; done
  [[ "$(/usr/bin/plutil -extract id raw -o - plugin-release.json)" == com.innerparakeet.rolebus &&
     "$(/usr/bin/plutil -extract name raw -o - plugin-release.json)" == "Role Bus" &&
     "$(/usr/bin/plutil -extract apiVersion raw -o - plugin-release.json)" == 1 &&
     "$(/usr/bin/plutil -extract entry.native raw -o - plugin-release.json)" == RoleBus.dylib &&
     "$(/usr/bin/plutil -extract version raw -o - plugin-release.json)" == 1.1 ]] || {
    echo "Unexpected mixer manifest. Use the complete SpliceKit source ZIP and retry." >&2
    return 1
  }
}

exists() { [[ -e "$1" || -L "$1" ]]; }

matches_payload() {
  local folder=$1 name=$2
  [[ ! -L "$folder/$name" ]] || return 1
  [[ "$name" == manual || -f "$folder/$name" ]] || return 1
  case "$name" in
    manual) [[ -d "$folder/manual" ]] && diff -qr manual "$folder/manual" ;;
    RoleBus.dylib) cmp -s build/release/RoleBus.dylib "$folder/$name" ;;
    plugin.json) cmp -s plugin-release.json "$folder/$name" ;;
    README.md) cmp -s README.md "$folder/$name" ;;
  esac
}

verify_payload() {
  local name
  for name in manual README.md RoleBus.dylib plugin.json; do
    matches_payload "$1" "$name" || { echo "Could not verify $1/$name." >&2; return 1; }
  done
}

move_to_empty() {
  ! exists "$2" && mv -n "$1" "$2" && ! exists "$1" && exists "$2"
}

rollback() {
  local name live failed=no
  for name in plugin.json RoleBus.dylib README.md manual; do
    live="$DEST/$name"
    # Only a completed rename consumes a staged name. This also covers a
    # signal delivered after rename but before the command returns.
    if ! exists "$incoming/$name"; then
      if ! matches_payload "$DEST" "$name"; then
        echo "Cannot safely withdraw $live. Check for intervening changes." >&2
        failed=yes
        continue
      fi
      if [[ "$name" != manual && -f "$previous/$name" ]]; then
        mv -f "$previous/$name" "$live" || failed=yes
      else
        move_to_empty "$live" "$incoming/$name" || failed=yes
      fi
    fi
  done
  # An interruption can also land between the two directory moves.
  if exists "$previous/manual"; then
    move_to_empty "$previous/manual" "$DEST/manual" || failed=yes
  fi
  [[ "$failed" == no ]]
}

keep_recovery() {
  echo "Keep the recovery folder at $pending and the installed files. Leave all editors closed and contact support before retrying." >&2
}

finish_install() {
  local status=$1
  trap - EXIT
  trap '' HUP INT TERM
  if [[ "$publishing" == yes && "$verified" != yes ]]; then
    if ! rollback; then
      echo "Could not restore every previous file." >&2
      keep_recovery
      exit 1
    fi
    echo "Restored the previous files. Correct the problem and retry tools/install.sh." >&2
  fi
  # Once the full set is verified, a cleanup error must never initiate
  # another rollback with potentially incomplete backups.
  if ! rm -rf -- "$pending"; then
    [[ "$verified" != yes ]] || echo "The new files were verified, but cleanup failed." >&2
    keep_recovery
    exit 1
  fi
  if [[ "$created" == yes && "$status" != 0 ]]; then
    rmdir "$DEST" 2>/dev/null || :  # Leave a populated folder intact.
  fi
  exit "$status"
}

publish_mixer() (
  # Keep the EXIT trap's state in this subshell through function return.
  pending="$DEST/.RoleBus-install-pending"
  incoming="$pending/incoming"
  previous="$pending/previous"
  publishing=no
  verified=no
  created=no
  [[ ! -L "$DEST" ]] || { echo "Check the linked plug-in folder at $DEST." >&2; exit 1; }
  if [[ ! -d "$DEST" ]]; then
    mkdir -p "${DEST%/*}"
    mkdir "$DEST"
    created=yes
  fi
  # A previous interruption or another installer owns an existing folder.
  if ! mkdir -m 700 "$pending"; then
    if exists "$pending"; then keep_recovery; fi
    exit 1
  fi
  trap 'finish_install "$?"' EXIT
  trap 'exit 1' HUP INT TERM
  mkdir "$incoming" "$previous"
  cp build/release/RoleBus.dylib "$incoming/RoleBus.dylib"
  cp plugin-release.json "$incoming/plugin.json"
  cp README.md "$incoming/README.md"
  cp -R manual "$incoming/manual"
  verify_payload "$incoming"

  for name in README.md RoleBus.dylib plugin.json; do
    if exists "$DEST/$name"; then
      [[ -f "$DEST/$name" && ! -L "$DEST/$name" ]] || { echo "Unexpected file at $DEST/$name." >&2; exit 1; }
      cp -p "$DEST/$name" "$previous/$name"
      cmp -s "$DEST/$name" "$previous/$name" || {
        echo "Could not verify the backup of $DEST/$name. Check free space and retry." >&2
        exit 1
      }
    fi
  done
  if exists "$DEST/manual" && [[ ! -d "$DEST/manual" || -L "$DEST/manual" ]]; then
    echo "Unexpected item at $DEST/manual." >&2
    exit 1
  fi

  check_editor
  publishing=yes
  if exists "$DEST/manual"; then move_to_empty "$DEST/manual" "$previous/manual" || exit 1; fi
  move_to_empty "$incoming/manual" "$DEST/manual" || exit 1
  for name in README.md RoleBus.dylib plugin.json; do
    if [[ "$name" == RoleBus.dylib ]]; then check_editor; fi
    if exists "$previous/$name"; then
      # Each regular file, especially a previously loaded dylib, changes
      # atomically to a fresh inode. Publish the manifest last.
      [[ ! -L "$DEST/$name" && -f "$DEST/$name" ]] && cmp -s "$previous/$name" "$DEST/$name" || {
        echo "The installed $name changed during setup. Check the file and retry." >&2
        exit 1
      }
      mv -f "$incoming/$name" "$DEST/$name"
    else
      move_to_empty "$incoming/$name" "$DEST/$name" || exit 1
    fi
  done
  verify_payload "$DEST"
  verified=yes
)

if [[ "${1:-}" != build ]]; then
  check_source
  check_editor
fi

/bin/bash "$check" mixer install
R=rel
mkdir -p build/release
/usr/bin/xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -dynamiclib -fobjc-arc -framework Foundation -framework CoreMedia -framework AudioToolbox -framework AppKit -framework QuartzCore \
  -DRBBus=RBBus_$R -DRBBusModel=RBBusModel_$R -DRBLane=RBLane_$R -DRBLaneView=RBLaneView_$R -DRBLaneTip=RBLaneTip_$R -DRBMixerView=RBMixerView_$R -DRBMixerListView=RBMixerListView_$R \
  -DRBMixerStrip=RBMixerStrip_$R -DRBMixerFxVC=RBMixerFxVC_$R -DRBMixerCtl=RBMixerCtl_$R -DRBMixerDoc=RBMixerDoc_$R -DRBFxWatch=RBFxWatch_$R -DRBRoleAcc=RBRoleAcc_$R -DRBRoleCtl=RBRoleCtl_$R -DRBRoleTip=RBRoleTip_$R -DRBPassView=RBPassView_$R \
  -Wl,-undefined,dynamic_lookup -install_name @rpath/RoleBus.dylib -o build/release/RoleBus.dylib RoleBus.m
codesign -s - -f build/release/RoleBus.dylib
/usr/bin/xcrun --sdk macosx nm -gU build/release/RoleBus.dylib | grep -q SpliceKitPlugin_init || { echo "ERROR: SpliceKitPlugin_init not exported"; exit 1; }
echo "built build/release/RoleBus.dylib"
[ "${1:-}" = "build" ] && exit 0

require_file build/release/RoleBus.dylib
publish_mixer
echo "installed in $DEST"
echo "Open the SpliceKit copy of Final Cut Pro. Check Splices > Roles Based Mixer and the latest Role Bus 1.1 entry in ~/Library/Logs/RolesBasedMixer/rb.log."
echo
echo "Switch off:   Splices > Roles Based Mixer > untick 'Roles Based Mixer Enabled' (persists)"
echo "              or quit all copies of Final Cut Pro and move the folder to ~/Library/Application Support/SpliceKit/plugins-disabled/"
echo "Uninstall:    quit all copies of Final Cut Pro and remove the installed plug-in folder. Keep the library settings."
