#!/bin/bash
# Host-free regression suite. No plugin installation, app launch or user defaults.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
work="$(mktemp -d "$PWD/build/mixer-tests.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work/" RB_TEST_HOME="$work" ROLEBUS_LOADED_FROM=fixture
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$work/modules}"
clang -arch arm64 -mmacosx-version-min=14.0 -fobjc-arc -Werror \
  -framework Foundation -framework AppKit -framework AudioToolbox -framework CoreMedia -framework QuartzCore \
  -I"${RB_TEST_SOURCE:-.}" -Wl,-export_dynamic tests/MixerTests.m -o "$work/mixer-tests"
"$work/mixer-tests"
