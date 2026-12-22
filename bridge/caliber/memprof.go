package backend

// Opt-in memory diagnostics for Scratchpad issue #292.
//
// SCRATCHPAD_MEM_PROF=<dir> starts a local HTTP control endpoint and a
// sampler. Nothing in this file runs unless that environment variable is set,
// so production and default tests keep their ordinary allocation behavior.
//
// The diagnostics keep the three memory notions separate everywhere:
//   - live heap: runtime.MemStats.HeapAlloc after runtime.GC()
//   - cumulative allocations: runtime.MemStats.TotalAlloc deltas
//   - committed process memory: OS private bytes (Windows PrivateUsage)
//
// Boundary snapshots also write Go heap and allocs pprof profiles so the top
// allocators can be diffed by function.

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"runtime/pprof"
	"strconv"
	"strings"
	"sync"
	"time"
)

type memStatsValues struct {
	HeapAlloc      uint64  `json:"heap_alloc"`
	HeapInuse      uint64  `json:"heap_inuse"`
	HeapIdle       uint64  `json:"heap_idle"`
	HeapReleased   uint64  `json:"heap_released"`
	HeapSys        uint64  `json:"heap_sys"`
	HeapObjects    uint64  `json:"heap_objects"`
	StackInuse     uint64  `json:"stack_inuse"`
	StackSys       uint64  `json:"stack_sys"`
	MSpanInuse     uint64  `json:"mspan_inuse"`
	MCacheInuse    uint64  `json:"mcache_inuse"`
	Mallocs        uint64  `json:"mallocs"`
	Frees          uint64  `json:"frees"`
	TotalAlloc     uint64  `json:"total_alloc"`
	Sys            uint64  `json:"sys"`
	NumGC          uint32  `json:"num_gc"`
	PauseTotalNs   uint64  `json:"pause_total_ns"`
	LastPauseNs    uint64  `json:"last_pause_ns"`
	GCCPUFraction  float64 `json:"gc_cpu_fraction"`
	NextGC         uint64  `json:"next_gc"`
	LastGCUnixNano uint64  `json:"last_gc_unix_nano"`
}

func readMemStats() memStatsValues {
	var m runtime.MemStats
	runtime.ReadMemStats(&m)
	var lastPause uint64
	// PauseNs is a ring buffer indexed by (NumGC+255)%256 after the buffer
	// wraps; the most recent pause is at NumGC-1.
	if m.NumGC > 0 {
		lastPause = m.PauseNs[(m.NumGC+255)%256]
	}
	return memStatsValues{
		HeapAlloc:      m.HeapAlloc,
		HeapInuse:      m.HeapInuse,
		HeapIdle:       m.HeapIdle,
		HeapReleased:   m.HeapReleased,
		HeapSys:        m.HeapSys,
		HeapObjects:    m.HeapObjects,
		StackInuse:     m.StackInuse,
		StackSys:       m.StackSys,
		MSpanInuse:     m.MSpanInuse,
		MCacheInuse:    m.MCacheInuse,
		Mallocs:        m.Mallocs,
		Frees:          m.Frees,
		TotalAlloc:     m.TotalAlloc,
		Sys:            m.Sys,
		NumGC:          m.NumGC,
		PauseTotalNs:   m.PauseTotalNs,
		LastPauseNs:    lastPause,
		GCCPUFraction:  m.GCCPUFraction,
		NextGC:         m.NextGC,
		LastGCUnixNano: m.LastGC,
	}
}

type processMemory struct {
	PrivateBytes    uint64 `json:"private_bytes"`
	WorkingSetBytes uint64 `json:"working_set_bytes"`
	PagefileBytes   uint64 `json:"pagefile_bytes"`
	PeakWorkingSet  uint64 `json:"peak_working_set_bytes"`
	PeakPagefile    uint64 `json:"peak_pagefile_bytes"`
}

