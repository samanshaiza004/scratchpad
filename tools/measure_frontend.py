"""Measure a built Scratchpad from outside the process (Windows only).

    python tools/measure_frontend.py --exe out/alicorn/scratchpad-alicorn.exe \
        --run d3d12=--backend=d3d12 --run vulkan=--backend=vulkan

Each --run is NAME=ARGUMENTS. Runs take turns, so a busy moment on the machine
does not land on one of them. Every run opens a 20,000-line file in a throwaway
workspace and profile, idles, types, pages, and writes one diagnostics capture.
Look at the picture in that capture before believing the numbers.

The window has to keep keyboard focus: leave the machine alone meanwhile. Keys
are posted to the application's own window and never reach another program.
"""
import argparse
import ctypes
import ctypes.wintypes as w
import json
import os
import pathlib
import statistics
import subprocess
import tempfile
import time

user32 = ctypes.WinDLL("user32", use_last_error=True)
kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
psapi = ctypes.WinDLL("psapi", use_last_error=True)
kernel32.OpenProcess.restype = w.HANDLE
kernel32.GetProcessTimes.argtypes = [w.HANDLE] + [ctypes.POINTER(w.FILETIME)] * 4
user32.PostMessageW.argtypes = [w.HWND, w.UINT, w.WPARAM, w.LPARAM]
WINDOW_CALLBACK = ctypes.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)

KEY_DOWN, KEY_UP = 0x0100, 0x0101
CONTROL, RETURN, PAGE_DOWN, F12 = 0x11, 0x0D, 0x22, 0x7B
TYPED, PAGES, IDLE_SECONDS = 120, 120, 5


class Memory(ctypes.Structure):
    _fields_ = [("cb", w.DWORD), ("faults", w.DWORD)] + [
        (name, ctypes.c_size_t)
        for name in ("peak_working", "working", "peak_paged", "paged", "peak_nonpaged",
                     "nonpaged", "pagefile", "peak_pagefile", "private")
    ]


psapi.GetProcessMemoryInfo.argtypes = [w.HANDLE, ctypes.POINTER(Memory), w.DWORD]


def window_of(pid):
    found = []

    def visit(hwnd, _):
        owner = w.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(owner))
        if owner.value == pid and user32.IsWindowVisible(hwnd):
            found.append(hwnd)
        return True

    user32.EnumWindows(WINDOW_CALLBACK(visit), 0)
    return found[0] if found else None


def cpu_ms(handle):
    times = [w.FILETIME() for _ in range(4)]
    if not kernel32.GetProcessTimes(handle, *map(ctypes.byref, times)):
        raise ctypes.WinError(ctypes.get_last_error())
    return sum((t.dwHighDateTime << 32) + t.dwLowDateTime for t in times[2:]) / 10_000


def private_mb(handle):
    memory = Memory(cb=ctypes.sizeof(Memory))
    if not psapi.GetProcessMemoryInfo(handle, ctypes.byref(memory), memory.cb):
        raise ctypes.WinError(ctypes.get_last_error())
    return memory.private / 2**20


def key(hwnd, code, up=True):
    scan = user32.MapVirtualKeyW(code, 0)
    extended = 1 << 24 if code == PAGE_DOWN else 0
    user32.PostMessageW(hwnd, KEY_DOWN, code, 1 | scan << 16 | extended)
    if up:
        release(hwnd, code)


def release(hwnd, code):
    scan = user32.MapVirtualKeyW(code, 0)
    user32.PostMessageW(hwnd, KEY_UP, code, 1 | scan << 16 | 0xC0000000)


def text(hwnd, value, every):
    for character in value:
        key(hwnd, ord(character.upper()))
        time.sleep(every)


def gpu(pid, seconds):
    """Return (busiest engine %, dedicated MB) for one process."""
    script = (
        f"$c = Get-Counter -SampleInterval {seconds} -ErrorAction SilentlyContinue -Counter "
        f"'\\GPU Engine(pid_{pid}_*)\\Utilization Percentage','\\GPU Process Memory(pid_{pid}_*)\\Dedicated Usage';"
        "$c.CounterSamples | ForEach-Object { \"$($_.Path)|$($_.CookedValue)\" }"
    )
    output = subprocess.run(["powershell", "-NoProfile", "-Command", script], capture_output=True, text=True).stdout
    engines, memory = [0.0], 0.0
    for line in output.splitlines():
        path, _, value = line.rpartition("|")
        if "gpu engine" in path:
            engines.append(float(value))
        elif "gpu process memory" in path:
            memory += float(value)
    return max(engines), memory / 2**20


