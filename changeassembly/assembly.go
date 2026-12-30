// Package changeassembly is a research-only probe for Git tree assembly.
// It makes no claims about runtime behavior or independent change verification.
package changeassembly

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"
)

const (
	commandTimeout = 3 * time.Second
	maxOutputBytes = 1 << 20
)

// Snapshot identifies a committed state by both its complete commit and tree OIDs.
type Snapshot struct {
	CommitOID string
	TreeOID   string
}

// Change is a tip snapshot tied to the exact base snapshot from which it was made.
type Change struct {
	Base Snapshot
	Tip  Snapshot
}

// Assembly records the requested base and changes, plus directional Git tree evidence.
type Assembly struct {
	Base                Snapshot
	Left                Change
	Right               Change
	LeftThenRightMerge  Direction
	RightThenLeftMerge  Direction
	LeftThenRightReplay ReplayDirection
	RightThenLeftReplay ReplayDirection
	MergeCompatible     bool
	OrderIndependent    bool
}

// Direction is a successful synthesized tree, or a clean-merge conflict.
type Direction struct {
	Clean   bool
	TreeOID string
}

// ReplayDirection is a sequential patch application from the exact base tree.
type ReplayDirection struct {
	Clean   bool
	TreeOID string
	Error   string
}

// Probe records bidirectional merge-tree and sequential patch-replay evidence for
// two changes from one exact base. It verifies full commit/tree identities and ancestry.
func Probe(ctx context.Context, repo string, base Snapshot, left, right Change) (Assembly, error) {
	out := Assembly{Base: base, Left: left, Right: right}
	if repo == "" {
		return out, errors.New("repository path is empty")
	}
	for name, s := range map[string]Snapshot{"base": base, "left base": left.Base, "left tip": left.Tip, "right base": right.Base, "right tip": right.Tip} {
		if err := verifySnapshot(ctx, repo, name, s); err != nil {
			return out, err
		}
	}
	if !same(base, left.Base) || !same(base, right.Base) {
		return out, errors.New("change base snapshot does not match requested base")
	}
	for name, c := range map[string]Change{"left": left, "right": right} {
		if err := ancestor(ctx, repo, base.CommitOID, c.Tip.CommitOID); err != nil {
			return out, fmt.Errorf("%s tip is not based on requested base: %w", name, err)
		}
	}
	var err error
	if out.LeftThenRightMerge, err = merge(ctx, repo, base.CommitOID, left.Tip.CommitOID, right.Tip.CommitOID); err != nil {
		return out, fmt.Errorf("left then right: %w", err)
	}
	if out.RightThenLeftMerge, err = merge(ctx, repo, base.CommitOID, right.Tip.CommitOID, left.Tip.CommitOID); err != nil {
		return out, fmt.Errorf("right then left: %w", err)
	}
	leftPatch, leftErr := git(ctx, repo, "diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--unified=0", "--binary", "--full-index", base.CommitOID, left.Tip.CommitOID, "--")
	rightPatch, rightErr := git(ctx, repo, "diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--unified=0", "--binary", "--full-index", base.CommitOID, right.Tip.CommitOID, "--")
	if leftErr != nil {
		out.LeftThenRightReplay = ReplayDirection{Error: leftErr.Error()}
		out.RightThenLeftReplay = ReplayDirection{Error: leftErr.Error()}
	} else if rightErr != nil {
		out.LeftThenRightReplay = ReplayDirection{Error: rightErr.Error()}
		out.RightThenLeftReplay = ReplayDirection{Error: rightErr.Error()}
	} else {
		out.LeftThenRightReplay = replay(ctx, repo, base.TreeOID, []byte(leftPatch), []byte(rightPatch))
		out.RightThenLeftReplay = replay(ctx, repo, base.TreeOID, []byte(rightPatch), []byte(leftPatch))
	}
	out.MergeCompatible = out.LeftThenRightMerge.Clean && out.RightThenLeftMerge.Clean
	out.OrderIndependent = out.LeftThenRightReplay.Clean && out.RightThenLeftReplay.Clean && out.LeftThenRightReplay.TreeOID == out.RightThenLeftReplay.TreeOID
	return out, nil
}

func same(a, b Snapshot) bool { return a.CommitOID == b.CommitOID && a.TreeOID == b.TreeOID }

func verifySnapshot(ctx context.Context, repo, name string, s Snapshot) error {
	if !fullOID(s.CommitOID) || !fullOID(s.TreeOID) {
		return fmt.Errorf("%s requires full hexadecimal commit and tree OIDs", name)
	}
	c, err := git(ctx, repo, "rev-parse", "--verify", s.CommitOID+"^{commit}")
	if err != nil || strings.TrimSpace(c) != s.CommitOID {
		return fmt.Errorf("%s commit OID is stale, invalid, or not canonical", name)
	}
	t, err := git(ctx, repo, "rev-parse", "--verify", s.CommitOID+"^{tree}")
	if err != nil || strings.TrimSpace(t) != s.TreeOID {
		return fmt.Errorf("%s tree OID does not match its commit", name)
	}
	return nil
}

