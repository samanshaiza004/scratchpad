//go:build cgo && !treesitter_pure && !treesitter_none

package treesitter

import (
	"cmp"
	"fmt"
	"slices"
	"sort"
	"strings"

	ts "github.com/tree-sitter/go-tree-sitter"
	treeSitterGo "github.com/tree-sitter/tree-sitter-go/bindings/go"

	"scratchpad/document"
	"scratchpad/editor"
)

type goImplementationCGo struct {
	parser      *ts.Parser
	language    *ts.Language
	highlight   *ts.Query
	tags        *ts.Query
	tree        *ts.Tree
	revision    uint64
	hasRevision bool
	sizes       resultSizes
}

// resultSizes holds the previous analysis's result counts. Each edit analyzes
// the whole file again and gives nearly the same counts, so reserving that much
// avoids regrowing document-sized slices on every keystroke.
type resultSizes struct {
	highlights int
	selections int
}

func reserve(previous int) int { return previous + previous/16 }

func newGoImplementation() (goImplementation, error) {
	language := ts.NewLanguage(treeSitterGo.Language())
	parser := ts.NewParser()
	if err := parser.SetLanguage(language); err != nil {
		parser.Close()
		return nil, err
	}
	highlight, queryErr := ts.NewQuery(language, GoHighlightsQuery)
	if queryErr != nil {
		parser.Close()
		return nil, queryErr
	}
	tags, queryErr := ts.NewQuery(language, GoTagsQuery)
	if queryErr != nil {
		highlight.Close()
		parser.Close()
		return nil, queryErr
	}
	return &goImplementationCGo{parser: parser, language: language, highlight: highlight, tags: tags}, nil
}

func (g *goImplementationCGo) Analyze(source []byte, revision uint64, edits []editor.SourceEdit) (document.CodeProjection, error) {
	if g.tree != nil && (!g.hasRevision || len(edits) == 0 || edits[0].BeforeRevision != g.revision) {
		g.tree.Close()
		g.tree = nil
	}
	if g.tree != nil {
		for _, edit := range edits {
			g.tree.Edit(&ts.InputEdit{
				StartByte: uint(edit.StartByte), OldEndByte: uint(edit.OldEndByte), NewEndByte: uint(edit.NewEndByte),
				StartPosition:  ts.Point{Row: uint(edit.StartPoint.Row), Column: uint(edit.StartPoint.Column)},
				OldEndPosition: ts.Point{Row: uint(edit.OldEndPoint.Row), Column: uint(edit.OldEndPoint.Column)},
				NewEndPosition: ts.Point{Row: uint(edit.NewEndPoint.Row), Column: uint(edit.NewEndPoint.Column)},
			})
		}
	}
	oldTree := g.tree
	g.tree = g.parser.Parse(source, oldTree)
	if oldTree != nil && oldTree != g.tree {
		oldTree.Close()
	}
	if g.tree == nil || g.tree.RootNode() == nil {
		return document.CodeProjection{}, fmt.Errorf("Go parser returned no tree")
	}
	g.revision, g.hasRevision = revision, true
	return g.lower(source), nil
}

func (g *goImplementationCGo) lower(source []byte) document.CodeProjection {
	highlights := captureHighlights(g.highlight, g.tree.RootNode(), source, &g.sizes)
	symbols := captureSymbols(g.tags, g.tree.RootNode(), source)
	folds, selections := collectSyntaxRanges(g.tree.RootNode(), source, &g.sizes)
	projection := document.NewCodeProjection(g.revision, "go", highlights, symbols, folds)
	projection.SelectionRanges = selections
	return projection
}

func (g *goImplementationCGo) Close() {
	if g == nil {
		return
	}
	if g.tree != nil {
		g.tree.Close()
	}
	if g.highlight != nil {
		g.highlight.Close()
	}
	if g.tags != nil {
		g.tags.Close()
	}
	if g.parser != nil {
		g.parser.Close()
	}
}

