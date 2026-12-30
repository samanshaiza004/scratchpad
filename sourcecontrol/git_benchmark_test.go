package sourcecontrol

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// BenchmarkGitSnapshotRefresh compares today's safety-reviewed snapshot with
// the prior status/ref/history refresh path. Repositories are prepared outside
// the timed region so the result measures refresh latency, not fixture setup.
func BenchmarkGitSnapshotRefresh(b *testing.B) {
	for _, changed := range []int{0, 1, 50, 200} {
		root := gitRefreshBenchmarkRepository(b, changed)
		b.Run(fmt.Sprintf("changed-%d/without-stage-review", changed), func(b *testing.B) {
			b.ReportAllocs()
			b.ResetTimer()
			for range b.N {
				if _, err := loadGitSnapshotWithoutStageReview(context.Background(), root); err != nil {
					b.Fatal(err)
				}
			}
		})
		b.Run(fmt.Sprintf("changed-%d/with-stage-review", changed), func(b *testing.B) {
			b.ReportAllocs()
			b.ResetTimer()
			for range b.N {
				if _, err := Load(context.Background(), root); err != nil {
					b.Fatal(err)
				}
			}
		})
	}
}

func gitRefreshBenchmarkRepository(b *testing.B, changed int) string {
	b.Helper()
	root := b.TempDir()
	benchmarkGit(b, root, "init", "-q")
	benchmarkGit(b, root, "config", "user.name", "Scratchpad Benchmark")
	benchmarkGit(b, root, "config", "user.email", "benchmark@example.invalid")
	count := max(changed, 50)
	for i := range count {
		name := filepath.Join(root, fmt.Sprintf("file-%03d.txt", i))
		if err := os.WriteFile(name, []byte("committed content\n"), 0o644); err != nil {
			b.Fatal(err)
		}
	}
	benchmarkGit(b, root, "add", "--", ".")
	benchmarkGit(b, root, "commit", "-q", "-m", "benchmark baseline")
	for i := 0; i < changed; i++ {
		name := filepath.Join(root, fmt.Sprintf("file-%03d.txt", i))
		if err := os.WriteFile(name, []byte("modified content for refresh benchmark\n"), 0o644); err != nil {
			b.Fatal(err)
		}
	}
	return root
}

func benchmarkGit(b *testing.B, root string, args ...string) {
	b.Helper()
	command := exec.Command("git", append([]string{"-C", root}, args...)...)
	if output, err := command.CombinedOutput(); err != nil {
		b.Fatalf("git %v: %v\n%s", args, err, output)
	}
}

// loadGitSnapshotWithoutStageReview reproduces the pre-review refresh work:
// resolve the root, read status, refs, and bounded history. It is intentionally
// benchmark-only; production callers must use Load and its stage guarantees.
func loadGitSnapshotWithoutStageReview(ctx context.Context, workspace string) (Snapshot, error) {
	if workspace == "" {
		return Snapshot{}, fmt.Errorf("no workspace is open")
	}
	rootBytes, err := run(ctx, workspace, "rev-parse", "--show-toplevel")
	if err != nil {
		return Snapshot{}, err
	}
	root := filepath.Clean(strings.TrimSpace(string(rootBytes)))
	statusBytes, err := run(ctx, root, "status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all")
	if err != nil {
		return Snapshot{}, err
	}
	snapshot := Snapshot{Available: true, Root: root, Files: []File{}, Commits: []Commit{}, Refs: []Ref{}}
	parseStatus(&snapshot, statusBytes)
	refBytes, err := run(ctx, root, "for-each-ref", "--format=%(refname)%00%(objectname)%00%(objecttype)%00%(*objectname)%00%(*objecttype)%00%(HEAD)%00%(symref)%00", "refs/heads", "refs/remotes", "refs/tags")
	if err != nil {
		return Snapshot{}, err
	}
	snapshot.Refs = parseRefs(refBytes)
	logBytes, err := run(ctx, root, "log", "--all", "--topo-order", "-n", fmt.Sprint(MaxCommits), "--date=iso-strict", "--format=%H%x00%P%x00%an%x00%ad%x00%s%x00%D%x1e")
	if err == nil {
		snapshot.Commits = parseLog(logBytes)
	}
	return snapshot, nil
}
