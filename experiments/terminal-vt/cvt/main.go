//go:build darwin && cgo

package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"sort"
	"strings"
	"time"

	"charm.land/cvt"
)

const snapshotHeaderSize = 24

type snapshot struct {
	Cols           uint16
	Rows           uint16
	CursorX        uint16
	CursorY        uint16
	Alternate      bool
	CursorVisible  bool
	ScrollbackRows uint32
	Text           string
}

type result struct {
	Engine                    string `json:"engine"`
	Workload                  string `json:"workload"`
	OK                        bool   `json:"ok"`
	Error                     string `json:"error,omitempty"`
	InputBytes                uint64 `json:"input_bytes"`
	WriteCalls                uint64 `json:"write_calls"`
	SnapshotCalls             uint64 `json:"snapshot_calls"`
	SnapshotBytesTotal        uint64 `json:"snapshot_bytes_total"`
	SnapshotBytesLast         uint64 `json:"snapshot_bytes_last"`
	CaliberCopiedBytes        uint64 `json:"caliber_copied_bytes"`
	EngineBoundaryCopiedBytes uint64 `json:"engine_boundary_copied_bytes"`
	OutputToSnapshotP50NS     uint64 `json:"output_to_snapshot_p50_ns"`
	OutputToSnapshotP95NS     uint64 `json:"output_to_snapshot_p95_ns"`
	OutputToSnapshotMaxNS     uint64 `json:"output_to_snapshot_max_ns"`
	OutputToAdoptionP50NS     uint64 `json:"output_to_adoption_p50_ns"`
	OutputToAdoptionP95NS     uint64 `json:"output_to_adoption_p95_ns"`
	OutputToAdoptionMaxNS     uint64 `json:"output_to_adoption_max_ns"`
	CaliberAdoptionP50NS      uint64 `json:"caliber_adoption_p50_ns"`
	CaliberAdoptionP95NS      uint64 `json:"caliber_adoption_p95_ns"`
	CaliberAdoptionMaxNS      uint64 `json:"caliber_adoption_max_ns"`
	CPUUserNS                 uint64 `json:"cpu_user_ns"`
	CPUSystemNS               uint64 `json:"cpu_system_ns"`
	PeakRSSBytes              uint64 `json:"peak_rss_bytes"`
	IdleWakeDelta100MS        uint64 `json:"idle_wake_delta_100ms"`
	Cols                      uint16 `json:"cols"`
	Rows                      uint16 `json:"rows"`
	CursorX                   uint16 `json:"cursor_x"`
	CursorY                   uint16 `json:"cursor_y"`
	Alternate                 bool   `json:"alternate"`
	CursorVisible             bool   `json:"cursor_visible"`
	ScrollbackRows            uint32 `json:"scrollback_rows"`
	SnapshotSHA256            string `json:"snapshot_sha256"`
	FixtureSHA256             string `json:"fixture_sha256"`
	snapshotData              []byte
}

type workload struct {
	cols         int
	rows         int
	chunkBytes   int
	snapshotEach bool
	resize       bool
}

var workloads = map[string]workload{
	"interactive": {cols: 80, rows: 24, chunkBytes: 1, snapshotEach: true},
	"compiler":    {cols: 100, rows: 32, chunkBytes: 4096, snapshotEach: true},
	"resize":      {cols: 80, rows: 24, resize: true},
	"tui":         {cols: 100, rows: 32, chunkBytes: 0, snapshotEach: true},
	"unicode":     {cols: 100, rows: 32, chunkBytes: 0, snapshotEach: true},
	"scrollback":  {cols: 80, rows: 24, chunkBytes: 4096, snapshotEach: true},
	"hidden":      {cols: 100, rows: 32, chunkBytes: 4096, snapshotEach: false},
}

func main() {
	if len(os.Args) != 3 && len(os.Args) != 4 {
		fmt.Fprintln(os.Stderr, "usage: cvt-probe WORKLOAD FIXTURE_DIR [SNAPSHOT_PATH]")
		os.Exit(2)
	}
	name, fixtureDir := os.Args[1], os.Args[2]
	r, err := runWorkload(name, fixtureDir)
	if err != nil {
		r.OK = false
		r.Error = err.Error()
	}
	encoded, marshalErr := json.Marshal(r)
	if marshalErr != nil {
		fmt.Fprintln(os.Stderr, marshalErr)
		os.Exit(2)
	}
	if len(os.Args) == 4 && r.OK {
		if writeErr := os.WriteFile(os.Args[3], r.snapshotData, 0600); writeErr != nil {
			fmt.Fprintln(os.Stderr, "write snapshot:", writeErr)
			os.Exit(1)
		}
	}
	fmt.Println(string(encoded))
	if err != nil {
		os.Exit(1)
	}
}

