"""Drive Scratchpad's issue #292 memory experiment matrix.

This is the opt-in companion to the Go backend's SCRATCHPAD_MEM_PROF
diagnostics (bridge/caliber/memprof.go). Every simulated keystroke is checked
against the backend's live document state through the local diagnostics
endpoint: the active document's revision and length must advance, and the
document SHA-256 must change, for each character. If keyboard focus is lost,
the driver restores focus to the app window and retries the undelivered key.

The backend records three separate quantities:
  * live heap: HeapAlloc after runtime.GC()
  * cumulative allocations: TotalAlloc deltas and per-command command deltas
  * committed process memory: OS private bytes (PrivateUsage on Windows)

Usage:
  python tools/memory_matrix.py --exe out/alicorn/scratchpad-alicorn.exe \
      --out out/memory-matrix
"""
import argparse
import ctypes
import ctypes.wintypes as w
import hashlib
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request

user32 = ctypes.WinDLL("user32", use_last_error=True)
kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)

user32.GetForegroundWindow.restype = w.HWND
user32.GetWindowThreadProcessId.argtypes = [w.HWND, ctypes.POINTER(w.DWORD)]
user32.SetForegroundWindow.argtypes = [w.HWND]
user32.BringWindowToTop.argtypes = [w.HWND]
user32.SetActiveWindow.argtypes = [w.HWND]
user32.ShowWindow.argtypes = [w.HWND, ctypes.c_int]
user32.IsWindowVisible.argtypes = [w.HWND]
user32.GetWindowTextLengthW.argtypes = [w.HWND]
user32.GetWindowRect.argtypes = [w.HWND, ctypes.POINTER(w.RECT)]
user32.AttachThreadInput.argtypes = [w.DWORD, w.DWORD, w.BOOL]
user32.MapVirtualKeyW.argtypes = [w.UINT, w.UINT]
user32.PostMessageW.argtypes = [w.HWND, w.UINT, w.WPARAM, w.LPARAM]
user32.SetWindowPos.argtypes = [w.HWND, w.HWND, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int, w.UINT]
user32.keybd_event.argtypes = [w.BYTE, w.BYTE, w.DWORD, ctypes.c_size_t]
user32.PeekMessageW.argtypes = [ctypes.c_void_p, w.HWND, w.UINT, w.UINT, w.UINT]
user32.GetClientRect.argtypes = [w.HWND, ctypes.POINTER(w.RECT)]
user32.ClientToScreen.argtypes = [w.HWND, ctypes.POINTER(w.POINT)]
user32.SetCursorPos.argtypes = [ctypes.c_int, ctypes.c_int]
user32.mouse_event.argtypes = [w.DWORD, w.DWORD, w.DWORD, w.DWORD, ctypes.c_size_t]
kernel32.GetCurrentThreadId.restype = w.DWORD
_message_queue_ready = False


def activate_with_click(hwnd):
    # A real mouse press on the integrated titlebar's blank middle gives SDL
    # an OS-level activation/focus transition even when the app was launched
    # by a background process. Without this, the second app in one driver
    # invocation receives WM_KEYDOWN shortcuts but not text-input characters.
    rect = w.RECT()
    if not user32.GetClientRect(hwnd, ctypes.byref(rect)):
        return
    x = max(rect.right // 2, 40)
    y = min(18, max(rect.bottom - 2, 2))
    point = w.POINT(x, y)
    user32.ClientToScreen(hwnd, ctypes.byref(point))
    user32.SetCursorPos(point.x, point.y)
    time.sleep(0.02)
    user32.mouse_event(0x0002, 0, 0, 0, 0)
    user32.mouse_event(0x0004, 0, 0, 0, 0)
    time.sleep(0.05)

WINDOW_CALLBACK = ctypes.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)

