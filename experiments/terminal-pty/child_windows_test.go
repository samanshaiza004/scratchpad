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
		cols, rows, err := consoleWindowSize()
		if err != nil {
			fmt.Fprintf(os.Stdout, "size-error:%v\r\n", err)
			return
		}
		fmt.Printf("size:%dx%d\r\n", cols, rows)
	case "size-detail":
		cols, rows, err := consoleWindowSize()
		if err != nil {
			fmt.Fprintf(os.Stdout, "size-error:%v\r\n", err)
			return
		}
		fmt.Printf("size-conout:%dx%d\r\n", cols, rows)
	case "exit":
		fmt.Fprintln(os.Stdout, "exiting")
		os.Exit(23)
	case "wait":
		time.Sleep(30 * time.Second)
	}
}

// ConPTY redirects the process standard output to its pipe. Console APIs need
// a console screen-buffer handle, so reopen CONOUT$ instead of passing the
// redirected STD_OUTPUT_HANDLE to GetConsoleScreenBufferInfo.
func consoleWindowSize() (int, int, error) {
	name, err := windows.UTF16PtrFromString("CONOUT$")
	if err != nil {
		return 0, 0, err
	}
	h, err := windows.CreateFile(
		name,
		windows.GENERIC_READ,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE,
		nil,
		windows.OPEN_EXISTING,
		0,
		0,
	)
	if err != nil {
		return 0, 0, fmt.Errorf("open CONOUT$: %w", err)
	}
	defer windows.CloseHandle(h)

	var info windows.ConsoleScreenBufferInfo
	if err := windows.GetConsoleScreenBufferInfo(h, &info); err != nil {
		return 0, 0, fmt.Errorf("GetConsoleScreenBufferInfo(CONOUT$): %w", err)
	}
	return int(info.Window.Right - info.Window.Left + 1), int(info.Window.Bottom - info.Window.Top + 1), nil
}
