#!/bin/bash
# Editor Toolkit for SpliceKit - build and install any or all of the plugins.
#
#   ./install.sh --list                 show every plugin and preset
#   ./install.sh --check-tools          check the compiler and SDK without installing
#   ./install.sh --all                  build + install everything
#   ./install.sh raw-tab flip           build + install just these
#   ./install.sh @raw                   build + install a preset (see --list)
#   ./install.sh --uninstall flip       remove a plugin
#
# Needs: Final Cut Pro with SpliceKit, Apple Silicon, and the Xcode command line tools (xcode-select --install).
# Restart Final Cut Pro after installing so SpliceKit loads the new plugins.
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$(pwd)"
DEST="$HOME/Library/Application Support/SpliceKit/plugins"
LOGS="$HOME/Library/Logs/SpliceKit"
BUILD="$ROOT/build"

PRESET_raw="raw-tab raw-multi raw-gyro shortcuts"
PRESET_lock="grade-lock grade-lock-skim paste-below-lock topmost"
PRESET_workspace="workspace-collapse"
PRESET_editing="topmost paste-below-lock xml-clips audio-sync flip inspector-refresh"
PRESET_monitoring="fps-meter"

all_plugins() { ls -1 "$ROOT/plugins"; }
# A plugin name is only ever one of the folders in plugins/ - never a path (e.g. "../plugins/raw-tab" would
# otherwise build into the source folder, and "--uninstall .." would delete the whole SpliceKit plugins folder).
is_plugin() { [[ "$1" != */* && "$1" != .* ]] && all_plugins | grep -qx -- "$1"; }
json_field() { /usr/bin/plutil -extract "$2" raw -o - "$1" 2>/dev/null || true; }

list() {
  echo "Plugins:"
  for p in $(all_plugins); do printf "  %-20s %s\n" "$p" "$(json_field "$ROOT/plugins/$p/plugin.json" description)"; done
  echo; echo "Presets (install with ./install.sh @name):"
  for v in $(compgen -v | grep '^PRESET_'); do printf "  @%-19s %s\n" "${v#PRESET_}" "${!v}"; done
}

check="$ROOT/../../Scripts/developer-tools.sh"
check_tools() {
  [[ -f "$check" ]] || { echo "Open the full SpliceKit source folder so Scripts/developer-tools.sh is available." >&2; exit 1; }
  /bin/bash "$check" toolkit "$@"
}
checked_tools=no

build_one() {
  local p="$1" dir="$ROOT/plugins/$1"
  is_plugin "$p" || { echo "unknown plugin: $p (see --list)"; exit 1; }
  if [[ "$checked_tools" == no ]]; then
    check_tools install
    checked_tools=yes
  fi
  # shellcheck disable=SC1091
  SOURCE=""; PRODUCT=""; FRAMEWORKS=""; source "$dir/build.env"
  local fw=""; for f in $FRAMEWORKS; do fw="$fw -framework $f"; done
  mkdir -p "$BUILD/$p"
  echo "building $p"
  # shellcheck disable=SC2086
  /usr/bin/xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -dynamiclib -fobjc-arc -O2 $fw \
        -Wl,-undefined,dynamic_lookup -o "$BUILD/$p/$PRODUCT" "$dir/$SOURCE" 2> "$BUILD/$p/build.log" \
    || { cat "$BUILD/$p/build.log"; echo "build failed: $p"; exit 1; }
  codesign -s - -f "$BUILD/$p/$PRODUCT" >/dev/null 2>&1
  cp "$dir/plugin.json" "$BUILD/$p/"
}

publish_one() (
  # Keep the live data folder and any extra files. Stage the entire pair on
  # the destination volume before replacing either file.
  t="$DEST/$1"
  for file in "$t/$PRODUCT" "$t/plugin.json"; do
    if [[ -L "$t" || -L "$file" || ( -e "$file" && ! -f "$file" ) ]]; then
      echo "Unexpected item at $file. Check the plug-in folder and retry." >&2
      exit 1
    fi
  done
  mkdir -p "$t/data" "$LOGS" || exit 1
  stage=$(mktemp -d "$t/.install.XXXXXXXX") || exit 1
  publishing=no
  cleanup() {
    # A rename consumes its source. If only the binary moved, restore it
    # before discarding the staging directory, including on a caught signal.
    if [[ "$publishing" == yes && ! -e "$stage/$PRODUCT" && -e "$stage/plugin.json" ]]; then
      if [[ -e "$stage/previous" ]]; then
        mv -f "$stage/previous" "$t/$PRODUCT" || {
          echo "Could not restore $PRODUCT. Keep the recovery folder at $stage." >&2
          return 1
        }
      else
        rm -f "$t/$PRODUCT" || {
          echo "Could not remove the incomplete installation. Check $t before retrying." >&2
          return 1
        }
      fi
    fi
    rm -rf -- "$stage"
  }
  trap cleanup EXIT
  trap 'exit 1' HUP INT TERM
  cp "$BUILD/$1/$PRODUCT" "$stage/$PRODUCT" || exit 1
  cp "$BUILD/$1/plugin.json" "$stage/plugin.json" || exit 1
  if [[ -f "$t/$PRODUCT" ]]; then
    cp -p "$t/$PRODUCT" "$stage/previous" || exit 1
  fi
  publishing=yes
  mv -f "$stage/$PRODUCT" "$t/$PRODUCT" || exit 1
  mv -f "$stage/plugin.json" "$t/plugin.json" || exit 1
  echo "  installed -> $t"
)

install_one() {
  local p="$1"
  build_one "$p"
  publish_one "$p" || exit 1
}

uninstall_one() {
  local p="$1"
  is_plugin "$p" || { echo "unknown plugin: $p (see --list)"; return; }
  local t="$DEST/$p"
  [ -d "$t" ] || { echo "not installed: $p"; return; }
  rm -rf -- "$t" && echo "removed $p"
}

expand() {
  local out=""
  for a in "$@"; do
    case "$a" in
      @*) v="PRESET_${a#@}"; [ -n "${!v:-}" ] || { echo "unknown preset: $a"; exit 1; }; out="$out ${!v}";;
      *) out="$out $a";;
    esac
  done
  echo "$out" | tr ' ' '\n' | awk 'NF && !seen[$0]++'
}

hints() {
  local sel=" $* "
  for p in raw-multi raw-gyro shortcuts; do
    [[ "$sel" == *" $p "* && "$sel" != *" raw-tab "* && ! -d "$DEST/raw-tab" ]] && echo "note: $p works best with raw-tab installed too."
  done
  [[ "$sel" == *" grade-lock-skim "* && "$sel" != *" grade-lock "* && ! -d "$DEST/grade-lock" ]] && echo "note: grade-lock-skim is the second half of grade-lock; install both."
  return 0
}

case "${1:-}" in
  ""|-h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; echo; list;;
  --list) list;;
  --check-tools) check_tools;;
  --uninstall) shift; for p in $(expand "$@"); do uninstall_one "$p"; done; echo "Restart Final Cut Pro to unload.";;
  --all) sel=$(all_plugins); for p in $sel; do install_one "$p"; done; echo "Done. Restart Final Cut Pro.";;
  *) sel=$(expand "$@"); for p in $sel; do install_one "$p"; done; hints $sel; echo "Done. Restart Final Cut Pro.";;
esac