def measure(exe, arguments, workspace, out):
    profile = tempfile.mkdtemp(prefix="scratchpad-measure-profile-")
    environment = dict(os.environ, SCRATCHPAD_CONFIG_DIR=profile, SCRATCHPAD_ALICORN_WORKSPACE=str(workspace),
                       SCRATCHPAD_DISABLE_SESSION="1", SCRATCHPAD_DISABLE_RECOVERY="1")
    with open(out / "output.txt", "w") as log:
        started = time.perf_counter()
        process = subprocess.Popen([exe, "--diagnostics", f"--capture-dir={out}", *arguments],
                                   env=environment, stdout=log, stderr=log)
    try:
        while not (hwnd := window_of(process.pid)):
            if process.poll() is not None or time.perf_counter() - started > 30:
                raise RuntimeError(f"no window; see {out}")
            time.sleep(0.002)
        result = {"window visible, ms": (time.perf_counter() - started) * 1000}
        handle = kernel32.OpenProcess(0x0410, False, process.pid)
        time.sleep(2.5)
        key(hwnd, CONTROL, up=False)
        key(hwnd, ord("P"))
        release(hwnd, CONTROL)
        time.sleep(0.5)
        text(hwnd, "large", 0.03)
        time.sleep(0.5)
        key(hwnd, RETURN)
        time.sleep(2)
        result["CPU to open a large file, ms"] = cpu_ms(handle)

        before, clock = cpu_ms(handle), time.perf_counter()
        busy, dedicated = gpu(process.pid, IDLE_SECONDS)
        elapsed = (time.perf_counter() - clock) * 1000
        result["idle CPU, % of one core"] = (cpu_ms(handle) - before) / elapsed * 100
        result["idle GPU, %"] = busy
        result["private memory, MB"] = private_mb(handle)
        result["GPU memory, MB"] = dedicated

        before = cpu_ms(handle)
        text(hwnd, ("scratchpad " * TYPED)[:TYPED], 0.025)
        time.sleep(0.3)
        result["CPU per typed character, ms"] = (cpu_ms(handle) - before) / TYPED
        before = cpu_ms(handle)
        for _ in range(PAGES):
            key(hwnd, PAGE_DOWN)
            time.sleep(0.016)
        time.sleep(0.3)
        result["CPU per page down, ms"] = (cpu_ms(handle) - before) / PAGES
        result["private memory after, MB"] = private_mb(handle)
        focused = user32.GetForegroundWindow() == hwnd

        # --diagnostics already wrote one capture at startup.
        earlier = len(list(out.rglob("diagnostics.json")))
        key(hwnd, F12)
        deadline = time.perf_counter() + 10
        while len(reports := sorted(out.rglob("diagnostics.json"))) <= earlier:
            if time.perf_counter() > deadline:
                raise RuntimeError(f"no capture; see {out}")
            time.sleep(0.1)
        time.sleep(0.5)
        report = json.loads(reports[-1].read_text())
        frames = max(report["timing_ns"]["frames"], 1)
        result["frames submitted"] = report["gpu"]["submissions"]
        result["draw setup per frame, ms"] = report["timing_ns"]["gpu_encode"] / frames / 1e6
        result["submit per frame, ms"] = report["timing_ns"]["gpu_submit"] / frames / 1e6
        return report["backend"]["name"], focused, result
    finally:
        process.kill()
        process.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--exe", required=True)
    parser.add_argument("--run", action="append", required=True, metavar="NAME=ARGUMENTS")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--out", default="out/measure")
    options = parser.parse_args()
    runs = [(name, arguments.split()) for name, _, arguments in (run.partition("=") for run in options.run)]
    out = pathlib.Path(options.out).resolve() / time.strftime("%Y%m%d-%H%M%S")
    workspace = pathlib.Path(tempfile.mkdtemp(prefix="scratchpad-measure-"))
    lines = [f"func item{n}(value int) int {{ return value * {n} }} // keep the sum" for n in range(20_000)]
    (workspace / "large.go").write_text("package large\n\n" + "\n".join(lines) + "\n")

    results, names, unfocused = {name: [] for name, _ in runs}, {}, 0
    for turn in range(options.rounds):
        for name, arguments in runs:
            directory = out / f"{name}-{turn}"
            directory.mkdir(parents=True)
            names[name], focused, result = measure(str(pathlib.Path(options.exe).resolve()), arguments, workspace, directory)
            if focused:
                results[name].append(result)
            else:
                unfocused += 1
    (out / "results.json").write_text(json.dumps(results, indent=1))

    if not all(results.values()):
        raise SystemExit("Every run of one kind lost keyboard focus; measure again.")
    print("| Median |", " | ".join(f"{name} ({names[name]}), {len(results[name])} runs" for name, _ in runs), "|")
    print("| --- |" + " ---: |" * len(runs))
    for metric in results[runs[0][0]][0]:
        cells = []
        for name, _ in runs:
            values = [result[metric] for result in results[name]]
            cells.append(f"{statistics.median(values):.2f} ({min(values):.2f}–{max(values):.2f})")
        print("|", metric, "|", " | ".join(cells), "|")
    if unfocused:
        print(f"\n{unfocused} run(s) lost keyboard focus and are left out.")
    print(f"\nCaptures: {out}")


if __name__ == "__main__":
    main()
