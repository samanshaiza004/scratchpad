#!/bin/sh
set -eu

TASK_SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
TASK_EXPERIMENT_DIR=$(CDPATH='' cd -- "$TASK_SCRIPT_DIR/.." && pwd -P)
TASK_OUTPUT_DIR="$TASK_EXPERIMENT_DIR/.out"
TASK_VERSION=1.0.0
TASK_SOURCE_SHA256=4a6ef758be721923e1969e7b81b443dcc92d8dd3fb5a39600c03a8817a753676
TASK_DEPS_SHA256=4d5ea5e448e4c7ea8fb55ccbaa8668f2a97d44f438cee831e2b7ecd162d85c29
TASK_PREFIX=${TERMINAL_VT_GHOSTTY_PREFIX:-$TASK_OUTPUT_DIR/libghostty-vt-$TASK_VERSION}
TASK_ZIG=${TERMINAL_VT_ZIG:-zig}
TASK_DIST_DIR="$TASK_OUTPUT_DIR/libghostty-vt-$TASK_VERSION-dist"
TASK_SOURCE_TARBALL="$TASK_DIST_DIR/libghostty-vt-$TASK_VERSION.tar.gz"
TASK_DEPS_TARBALL="$TASK_DIST_DIR/libghostty-vt-$TASK_VERSION-deps.tar.gz"
TASK_SOURCE_DIR="$TASK_DIST_DIR/libghostty-vt-$TASK_VERSION"
TASK_DEPS_DIR="$TASK_DIST_DIR/libghostty-vt-$TASK_VERSION-deps"

if [ "$(uname -s)" != Darwin ]; then
	printf '%s\n' 'This T0 adapter currently targets macOS only.' >&2
	exit 2
fi

if [ -f "$TASK_PREFIX/include/ghostty/vt.h" ] && [ -f "$TASK_PREFIX/lib/libghostty-vt.1.dylib" ]; then
	printf 'Using libghostty-vt %s at %s\n' "$TASK_VERSION" "$TASK_PREFIX"
	exit 0
fi

if ! command -v "$TASK_ZIG" >/dev/null 2>&1; then
	printf 'Zig 0.17.x is required to build libghostty-vt %s.\n' "$TASK_VERSION" >&2
	exit 1
fi
case "$("$TASK_ZIG" version)" in
	0.17.*) ;;
	*) printf 'libghostty-vt %s requires Zig 0.17.x; found %s.\n' "$TASK_VERSION" "$("$TASK_ZIG" version)" >&2; exit 1 ;;
esac

mkdir -p "$TASK_DIST_DIR" "$TASK_PREFIX"
if [ ! -f "$TASK_SOURCE_TARBALL" ]; then
	curl -fL --retry 3 -o "$TASK_SOURCE_TARBALL" "https://release.files.ghostty.org/libghostty-vt/$TASK_VERSION/libghostty-vt-$TASK_VERSION.tar.gz"
fi
if [ ! -f "$TASK_DEPS_TARBALL" ]; then
	curl -fL --retry 3 -o "$TASK_DEPS_TARBALL" "https://release.files.ghostty.org/libghostty-vt/$TASK_VERSION/libghostty-vt-$TASK_VERSION-deps.tar.gz"
fi
printf '%s  %s\n' "$TASK_SOURCE_SHA256" "$TASK_SOURCE_TARBALL" | shasum -a 256 -c -
printf '%s  %s\n' "$TASK_DEPS_SHA256" "$TASK_DEPS_TARBALL" | shasum -a 256 -c -

if [ ! -f "$TASK_SOURCE_DIR/LIB_VERSION" ]; then
	tar -xzf "$TASK_SOURCE_TARBALL" -C "$TASK_DIST_DIR"
fi
if [ ! -d "$TASK_DEPS_DIR" ]; then
	tar -xzf "$TASK_DEPS_TARBALL" -C "$TASK_DIST_DIR"
fi

TASK_ARCH=$(uname -m)
case "$TASK_ARCH" in
	arm64) TASK_ARCH=aarch64 ;;
	esac
TASK_CACHE=$(mktemp -d "${TMPDIR:-/tmp}/alicorn-libghostty-vt.XXXXXX")
trap 'rm -rf "$TASK_CACHE"' EXIT HUP INT TERM
(
	cd "$TASK_SOURCE_DIR"
	ZIG_GLOBAL_CACHE_DIR="$TASK_CACHE" "$TASK_ZIG" build \
		--prefix "$TASK_PREFIX" \
		--system "$TASK_DEPS_DIR" \
		-Dtarget="$TASK_ARCH-macos.14.0" \
		-Doptimize=ReleaseFast \
		-Dcpu=baseline
)
test -f "$TASK_PREFIX/include/ghostty/vt.h"
test -f "$TASK_PREFIX/lib/libghostty-vt.1.dylib"
printf 'Built libghostty-vt %s for %s at %s\n' "$TASK_VERSION" "$TASK_ARCH-macos.14.0" "$TASK_PREFIX"