WM_KEYDOWN, WM_KEYUP = 0x0100, 0x0101
VK_CONTROL, VK_RETURN, VK_PAGEDOWN, VK_ESCAPE = 0x11, 0x0D, 0x22, 0x1B
SW_RESTORE = 9
HWND_TOPMOST, HWND_NOTOPMOST = -1, -2
SWP_NOSIZE, SWP_NOMOVE, SWP_SHOWWINDOW = 0x0001, 0x0002, 0x0040


def windows_of(pid):
    found = []

    def visit(hwnd, _):
        owner = w.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(owner))
        if owner.value == pid and user32.IsWindowVisible(hwnd):
            rect = w.RECT()
            user32.GetWindowRect(hwnd, ctypes.byref(rect))
            area = max(1, rect.right - rect.left) * max(1, rect.bottom - rect.top)
            found.append((area, hwnd))
        return True

    user32.EnumWindows(WINDOW_CALLBACK(visit), 0)
    found.sort(reverse=True)
    return [hwnd for _, hwnd in found]


def ensure_message_queue():
    global _message_queue_ready
    if _message_queue_ready:
        return
    # AttachThreadInput needs a message queue on the calling thread to take
    # effect; Python's main thread has none until it peeks once.
    message = ctypes.create_string_buffer(128)
    user32.PeekMessageW(ctypes.cast(message, ctypes.c_void_p), None, 0, 0, 0)
    _message_queue_ready = True


def focus_window(hwnd, timeout=8.0):
    ensure_message_queue()
    deadline = time.perf_counter() + timeout
    attempt = 0
    while time.perf_counter() < deadline:
        if user32.GetForegroundWindow() == hwnd:
            return True
        fg = user32.GetForegroundWindow()
        fg_thread = user32.GetWindowThreadProcessId(fg, None)
        target_thread = user32.GetWindowThreadProcessId(hwnd, None)
        cur_thread = kernel32.GetCurrentThreadId()
        attached_fg = bool(fg_thread) and user32.AttachThreadInput(cur_thread, fg_thread, True)
        attached_target = target_thread != fg_thread and bool(target_thread) and user32.AttachThreadInput(cur_thread, target_thread, True)
        try:
            user32.ShowWindow(hwnd, SW_RESTORE)
            if attempt == 1 or attempt == 4:
                # Briefly topmost/not-topmost can nudge the shell into
                # allowing the foreground change on locked desktops.
                user32.SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOSIZE | SWP_NOMOVE | SWP_SHOWWINDOW)
                user32.SetWindowPos(hwnd, HWND_NOTOPMOST, 0, 0, 0, 0, SWP_NOSIZE | SWP_NOMOVE | SWP_SHOWWINDOW)
            user32.BringWindowToTop(hwnd)
            user32.SetForegroundWindow(hwnd)
            user32.SetActiveWindow(hwnd)
        finally:
            if attached_target:
                user32.AttachThreadInput(cur_thread, target_thread, False)
            if attached_fg:
                user32.AttachThreadInput(cur_thread, fg_thread, False)
        if user32.GetForegroundWindow() != hwnd and attempt >= 2:
            # Only synthesize Alt while some other window is foreground: if
            # Scratchpad already owns focus, Alt would open its native menu and
            # steal editor focus (the prior run's failure).
            if user32.GetForegroundWindow() != hwnd:
                user32.keybd_event(0x12, 0, 0, 0)
                user32.keybd_event(0x12, 0, 2, 0)
        if user32.GetForegroundWindow() != hwnd:
            user32.SetForegroundWindow(hwnd)
        attempt += 1
        time.sleep(0.05)
    return user32.GetForegroundWindow() == hwnd


def post_key_event(hwnd, vk, down, extended=False):
    scan = user32.MapVirtualKeyW(vk, 0)
    lparam = 1 | (scan << 16)
    if extended:
        lparam |= 1 << 24
    if not down:
        lparam |= (1 << 30) | (1 << 31)
    msg = WM_KEYDOWN if down else WM_KEYUP
    user32.PostMessageW(hwnd, msg, vk, lparam)


def press_vk(hwnd, vk, extended=False):
    post_key_event(hwnd, vk, True, extended)
    post_key_event(hwnd, vk, False, extended)


