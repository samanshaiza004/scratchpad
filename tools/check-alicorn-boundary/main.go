package main

import (
	"bufio"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

var runtimeFieldAccess = regexp.MustCompile(`\b(?:rt|runtime)\.[A-Za-z_][A-Za-z0-9_]*\b`)

// runtimeCall matches a call into alicorn:runtime. Types and constants are
// capitalized, so only procedures match.
var runtimeCall = regexp.MustCompile(`\balicorn\.([a-z_][A-Za-z0-9_]*)\(`)

var inventoryName = regexp.MustCompile("`([a-z_][A-Za-z0-9_]*)`")

// inventoryPath lists why each runtime procedure is called directly.
var inventoryPath = filepath.Join("docs", "frontends", "alicorn", "RUNTIME-API.md")

// inventoried returns the names in the first column of the inventory's tables.
func inventoried(text string) map[string]bool {
	names := map[string]bool{}
	for _, line := range strings.Split(text, "\n") {
		if !strings.HasPrefix(line, "| `") {
			continue
		}
		cell, _, _ := strings.Cut(strings.TrimPrefix(line, "|"), "|")
		for _, match := range inventoryName.FindAllStringSubmatch(cell, -1) {
			names[match[1]] = true
		}
	}
	return names
}

// inventoryProblems compares the calls found in the source with the inventory.
func inventoryProblems(calls map[string]string, listed map[string]bool) []string {
	var problems []string
	for name, where := range calls {
		if !listed[name] {
			problems = append(problems, fmt.Sprintf("%s: alicorn.%s is not in %s; use alicorn:ui, or add it with its reason", where, name, filepath.ToSlash(inventoryPath)))
		}
	}
	for name := range listed {
		// A row may name a ui.* procedure in its reason; only the first column counts.
		if _, used := calls[name]; !used {
			problems = append(problems, fmt.Sprintf("%s: %s is listed but no longer called; remove it", filepath.ToSlash(inventoryPath), name))
		}
	}
	slices.Sort(problems)
	return problems
}

func main() {
	root := filepath.Join("frontends", "alicorn")
	var violations []string
	calls := map[string]string{}
	err := filepath.WalkDir(root, func(path string, entry os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.IsDir() || filepath.Ext(path) != ".odin" || strings.HasSuffix(path, "_test.odin") {
			return nil
		}
		// The opt-in editor row trace is a read-only diagnostic that fingerprints
		// retained style and paint products intentionally omitted from Alicorn's
		// application query API. The opt-in memory tracker reads the allocation
		// counters, which have no public query either. Keep this exception to those
		// two observers.
		relative, relErr := filepath.Rel(root, path)
		readsFields := relErr == nil && (relative == "editor_row_trace.odin" || relative == "mem_track.odin")
		file, err := os.Open(path)
		if err != nil {
			return err
		}
		scanner := bufio.NewScanner(file)
		scanner.Buffer(make([]byte, 64*1024), 4*1024*1024)
		lineNumber := 0
		for scanner.Scan() {
			lineNumber++
			for _, match := range runtimeCall.FindAllStringSubmatch(scanner.Text(), -1) {
				if _, seen := calls[match[1]]; !seen {
					calls[match[1]] = fmt.Sprintf("%s:%d", filepath.ToSlash(path), lineNumber)
				}
			}
			if !readsFields && runtimeFieldAccess.Match(scanner.Bytes()) {
				violations = append(violations, fmt.Sprintf("%s:%d: use Alicorn's public runtime query API instead of direct Runtime fields", path, lineNumber))
			}
		}
		scanErr := scanner.Err()
		closeErr := file.Close()
		if scanErr != nil {
			return scanErr
		}
		return closeErr
	})
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	inventory, err := os.ReadFile(inventoryPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	violations = append(violations, inventoryProblems(calls, inventoried(string(inventory)))...)
	if len(violations) > 0 {
		for _, violation := range violations {
			fmt.Fprintln(os.Stderr, violation)
		}
		os.Exit(1)
	}
	fmt.Println("Scratchpad Alicorn frontend does not access Runtime implementation fields directly.")
	fmt.Printf("All %d runtime procedures it calls are inventoried.\n", len(calls))
}
