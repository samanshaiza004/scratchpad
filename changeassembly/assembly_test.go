package changeassembly

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

type fixture struct {
	repo string
	base Snapshot
}

func newFixture(t *testing.T) fixture {
	t.Helper()
	repo := t.TempDir()
	run(t, repo, "init", "-q")
	run(t, repo, "config", "user.name", "Probe")
	run(t, repo, "config", "user.email", "probe@example.invalid")
	write(t, repo, "shared.txt", "alpha\nbeta\ngamma\n")
	run(t, repo, "add", "shared.txt")
	run(t, repo, "commit", "-qm", "base")
	return fixture{repo: repo, base: snapshot(t, repo, "HEAD")}
}

func (f fixture) change(t *testing.T, name string, files map[string]string) Change {
	t.Helper()
	run(t, f.repo, "checkout", "-q", "-B", name, f.base.CommitOID)
	for path, body := range files {
		write(t, f.repo, path, body)
	}
	run(t, f.repo, "add", "-A")
	run(t, f.repo, "commit", "-qm", name)
	return Change{Base: f.base, Tip: snapshot(t, f.repo, "HEAD")}
}

func snapshot(t *testing.T, repo, rev string) Snapshot {
	t.Helper()
	commit := strings.TrimSpace(run(t, repo, "rev-parse", "--verify", rev+"^{commit}"))
	tree := strings.TrimSpace(run(t, repo, "rev-parse", "--verify", commit+"^{tree}"))
	return Snapshot{CommitOID: commit, TreeOID: tree}
}

