//go:build cgo && !treesitter_pure && !treesitter_none

package treesitter

import (
	"slices"
	"strings"
	"testing"
)

// "void" is a predefined_type node filled by its keyword token, and both are
// captured. Where spans cover the same text their order decides the color, so
// the outer node has to stay first.
func TestHighlightsOverTheSameTextKeepTheOuterNodeFirst(t *testing.T) {
	implementation, err := newTypeScriptImplementation(false)
	if err != nil {
		t.Fatal(err)
	}
	defer implementation.Close()
	source := "function run(): void {}\n"
	projection, err := implementation.Analyze([]byte(source), 0, nil)
	if err != nil {
		t.Fatal(err)
	}
	start := strings.Index(source, "void")
	var kinds []string
	for _, span := range projection.Highlights {
		if span.StartByte == start && span.EndByte == start+len("void") {
			kinds = append(kinds, string(span.Kind))
		}
	}
	if want := []string{"type", "keyword"}; !slices.Equal(kinds, want) {
		t.Fatalf("void is highlighted as %q, want %q", kinds, want)
	}
}