def press_ctrl(hwnd, vk):
    post_key_event(hwnd, VK_CONTROL, True)
    press_vk(hwnd, vk)
    post_key_event(hwnd, VK_CONTROL, False)


def post_char(hwnd, ch):
    vk = user32.VkKeyScanW(ord(ch)) & 0xFF if hasattr(user32, "VkKeyScanW") else ord(ch.upper())
    press_vk(hwnd, vk)


class Client:
    def __init__(self, port):
        self.base = f"http://127.0.0.1:{port}"

    def get(self, path, timeout=30):
        with urllib.request.urlopen(self.base + path, timeout=timeout) as response:
            return json.load(response)

    def verify(self):
        return self.get("/verify")

    def state(self):
        return self.get("/state")

    def snapshot(self, label, gc=True):
        query = f"/snapshot?label={label}&gc={'1' if gc else '0'}"
        return self.get(query, timeout=120)

    def sample(self):
        return self.get("/sample")

    def gogc(self, value):
        return self.get(f"/gogc?value={value}")


class Run:
    def __init__(self, exe, workspace, out_dir, env_overrides, args, log, port):
        self.exe = str(exe)
        self.workspace = workspace
        self.out_dir = out_dir
        self.log = log
        self.client = Client(port)
        self.hwnd = None
        self.pid = None
        self.retries = 0
        self.keystrokes_verified = 0
        self.notes = []
        self.env = None
        self.args = args
        self.env_overrides = env_overrides
        self.proc = None

    def launch(self, profile_dir, memprof_dir):
        env = dict(os.environ)
        env.update({
            "SCRATCHPAD_CONFIG_DIR": str(profile_dir),
            "SCRATCHPAD_ALICORN_WORKSPACE": str(self.workspace),
            "SCRATCHPAD_DISABLE_SESSION": "1",
            "SCRATCHPAD_DISABLE_RECOVERY": "1",
            "SCRATCHPAD_MEM_PROF": str(memprof_dir),
            "SCRATCHPAD_MEM_PROF_INTERVAL_MS": "200",
            "SCRATCHPAD_MEM_PROF_RATE_KB": "64",
        })
        env.update(self.env_overrides)
        self.env = env
        # Launch the exe directly; its sibling backend/Caliber DLLs resolve
        # from the executable directory.
        log_file = open(self.log, "w", encoding="utf-8", errors="replace")
        self._log_file = log_file
        self.proc = subprocess.Popen(
            [self.exe, *self.args], env=env, cwd=str(pathlib.Path(self.exe).parent),
            stdout=log_file, stderr=subprocess.STDOUT,
        )
        self.pid = self.proc.pid
        deadline = time.perf_counter() + 60
        while time.perf_counter() < deadline:
            if self.proc.poll() is not None:
                raise RuntimeError(f"app exited early with {self.proc.returncode}; see {self.log}")
            hwnds = windows_of(self.pid)
            if hwnds:
                self.hwnd = hwnds[0]
                break
            time.sleep(0.02)
        if not self.hwnd:
            raise RuntimeError(f"no window appeared; see {self.log}")
        # Wait for the diagnostics endpoint and a running backend.
        deadline = time.perf_counter() + 30
        while time.perf_counter() < deadline:
            try:
                state = self.client.state()
                if state.get("lifecycle") == "running":
                    break
            except Exception:
                pass
            time.sleep(0.05)
        else:
            raise RuntimeError("backend diagnostics endpoint did not become ready")
        if not focus_window(self.hwnd):
            raise RuntimeError(f"could not focus app window; see {self.log}")
        time.sleep(1.0)

    def close(self):
        try:
            if self.proc and self.proc.poll() is None:
                self.proc.kill()
                self.proc.wait(timeout=5)
        finally:
            try:
                self._log_file.close()
            except Exception:
                pass

    def ensure_focus(self):
        if user32.GetForegroundWindow() != self.hwnd:
            if not focus_window(self.hwnd):
                raise RuntimeError("lost keyboard focus and could not restore it")
            # Give the window a moment to process activation.
            time.sleep(0.1)
            return True
        return False

    def active_doc(self, state=None):
        state = state or self.client.state()
        active = state.get("active") or ""
        for doc in state.get("documents", []):
            if doc.get("id") == active:
                return doc
        docs = state.get("documents", [])
        return docs[0] if docs else None

    def wait_for(self, predicate, description, timeout=15, interval=0.02):
        deadline = time.perf_counter() + timeout
        last = None
        while time.perf_counter() < deadline:
            try:
                last = self.client.state()
                if predicate(last):
                    return last
            except Exception as exc:
                last = {"error": str(exc)}
            time.sleep(interval)
        raise RuntimeError(f"timed out waiting for {description}; last state: {last}")

    def quick_open(self, query, filename):
        last_error = None
        for attempt in range(4):
            if attempt > 0:
                self.notes.append({"event": "quick_open_retry", "query": query, "attempt": attempt})
                time.sleep(0.2)
            self.ensure_focus()
            if attempt > 0:
                activate_with_click(self.hwnd)
            press_ctrl(self.hwnd, ord("P"))
            time.sleep(0.5 if attempt else 0.35)
            self.ensure_focus()
            for ch in query:
                post_char(self.hwnd, ch)
                time.sleep(0.04)
            time.sleep(0.45)
            self.ensure_focus()
            press_vk(self.hwnd, VK_RETURN)
            try:
                state = self.wait_for(
                    lambda s: any(d.get("path", "").replace("\\", "/").endswith("/" + filename)
                                  for d in s.get("documents", [])) and self.active_doc(s) and
                              self.active_doc(s).get("path", "").replace("\\", "/").endswith("/" + filename),
                    f"open of {filename}", timeout=6)
                return state
            except RuntimeError as exc:
                last_error = exc
                # Dismiss a possibly open palette or wrongly matched document
                # (for example an empty query opening the alphabetically first
                # file) before retrying.
                self.ensure_focus()
                press_vk(self.hwnd, VK_ESCAPE)
                time.sleep(0.15)
                try:
                    current = self.client.state()
                    if len(current.get("documents", [])) > 0 and not any(
                            d.get("path", "").replace("\\", "/").endswith("/" + filename)
                            for d in current.get("documents", [])):
                        self.close_active(expect_count=0)
                except Exception:
                    pass
        raise last_error if last_error else RuntimeError(f"could not open {filename}")

    def close_active(self, expect_count=None):
        self.ensure_focus()
        press_ctrl(self.hwnd, ord("W"))
        target = expect_count if expect_count is not None else 0
        return self.wait_for(lambda s: len(s.get("documents", [])) == target, "document close", timeout=15)

    def type_verified(self, text, doc_path_suffix):
        if not focus_window(self.hwnd):
            raise RuntimeError("editor window is not foreground")
        state = self.client.verify()
        doc = None
        for item in state.get("documents", []):
            if item.get("path", "").replace("\\", "/").endswith("/" + doc_path_suffix):
                doc = item
                break
        if doc is None:
            raise RuntimeError(f"document {doc_path_suffix} not open for typing: {state}")
        prev_rev = doc["revision"]
        prev_len = doc["byte_len"]
        prev_hash = doc["sha256"]
        verified = []
        for ch in text:
            delivered = False
            last_error = ""
            for attempt in range(5):
                if user32.GetForegroundWindow() != self.hwnd:
                    if not focus_window(self.hwnd):
                        continue
                    self.notes.append({"event": "refocus_mid_typing", "char": ch, "attempt": attempt})
                    time.sleep(0.1)
                if attempt > 0:
                    # Re-check whether the previous attempt actually landed
                    # late before sending again.
                    probe = self.client.verify()
                    probe_doc = next((d for d in probe.get("documents", [])
                                      if d.get("path", "").replace("\\", "/").endswith("/" + doc_path_suffix)), None)
                    if probe_doc and probe_doc["revision"] != prev_rev:
                        doc = probe_doc
                        delivered = True
                        break
                    self.retries += 1
                    self.ensure_focus()
                post_char(self.hwnd, ch)
                deadline = time.perf_counter() + 5.0
                while time.perf_counter() < deadline:
                    check = self.client.verify()
                    current = next((d for d in check.get("documents", [])
                                    if d.get("path", "").replace("\\", "/").endswith("/" + doc_path_suffix)), None)
                    if current and current["revision"] != prev_rev:
                        doc = current
                        delivered = True
                        break
                    last_error = f"rev {current['revision'] if current else None} unchanged"
                    time.sleep(0.006)
                if delivered:
                    break
            if not delivered:
                raise RuntimeError(f"keystroke {ch!r} was not delivered to the editor ({last_error}); retries={self.retries}")
            if doc["byte_len"] != prev_len + 1:
                raise RuntimeError(f"keystroke {ch!r} changed length {prev_len}->{doc['byte_len']}, expected +1")
            if doc["sha256"] == prev_hash:
                raise RuntimeError(f"keystroke {ch!r} did not change document SHA-256")
            if doc["revision"] == prev_rev:
                raise RuntimeError(f"keystroke {ch!r} did not advance revision")
            prev_rev, prev_len, prev_hash = doc["revision"], doc["byte_len"], doc["sha256"]
            self.keystrokes_verified += 1
            verified.append(ch)
        return {
            "typed_chars": len(verified),
            "retries": self.retries,
            "final_revision": prev_rev,
            "final_length": prev_len,
            "final_sha256": prev_hash,
        }

    def page_downs(self, count):
        if not focus_window(self.hwnd):
            raise RuntimeError("editor window is not foreground")
        before = self.client.verify()
        doc_before = self.active_doc(before)
        for _ in range(count):
            if user32.GetForegroundWindow() != self.hwnd:
                focus_window(self.hwnd)
                time.sleep(0.04)
            press_vk(self.hwnd, VK_PAGEDOWN, extended=True)
            time.sleep(0.012)
        time.sleep(0.3)
        after = self.client.verify()
        doc_after = self.active_doc(after)
        if doc_after["revision"] != doc_before["revision"] or doc_after["byte_len"] != doc_before["byte_len"]:
            raise RuntimeError("redraw/scroll workload unexpectedly edited the document")
        if doc_after["sha256"] != doc_before["sha256"]:
            raise RuntimeError("redraw/scroll workload changed document SHA-256")
        return {"page_downs": count, "sha256": doc_after["sha256"]}


