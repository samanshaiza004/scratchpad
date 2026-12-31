//go:build windows

package main

import (
	"errors"
	"io"
	"os"
)

func expectedPTYEnd(err error) bool {
	return errors.Is(err, io.EOF) || errors.Is(err, io.ErrClosedPipe) || errors.Is(err, os.ErrClosed)
}
