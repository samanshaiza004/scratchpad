//go:build darwin || linux

package ptyprobe

import (
	"fmt"
	"os"
	"syscall"
	"time"
	"unsafe"
)

func roundTripInput() []byte {
	return []byte("probe-input\n")
}

func childMain(mode string) {
	switch mode {
	case "roundtrip":
		line, _ := readOneLine()
		fmt.Printf("child:%s\n", line)
	case "size":
		var ws struct {
			Row, Col, X, Y uint16
		}
		_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, os.Stdin.Fd(), uintptr(syscall.TIOCGWINSZ), uintptr(unsafe.Pointer(&ws)))
		if errno == 0 {
			fmt.Printf("size:%dx%d\n", ws.Col, ws.Row)
		}
	case "exit":
		fmt.Fprintln(os.Stdout, "exiting")
		os.Exit(23)
	case "wait":
		time.Sleep(30 * time.Second)
	}
}
