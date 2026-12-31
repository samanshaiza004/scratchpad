//go:build darwin && cgo

package main

/*
#cgo CFLAGS: -I${SRCDIR}/../../../.deps/caliber/include
#cgo LDFLAGS: -L${SRCDIR}/../../../frontends/alicorn/build/caliber-target/release -lcaliber_ffi -Wl,-rpath,${SRCDIR}/../../../frontends/alicorn/build/caliber-target/release
#include "../adapter/adapter.h"
*/
import "C"

import (
	"errors"
	"unsafe"
)

type caliberBoundary struct {
	ptr *C.TVCaliber
}

func newCaliberBoundary() (*caliberBoundary, error) {
	var ptr *C.TVCaliber
	if C.tv_caliber_new(&ptr) != C.TV_OK {
		return nil, errors.New("Caliber context creation failed")
	}
	return &caliberBoundary{ptr: ptr}, nil
}

func (c *caliberBoundary) close() { C.tv_caliber_free(c.ptr) }

func (c *caliberBoundary) roundTrip(data []byte) ([]byte, uint64, uint64, error) {
	if len(data) == 0 {
		return nil, 0, 0, errors.New("empty snapshot is invalid for this probe")
	}
	out := make([]byte, len(data))
	var outLen C.size_t
	var revision C.uint64_t
	var copied C.size_t
	status := C.tv_caliber_round_trip(
		c.ptr,
		(*C.uint8_t)(unsafe.Pointer(&data[0])),
		C.size_t(len(data)),
		(*C.uint8_t)(unsafe.Pointer(&out[0])),
		C.size_t(len(out)),
		&outLen,
		&revision,
		&copied,
	)
	if status != C.TV_OK {
		return nil, 0, 0, errors.New("Caliber snapshot round-trip failed")
	}
	return out[:int(outLen)], uint64(revision), uint64(copied), nil
}

func (c *caliberBoundary) idleWakes(milliseconds uint32) (uint64, error) {
	var delta C.uint64_t
	if C.tv_caliber_idle_wakes(c.ptr, C.uint32_t(milliseconds), &delta) != C.TV_OK {
		return 0, errors.New("Caliber idle wake measurement failed")
	}
	return uint64(delta), nil
}

func processStats() (userNS, systemNS, peakRSS uint64, err error) {
	var user, system, peak C.uint64_t
	if C.tv_process_stats(&user, &system, &peak) != C.TV_OK {
		return 0, 0, 0, errors.New("getrusage failed")
	}
	return uint64(user), uint64(system), uint64(peak), nil
}
