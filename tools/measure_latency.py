"""Measure key-to-present latency of a built Scratchpad (Windows only).

    python tools/measure_latency.py --exe out/alicorn/scratchpad-alicorn.exe

Use a release build (`alicorn-dev build --release`). Each workload runs in its
own process with a throwaway workspace and profile. The driver notes the
performance counter just before it posts a key, and `--timings` reports the same
counter when each frame's present call returned. Latency is the time from the
key to the first present that followed it. It ends when the frame is handed to
Windows; the display shows it at a later refresh.

A typed character is drawn from the window's own copy of the text, so the first
frame shows it. Syntax colors arrive in a later frame. Every run saves the file
and checks that all characters arrived in the right place.

The window needs keyboard focus and the wheel needs the pointer. With
--when-idle SECONDS each run waits until nobody has used the machine for that
long, and a run that someone interrupts is thrown away and repeated. So is a
run during which other programs used more than one core.
"""
import argparse
import bisect
import ctypes
import ctypes.wintypes as w
import json
import os
import pathlib
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

import measure_frontend as mf
import memory_matrix as mm

HOME, END, UP, DOWN, ESCAPE = 0x24, 0x23, 0x26, 0x28, 0x1B
WM_CLOSE, WM_MOUSEWHEEL = 0x0010, 0x020A
KEYS = 80  # The app keeps its last 256 frames, and one key can cause several.
TYPED = ("scratchpad" * KEYS)[:KEYS]
BATCH = re.compile(r"\[alicorn-input-batch\].* present_end_qpc=(\d+) qpc_frequency=(\d+)")


def code_line(length):
    parts, size, n = ["package a; var v = []any{"], 25, 0
    while size < length - 1:
        part = f'{n % 97}, "s{n % 89}", f(x{n % 83}), '
        parts.append(part)
        size += len(part)
        n += 1
    return "".join(parts)[: length - 1] + "}"


def json_line(length):
    parts, size, n = ['{"items":['], 10, 0
    while size < length - 3:
        part = f'{{"id":{n},"name":"item {n}","ok":true,"v":[1,2.5,null]}},'
        parts.append(part)
        size += len(part)
        n += 1
    return "".join(parts)[:-1] + "]}"


