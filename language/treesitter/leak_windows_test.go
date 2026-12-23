//go:build cgo && !treesitter_pure && !treesitter_none

package treesitter

import (
	"fmt"
	"runtime/debug"
	"syscall"
	"testing"
	"unsafe"
)

// Analysis allocates in C, which Go's heap counters do not see, so this
// measures the process. The leak it guards against (QueryCaptures.Next) added
// about 50 MiB over these passes.
func TestRepeatedAnalysisDoesNotGrowNativeMemory(t *testing.T) {
	source := []byte("package large\n\n")
	for i := range 2000 {
		source = fmt.Appendf(source, "func item%d(value int) int { return value * %d } // keep\n", i, i)
	}
	implementation, err := newGoImplementation()
	if err != nil {
		t.Fatal(err)
	}
	defer implementation.Close()
	analyze := func(passes int) {
		for range passes {
			if _, err := implementation.Analyze(source, 0, nil); err != nil {
				t.Fatal(err)
			}
		}
	}
	analyze(5)
	before := processPrivateBytes(t)
	analyze(60)
	const limit = 16 << 20
	if after := processPrivateBytes(t); after > before+limit {
		t.Fatalf("private memory grew %d MiB over 60 analyses of one file", (after-before)>>20)
	}
}

func processPrivateBytes(t *testing.T) uintptr {
	t.Helper()
	debug.FreeOSMemory()
	var counters struct {
		size, pageFaults           uint32
		peakWorkingSet, workingSet uintptr
		peakPagedPool, pagedPool   uintptr
		peakNonPaged, nonPaged     uintptr
		pagefile, peakPagefile     uintptr
		privateUsage               uintptr
	}
	counters.size = uint32(unsafe.Sizeof(counters))
	process, err := syscall.GetCurrentProcess()
	if err != nil {
		t.Fatal(err)
	}
	ok, _, err := syscall.NewLazyDLL("psapi.dll").NewProc("GetProcessMemoryInfo").Call(
		uintptr(process), uintptr(unsafe.Pointer(&counters)), uintptr(counters.size))
	if ok == 0 {
		t.Fatal(err)
	}
	return counters.privateUsage
}