type memSnapshotRecord struct {
	Kind            string            `json:"kind"`
	Seq             int               `json:"seq"`
	Label           string            `json:"label,omitempty"`
	WallTime        string            `json:"wall_time"`
	UnixNano        int64             `json:"unix_nano"`
	PID             int               `json:"pid"`
	Process         processMemory     `json:"process"`
	Ambient         memStatsValues    `json:"ambient"`
	PostGC          *memStatsValues   `json:"post_gc,omitempty"`
	PostDiag        *memStatsValues   `json:"post_diag,omitempty"`
	SincePrev       *memStatsValues   `json:"since_prev,omitempty"`
	TotalAllocDelta uint64            `json:"total_alloc_delta_since_prev"`
	WallDeltaMs     float64           `json:"wall_delta_ms_since_prev"`
	HeapProfile     string            `json:"heap_profile,omitempty"`
	AllocsProfile   string            `json:"allocs_profile,omitempty"`
	RuntimeFields   map[string]any    `json:"fields,omitempty"`
	Env             map[string]string `json:"env,omitempty"`
}

type memProfiler struct {
	dir          string
	mu           sync.Mutex
	seq          int
	prevPostGC   *memStatsValues
	prevTotal    uint64
	prevMallocs  uint64
	prevWall     time.Time
	prevSet      bool
	server       *http.Server
	listener     net.Listener
	startedAt    time.Time
	interval     time.Duration
	rateKB       int
	lineBuf      []byte
	cmdBuf       []byte
	samplesFile  *os.File
	commandsFile *os.File
}

var (
	memProfMu      sync.Mutex
	memProf        *memProfiler
	memProfRuntime *Runtime
)

var memVerifyScratch = sync.Pool{New: func() any {
	return make([]byte, 64*1024)
}}

func init() {
	memProfInit()
}

func memProfActive() bool {
	memProfMu.Lock()
	active := memProf != nil
	memProfMu.Unlock()
	return active
}

func memProfAttach(r *Runtime) {
	if !memProfActive() {
		return
	}
	memProfMu.Lock()
	memProfRuntime = r
	memProfMu.Unlock()
}

func memProfDetach(r *Runtime) {
	if !memProfActive() {
		return
	}
	memProfMu.Lock()
	if memProfRuntime == r {
		memProfRuntime = nil
	}
	memProfMu.Unlock()
}

