//go:build windows

package ptyprobe

import (
	"fmt"
	"os"
	"time"

	"golang.org/x/sys/windows"
)

func roundTripInput() []byte {
	// ConPTY's console input path recognizes carriage return as Enter.
	return []byte("probe-input\r")
}

func childMain(mode string) {
	switch mode {
	case "roundtrip":
		line, _ := readOneLine()
		fmt.Printf("child:%s\r\n", line)
	case "size":
		h, err := windows.GetStdHandle(windows.STD_OUTPUT_HANDLE)
		var info windows.ConsoleScreenBufferInfo
		if err == nil && windows.GetConsoleScreenBufferInfo(h, &info) == nil {
			cols := info.Window.Right - info.Window.Left + 1
			rows := info.Window.Bottom - info.Window.Top + 1
			fmt.Printf("size:%dx%d\r\n", cols, rows)
		}
	case "exit":
		fmt.Fprintln(os.Stdout, "exiting")
		os.Exit(23)
	case "wait":
		time.Sleep(30 * time.Second)
	}
}
