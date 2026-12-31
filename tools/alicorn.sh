#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
PROJECT_ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd -P)
COMMAND=${1:-test}
if [ "$#" -gt 0 ]; then shift; fi
case "$COMMAND" in
    build|test|smoke|run|package) ;;
    *) printf 'Usage: sh tools/alicorn.sh [build|test|smoke|run|package] [alicorn-dev options]\n  build/run: --terminal enables the experimental macOS Ghostty development path\n' >&2; exit 2 ;;
esac

if [ "$COMMAND" = build ] || [ "$COMMAND" = run ]; then
    for OPTION in "$@"; do
        case "$OPTION" in
            --terminal|--terminal=true)
                if [ "$(uname -s)" != Darwin ]; then
                    printf '%s\n' '--terminal currently supports macOS only; the Ghostty development adapter has no build for this host yet.' >&2
                    exit 2
                fi
                ;;
        esac
    done
fi

GO_EXEC=${SCRATCHPAD_GO:-go}
if ! command -v "$GO_EXEC" >/dev/null 2>&1; then
    printf 'Go executable not found: %s. Install Go with cgo enabled or set SCRATCHPAD_GO.\n' "$GO_EXEC" >&2
    exit 1
fi

"$SCRIPT_DIR/caliber.sh" sync --project-root "$PROJECT_ROOT"
cd "$PROJECT_ROOT"
exec "$GO_EXEC" run ./cmd/alicorn-dev "$COMMAND" --go "$GO_EXEC" "$@"