func memProfInit() {
	dir := strings.TrimSpace(os.Getenv("SCRATCHPAD_MEM_PROF"))
	if dir == "" {
		return
	}
	memProfMu.Lock()
	defer memProfMu.Unlock()
	if memProf != nil {
		return
	}
	abs, err := filepath.Abs(dir)
	if err != nil {
		abs = dir
	}
	if err := os.MkdirAll(abs, 0o755); err != nil {
		fmt.Fprintf(os.Stderr, "SCRATCHPAD_MEM_PROF: cannot create %s: %v\n", abs, err)
		return
	}
	p := &memProfiler{
		dir:       abs,
		startedAt: time.Now(),
		interval:  250 * time.Millisecond,
		rateKB:    0,
	}
	if raw := strings.TrimSpace(os.Getenv("SCRATCHPAD_MEM_PROF_INTERVAL_MS")); raw != "" {
		if ms, err := strconv.Atoi(raw); err == nil && ms >= 20 {
			p.interval = time.Duration(ms) * time.Millisecond
		}
	}
	if raw := strings.TrimSpace(os.Getenv("SCRATCHPAD_MEM_PROF_RATE_KB")); raw != "" {
		if kb, err := strconv.Atoi(raw); err == nil && kb >= 1 {
			p.rateKB = kb
			runtime.MemProfileRate = kb * 1024
		}
	}
	if p.rateKB == 0 {
		// A finer sampling rate than Go's 512 KiB default attributes the
		// 100 KiB-scale per-edit allocations this investigation is about.
		p.rateKB = 64
		runtime.MemProfileRate = p.rateKB * 1024
	}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		fmt.Fprintf(os.Stderr, "SCRATCHPAD_MEM_PROF: listen failed: %v\n", err)
		return
	}
	p.listener = listener
	p.server = &http.Server{Handler: p}
	port := listener.Addr().(*net.TCPAddr).Port
	_ = os.WriteFile(filepath.Join(abs, "port.txt"), []byte(strconv.Itoa(port)+"\n"), 0o644)
	_ = os.WriteFile(filepath.Join(abs, "meta.json"), []byte(fmt.Sprintf(
		"{\"pid\":%d,\"go\":%q,\"goos\":%q,\"goarch\":%q,\"mem_profile_rate_bytes\":%d,\"interval_ms\":%d,\"started\":%q}\n",
		os.Getpid(), runtime.Version(), runtime.GOOS, runtime.GOARCH, runtime.MemProfileRate, p.interval.Milliseconds(), p.startedAt.Format(time.RFC3339Nano),
	)), 0o644)
	if file, err := os.OpenFile(filepath.Join(abs, "snapshots.jsonl"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644); err == nil {
		p.samplesFile = file
	}
	if file, err := os.OpenFile(filepath.Join(abs, "commands.jsonl"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644); err == nil {
		p.commandsFile = file
	}
	p.lineBuf = make([]byte, 0, 4096)
	p.cmdBuf = make([]byte, 0, 1024)
	memProf = p
	go p.serve()
	go p.sampleLoop()
}

func (p *memProfiler) serve() {
	if p.server != nil && p.listener != nil {
		_ = p.server.Serve(p.listener)
	}
}

func (p *memProfiler) envSummary() map[string]string {
	keys := []string{"GOGC", "GOMEMLIMIT", "GODEBUG", "SCRATCHPAD_DISABLE_SESSION", "SCRATCHPAD_DISABLE_RECOVERY", "SCRATCHPAD_DISABLE_UNDO", "SCRATCHPAD_DISABLE_PROJECTIONS"}
	out := make(map[string]string, len(keys))
	for _, key := range keys {
		if value, ok := os.LookupEnv(key); ok {
			out[key] = value
		}
	}
	return out
}

func (p *memProfiler) appendRecord(record memSnapshotRecord) {
	data, err := json.Marshal(record)
	if err != nil {
		return
	}
	data = append(data, '\n')
	if p.samplesFile != nil {
		_, _ = p.samplesFile.Write(data)
		return
	}
	f, err := os.OpenFile(filepath.Join(p.dir, "snapshots.jsonl"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return
	}
	_, _ = f.Write(data)
	_ = f.Close()
}

func appendJSONUint(dst []byte, key string, value uint64) []byte {
	dst = append(dst, '"')
	dst = append(dst, key...)
	dst = append(dst, '"', ':', ' ')
	// Remove the accidental space above for compact JSON.
	dst = dst[:len(dst)-1]
	dst = strconv.AppendUint(dst, value, 10)
	return append(dst, ',')
}

func appendJSONInt(dst []byte, key string, value int64) []byte {
	dst = append(dst, '"')
	dst = append(dst, key...)
	dst = append(dst, '"', ':')
	dst = strconv.AppendInt(dst, value, 10)
	return append(dst, ',')
}

// appendMemStatsJSON appends the fields of values into a compact JSON object
// without allocating, so periodic sampling does not perturb TotalAlloc.
func appendMemStatsJSON(dst []byte, key string, v memStatsValues) []byte {
	dst = append(dst, '"')
	dst = append(dst, key...)
	dst = append(dst, '"', ':', '{')
	dst = appendJSONUint(dst, "heap_alloc", v.HeapAlloc)
	dst = appendJSONUint(dst, "heap_inuse", v.HeapInuse)
	dst = appendJSONUint(dst, "heap_idle", v.HeapIdle)
	dst = appendJSONUint(dst, "heap_released", v.HeapReleased)
	dst = appendJSONUint(dst, "heap_sys", v.HeapSys)
	dst = appendJSONUint(dst, "heap_objects", v.HeapObjects)
	dst = appendJSONUint(dst, "stack_inuse", v.StackInuse)
	dst = appendJSONUint(dst, "mspan_inuse", v.MSpanInuse)
	dst = appendJSONUint(dst, "mcache_inuse", v.MCacheInuse)
	dst = appendJSONUint(dst, "mallocs", v.Mallocs)
	dst = appendJSONUint(dst, "frees", v.Frees)
	dst = appendJSONUint(dst, "total_alloc", v.TotalAlloc)
	dst = appendJSONUint(dst, "sys", v.Sys)
	dst = appendJSONUint(dst, "num_gc", uint64(v.NumGC))
	dst = appendJSONUint(dst, "pause_total_ns", v.PauseTotalNs)
	dst = appendJSONUint(dst, "last_pause_ns", v.LastPauseNs)
	dst = appendJSONUint(dst, "next_gc", v.NextGC)
	dst = dst[:len(dst)-1] // trailing comma
	return append(dst, '}', ',')
}

func appendProcessJSON(dst []byte, v processMemory) []byte {
	dst = append(dst, '"', 'p', 'r', 'o', 'c', 'e', 's', 's', '"', ':', '{')
	dst = appendJSONUint(dst, "private_bytes", v.PrivateBytes)
	dst = appendJSONUint(dst, "working_set_bytes", v.WorkingSetBytes)
	dst = appendJSONUint(dst, "pagefile_bytes", v.PagefileBytes)
	dst = appendJSONUint(dst, "peak_working_set_bytes", v.PeakWorkingSet)
	dst = appendJSONUint(dst, "peak_pagefile_bytes", v.PeakPagefile)
	dst = dst[:len(dst)-1]
	return append(dst, '}', ',')
}

func (p *memProfiler) sampleLoop() {
	ticker := time.NewTicker(p.interval)
	defer ticker.Stop()
	// Record the very first sample immediately.
	p.recordAmbient()
	for range ticker.C {
		p.recordAmbient()
	}
}

func (p *memProfiler) recordAmbient() {
	ambient := readMemStats()
	process := processMemoryUsage()
	now := time.Now()
	p.mu.Lock()
	p.seq++
	seq := p.seq
	b := p.lineBuf[:0]
	b = append(b, '{')
	b = append(b, `"kind":"ambient","seq":`...)
	b = strconv.AppendInt(b, int64(seq), 10)
	b = append(b, `,"unix_nano":`...)
	b = strconv.AppendInt(b, now.UnixNano(), 10)
	b = append(b, `,"pid":`...)
	b = strconv.AppendInt(b, int64(os.Getpid()), 10)
	b = append(b, ',')
	b = appendProcessJSON(b, process)
	b = appendMemStatsJSON(b, "ambient", ambient)
	b = b[:len(b)-1]
	b = append(b, '}', '\n')
	if p.samplesFile != nil {
		_, _ = p.samplesFile.Write(b)
	}
	p.lineBuf = b[:0]
	p.mu.Unlock()
}

func (p *memProfiler) takeSnapshot(label string, runGC bool) memSnapshotRecord {
	now := time.Now()
	ambient := readMemStats()
	process := processMemoryUsage()
	var postGC *memStatsValues
	if runGC {
		runtime.GC()
		values := readMemStats()
		postGC = &values
		process = processMemoryUsage()
	}
	live := ambient
	if postGC != nil {
		live = *postGC
	}
	p.mu.Lock()
	p.seq++
	seq := p.seq
	var since *memStatsValues
	var totalDelta uint64
	var wallDeltaMs float64
	if p.prevSet {
		delta := memStatsValues{
			HeapAlloc:    live.HeapAlloc - p.prevPostGC.HeapAlloc,
			HeapObjects:  live.HeapObjects - p.prevPostGC.HeapObjects,
			Mallocs:      ambient.Mallocs - p.prevMallocs,
			NumGC:        ambient.NumGC - p.prevPostGC.NumGC,
			PauseTotalNs: ambient.PauseTotalNs - p.prevPostGC.PauseTotalNs,
		}
		// Frees is derived from Mallocs - live objects so it stays meaningful
		// across the cumulative counter boundary.
		if p.prevMallocs <= ambient.Mallocs {
			delta.Mallocs = ambient.Mallocs - p.prevMallocs
		}
		if ambient.TotalAlloc >= p.prevTotal {
			totalDelta = ambient.TotalAlloc - p.prevTotal
			delta.TotalAlloc = totalDelta
		}
		wallDeltaMs = float64(now.Sub(p.prevWall).Microseconds()) / 1000
		since = &delta
	}
	p.mu.Unlock()

	safeLabel := sanitizeLabel(label)
	heapName := fmt.Sprintf("heap-%03d-%s.pprof", seq, safeLabel)
	allocsName := fmt.Sprintf("allocs-%03d-%s.pprof", seq, safeLabel)
	p.writeProfile(heapName, "heap")
	p.writeProfile(allocsName, "allocs")
	// Read the cumulative counters again after diagnostics wrote profiles so
	// the next workload delta excludes this snapshot's own pprof work.
	postDiag := readMemStats()
	p.mu.Lock()
	prevLive := live
	p.prevPostGC = &prevLive
	p.prevTotal = postDiag.TotalAlloc
	p.prevMallocs = postDiag.Mallocs
	p.prevWall = time.Now()
	p.prevSet = true
	p.mu.Unlock()

	record := memSnapshotRecord{
		Kind:            "boundary",
		Seq:             seq,
		Label:           label,
		WallTime:        now.UTC().Format(time.RFC3339Nano),
		UnixNano:        now.UnixNano(),
		PID:             os.Getpid(),
		Process:         process,
		Ambient:         ambient,
		PostGC:          postGC,
		PostDiag:        &postDiag,
		SincePrev:       since,
		TotalAllocDelta: totalDelta,
		WallDeltaMs:     wallDeltaMs,
		HeapProfile:     heapName,
		AllocsProfile:   allocsName,
		Env:             p.envSummary(),
	}
	p.appendRecord(record)
	return record
}

func sanitizeLabel(label string) string {
	if label == "" {
		return "snapshot"
	}
	var b strings.Builder
	for _, r := range label {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == '-', r == '_', r == '.':
			b.WriteRune(r)
		default:
			b.WriteByte('_')
		}
	}
	if b.Len() == 0 {
		return "snapshot"
	}
	return b.String()
}

func (p *memProfiler) writeProfile(name, profile string) {
	lookup := pprof.Lookup(profile)
	if lookup == nil {
		return
	}
	f, err := os.Create(filepath.Join(p.dir, name))
	if err != nil {
		return
	}
	_ = lookup.WriteTo(f, 0)
	_ = f.Close()
}

func (p *memProfiler) recordCommand(command string, before, after memStatsValues, sweepErr string) {
	process := processMemoryUsage()
	now := time.Now()
	p.mu.Lock()
	b := p.cmdBuf[:0]
	b = append(b, '{')
	b = append(b, `"kind":"command","snapshot_seq":`...)
	b = strconv.AppendInt(b, int64(p.seq), 10)
	b = append(b, `,"unix_nano":`...)
	b = strconv.AppendInt(b, now.UnixNano(), 10)
	b = append(b, `,"command":"`...)
	b = append(b, command...)
	b = append(b, '"', ',')
	if sweepErr != "" {
		b = append(b, `"error":"`...)
		b = append(b, sanitizeLabel(sweepErr)...)
		b = append(b, '"', ',')
	}
	b = appendJSONUint(b, "total_alloc_delta", after.TotalAlloc-before.TotalAlloc)
	b = appendJSONUint(b, "mallocs_delta", after.Mallocs-before.Mallocs)
	b = appendJSONUint(b, "heap_alloc_after", after.HeapAlloc)
	b = appendJSONUint(b, "heap_objects_after", after.HeapObjects)
	b = appendJSONUint(b, "num_gc_after", uint64(after.NumGC))
	b = appendProcessJSON(b, process)
	b = b[:len(b)-1]
	b = append(b, '}', '\n')
	if p.commandsFile != nil {
		_, _ = p.commandsFile.Write(b)
	}
	p.cmdBuf = b[:0]
	p.mu.Unlock()
}

func memProfRecordCommand(command string, before, after memStatsValues, sweepErr string) {
	memProfMu.Lock()
	p := memProf
	memProfMu.Unlock()
	if p == nil {
		return
	}
	p.recordCommand(command, before, after, sweepErr)
}

type memDocIdentity struct {
	ID           string `json:"id"`
	Path         string `json:"path"`
	Revision     uint64 `json:"revision"`
	ByteLen      int    `json:"byte_len"`
	SHA256       string `json:"sha256"`
	Dirty        bool   `json:"dirty"`
	UndoCount    int    `json:"undo_count"`
	UndoBytes    int    `json:"undo_bytes"`
	RedoCount    int    `json:"redo_count"`
	RedoBytes    int    `json:"redo_bytes"`
	RootLanguage string `json:"root_language"`
}

func (r *Runtime) memProfVerifyState(hashBytes bool) map[string]any {
	r.mu.Lock()
	defer r.mu.Unlock()
	out := map[string]any{
		"lifecycle": r.lifecycle,
	}
	if r.app == nil {
		return out
	}
	active := r.app.Active
	documents := make([]memDocIdentity, 0, len(r.app.Order))
	var scratch []byte
	if hashBytes {
		scratch = memVerifyScratch.Get().([]byte)
		defer memVerifyScratch.Put(scratch)
	}
	for _, id := range r.app.Order {
		doc := r.app.Documents[id]
		if doc == nil || doc.Editor == nil {
			continue
		}
		digest := ""
		if hashBytes {
			hash := sha256.New()
			for offset := 0; offset < doc.Editor.Buffer.ByteLen(); {
				n, err := doc.Editor.Buffer.ReadAt(scratch, int64(offset))
				if n > 0 {
					_, _ = hash.Write(scratch[:n])
					offset += n
				}
				if err != nil {
					break
				}
			}
			digest = hex.EncodeToString(hash.Sum(nil))
		}
		undoCount, undoBytes, redoCount, redoBytes := doc.Editor.HistoryStats()
		documents = append(documents, memDocIdentity{
			ID:           string(id),
			Path:         doc.Path,
			Revision:     doc.Revision(),
			ByteLen:      doc.Editor.Buffer.ByteLen(),
			SHA256:       digest,
			Dirty:        doc.Dirty(),
			UndoCount:    undoCount,
			UndoBytes:    undoBytes,
			RedoCount:    redoCount,
			RedoBytes:    redoBytes,
			RootLanguage: doc.RootLanguage,
		})
	}
	out["active"] = string(active)
	out["documents"] = documents
	out["document_count"] = len(documents)
	if r.state.Revision != 0 {
		out["state_revision"] = r.state.Revision
	}
	if r.startupNotice != "" {
		out["startup_notice"] = r.startupNotice
	}
	if r.asyncError != "" {
		out["error"] = r.asyncError
	}
	return out
}

func (p *memProfiler) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	switch req.URL.Path {
	case "/snapshot":
		label := req.URL.Query().Get("label")
		runGC := req.URL.Query().Get("gc") != "0"
		record := p.takeSnapshot(label, runGC)
		_ = json.NewEncoder(w).Encode(record)
	case "/verify":
		memProfMu.Lock()
		rt := memProfRuntime
		memProfMu.Unlock()
		if rt == nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"error": "runtime not attached"})
			return
		}
		_ = json.NewEncoder(w).Encode(rt.memProfVerifyState(true))
	case "/state":
		// Cheap identity query for per-keystroke delivery verification. It
		// intentionally skips hashing the document bytes.
		memProfMu.Lock()
		rt := memProfRuntime
		memProfMu.Unlock()
		if rt == nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"error": "runtime not attached"})
			return
		}
		_ = json.NewEncoder(w).Encode(rt.memProfVerifyState(false))
	case "/sample":
		// Ambient sample without GC; used by the driver immediately before and
		// after workloads without perturbing heap liveness.
		values := readMemStats()
		_ = json.NewEncoder(w).Encode(map[string]any{
			"kind":      "sample",
			"wall_time": time.Now().UTC().Format(time.RFC3339Nano),
			"unix_nano": time.Now().UnixNano(),
			"process":   processMemoryUsage(),
			"ambient":   values,
		})
	case "/gc":
		start := time.Now()
		runtime.GC()
		_ = json.NewEncoder(w).Encode(map[string]any{
			"post_gc":   readMemStats(),
			"process":   processMemoryUsage(),
			"gc_millis": float64(time.Since(start).Microseconds()) / 1000,
		})
	case "/gogc":
		raw := req.URL.Query().Get("value")
		value, err := strconv.Atoi(raw)
		if err != nil {
			http.Error(w, "value must be an integer", http.StatusBadRequest)
			return
		}
		previous := debug.SetGCPercent(value)
		_ = json.NewEncoder(w).Encode(map[string]any{"previous": previous, "current": value})
	case "/free-os":
		debug.FreeOSMemory()
		_ = json.NewEncoder(w).Encode(map[string]any{
			"post":    readMemStats(),
			"process": processMemoryUsage(),
		})
	case "/shutdown":
		_ = json.NewEncoder(w).Encode(map[string]any{"stopping": true})
		go func() {
			time.Sleep(50 * time.Millisecond)
			_ = p.server.Close()
		}()
	default:
		http.NotFound(w, req)
	}
}
