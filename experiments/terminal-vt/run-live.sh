#!/bin/sh
set -eu

TASK_SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
TASK_REPO_ROOT=$(CDPATH='' cd -- "$TASK_SCRIPT_DIR/../.." && pwd -P)
TASK_OUTPUT_DIR="$TASK_SCRIPT_DIR/.out/live"
TASK_GO=${TERMINAL_VT_GO:-go}
TASK_ODIN=${TERMINAL_VT_ODIN:-odin}
TASK_CC=${TERMINAL_VT_CC:-cc}
TASK_AR=${TERMINAL_VT_AR:-ar}
TASK_CARGO=${TERMINAL_VT_CARGO:-cargo}
TASK_GHOSTTY_PREFIX=${TERMINAL_VT_GHOSTTY_PREFIX:-$TASK_SCRIPT_DIR/.out/libghostty-vt-1.0.0}
TASK_CALIBER_LIB=${TERMINAL_VT_CALIBER_LIB:-}
TASK_ADAPTER_DIR="$TASK_OUTPUT_DIR/adapter"

if [ "$(uname -s)" != Darwin ]; then
	printf '%s\n' 'The live Ghostty/Odin prototype currently targets macOS.' >&2
	exit 2
fi
if [ ! -f "$TASK_GHOSTTY_PREFIX/include/ghostty/vt.h" ]; then
	"$TASK_SCRIPT_DIR/tools/build_ghostty.sh"
fi
if [ -z "$TASK_CALIBER_LIB" ]; then
	TASK_CALIBER_TARGET="$TASK_OUTPUT_DIR/caliber-target"
	TASK_CALIBER_LIB="$TASK_CALIBER_TARGET/release"
	if [ ! -f "$TASK_CALIBER_LIB/libcaliber_ffi.dylib" ]; then
		mkdir -p "$TASK_CALIBER_TARGET"
		CARGO_TARGET_DIR="$TASK_CALIBER_TARGET" "$TASK_CARGO" build \
			--manifest-path "$TASK_REPO_ROOT/.deps/caliber/Cargo.toml" \
			-p caliber-ffi --release
	fi
fi
if [ ! -f "$TASK_CALIBER_LIB/libcaliber_ffi.dylib" ]; then
	printf 'Caliber dylib not found in %s.\n' "$TASK_CALIBER_LIB" >&2
	exit 1
fi

mkdir -p "$TASK_OUTPUT_DIR" "$TASK_ADAPTER_DIR"
(
	cd "$TASK_SCRIPT_DIR/cvt"
	TASK_CGO_LDFLAGS="-L$TASK_CALIBER_LIB"
	if [ -n "${CGO_LDFLAGS:-}" ]; then TASK_CGO_LDFLAGS="$TASK_CGO_LDFLAGS $CGO_LDFLAGS"; fi
	CGO_LDFLAGS="$TASK_CGO_LDFLAGS" \
	DYLD_LIBRARY_PATH="$TASK_CALIBER_LIB${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}" \
		"$TASK_GO" test -count=1 ./...
)
(
	cd "$TASK_REPO_ROOT/experiments/terminal-pty"
	"$TASK_GO" test -count=1 ./...
	"$TASK_GO" build -o "$TASK_OUTPUT_DIR/terminal-pty-worker" ./worker
)

"$TASK_CC" -std=c11 -O2 -Wall -Wextra -Werror -mmacosx-version-min=14.0 \
	-I"$TASK_GHOSTTY_PREFIX/include" \
	-I"$TASK_REPO_ROOT/.deps/caliber/include" \
	-c "$TASK_SCRIPT_DIR/adapter/adapter.c" -o "$TASK_ADAPTER_DIR/ghostty_adapter.o"
"$TASK_CC" -std=c11 -O2 -Wall -Wextra -Werror -mmacosx-version-min=14.0 \
	-I"$TASK_GHOSTTY_PREFIX/include" \
	-I"$TASK_REPO_ROOT/.deps/caliber/include" \
	-c "$TASK_SCRIPT_DIR/adapter/caliber_api.c" -o "$TASK_ADAPTER_DIR/caliber_api.o"
"$TASK_AR" rcs "$TASK_ADAPTER_DIR/libterminalvtadapter.a" \
	"$TASK_ADAPTER_DIR/ghostty_adapter.o" "$TASK_ADAPTER_DIR/caliber_api.o"

"$TASK_ODIN" build "$TASK_SCRIPT_DIR/live" \
	-out:"$TASK_OUTPUT_DIR/terminal-live-probe" \
	-o:speed \
	-minimum-os-version:14.0 \
	"-extra-linker-flags:-L$TASK_ADAPTER_DIR -L$TASK_GHOSTTY_PREFIX/lib -L$TASK_CALIBER_LIB -Wl,-rpath,$TASK_GHOSTTY_PREFIX/lib -Wl,-rpath,$TASK_CALIBER_LIB -lghostty-vt -lcaliber_ffi"

"$TASK_OUTPUT_DIR/terminal-live-probe" "$TASK_OUTPUT_DIR/terminal-pty-worker"