func runWorkload(name, fixtureDir string) (result, error) {
	spec, ok := workloads[name]
	if !ok {
		return result{}, fmt.Errorf("unknown workload %q", name)
	}
	fixturePath := fixtureDir + "/" + name + ".vt"
	fixture, err := os.ReadFile(fixturePath)
	if err != nil {
		return result{}, fmt.Errorf("read fixture: %w", err)
	}
	fixture = decodeFixture(fixture)
	fixtureDigest := sha256.Sum256(fixture)
	term := cvt.NewEmulator(spec.cols, spec.rows)
	defer term.Close()
	term.SetScrollbackSize(2000)
	caliber, err := newCaliberBoundary()
	if err != nil {
		return result{}, err
	}
	defer caliber.close()

	r := result{
		Engine:        "cvt",
		Workload:      name,
		FixtureSHA256: hex.EncodeToString(fixtureDigest[:]),
	}
	var outputToSnapshot, outputToAdoption, adoptionOnly []uint64
	var lastWriteEnd time.Time
	var lastSnapshot snapshot

	adopt := func(snapshotStart time.Time) error {
		encoded := encodeSnapshot(term)
		snapshotEnd := time.Now()
		adopted, _, copied, roundTripErr := caliber.roundTrip(encoded)
		adoptEnd := time.Now()
		if roundTripErr != nil {
			return roundTripErr
		}
		if !bytes.Equal(encoded, adopted) {
			return errors.New("Caliber readback differs from the copied snapshot")
		}
		r.SnapshotCalls++
		r.SnapshotBytesTotal += uint64(len(encoded))
		r.SnapshotBytesLast = uint64(len(encoded))
		r.CaliberCopiedBytes += copied
		outputToSnapshot = append(outputToSnapshot, uint64(snapshotEnd.Sub(snapshotStart)))
		outputToAdoption = append(outputToAdoption, uint64(adoptEnd.Sub(snapshotStart)))
		adoptionOnly = append(adoptionOnly, uint64(adoptEnd.Sub(snapshotEnd)))
		r.SnapshotSHA256 = sha256Hex(encoded)
		decoded, decodeErr := decodeSnapshot(encoded)
		if decodeErr != nil {
			return decodeErr
		}
		r.Cols, r.Rows = decoded.Cols, decoded.Rows
		r.CursorX, r.CursorY = decoded.CursorX, decoded.CursorY
		r.Alternate, r.CursorVisible = decoded.Alternate, decoded.CursorVisible
		r.ScrollbackRows = decoded.ScrollbackRows
		lastSnapshot = decoded
		r.snapshotData = encoded
		return nil
	}

	if spec.resize {
		for i := 0; i < 600; i++ {
			cols := 60 + i%61
			rows := 18 + i%31
			started := time.Now()
			term.Resize(cols, rows)
			lastWriteEnd = time.Now()
			if err := adopt(started); err != nil {
				return r, err
			}
		}
	} else if len(fixture) != 0 {
		chunkSize := spec.chunkBytes
		if chunkSize <= 0 {
			chunkSize = len(fixture)
		}
		for offset := 0; offset < len(fixture); offset += chunkSize {
			end := min(offset+chunkSize, len(fixture))
			chunk := fixture[offset:end]
			started := time.Now()
			written, writeErr := term.Write(chunk)
			if writeErr != nil || written != len(chunk) {
				return r, fmt.Errorf("cvt write %d/%d bytes: %v", written, len(chunk), writeErr)
			}
			lastWriteEnd = time.Now()
			r.InputBytes += uint64(written)
			r.WriteCalls++
			if spec.snapshotEach {
				if err := adopt(started); err != nil {
					return r, err
				}
			}
		}
		if !spec.snapshotEach {
			if err := adopt(lastWriteEnd); err != nil {
				return r, err
			}
		}
	} else {
		lastWriteEnd = time.Now()
		if err := adopt(lastWriteEnd); err != nil {
			return r, err
		}
	}

	if len(outputToSnapshot) == 0 {
		return r, errors.New("workload produced no snapshot sample")
	}
	if err := checkCorrectness(name, lastSnapshot); err != nil {
		return r, err
	}
	if name == "resize" && (r.Cols != 110 || r.Rows != 28) {
		return r, fmt.Errorf("resize final dimensions = %dx%d, want 110x28", r.Cols, r.Rows)
	}
	if delta, idleErr := caliber.idleWakes(100); idleErr != nil {
		return r, idleErr
	} else {
		r.IdleWakeDelta100MS = delta
	}
	r.OutputToSnapshotP50NS, r.OutputToSnapshotP95NS, r.OutputToSnapshotMaxNS = summarize(outputToSnapshot)
	r.OutputToAdoptionP50NS, r.OutputToAdoptionP95NS, r.OutputToAdoptionMaxNS = summarize(outputToAdoption)
	r.CaliberAdoptionP50NS, r.CaliberAdoptionP95NS, r.CaliberAdoptionMaxNS = summarize(adoptionOnly)
	user, system, peak, err := processStats()
	if err != nil {
		return r, err
	}
	r.CPUUserNS, r.CPUSystemNS, r.PeakRSSBytes = user, system, peak
	r.OK = true
	return r, nil
}

