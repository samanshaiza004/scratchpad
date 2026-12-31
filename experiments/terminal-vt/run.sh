#!/bin/sh
set -eu

TASK_SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
TASK_REPO_ROOT=$(CDPATH='' cd -- "$TASK_SCRIPT_DIR/../.." && pwd -P)
TASK_OUTPUT_DIR="$TASK_SCRIPT_DIR/.out"
TASK_RESULTS_DIR="$TASK_OUTPUT_DIR/results"
TASK_GO=${TERMINAL_VT_GO:-go}
TASK_ODIN=${TERMINAL_VT_ODIN:-odin}
TASK_CC=${TERMINAL_VT_CC:-cc}
TASK_AR=${TERMINAL_VT_AR:-ar}
TASK_RUNS=${TERMINAL_VT_RUNS:-5}
TASK_GHOSTTY_PREFIX=${TERMINAL_VT_GHOSTTY_PREFIX:-$TASK_OUTPUT_DIR/libghostty-vt-1.0.0}
TASK_CALIBER_LIB="$TASK_REPO_ROOT/frontends/alicorn/build/caliber-target/release"
TASK_ADAPTER_DIR="$TASK_OUTPUT_DIR/odin"

if [ "$(uname -s)" != Darwin ]; then
	printf '%s\n' 'The current T0 runners are macOS-only.' >&2
	exit 2
fi
case "$TASK_RUNS" in
	''|*[!0-9]*) printf 'TERMINAL_VT_RUNS must be a positive integer; found %s.\n' "$TASK_RUNS" >&2; exit 2 ;;
esac
if [ "$TASK_RUNS" -lt 1 ]; then
	printf '%s\n' 'TERMINAL_VT_RUNS must be at least 1.' >&2
	exit 2
fi

if [ ! -f "$TASK_GHOSTTY_PREFIX/include/ghostty/vt.h" ]; then
	"$TASK_SCRIPT_DIR/tools/build_ghostty.sh"
fi
if [ ! -f "$TASK_REPO_ROOT/.deps/caliber/include/caliber.h" ] || [ ! -f "$TASK_CALIBER_LIB/libcaliber_ffi.dylib" ]; then
	printf 'Caliber is not built. Run %s/tools/alicorn.sh build, then retry.\n' "$TASK_REPO_ROOT" >&2
	exit 1
fi

mkdir -p "$TASK_OUTPUT_DIR" "$TASK_RESULTS_DIR" "$TASK_ADAPTER_DIR"
rm -f "$TASK_RESULTS_DIR"/*.json
TASK_FIXTURES="$TASK_OUTPUT_DIR/fixtures"
python3 "$TASK_SCRIPT_DIR/tools/gen_fixtures.py" "$TASK_FIXTURES"

TASK_ODIN_VERSION=$("$TASK_ODIN" version)
TASK_GO_VERSION=$("$TASK_GO" version)
TASK_GHOSTTY_LIB="$TASK_GHOSTTY_PREFIX/lib"

(
	cd "$TASK_SCRIPT_DIR/cvt"
	"$TASK_GO" test -count=1 ./...
	"$TASK_GO" build -o "$TASK_OUTPUT_DIR/cvt-probe" .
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

"$TASK_ODIN" build "$TASK_SCRIPT_DIR/ghostty-odin" \
	-out:"$TASK_OUTPUT_DIR/ghostty-probe" \
	-o:speed \
	-minimum-os-version:14.0 \
	"-extra-linker-flags:-L$TASK_ADAPTER_DIR -L$TASK_GHOSTTY_LIB -L$TASK_CALIBER_LIB -Wl,-rpath,$TASK_GHOSTTY_LIB -Wl,-rpath,$TASK_CALIBER_LIB -lghostty-vt -lcaliber_ffi"

for workload in interactive compiler resize tui unicode scrollback hidden; do
	index=1
	while [ "$index" -le "$TASK_RUNS" ]; do
		run_number=$(printf '%02d' "$index")
		"$TASK_OUTPUT_DIR/cvt-probe" "$workload" "$TASK_FIXTURES" \
			"$TASK_OUTPUT_DIR/$workload-cvt.snapshot" \
			>"$TASK_RESULTS_DIR/$workload-cvt-run-$run_number.json"
		"$TASK_OUTPUT_DIR/ghostty-probe" "$workload" "$TASK_FIXTURES" \
			"$TASK_OUTPUT_DIR/$workload-ghostty.snapshot" \
			>"$TASK_RESULTS_DIR/$workload-ghostty-run-$run_number.json"
		index=$((index + 1))
	done
done

printf 'Odin: %s\nGo: %s\nlibghostty-vt: 1.0.0\nRepeated process runs per workload: %s\n' \
	"$TASK_ODIN_VERSION" "$TASK_GO_VERSION" "$TASK_RUNS" >"$TASK_RESULTS_DIR/environment.txt"
python3 "$TASK_SCRIPT_DIR/tools/summarize.py" "$TASK_RESULTS_DIR"
