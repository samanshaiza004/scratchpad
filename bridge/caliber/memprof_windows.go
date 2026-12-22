//go:build windows

package backend

import (
	"syscall"
	"unsafe"
)

type processMemoryCountersEx struct {
	Cb                         uint32
	PageFaultCount             uint32
	PeakWorkingSetSize         uintptr
	WorkingSetSize             uintptr
	QuotaPeakPagedPoolUsage    uintptr
	QuotaPagedPoolUsage        uintptr
	QuotaPeakNonPagedPoolUsage uintptr
	QuotaNonPagedPoolUsage     uintptr
	PagefileUsage              uintptr
	PeakPagefileUsage          uintptr
	PrivateUsage               uintptr
}

var (
	psapiDLL             = syscall.NewLazyDLL("psapi.dll")
	getProcessMemoryInfo = psapiDLL.NewProc("GetProcessMemoryInfo")
	kernel32DLL          = syscall.NewLazyDLL("kernel32.dll")
	getCurrentProcess    = kernel32DLL.NewProc("GetCurrentProcess")
)

func processMemoryUsage() processMemory {
	var counters processMemoryCountersEx
	counters.Cb = uint32(unsafe.Sizeof(counters))
	handle, _, _ := getCurrentProcess.Call()
	result, _, _ := getProcessMemoryInfo.Call(handle, uintptr(unsafe.Pointer(&counters)), unsafe.Sizeof(counters))
	if result == 0 {
		return processMemory{}
	}
	return processMemory{
		PrivateBytes:    uint64(counters.PrivateUsage),
		WorkingSetBytes: uint64(counters.WorkingSetSize),
		PagefileBytes:   uint64(counters.PagefileUsage),
		PeakWorkingSet:  uint64(counters.PeakWorkingSetSize),
		PeakPagefile:    uint64(counters.PeakPagefileUsage),
	}
}
