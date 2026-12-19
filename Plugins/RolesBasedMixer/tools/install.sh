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
/bin/bash "$check" mixer install
DEST="$HOME/Library/Application Support/SpliceKit/plugins/com.innerparakeet.rolebus"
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

check_editor() {
  local status=0
  pgrep -x "Final Cut Pro" >/dev/null || status=$?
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

check_editor
mkdir -p "$DEST"
# Atomic replacement with a fresh inode: avoids keeping the kernel's cached code signature ("Code Signature Invalid") and never leaves a missing or half-written dylib if interrupted.
TMP_DYLIB="$(mktemp "$DEST/.RoleBus.dylib.XXXXXX")"
trap 'rm -f "$TMP_DYLIB"' EXIT
cp build/release/RoleBus.dylib "$TMP_DYLIB"
mv -f "$TMP_DYLIB" "$DEST/RoleBus.dylib"
trap - EXIT
cp plugin-release.json "$DEST/plugin.json"
cp README.md "$DEST/README.md"
rm -rf "$DEST/manual"; [ -d manual ] && cp -R manual "$DEST/manual"
echo "installed in $DEST"
echo "Open the SpliceKit copy of Final Cut Pro. Check Splices > Roles Based Mixer and the latest Role Bus 1.1 entry in ~/Library/Logs/RolesBasedMixer/rb.log."
echo
echo "Switch off:   Splices > Roles Based Mixer > untick 'Roles Based Mixer Enabled' (persists)"
echo "              or quit all copies of Final Cut Pro and move the folder to ~/Library/Application Support/SpliceKit/plugins-disabled/"
echo "Uninstall:    quit all copies of Final Cut Pro and remove the installed plug-in folder. Keep the library settings."