func write(t *testing.T, repo, path, body string) {
	t.Helper()
	full := filepath.Join(repo, path)
	if err := os.MkdirAll(filepath.Dir(full), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(full, []byte(body), 0644); err != nil {
		t.Fatal(err)
	}
}

func run(t *testing.T, repo string, args ...string) string {
	t.Helper()
	argv := append([]string{"-C", repo}, args...)
	out, err := exec.Command("git", argv...).CombinedOutput()
	if err != nil {
		t.Fatalf("git %v: %v\n%s", args, err, out)
	}
	return string(out)
}

func TestProbeDisjointEditsSameTreeBothOrders(t *testing.T) {
	f := newFixture(t)
	a := f.change(t, "left", map[string]string{"left.txt": "left\n"})
	b := f.change(t, "right", map[string]string{"right.txt": "right\n"})
	got, err := Probe(context.Background(), f.repo, f.base, a, b)
	if err != nil {
		t.Fatal(err)
	}
	if !got.MergeCompatible || !got.OrderIndependent {
		t.Fatalf("classification: %+v", got)
	}
	if got.LeftThenRightReplay.TreeOID != got.RightThenLeftReplay.TreeOID {
		t.Fatalf("replay tree OIDs differ: %+v", got)
	}
	t.Logf("disjoint base_tree=%s left_then_right_replay=%s right_then_left_replay=%s", f.base.TreeOID, got.LeftThenRightReplay.TreeOID, got.RightThenLeftReplay.TreeOID)
}

func TestProbeSameFileIndependentEditsReplayCleanAndEqual(t *testing.T) {
	f := newFixture(t)
	a := f.change(t, "left", map[string]string{"shared.txt": "LEFT\nbeta\ngamma\n"})
	b := f.change(t, "right", map[string]string{"shared.txt": "alpha\nbeta\nRIGHT\n"})
	got, err := Probe(context.Background(), f.repo, f.base, a, b)
	if err != nil {
		t.Fatal(err)
	}
	if !got.LeftThenRightReplay.Clean || !got.RightThenLeftReplay.Clean || !got.OrderIndependent {
		t.Fatalf("expected clean, equal same-file replay trees: %+v", got)
	}
	t.Logf("same-file base_tree=%s left_then_right_replay=%s right_then_left_replay=%s", f.base.TreeOID, got.LeftThenRightReplay.TreeOID, got.RightThenLeftReplay.TreeOID)
}

func TestProbeEmptyChangesReplayAsNoOp(t *testing.T) {
	f := newFixture(t)
	a := Change{Base: f.base, Tip: f.base}
	b := Change{Base: f.base, Tip: f.base}
	got, err := Probe(context.Background(), f.repo, f.base, a, b)
	if err != nil {
		t.Fatal(err)
	}
	if !got.MergeCompatible || !got.OrderIndependent ||
		got.LeftThenRightReplay.TreeOID != f.base.TreeOID ||
		got.RightThenLeftReplay.TreeOID != f.base.TreeOID {
		t.Fatalf("empty changes should replay as the base tree: %+v", got)
	}
}

func TestProbeConflictingEdits(t *testing.T) {
	f := newFixture(t)
	a := f.change(t, "left", map[string]string{"shared.txt": "left\nbeta\ngamma\n"})
	b := f.change(t, "right", map[string]string{"shared.txt": "right\nbeta\ngamma\n"})
	got, err := Probe(context.Background(), f.repo, f.base, a, b)
	if err != nil {
		t.Fatal(err)
	}
	if got.MergeCompatible || got.OrderIndependent || got.LeftThenRightMerge.Clean || got.RightThenLeftMerge.Clean || got.LeftThenRightReplay.Clean || got.RightThenLeftReplay.Clean {
		t.Fatalf("expected conflict evidence: %+v", got)
	}
}

func TestProbeCleanMergeWithOrderDependentTree(t *testing.T) {
	f := newFixture(t)
	write(t, f.repo, ".gitattributes", "shared.txt merge=keep-ours\n")
	run(t, f.repo, "add", ".gitattributes")
	run(t, f.repo, "commit", "-qm", "configure merge driver")
	f.base = snapshot(t, f.repo, "HEAD")
	run(t, f.repo, "config", "merge.keep-ours.driver", "true")
	a := f.change(t, "left", map[string]string{"shared.txt": "left\nbeta\ngamma\n"})
	b := f.change(t, "right", map[string]string{"shared.txt": "right\nbeta\ngamma\n"})
	got, err := Probe(context.Background(), f.repo, f.base, a, b)
	if err != nil {
		t.Fatal(err)
	}
	if !got.MergeCompatible || got.OrderIndependent {
		t.Fatalf("expected merge-compatible but non-independent patch replay: %+v", got)
	}
	if got.LeftThenRightMerge.TreeOID != a.Tip.TreeOID || got.RightThenLeftMerge.TreeOID != b.Tip.TreeOID {
		t.Fatalf("custom merge driver did not preserve the directional ours trees: %+v", got)
	}
	if got.LeftThenRightReplay.Clean || got.RightThenLeftReplay.Clean {
		t.Fatalf("expected patch replay failure despite custom-driver merge compatibility: %+v", got)
	}
}

func TestProbeRejectsStaleAndWrongSnapshots(t *testing.T) {
	f := newFixture(t)
	a := f.change(t, "left", map[string]string{"left.txt": "left\n"})
	b := f.change(t, "right", map[string]string{"right.txt": "right\n"})
	wrong := a
	wrong.Tip.TreeOID = f.base.TreeOID
	if _, err := Probe(context.Background(), f.repo, f.base, wrong, b); err == nil {
		t.Fatal("accepted wrong tip tree")
	}
	stale := snapshot(t, f.repo, a.Tip.CommitOID)
	staleBase := Change{Base: stale, Tip: b.Tip}
	if _, err := Probe(context.Background(), f.repo, f.base, staleBase, b); err == nil {
		t.Fatal("accepted stale change base")
	}
}

func TestProbeReportsGitCommandFailure(t *testing.T) {
	f := newFixture(t)
	a := f.change(t, "left", map[string]string{"left.txt": "left\n"})
	b := f.change(t, "right", map[string]string{"right.txt": "right\n"})
	if _, err := Probe(context.Background(), filepath.Join(f.repo, "missing"), f.base, a, b); err == nil {
		t.Fatal("expected Git command failure")
	}
}
