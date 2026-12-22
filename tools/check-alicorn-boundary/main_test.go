package main

import (
	"strings"
	"testing"
)

func TestInventoryProblemsReportsBothDirections(t *testing.T) {
	listed := inventoried("| Functions | Why |\n|---|---|\n| `focus`, `gone` | `ui.invalidate` needs a context. |\n")
	problems := inventoryProblems(map[string]string{"focus": "a.odin:1", "fresh": "a.odin:2"}, listed)
	if len(problems) != 2 {
		t.Fatalf("problems = %q", problems)
	}
	joined := strings.Join(problems, "\n")
	if !strings.Contains(joined, "alicorn.fresh is not in") || !strings.Contains(joined, "gone is listed but no longer called") {
		t.Fatalf("problems = %q", problems)
	}
}