// captureHighlights lists the query's captures in source order. Where several
// cover the same text the order decides which color is drawn, so it follows
// QueryCursor.Captures: an outer node before the child that fills it, then the
// order of the patterns in the query.
//
// It does not use QueryCursor.Captures: in go-tree-sitter 0.25.0 every
// QueryCaptures.Next leaks a C allocation, which adds up to megabytes per edit
// in a large file. QueryMatches frees what it allocates.
func captureHighlights(query *ts.Query, root *ts.Node, source []byte, sizes *resultSizes) []document.HighlightSpan {
	cursor := ts.NewQueryCursor()
	defer cursor.Close()
	matches := cursor.Matches(query, root, source)
	names := query.CaptureNames()
	type capturedSpan struct {
		span        document.HighlightSpan
		descendants uint32
		pattern     uint32
	}
	captured := make([]capturedSpan, 0, reserve(sizes.highlights))
	for match := matches.Next(); match != nil; match = matches.Next() {
		for i := range match.Captures {
			capture := &match.Captures[i]
			start, end := int(capture.Node.StartByte()), int(capture.Node.EndByte())
			if start >= end || end > len(source) {
				continue
			}
			captured = append(captured, capturedSpan{
				span:        document.HighlightSpan{StartByte: start, EndByte: end, Kind: highlightKind(names[capture.Index])},
				descendants: uint32(capture.Node.DescendantCount()),
				pattern:     uint32(match.PatternIndex),
			})
		}
	}
	sizes.highlights = len(captured)
	slices.SortStableFunc(captured, func(a, b capturedSpan) int {
		return cmp.Or(
			cmp.Compare(a.span.StartByte, b.span.StartByte),
			cmp.Compare(a.span.EndByte, b.span.EndByte),
			cmp.Compare(b.descendants, a.descendants),
			cmp.Compare(a.pattern, b.pattern),
		)
	})
	spans := make([]document.HighlightSpan, len(captured))
	for i := range captured {
		spans[i] = captured[i].span
	}
	return spans
}

func captureSymbols(query *ts.Query, root *ts.Node, source []byte) []document.Symbol {
	cursor := ts.NewQueryCursor()
	defer cursor.Close()
	matches := cursor.Matches(query, root, source)
	names := query.CaptureNames()
	symbols := make([]document.Symbol, 0)
	for match := matches.Next(); match != nil; match = matches.Next() {
		var name string
		var nameStart, nameEnd int
		var kind string
		var start, end int
		for _, capture := range match.Captures {
			captureName := names[capture.Index]
			captureStart, captureEnd := int(capture.Node.StartByte()), int(capture.Node.EndByte())
			switch {
			case captureName == "name":
				name = string(source[captureStart:captureEnd])
				nameStart, nameEnd = captureStart, captureEnd
			case strings.HasPrefix(captureName, "definition."):
				kind = strings.TrimPrefix(captureName, "definition.")
				start, end = captureStart, captureEnd
			}
		}
		if kind != "" && name != "" && start >= 0 && end <= len(source) && nameStart >= start && nameEnd <= end {
			symbols = append(symbols, document.Symbol{Name: name, Kind: kind, StartByte: start, EndByte: end})
		}
	}
	sort.SliceStable(symbols, func(i, j int) bool { return symbols[i].StartByte < symbols[j].StartByte })
	return symbols
}

// collectSyntaxRanges lowers the existing analysis tree to byte ranges. A
// single cursor keeps traversal iterative, including for deeply nested syntax.
func collectSyntaxRanges(root *ts.Node, source []byte, sizes *resultSizes) ([]document.LanguageFold, []document.SelectionRange) {
	if root == nil {
		return nil, nil
	}
	folds := make([]document.LanguageFold, 0)
	selections := make([]document.SelectionRange, 0, reserve(sizes.selections))
	cursor := root.Walk()
	defer cursor.Close()
	for {
		node := cursor.Node()
		start, end := int(node.StartByte()), int(node.EndByte())
		if node.IsNamed() && !node.IsMissing() && !node.IsError() {
			selections = append(selections, document.SelectionRange{StartByte: start, EndByte: end})
		}
		if start >= 0 && end <= len(source) && end-start > 1 && isFoldNode(node.Kind()) && bytesContainNewline(source[start:end]) {
			folds = append(folds, document.LanguageFold{StartByte: start, BodyStartByte: foldBodyStartCGo(node), EndByte: end})
		}
		if cursor.GotoFirstChild() {
			continue
		}
		for !cursor.GotoNextSibling() {
			if !cursor.GotoParent() {
				sizes.selections = len(selections)
				return folds, normalizeSelectionRanges(selections, len(source))
			}
		}
	}
}

func foldBodyStartCGo(node *ts.Node) int {
	if node == nil {
		return 0
	}
	if isFoldBodyNode(node.Kind()) {
		return int(node.StartByte())
	}
	for i := uint(0); i < node.ChildCount(); i++ {
		child := node.Child(i)
		if child != nil && isFoldBodyNode(child.Kind()) {
			return int(child.StartByte())
		}
	}
	// Some language grammars wrap the body in a declaration-specific node.
	// Keeping the declaration's first line visible is still a safe fallback.
	return int(node.StartByte())
}