func encodeSnapshot(term *cvt.Emulator) []byte {
	// TVS1 carries visible text with trailing empty viewport rows omitted, so
	// the Go engine and Ghostty formatter use the same bounded snapshot shape.
	text := strings.TrimRight(term.String(), "\n")
	pos := term.CursorPosition()
	sb := term.ScrollbackLen()
	if sb < 0 {
		sb = 0
	}
	if sb > int(^uint32(0)) {
		sb = int(^uint32(0))
	}
	data := make([]byte, snapshotHeaderSize+len(text))
	copy(data[:4], "TVS1")
	binary.LittleEndian.PutUint16(data[4:6], uint16(term.Width()))
	binary.LittleEndian.PutUint16(data[6:8], uint16(term.Height()))
	binary.LittleEndian.PutUint16(data[8:10], uint16(pos.X))
	binary.LittleEndian.PutUint16(data[10:12], uint16(pos.Y))
	if term.IsAltScreen() {
		data[12] |= 1
	}
	if !term.CursorHidden() {
		data[12] |= 2
	}
	binary.LittleEndian.PutUint32(data[16:20], uint32(sb))
	binary.LittleEndian.PutUint32(data[20:24], uint32(len(text)))
	copy(data[24:], text)
	return data
}

func decodeSnapshot(data []byte) (snapshot, error) {
	if len(data) < snapshotHeaderSize || string(data[:4]) != "TVS1" {
		return snapshot{}, errors.New("invalid TVS1 snapshot header")
	}
	textLen := int(binary.LittleEndian.Uint32(data[20:24]))
	if textLen != len(data)-snapshotHeaderSize {
		return snapshot{}, errors.New("TVS1 text length does not match buffer")
	}
	return snapshot{
		Cols: binary.LittleEndian.Uint16(data[4:6]), Rows: binary.LittleEndian.Uint16(data[6:8]),
		CursorX: binary.LittleEndian.Uint16(data[8:10]), CursorY: binary.LittleEndian.Uint16(data[10:12]),
		Alternate: data[12]&1 != 0, CursorVisible: data[12]&2 != 0,
		ScrollbackRows: binary.LittleEndian.Uint32(data[16:20]), Text: string(data[24:]),
	}, nil
}

func decodeFixture(data []byte) []byte {
	s := string(data)
	replacer := strings.NewReplacer(
		"<ESC>", "\x1b", "<CR>", "\r", "<LF>", "\n", "<BS>", "\b", "<TAB>", "\t",
	)
	return []byte(replacer.Replace(s))
}

func checkCorrectness(name string, s snapshot) error {
	switch name {
	case "interactive":
		if !strings.Contains(s.Text, "hello") || s.Alternate {
			return errors.New("interactive output or primary-screen state missing")
		}
	case "compiler":
		if !strings.Contains(s.Text, "BUILD-SUCCESS 0042") || s.Alternate {
			return errors.New("compiler marker or primary-screen state missing")
		}
	case "tui":
		if !s.Alternate || s.CursorVisible || !strings.Contains(s.Text, "FULL SCREEN READY") {
			return errors.New("alternate-screen marker, screen flag, or hidden cursor missing")
		}
	case "unicode":
		for _, want := range []string{"端末", "é", "👩🏽‍💻", "👨‍👩‍👧‍👦"} {
			if !strings.Contains(s.Text, want) {
				return fmt.Errorf("Unicode marker %q missing", want)
			}
		}
	case "scrollback":
		if s.ScrollbackRows == 0 || !strings.Contains(s.Text, "SCROLLBACK-END-1599") {
			return errors.New("scrollback rows or final scrollback marker missing")
		}
	case "hidden":
		if s.ScrollbackRows == 0 || !strings.Contains(s.Text, "HIDDEN-OUTPUT-END") {
			return errors.New("hidden-output final marker or scrollback missing")
		}
	case "resize":
		if s.Alternate {
			return errors.New("resize unexpectedly entered alternate screen")
		}
	default:
		return fmt.Errorf("no correctness rule for %s", name)
	}
	return nil
}

func summarize(samples []uint64) (p50, p95, maxValue uint64) {
	values := append([]uint64(nil), samples...)
	sort.Slice(values, func(i, j int) bool { return values[i] < values[j] })
	if len(values) == 0 {
		return 0, 0, 0
	}
	p50 = values[(len(values)-1)*50/100]
	p95 = values[(len(values)-1)*95/100]
	maxValue = values[len(values)-1]
	return
}

func sha256Hex(data []byte) string {
	digest := sha256.Sum256(data)
	return hex.EncodeToString(digest[:])
}
