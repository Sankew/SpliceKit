#!/bin/bash
# Shared by the two source installers and the patcher. 'patcher' only checks
# readiness. Its Install button owns the request to macOS.
set -eo pipefail

case "$1" in
    patcher) target=() ;;
    mixer|toolkit) target=(-arch arm64 -mmacosx-version-min=14.0) ;;
    *) exit 2 ;;
esac

unavailable() {
    echo "Apple’s developer tools are needed to build this software." >&2
    if [[ "$1" == repair ]]; then
        echo "Open Xcode to finish setup and review its license. Check Xcode > Settings > Locations > Command Line Tools or check Software Update in System Settings." >&2
    elif [[ "$1" == missing && "$mode" == install && -t 0 && -t 2 ]]; then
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
    echo "Help: https://developer.apple.com/documentation/xcode/installing-the-command-line-tools" >&2
    if [[ "$1" == repair ]]; then exit 2; fi
    exit 1
}

mode=${2:-check}
# /usr/bin/clang and friends can be stubs that pop up an installer. Check
# the selection first. Never fall through to a stub with no developer dir.
selected=$(/usr/bin/xcode-select --print-path 2>/dev/null) || unavailable missing
[[ -n "$selected" && -d "$selected" ]] || unavailable missing
export DEVELOPER_DIR="$selected"
if [[ ! -x "$selected/usr/bin/clang" && ! -x "$selected/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang" ]]; then
    unavailable repair
fi

# A path or a version number alone cannot detect a broken SDK or linker.
work=$(mktemp -d "${TMPDIR:-/tmp}/SpliceKit-tools.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
printf '%s\n' '#import <Foundation/Foundation.h>' 'int main(void) { return 0; }' > "$work/check.m"
if ! /usr/bin/xcrun --no-cache --sdk macosx clang "${target[@]}" -framework Foundation "$work/check.m" -o "$work/check"; then
    unavailable repair
fi
if [[ "$1" == mixer ]] && ! /usr/bin/xcrun --no-cache --sdk macosx nm -gU "$work/check" >/dev/null; then
    unavailable repair
fi
echo "Developer tools ready ($selected)"
