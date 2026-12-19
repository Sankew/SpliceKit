#!/bin/bash
# Shared by the two source installers and the patcher. 'patcher' only checks
# readiness. Its Install button owns the request to macOS. The patcher
# reserves 10 for installable missing tools, 2 for repair, 3 for temporary
# storage and 4 for a moved or missing Xcode selection.
set -eo pipefail

client=$1
case "$client" in
    patcher) target=() ;;
    mixer|toolkit) target=(-arch arm64 -mmacosx-version-min=14.0) ;;
    *) exit 2 ;;
esac

unavailable() {
    if [[ "$client" == patcher && "$1" != missing ]]; then
        # The panel owns the repair instructions. Keep the selected path
        # and any compiler diagnostic without duplicating terminal prompts.
        echo "$selected" >&2
        if [[ "$1" == xcode ]]; then exit 4; fi
        exit 2
    fi
    echo "Apple’s developer tools are needed to build this software." >&2
    if [[ "$1" == xcode ]]; then
        echo "The selected Xcode is missing or has moved: $selected" >&2
        echo "Open your current Xcode and check Settings > Locations > Command Line Tools. If you removed Xcode, ask your Mac administrator to reset the system-wide developer selection to its default (xcode-select --reset)." >&2
        echo "Run the same command again after correcting the selection." >&2
        exit 4
    elif [[ "$1" == repair ]]; then
        echo "Check System Settings > General > Software Update for Command Line Tools and SDK updates. If you use Xcode, open it to finish setup, review the license and check Settings > Locations > Command Line Tools. Then run the same command again." >&2
        exit 2
    elif [[ "$client" != patcher && "$1" == missing && "$mode" == install && -t 0 && -t 2 ]]; then
        printf 'Open Apple’s Command Line Tools installer? [y/N] ' >&2
        if IFS= read -r answer && [[ "$answer" == [yY] || "$answer" == [yY][eE][sS] ]]; then
            if /usr/bin/xcode-select --install >&2; then
                echo "Installation requested. In Apple’s dialog, click Install, review the license and click Done when finished. If you cancel, you can try again later." >&2
                echo "Run the same command again after installation." >&2
                exit 1
            fi
            echo "macOS couldn’t start the installer. If it is already open, finish it first." >&2
        fi
    fi
    echo "To request installation manually, open Terminal and run /usr/bin/xcode-select --install" >&2
    echo "Click Install, review the license and click Done when finished. Then run the same command again." >&2
    echo "If macOS says the tools are already installed, check System Settings > General > Software Update." >&2
    echo "Help: https://developer.apple.com/documentation/xcode/installing-the-command-line-tools" >&2
    if [[ "$client" == patcher ]]; then exit 10; fi
    exit 1
}

scratch_failure() {
    echo "Couldn’t create temporary files in ${TMPDIR:-/tmp}. Check free space and write access, then retry." >&2
    exit 3
}

mode=${2:-check}
# /usr/bin/clang and friends can be stubs that pop up an installer. Check
# the selection first. Never fall through to a stub with no developer dir.
selected=$(/usr/bin/xcode-select --print-path 2>/dev/null) || unavailable missing
[[ -n "$selected" ]] || unavailable missing
selected=${selected%/}
case "$selected" in
    */CommandLineTools) provider=clt ;;
    *.app/Contents/Developer|*.app) provider=xcode ;;
    *) provider=other ;;
esac
if [[ ! -d "$selected" && "$provider" == xcode ]]; then
    unavailable xcode
fi
if [[ ! -d "$selected" || ( ! -x "$selected/usr/bin/clang" && ! -x "$selected/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang" ) ]]; then
    if [[ "$provider" == clt ]]; then unavailable missing; fi
    unavailable repair
fi
export DEVELOPER_DIR="$selected"

# A path or a version number alone cannot detect a broken SDK or linker.
work=$(mktemp -d "${TMPDIR:-/tmp}/SpliceKit-tools.XXXXXXXX") || scratch_failure
trap 'rm -rf "$work"' EXIT
printf '%s\n' '#import <Foundation/Foundation.h>' 'int main(void) { return 0; }' > "$work/check.m" || scratch_failure
if ! /usr/bin/xcrun --no-cache --sdk macosx clang "${target[@]}" -framework Foundation "$work/check.m" -o "$work/check"; then
    # Some upgrades leave clang but remove the selected xcrun. Only use
    # that clue after a failed build, so a working selection always wins.
    if [[ "$provider" == clt && ! -x "$selected/usr/bin/xcrun" ]]; then unavailable missing; fi
    unavailable repair
fi
if [[ "$1" == mixer ]] && ! /usr/bin/xcrun --no-cache --sdk macosx nm -gU "$work/check" >/dev/null; then
    unavailable repair
fi
echo "Developer tools ready ($selected)"
