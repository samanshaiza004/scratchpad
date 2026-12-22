//go:build !windows

package backend

func processMemoryUsage() processMemory {
	return processMemory{}
}