def make_workspace(path):
    path.mkdir(parents=True, exist_ok=True)
    # A 1.4 MB Go source file similar to the founder's workload: many lines,
    # syntax highlighting, folds and symbols active.
    lines = ["package workload", "", "// Generated issue-292 memory probe source."]
    n = 0
    size = sum(len(line) + 1 for line in lines)
    target_bytes = 1_400_000
    while size < target_bytes:
        line = f"func item{n}(value int) int {{ total := value * {n % 97}; return total + {n} }} // padding text for size {n}"
        lines.append(line)
        size += len(line) + 1
        n += 1
    target = "\n".join(lines) + "\n"
    (path / "target.go").write_text(target, encoding="utf-8")
    (path / "blank.go").write_text("", encoding="utf-8")
    return path


def target_hashes(workspace):
    target = workspace / "target.go"
    return {
        "target.go": hashlib.sha256(target.read_bytes()).hexdigest(),
        "blank.go": hashlib.sha256((workspace / "blank.go").read_bytes()).hexdigest(),
    }


def summarize_snapshot(record):
    post = record.get("post_gc") or record.get("ambient") or {}
    return {
        "seq": record.get("seq"),
        "label": record.get("label"),
        "wall_time": record.get("wall_time"),
        "unix_nano": record.get("unix_nano"),
        "heap_alloc_pre_gc": record.get("ambient", {}).get("heap_alloc"),
        "heap_alloc_post_gc": post.get("heap_alloc"),
        "heap_sys": post.get("heap_sys"),
        "heap_idle": post.get("heap_idle"),
        "heap_released": post.get("heap_released"),
        "total_alloc": record.get("ambient", {}).get("total_alloc"),
        "total_alloc_delta_since_prev": record.get("total_alloc_delta_since_prev"),
        "wall_delta_ms_since_prev": record.get("wall_delta_ms_since_prev"),
        "num_gc": record.get("ambient", {}).get("num_gc"),
        "pause_total_ns": record.get("ambient", {}).get("pause_total_ns"),
        "private_bytes": record.get("process", {}).get("private_bytes"),
        "working_set_bytes": record.get("process", {}).get("working_set_bytes"),
        "heap_profile": record.get("heap_profile"),
        "allocs_profile": record.get("allocs_profile"),
    }