func fullOID(s string) bool {
	if len(s) != 40 && len(s) != 64 {
		return false
	}
	for _, r := range s {
		if !(r >= '0' && r <= '9' || r >= 'a' && r <= 'f') {
			return false
		}
	}
	return true
}

func ancestor(ctx context.Context, repo, base, tip string) error {
	_, err := git(ctx, repo, "merge-base", "--is-ancestor", base, tip)
	return err
}

func merge(ctx context.Context, repo, base, first, second string) (Direction, error) {
	args := []string{"merge-tree", "--write-tree", "--merge-base=" + base, first, second}
	out, err := git(ctx, repo, args...)
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) && exit.ExitCode() == 1 {
			return Direction{Clean: false}, nil
		}
		return Direction{}, err
	}
	tree := strings.TrimSpace(strings.SplitN(out, "\n", 2)[0])
	if !fullOID(tree) {
		return Direction{}, fmt.Errorf("git merge-tree returned invalid tree OID %q", tree)
	}
	return Direction{Clean: true, TreeOID: tree}, nil
}

func replay(ctx context.Context, repo, baseTree string, first, second []byte) ReplayDirection {
	file, err := os.CreateTemp("", "scratchpad-changeassembly-index-*")
	if err != nil {
		return ReplayDirection{Error: err.Error()}
	}
	indexPath := file.Name()
	if err := file.Close(); err != nil {
		_ = os.Remove(indexPath)
		return ReplayDirection{Error: err.Error()}
	}
	if err := os.Remove(indexPath); err != nil {
		return ReplayDirection{Error: err.Error()}
	}
	defer func() {
		_ = os.Remove(indexPath)
		_ = os.Remove(indexPath + ".lock")
	}()
	env := map[string]string{"GIT_INDEX_FILE": indexPath}
	if _, err := gitWithEnv(ctx, repo, env, nil, "read-tree", baseTree); err != nil {
		return ReplayDirection{Error: err.Error()}
	}
	for _, patch := range [][]byte{first, second} {
		if len(patch) == 0 {
			continue
		}
		if _, err := gitWithEnv(ctx, repo, env, patch, "apply", "--cached", "--binary", "--unidiff-zero", "-"); err != nil {
			return ReplayDirection{Error: err.Error()}
		}
	}
	tree, err := gitWithEnv(ctx, repo, env, nil, "write-tree")
	if err != nil {
		return ReplayDirection{Error: err.Error()}
	}
	tree = strings.TrimSpace(tree)
	if !fullOID(tree) {
		return ReplayDirection{Error: fmt.Sprintf("git write-tree returned invalid tree OID %q", tree)}
	}
	return ReplayDirection{Clean: true, TreeOID: tree}
}

func git(parent context.Context, repo string, args ...string) (string, error) {
	return gitWithEnv(parent, repo, nil, nil, args...)
}

func gitWithEnv(parent context.Context, repo string, env map[string]string, stdin []byte, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(parent, commandTimeout)
	defer cancel()
	argv := append([]string{"-C", repo, "--no-optional-locks"}, args...)
	cmd := exec.CommandContext(ctx, "git", argv...)
	if env != nil {
		cmd.Env = make([]string, 0, len(os.Environ())+len(env))
		for _, pair := range os.Environ() {
			name, _, found := strings.Cut(pair, "=")
			if !found {
				cmd.Env = append(cmd.Env, pair)
				continue
			}
			overridden := false
			for key := range env {
				if strings.EqualFold(name, key) {
					overridden = true
					break
				}
			}
			if !overridden {
				cmd.Env = append(cmd.Env, pair)
			}
		}
		for key, value := range env {
			cmd.Env = append(cmd.Env, key+"="+value)
		}
	}
	if stdin != nil {
		cmd.Stdin = bytes.NewReader(stdin)
	}
	var stdout, stderr cappedBuffer
	stdout.limit, stderr.limit = maxOutputBytes, maxOutputBytes
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	err := cmd.Run()
	if ctx.Err() != nil {
		return "", ctx.Err()
	}
	if err != nil {
		return "", fmt.Errorf("git %s failed: %w: %s", args[0], err, strings.TrimSpace(stderr.String()))
	}
	if stdout.exceeded || stderr.exceeded {
		return "", errors.New("git output exceeded probe limit")
	}
	return stdout.String(), nil
}

type cappedBuffer struct {
	bytes.Buffer
	limit    int
	exceeded bool
}

func (b *cappedBuffer) Write(p []byte) (int, error) {
	if b.Len()+len(p) > b.limit {
		b.exceeded = true
		return 0, errors.New("output limit exceeded")
	}
	return b.Buffer.Write(p)
}