def mixed_line(length):
    return ("// " + "hello שלום عالم مرحبا 123 world " * (length // 30 + 1))[:length]


def with_ruler(line, comment="//"):
    """Add a second line half as long, which puts the caret mid-line."""
    return line + "\n" + comment + "-" * (len(line) // 2 - len(comment)) + "\n"


def go_file(functions):
    return "package large\n\n" + "\n".join(
        f"func item{n}(value int) int {{ total := value * {n % 97}; return total + {n} }} // padding text for size {n}"
        for n in range(functions)) + "\n"


def log_file(megabytes):
    line = "2026-12-23T10:00:00.{:03d}Z INFO  worker[{}] request finished path=/api/items/{} status=200 took=13ms"
    count = megabytes * 1_000_000 // 95
    return "\n".join(line.format(n % 1000, n % 16, n) for n in range(count)) + "\n"


def script_line(length):
    """Minified JavaScript: short names, no spaces, one line."""
    parts, size, n = ['"use strict";'], 13, 0
    while size < length:
        part = f'function f{n}(a,b){{return a>b?a*{n}:b.map(c=>c+"{n}")||[a,!0,/x{n}/g]}}'
        parts.append(part)
        size, n = size + len(part), n + 1
    return "".join(parts)


def workloads():
    """name -> (file name, contents, where the caret goes, page downs first)"""
    long = {n: with_ruler(code_line(n)) for n in (1_600, 10_000)}
    result = {
        "small Go file": ("small.go", go_file(200), "start", 3),
        "1.4 MB Go file, top": ("large.go", go_file(13_500), "start", 0),
        "1.4 MB Go file, page 40": ("large.go", go_file(13_500), "start", 40),
        "8 MB log": ("server.log", log_file(8), "start", 5),
    }
    for length, contents in long.items():
        for place in ("start", "middle", "end"):
            result[f"{length:,}-character code line, {place}"] = ("long.go", contents, place, 0)
    result["10,000-character unbroken word, end"] = ("word.go", with_ruler("//" + "x" * 9_998), "end", 0)
    result["1,600-character mixed-direction line, end"] = ("mixed.go", with_ruler(mixed_line(1_600)), "end", 0)
    result["10,000-character minified JSON, end"] = ("small.json", with_ruler(json_line(10_000)), "end", 0)
    result["300 KB minified JSON, start"] = ("mini.json", json_line(300_000), "start", 0)
    result["300 KB minified JavaScript, start"] = ("mini.js", script_line(300_000), "start", 0)
    return result


def counter():
    value = ctypes.c_longlong()
    mf.kernel32.QueryPerformanceCounter(ctypes.byref(value))
    return value.value


class LastInput(ctypes.Structure):
    _fields_ = [("size", w.UINT), ("tick", w.DWORD)]


def last_input():
    state = LastInput(size=ctypes.sizeof(LastInput))
    mf.user32.GetLastInputInfo(ctypes.byref(state))
    return state.tick


class Interrupted(Exception):
    """A person or another program used the machine during a run."""


class Presence:
    """Tells the driver's own clicks from a person's input."""

    def __init__(self, seconds):
        self.seconds, self.own = seconds, None

    def wait(self):
        while self.seconds and last_input() != self.own:
            if (mf.kernel32.GetTickCount() - last_input()) & 0xFFFFFFFF >= self.seconds * 1000:
                break
            time.sleep(1)

    def clicked(self):
        self.own = last_input()

    def check(self):
        if self.seconds and self.own is not None and last_input() != self.own:
            raise Interrupted("the machine was used")


def busy_ms():
    """Processor time every program has used since Windows started, all cores together."""
    idle, kernel, user = (ctypes.c_ulonglong() for _ in range(3))
    mf.kernel32.GetSystemTimes(ctypes.byref(idle), ctypes.byref(kernel), ctypes.byref(user))
    return (kernel.value + user.value - idle.value) / 10_000  # kernel time includes idle time


class Others:
    """Notices other programs, such as a compiler, that slow the application down."""

    LIMIT = 1.0  # cores

    def __init__(self, handle=None):
        self.handle, self.clock = handle, time.perf_counter()
        self.used = busy_ms() - self.own()

    def own(self):
        return mf.cpu_ms(self.handle) if self.handle else 0

    def cores(self):
        return (busy_ms() - self.own() - self.used) / ((time.perf_counter() - self.clock) * 1000)

    def check(self):
        if (cores := self.cores()) > self.LIMIT:
            raise Interrupted(f"other programs used {cores:.1f} cores")

    @classmethod
    def wait(cls):
        while True:
            others = cls()
            time.sleep(3)
            if others.cores() <= cls.LIMIT:
                return


def percentile(values, fraction):
    ordered = sorted(values)
    return ordered[min(int(fraction * len(ordered)), len(ordered) - 1)]


def control(hwnd, code):
    """Press a key with Control held.

    Both have to be real key presses. Windows does not count a posted Control as
    held, and a busy window can receive a posted key before a real Control.
    """
    App.presence.check()
    if mf.user32.GetForegroundWindow() != hwnd:
        raise RuntimeError("the window lost keyboard focus")
    extended = 1 if code in (HOME, END) else 0
    press = lambda key, flags: mm.user32.keybd_event(key, mf.user32.MapVirtualKeyW(key, 0), flags, 0)
    press(mf.CONTROL, 0)
    try:
        press(code, extended)
        press(code, extended | 2)
    finally:
        press(mf.CONTROL, 2)
    time.sleep(0.03)
    App.presence.clicked()


class App:
    presence = Presence(0)

    def __init__(self, exe, workspace, out, arguments):
        self.presence.wait()
        self.profile = tempfile.mkdtemp(prefix="scratchpad-latency-profile-")
        self.log = out
        environment = dict(os.environ, SCRATCHPAD_CONFIG_DIR=self.profile, SCRATCHPAD_ALICORN_WORKSPACE=str(workspace),
                           SCRATCHPAD_DISABLE_SESSION="1", SCRATCHPAD_DISABLE_RECOVERY="1")
        with open(out, "w") as log:
            self.process = subprocess.Popen([exe, "--timings", *arguments], env=environment, stdout=log, stderr=log)
        deadline = time.perf_counter() + 60
        while not (hwnd := mf.window_of(self.process.pid)):
            if self.process.poll() is not None or time.perf_counter() > deadline:
                raise RuntimeError(f"no window; see {out}")
            time.sleep(0.02)
        self.hwnd = hwnd
        self.handle = mf.kernel32.OpenProcess(0x0410, False, self.process.pid)
        time.sleep(1.5)
        mm.focus_window(hwnd)
        mm.activate_with_click(hwnd)
        time.sleep(0.3)
        self.presence.clicked()

    def open(self, name):
        control(self.hwnd, ord("P"))
        time.sleep(0.5)
        for character in name.split(".")[0]:
            mm.post_char(self.hwnd, character)
            time.sleep(0.04)
        time.sleep(0.6)
        mf.key(self.hwnd, mf.RETURN)
        time.sleep(3)

    def finish(self):
        """Close the window and return the present times it reported, in counter ticks."""
        self.presence.check()
        if mf.user32.GetForegroundWindow() != self.hwnd:
            raise RuntimeError("the window lost keyboard focus")
        for _ in range(3):
            mf.user32.PostMessageW(self.hwnd, WM_CLOSE, 0, 0)
            try:
                self.process.wait(timeout=5)
                break
            except subprocess.TimeoutExpired:
                # Dismiss a question about unsaved changes, then save again.
                self.picture()
                mm.press_vk(self.hwnd, ESCAPE)
                time.sleep(0.3)
                control(self.hwnd, ord("S"))
                time.sleep(1)
        else:
            raise RuntimeError(f"the window did not close; see {self.log}")
        batches = BATCH.findall(self.log.read_text(errors="replace"))
        return [int(end) for end, _ in batches], int(batches[0][1])

    def picture(self):
        try:
            from PIL import ImageGrab
        except ImportError:
            return
        area = w.RECT()
        mm.user32.GetWindowRect(self.hwnd, ctypes.byref(area))
        ImageGrab.grab((area.left, area.top, area.right, area.bottom), all_screens=True).save(self.log.with_suffix(".png"))

    def stop(self):
        self.process.kill()
        self.process.wait()
        shutil.rmtree(self.profile, ignore_errors=True)


def type_run(exe, workspace, out, arguments, name, contents, place, pages, interval):
    path = workspace / name
    path.write_text(contents, encoding="utf-8", newline="\n")
    app = App(exe, workspace, out, arguments)
    try:
        app.open(name)
        control(app.hwnd, HOME)
        if place == "end":
            mm.press_vk(app.hwnd, END, extended=True)
        elif place == "middle":
            for code in (DOWN, END, UP):
                mm.press_vk(app.hwnd, code, extended=True)
        for _ in range(pages):
            mf.key(app.hwnd, mf.PAGE_DOWN)
            time.sleep(0.05)
        time.sleep(1.5)
        others = Others(app.handle)
        sent, cpu = [], mf.cpu_ms(app.handle)
        for character in TYPED:
            sent.append(counter())
            mm.post_char(app.hwnd, character)
            time.sleep(interval)
        time.sleep(0.3)
        cpu = (mf.cpu_ms(app.handle) - cpu) / KEYS
        others.check()
        private = mf.private_mb(app.handle)
        control(app.hwnd, ord("S"))
        for _ in range(10):
            time.sleep(0.5)
            if (saved := path.read_text(encoding="utf-8")) != contents:
                break
        offset = saved.find(TYPED)
        if offset < 0 or saved[:offset] + saved[offset + KEYS:] != contents:
            out.with_suffix(".saved").write_text(saved, encoding="utf-8", newline="\n")
            app.picture()
            raise RuntimeError(f"{name}: the saved file does not hold the typed text; see {out}")
        presents, frequency = app.finish()
    finally:
        app.stop()
    latencies = []
    for index, start in enumerate(sent):
        if start < presents[0]:
            continue  # Its frame may no longer be among those kept.
        position = bisect.bisect_right(presents, start)
        if position == len(presents):
            continue
        latencies.append((presents[position] - start) / frequency * 1000)
    return latencies, cpu, private, offset


def scroll_run(exe, workspace, out, arguments, name, contents, seconds=3):
    """Turn the wheel steadily and return the time between presents."""
    (workspace / name).write_text(contents, encoding="utf-8", newline="\n")
    app = App(exe, workspace, out, arguments)
    try:
        app.open(name)
        area = w.RECT()
        mm.user32.GetWindowRect(app.hwnd, ctypes.byref(area))
        x, y = (area.left * 2 + area.right * 3) // 5, (area.top + area.bottom) // 2
        app.presence.check()
        mm.user32.SetCursorPos(x, y)
        time.sleep(0.5)
        app.presence.clicked()
        others, start = Others(app.handle), counter()
        end = time.perf_counter() + seconds
        while time.perf_counter() < end:
            mf.user32.PostMessageW(app.hwnd, WM_MOUSEWHEEL, (-120 & 0xFFFF) << 16, (y << 16) | (x & 0xFFFF))
            time.sleep(0.004)
        others.check()
        time.sleep(0.5)
        presents, frequency = app.finish()
        presents = [present for present in presents if present > start]
    finally:
        app.stop()
    return [(b - a) / frequency * 1000 for a, b in zip(presents, presents[1:])][-200:]


def save_run(exe, workspace, out, arguments, name, contents, busy, times=10):
    """Type fast, save at once, and compare the file each time. Returns how many matched.

    Starts `busy` low-priority processes that only use the processor, because
    ordering mistakes between typing and saving show on a loaded machine.
    """
    path = workspace / name
    path.write_text(contents, encoding="utf-8", newline="\n")
    app = App(exe, workspace, out, arguments)
    load = []
    try:
        app.open(name)
        control(app.hwnd, HOME)
        time.sleep(0.5)
        load = [subprocess.Popen([sys.executable, "-c", "while True: pass"], creationflags=0x4000) for _ in range(busy)]
        typed = ""
        for turn in range(times):
            text = f"{turn % 10}{TYPED[1:]}"
            for character in text:
                mm.post_char(app.hwnd, character)
                time.sleep(0.008)
            control(app.hwnd, ord("S"))
            typed += text
            deadline = time.perf_counter() + 10
            while (saved := path.read_text(encoding="utf-8")) != typed + contents:
                if time.perf_counter() > deadline:
                    out.with_suffix(".saved").write_text(saved, encoding="utf-8", newline="\n")
                    app.picture()
                    return turn, times
                time.sleep(0.05)
        app.presence.check()
        return times, times
    finally:
        for process in load:
            process.kill()
        app.stop()


def idle_run(exe, workspace, out, arguments, name, contents, seconds):
    (workspace / name).write_text(contents, encoding="utf-8", newline="\n")
    app = App(exe, workspace, out, arguments)
    try:
        app.open(name)
        time.sleep(3)
        others = Others(app.handle)
        before, clock = mf.cpu_ms(app.handle), time.perf_counter()
        time.sleep(seconds)
        used = mf.cpu_ms(app.handle) - before
        app.presence.check()
        others.check()
        return used / ((time.perf_counter() - clock) * 1000) * 100, mf.private_mb(app.handle)
    finally:
        app.stop()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--exe", required=True)
    parser.add_argument("--out", default="out/latency")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--only", default="", help="run workloads whose name contains this; 'scroll', 'save' and 'idle' too")
    parser.add_argument("--interval", type=float, default=0.06, help="seconds between keys")
    parser.add_argument("--idle", type=float, default=20)
    parser.add_argument("--busy", type=int, default=8, help="processes that load the machine in the 'save' check")
    parser.add_argument("--when-idle", type=float, default=0, metavar="SECONDS")
    parser.add_argument("arguments", nargs="*", help="passed to Scratchpad, after --")
    options = parser.parse_args()
    exe = str(pathlib.Path(options.exe).resolve())
    out = pathlib.Path(options.out).resolve() / time.strftime("%Y%m%d-%H%M%S")
    out.mkdir(parents=True)
    results = {}
    App.presence = Presence(options.when_idle)

    def attempt(label, turn, call):
        while True:
            try:
                return attempt_once(label, turn, call)
            except Interrupted as reason:
                print(f"repeating {label}, round {turn + 1}: {reason}", flush=True)
                Others.wait()

    def attempt_once(label, turn, call):
        workspace = pathlib.Path(tempfile.mkdtemp(prefix="scratchpad-latency-"))
        log = out / (re.sub(r"\W+", "-", label) + f"-{turn}.txt")
        try:
            return call(workspace, log)
        except (RuntimeError, IndexError) as error:
            App.presence.check()
            print(f"skipped {label}, round {turn + 1}: {error}", flush=True)
        finally:
            shutil.rmtree(workspace, ignore_errors=True)
            (out / "results.json").write_text(json.dumps(results, indent=1))

    print("| Typing | keys | P50 ms | P95 ms | P99 ms | max ms | CPU per key ms | private MiB |")
    print("| --- |" + " ---: |" * 7)
    for label, (name, contents, place, pages) in workloads().items():
        if options.only not in label:
            continue
        runs = [run for turn in range(options.rounds) if (run := attempt(label, turn, lambda workspace, log: type_run(
            exe, workspace, log, options.arguments, name, contents, place, pages, options.interval)))]
        if not runs:
            continue
        values = [value for run in runs for value in run[0]]
        results[label] = {"latency_ms": values, "cpu_ms": [run[1] for run in runs],
                          "private_mib": [run[2] for run in runs], "offset": [run[3] for run in runs]}
        print(f"| {label} | {len(values)} |", " | ".join(f"{percentile(values, f):.1f}" for f in (0.5, 0.95, 0.99, 1)),
              f"| {statistics.median(r[1] for r in runs):.1f} | {statistics.median(r[2] for r in runs):.0f} |", flush=True)

    every = workloads()
    print("\n| Wheel scrolling | frames | P50 ms | P95 ms | P99 ms | max ms |")
    print("| --- |" + " ---: |" * 5)
    for source in ("1.4 MB Go file, top", "8 MB log"):
        label = f"scroll {source.split(',')[0]}"
        if options.only not in label:
            continue
        values = [value for turn in range(options.rounds) for value in attempt(label, turn, lambda workspace, log: scroll_run(
            exe, workspace, log, options.arguments, *every[source][:2])) or []]
        if values:
            results[label] = {"frame_ms": values}
            print(f"| {label} | {len(values)} |", " | ".join(f"{percentile(values, f):.1f}" for f in (0.5, 0.95, 0.99, 1)), "|", flush=True)

    for source in ("small Go file", "1.4 MB Go file, top"):
        for busy in (0, options.busy):
            label = f"save {source.split(',')[0]}, {busy} busy processes"
            if options.only not in label:
                continue
            if run := attempt(label, 0, lambda workspace, log: save_run(
                    exe, workspace, log, options.arguments, *every[source][:2], busy)):
                results[label] = {"matched": run[0], "saves": run[1]}
                print(f"\n{label}: {run[0]} of {run[1]} saved files matched", flush=True)

    print("\n| Idle | CPU, % of one core | private MiB |\n| --- | ---: | ---: |")
    for source in ("small Go file", "1.4 MB Go file, top"):
        label = f"idle {source.split(',')[0]}"
        if options.only not in label:
            continue
        if run := attempt(label, 0, lambda workspace, log: idle_run(
                exe, workspace, log, options.arguments, *every[source][:2], options.idle)):
            results[label] = {"cpu_percent": run[0], "private_mib": run[1]}
            print(f"| {label} | {run[0]:.2f} | {run[1]:.0f} |", flush=True)
    (out / "results.json").write_text(json.dumps(results, indent=1))


if __name__ == "__main__":
    main()