def cell_environment(name, options):
    env = {}
    if options.gogc:
        env["GOGC"] = options.gogc
    if "gogc25" in name:
        env["GOGC"] = "25"
    if "gogc50" in name:
        env["GOGC"] = "50"
    if "gogc400" in name:
        env["GOGC"] = "400"
    if "undo-off" in name:
        env["SCRATCHPAD_DISABLE_UNDO"] = "1"
    if "highlight-off" in name or "projection-off" in name:
        env["SCRATCHPAD_DISABLE_PROJECTIONS"] = "1"
    if options.gctrace:
        env["GODEBUG"] = "gctrace=1"
    return env


def run_cell(name, exe, workspace, out_root, options):
    cell_dir = out_root / name
    if cell_dir.exists():
        shutil.rmtree(cell_dir)
    cell_dir.mkdir(parents=True)
    memprof_dir = cell_dir / "memprof"
    profile_dir = tempfile.mkdtemp(prefix=f"scratchpad-{name}-profile-")
    log_path = cell_dir / "stdout.log"
    env_overrides = cell_environment(name, options)
    if name.endswith("odintrack"):
        env_overrides["SCRATCHPAD_FRONTEND_MEM_TRACK"] = str(cell_dir / "odin_mem.log")
        env_overrides["SCRATCHPAD_FRONTEND_MEM_TRACK_MS"] = "200"
        env_overrides["SCRATCHPAD_FRONTEND_MEM_TRACK_SITES_MS"] = "2000"
    # Reserve a port file by launching; we discover the port from the file.
    # Launch needs Client(port), so start the process manually here first.
    env = dict(os.environ)
    env.update({
        "SCRATCHPAD_CONFIG_DIR": profile_dir,
        "SCRATCHPAD_ALICORN_WORKSPACE": str(workspace),
        "SCRATCHPAD_DISABLE_SESSION": "1",
        "SCRATCHPAD_DISABLE_RECOVERY": "1",
        "SCRATCHPAD_MEM_PROF": str(memprof_dir),
        "SCRATCHPAD_MEM_PROF_INTERVAL_MS": "200",
        "SCRATCHPAD_MEM_PROF_RATE_KB": "64",
    })
    env.update(env_overrides)
    log_file = open(log_path, "w", encoding="utf-8", errors="replace")
    args = []
    if options.backend and options.backend != "auto":
        args += ["--backend", options.backend]
    proc = subprocess.Popen([str(exe), *args], env=env, cwd=str(exe.parent),
                            stdout=log_file, stderr=subprocess.STDOUT)
    pid = proc.pid
    try:
        hwnd = None
        deadline = time.perf_counter() + 60
        while time.perf_counter() < deadline:
            if proc.poll() is not None:
                raise RuntimeError(f"app exited early ({proc.returncode}); see {log_path}")
            windows = windows_of(pid)
            if windows:
                hwnd = windows[0]
                break
            time.sleep(0.02)
        if not hwnd:
            raise RuntimeError(f"no window appeared; see {log_path}")
        port_file = memprof_dir / "port.txt"
        deadline = time.perf_counter() + 30
        port = None
        while time.perf_counter() < deadline:
            try:
                port = int(port_file.read_text().strip())
                break
            except Exception:
                time.sleep(0.05)
        if port is None:
            raise RuntimeError("memory diagnostics endpoint did not publish a port")
        client = Client(port)
        deadline = time.perf_counter() + 30
        while time.perf_counter() < deadline:
            try:
                state = client.state()
                if state.get("lifecycle") == "running":
                    break
            except Exception:
                pass
            time.sleep(0.05)
        else:
            raise RuntimeError("backend did not become ready")
        time.sleep(0.5)
        if not focus_window(hwnd):
            raise RuntimeError("could not focus app window")
        activate_with_click(hwnd)
        if not focus_window(hwnd):
            raise RuntimeError("could not focus app window")
        time.sleep(0.8)

        runner = Run.__new__(Run)
        runner.exe = str(exe)
        runner.workspace = workspace
        runner.out_dir = cell_dir
        runner.log = log_path
        runner.client = client
        runner.hwnd = hwnd
        runner.pid = pid
        runner.retries = 0
        runner.keystrokes_verified = 0
        runner.notes = []
        runner.env = env
        runner.env_overrides = env_overrides
        runner.proc = proc
        runner._log_file = log_file
        runner.args = args

        result = {"cell": name, "environment": env_overrides, "steps": [], "snapshots": []}
        hashes = target_hashes(workspace)

        def snapshot(label):
            record = runner.client.snapshot(label, gc=True)
            result["snapshots"].append(record)
            return record

        def idle(label, seconds=None):
            seconds = seconds if seconds is not None else options.idle
            time.sleep(seconds)
            return snapshot(label)

        snapshot("startup")

        if name.startswith("type-"):
            doc_name = "blank.go" if "empty" in name else "target.go"
            query = "blank" if doc_name == "blank.go" else "target"
            runner.quick_open(query, doc_name)
            snapshot("opened")
            if "empty" not in name:
                time.sleep(options.settle)
                snapshot("settled")
            text = ("abcdefghijklmnopqrstuvwxyz0123456789" * ((options.chars // 36) + 1))[:options.chars]
            # Ensure the first keystroke lands in the editor, not a palette.
            # Snapshots along the way show whether growth levels off.
            chunk = options.checkpoint or len(text)
            for start in range(0, len(text), chunk):
                info = runner.type_verified(text[start:start + chunk], doc_name)
                result["steps"].append({"step": "type", "doc": doc_name, **info})
                if start + chunk < len(text):
                    snapshot(f"typed-{start + chunk}")
            time.sleep(0.8)
            snapshot("typed-end")
            idle("typed-idle")
            result["verified_state"] = runner.client.verify()
        elif name.startswith("redraw-"):
            runner.quick_open("target", "target.go")
            time.sleep(options.settle)
            snapshot("opened-settled")
            info = runner.page_downs(options.pages)
            result["steps"].append({"step": "redraw", **info})
            time.sleep(0.5)
            snapshot("redraw-end")
            idle("redraw-idle")
        elif name.startswith("open-close-"):
            runner.quick_open("target", "target.go")
            time.sleep(options.settle)
            first = runner.client.verify()
            first_doc = runner.active_doc(first)
            if first_doc.get("sha256") != hashes["target.go"] or first_doc.get("byte_len") != (workspace / "target.go").stat().st_size:
                raise RuntimeError(f"opened target.go content mismatch: {first_doc}")
            runner.close_active()
            snapshot("after-warmup")
            cycles = options.cycles
            checkpoints = sorted(set([cycles] + list(range(10, cycles + 1, 10))))
            for cycle in range(1, cycles + 1):
                runner.quick_open("target", "target.go")
                if cycle % 10 == 0 or cycle == 1:
                    state = runner.client.verify()
                    doc = runner.active_doc(state)
                    if doc.get("sha256") != hashes["target.go"]:
                        raise RuntimeError(f"cycle {cycle}: opened hash mismatch {doc.get('sha256')} != {hashes['target.go']}")
                    runner.close_active()
                    snapshot(f"cycle-{cycle}")
                else:
                    # Identity/length check before closing every cycle.
                    state = runner.client.state()
                    doc = runner.active_doc(state)
                    expected = (workspace / "target.go").stat().st_size
                    if not doc or doc.get("byte_len") != expected:
                        raise RuntimeError(f"cycle {cycle}: open length mismatch: {doc}")
                    runner.close_active()
            idle("cycles-idle")
            result["steps"].append({"step": "open-close", "cycles": cycles})
            result["verified_state"] = runner.client.verify()
        else:
            raise RuntimeError(f"unknown cell {name}")

        result["keystrokes_verified"] = runner.keystrokes_verified
        result["retries"] = runner.retries
        result["notes"] = runner.notes
        result["snapshots_summary"] = [summarize_snapshot(record) for record in result["snapshots"]]
        (cell_dir / "cell.json").write_text(json.dumps(result, indent=1), encoding="utf-8")
        return result
    finally:
        try:
            proc.kill()
            proc.wait(timeout=5)
        except Exception:
            pass
        try:
            log_file.close()
        except Exception:
            pass
        shutil.rmtree(profile_dir, ignore_errors=True)


ALL_CELLS = [
    "type-empty",
    "type-large",
    "type-large-undo-off",
    "type-large-highlight-off",
    "type-large-gogc25",
    "redraw-large",
    "open-close-large",
    "open-close-large-gogc25",
]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--exe", required=True)
    parser.add_argument("--out", default="out/memory-matrix")
    parser.add_argument("--cells", default="all", help="comma-separated cell names or 'all'")
    parser.add_argument("--chars", type=int, default=640)
    parser.add_argument("--checkpoint", type=int, default=0,
                        help="also snapshot after every N typed characters")
    parser.add_argument("--cycles", type=int, default=100)
    parser.add_argument("--pages", type=int, default=200)
    parser.add_argument("--idle", type=float, default=5.0)
    parser.add_argument("--settle", type=float, default=3.0)
    parser.add_argument("--gogc", default="")
    parser.add_argument("--gctrace", action="store_true")
    parser.add_argument("--backend", default="auto")
    options = parser.parse_args()
    exe = pathlib.Path(options.exe).resolve()
    out_root = pathlib.Path(options.out).resolve()
    out_root.mkdir(parents=True, exist_ok=True)
    # Keep the generated Go fixture under a testdata directory: Go tooling
    # ignores testdata paths, so `go test ./...` stays green with raw evidence
    # under out/.
    workspace = make_workspace(out_root / "testdata" / "workspace")
    cells = ALL_CELLS if options.cells == "all" else [c.strip() for c in options.cells.split(",") if c.strip()]
    all_results = {}
    for name in cells:
        started = time.perf_counter()
        print(f"[cell] {name}", flush=True)
        result = run_cell(name, exe, workspace, out_root, options)
        elapsed = time.perf_counter() - started
        result["elapsed_seconds"] = elapsed
        (out_root / name / "cell.json").write_text(json.dumps(result, indent=1), encoding="utf-8")
        all_results[name] = result
        print(f"[cell] {name} done in {elapsed:.1f}s; verified {result['keystrokes_verified']} keystrokes, retries {result['retries']}", flush=True)
        for snap in result["snapshots_summary"]:
            print(f"    {snap['label']:<22} HeapAlloc(live)={snap['heap_alloc_post_gc']/2**20:8.1f} MiB  "
                  f"TotalAlloc=+{snap['total_alloc_delta_since_prev']/2**20:8.1f} MiB  "
                  f"Private={snap['private_bytes']/2**20:8.1f} MiB  GC={snap['num_gc']}", flush=True)
        (out_root / "results.json").write_text(json.dumps(all_results, indent=1), encoding="utf-8")
    print(f"[done] results in {out_root / 'results.json'}")


if __name__ == "__main__":
    main()
