"""Use a Scratchpad package the way a person would, on a machine that did not build it.

    python tools/verify_package.py out/packages/<name> --out out/package-check

It needs only this file, the package directory and Python. The archive is unpacked
into a new directory outside the checkout, and the application starts there with an
empty profile and none of the variables that could lend it a library. Everything
after that goes through the operating system: real keys and pointer movement, the
platform's accessibility API to see what is on screen, and the files on disk.

It takes the keyboard focus and moves the pointer, so do not use the computer
meanwhile. Linux also needs a window manager, xdotool, AT-SPI (gir1.2-atspi-2.0
and python3-gi) and zenity for SDL's file dialogs. macOS needs Accessibility
permission for the program that runs this.
"""

import argparse
import base64
import hashlib
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import zipfile

SYSTEM = {"win32": "windows", "darwin": "darwin"}.get(sys.platform, "linux")
MODIFIER = "cmd" if SYSTEM == "darwin" else "ctrl"
LEAKS = ("SCRATCHPAD_BACKEND_LIBRARY", "LD_LIBRARY_PATH", "LD_PRELOAD", "DYLD_LIBRARY_PATH",
         "DYLD_FALLBACK_LIBRARY_PATH", "ODIN_ROOT", "ALICORN_ODIN", "LIBRARY_PATH")
BUILD_TOOLS = ("odin", "cargo", "rustc", "go")


def run(*args, **options):
    result = subprocess.run(args, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=60, **options)
    if result.returncode:
        raise RuntimeError(f"{args[0]} failed: {result.stderr.strip()[-800:]}")
    return result.stdout


def until(condition, what, seconds=20):
    deadline = time.monotonic() + seconds
    failure = None
    while True:
        try:
            if value := condition():
                return value
            failure = None
        except (RuntimeError, OSError, subprocess.TimeoutExpired) as error:
            failure = error
        if time.monotonic() > deadline:
            raise AssertionError(f"{what} did not happen in {seconds} s" + (f": {failure}" if failure else ""))
        time.sleep(0.25)


class Desktop:
    def drag(self, start, end):
        # Arrive at the tab the way a hand does, then press, move and let go.
        for step in range(10, -1, -1):
            self.pointer(start[0] + step * 2, start[1])
            time.sleep(0.03)
        time.sleep(0.3)
        self.pointer(*start, "down")
        for step in range(1, 25):
            self.pointer(start[0] + (end[0] - start[0]) * step / 24, start[1] + (end[1] - start[1]) * step / 24)
            time.sleep(0.03)
        time.sleep(0.3)
        self.pointer(*end, "up")


class Windows(Desktop):
    """Win32 input and UI Automation."""

    def __init__(self, process):
        import ctypes
        from ctypes import wintypes
        self.pid, self.c, self.w, self.user = process.pid, ctypes, wintypes, ctypes.windll.user32
        self.user.SetProcessDPIAware()

    def windows(self):
        found = []

        @self.c.WINFUNCTYPE(self.w.BOOL, self.w.HWND, self.w.LPARAM)
        def visit(handle, _):
            owner = self.w.DWORD()
            self.user.GetWindowThreadProcessId(handle, self.c.byref(owner))
            area = self.w.RECT()
            self.user.GetWindowRect(handle, self.c.byref(area))
            if owner.value == self.pid and self.user.IsWindowVisible(handle) and area.right - area.left > 60:
                text = self.c.create_unicode_buffer(300)
                self.user.GetWindowTextW(handle, text, 300)
                found.append((handle, text.value, (area.left, area.top, area.right - area.left, area.bottom - area.top)))
            return True

        self.user.EnumWindows(visit, 0)
        return found

    def focus(self, window):
        # Windows lets the program that made the last input change the foreground.
        # No keyboard has this key, so no application acts on it; Alt opens a menu.
        self.user.keybd_event(0xE8, 0, 0, 0)
        self.user.keybd_event(0xE8, 0, 2, 0)
        self.user.SetForegroundWindow(window)
        until(lambda: self.user.GetForegroundWindow() == window, "keyboard focus", 10)

    def fit(self, window):
        """A small screen cuts the window off, and a tab needs somewhere to be dropped."""
        self.user.SetWindowPos(window, 0, 60, 40, 880, 600, 0x14)

    KEYS = {"enter": 0x0D, "escape": 0x1B, "ctrl": 0x11, "shift": 0x10, "end": 0x23}

    def in_front(self):
        """Someone else may be using this computer: never type into their window."""
        owner = self.w.DWORD()
        self.user.GetWindowThreadProcessId(self.user.GetForegroundWindow(), self.c.byref(owner))
        if owner.value != self.pid:
            raise AssertionError("another program came to the front")

    def chord(self, keys):
        self.in_front()
        codes = [self.KEYS.get(key) or ord(key.upper()) for key in keys.split("+")]
        extended = lambda code: 1 if code == 0x23 else 0
        for code in codes:
            self.user.keybd_event(code, self.user.MapVirtualKeyW(code, 0), extended(code), 0)
            time.sleep(0.05)  # nobody lets go of Ctrl within a frame
        for code in reversed(codes):
            self.user.keybd_event(code, self.user.MapVirtualKeyW(code, 0), extended(code) | 2, 0)

    def text(self, text):
        c, w = self.c, self.w

        class Key(c.Structure):
            _fields_ = [("vk", w.WORD), ("scan", w.WORD), ("flags", w.DWORD), ("time", w.DWORD), ("extra", c.c_size_t)]

        class Input(c.Structure):
            _fields_ = [("type", w.DWORD), ("key", Key), ("padding", c.c_byte * 8)]

        for character in text:
            self.in_front()
            events = (Input * 2)(Input(1, Key(0, ord(character), 4, 0, 0)), Input(1, Key(0, ord(character), 6, 0, 0)))
            self.user.SendInput(2, events, c.sizeof(Input))
            time.sleep(0.02)

    def pointer(self, x, y, button=None):
        if button == "down":
            self.in_front()
        self.user.SetCursorPos(int(x), int(y))
        if button:
            self.user.mouse_event({"down": 2, "up": 4}[button], 0, 0, 0, 0)

    def tree(self, window):
        script = """
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$root = [Windows.Automation.AutomationElement]::FromHandle([IntPtr]%d)
$items = @($root) + @($root.FindAll('Descendants', [Windows.Automation.Condition]::TrueCondition))
$out = foreach ($item in $items) {
  $text = ''; $pattern = $null
  if ($item.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) { $text = $pattern.Current.Value }
  if (-not $text -and $item.TryGetCurrentPattern([Windows.Automation.TextPattern]::Pattern, [ref]$pattern)) { $text = $pattern.DocumentRange.GetText(4000) }
  $now = $item.Current; $area = $now.BoundingRectangle
  $box = if ($area.IsEmpty) { @(0,0,0,0) } else { @($area.X, $area.Y, $area.Width, $area.Height) }
  [pscustomobject]@{ role = $now.ControlType.ProgrammaticName; name = $now.Name; value = $text; box = $box; focused = $now.HasKeyboardFocus }
}
ConvertTo-Json -Compress -Depth 3 @($out)
""" % window
        encoded = base64.b64encode(script.encode("utf-16-le")).decode()
        return json.loads(run("powershell.exe", "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded))

    def libraries(self):
        output = run("powershell.exe", "-NoProfile", "-NonInteractive", "-Command",
                     f"(Get-Process -Id {self.pid}).Modules | ForEach-Object FileName")
        return [line.strip() for line in output.splitlines() if line.strip()]

    def picture(self, path):
        # Only the application's windows, not the rest of the desktop.
        shapes = [shape for _, _, shape in self.windows()]
        left, top = min(s[0] for s in shapes), min(s[1] for s in shapes)
        right, bottom = max(s[0] + s[2] for s in shapes), max(s[1] + s[3] for s in shapes)
        run("powershell.exe", "-NoProfile", "-NonInteractive", "-Command",
            "Add-Type -AssemblyName System.Windows.Forms, System.Drawing;"
            f"$b=New-Object Drawing.Bitmap {right - left},{bottom - top};"
            f"[Drawing.Graphics]::FromImage($b).CopyFromScreen({left},{top},0,0,$b.Size);"
            f"$b.Save('{path}')")

    def answer_save_dialog(self, path):
        self.text(str(path))
        self.chord("enter")

    def close(self, window):
        self.user.PostMessageW(window, 0x10, 0, 0)


class Linux(Desktop):
    """xdotool for input and AT-SPI for the accessibility tree."""

    def __init__(self, process):
        import gi
        gi.require_version("Atspi", "2.0")
        from gi.repository import Atspi
        self.pid, self.atspi = process.pid, Atspi

    def windows(self):
        # File dialogs belong to zenity, which is another process.
        found = []
        listing = subprocess.run(["xdotool", "search", "--onlyvisible", "--name", ".+"], capture_output=True, text=True).stdout
        for window in listing.split():
            # xdotool counts a decorated window's title bar twice.
            shape = subprocess.run(["xwininfo", "-id", window], capture_output=True, text=True).stdout
            values = dict((name.strip(), value.strip()) for name, _, value in (line.partition(":") for line in shape.splitlines()))
            title = subprocess.run(["xdotool", "getwindowname", window], capture_output=True, text=True).stdout.strip()
            owner = subprocess.run(["xdotool", "getwindowpid", window], capture_output=True, text=True).stdout.strip()
            if owner and int(values.get("Width", 0)) > 60:
                command = pathlib.Path(f"/proc/{owner}/comm").read_text().strip()
                if owner == str(self.pid) or command == "zenity":
                    found.append((int(window), title, tuple(int(values[key]) for key in ("Absolute upper-left X", "Absolute upper-left Y", "Width", "Height"))))
        return found

    def focus(self, window):
        run("xdotool", "windowactivate", "--sync", str(window))

    def chord(self, keys):
        run("xdotool", "key", "--clearmodifiers", keys.replace("enter", "Return").replace("escape", "Escape").replace("end", "End"))

    def text(self, text):
        run("xdotool", "type", "--clearmodifiers", "--delay", "25", text)

    def pointer(self, x, y, button=None):
        run("xdotool", "mousemove", str(int(x)), str(int(y)))
        if button:
            run("xdotool", "mouse" + button, "1")

    def tree(self, window):
        shapes = {handle: area for handle, _, area in self.windows()}
        origin = shapes.get(window, (0, 0))
        title = next((name for handle, name, _ in self.windows() if handle == window), None)
        items = []

        def visit(node, depth):
            if node is None or depth > 40 or len(items) > 4000:
                return
            node.clear_cache()
            value, box, on_screen = "", [0, 0, 0, 0], [0, 0, 0, 0]
            text = node.get_text_iface()
            if text is not None:
                value = self.atspi.Text.get_text(text, 0, min(self.atspi.Text.get_character_count(text), 4000))
            component = node.get_component_iface()
            if component is not None:
                area = component.get_extents(self.atspi.CoordType.WINDOW)
                box = [origin[0] + area.x, origin[1] + area.y, area.width, area.height]
                area = component.get_extents(self.atspi.CoordType.SCREEN)
                on_screen = [area.x, area.y, area.width, area.height]
            items.append({"role": node.get_role_name(), "name": node.get_name() or "", "value": value, "box": box, "screen": on_screen,
                          "focused": node.get_state_set().contains(self.atspi.StateType.FOCUSED)})
            for index in range(node.get_child_count()):
                visit(node.get_child_at_index(index), depth + 1)

        desktop = self.atspi.get_desktop(0)
        for index in range(desktop.get_child_count()):
            application = desktop.get_child_at_index(index)
            if application is None or application.get_process_id() != self.pid:
                continue
            for number in range(application.get_child_count()):
                frame = application.get_child_at_index(number)
                if frame is not None and frame.get_name() == title:
                    visit(frame, 0)
        return items

    def libraries(self):
        maps = pathlib.Path(f"/proc/{self.pid}/maps").read_text().splitlines()
        return sorted({line.split(None, 5)[5] for line in maps if len(line.split(None, 5)) == 6 and ".so" in line})

    def picture(self, path):
        run("import", "-window", "root", str(path))

    def answer_save_dialog(self, path):
        # zenity's name field has the focus and holds a suggestion.
        self.chord("ctrl+a")
        self.text(str(path))
        self.chord("enter")

    def close(self, window):
        # What a window manager sends for its close button.
        run("wmctrl", "-i", "-c", hex(int(window)))


class Mac(Desktop):
    """System Events for the accessibility tree, and Quartz events for input."""

    def __init__(self, process):
        self.pid = process.pid

    def script(self, body, *arguments):
        prelude = ("ObjC.import('CoreGraphics'); ObjC.import('Foundation');"
                   "const se = Application('System Events');"
                   f"const app = se.processes.whose({{unixId: {self.pid}}})[0];")
        return run("osascript", "-l", "JavaScript", "-e", prelude + body, *arguments)

    def windows(self):
        found = json.loads(self.script(
            "JSON.stringify(app.windows().map((w, i) => [w.title() || '', w.position(), w.size(), w.sheets.length, i]))"))
        result = []
        for title, position, size, sheets, _ in found:
            result.append((title, title, (*position, *size)))
            result += [(title + "#sheet", "Save", (*position, *size))] * sheets
        return result

    def focus(self, window):
        self.script("function run(a) { app.frontmost = true; for (const w of app.windows()) if (w.title() === a[0]) w.actions.byName('AXRaise').perform(); }", window)
        time.sleep(0.5)

    def fit(self, window):
        self.script("function run(a) { for (const w of app.windows()) if (w.title() === a[0]) { w.position = [60, 60]; w.size = [880, 560]; } }", window)

    CODES = {"enter": 36, "escape": 53, "end": 119, "a": 0, "g": 5, "p": 35, "s": 1, "w": 13, "x": 7, "c": 8, "v": 9, "z": 6}

    def chord(self, keys):
        *modifiers, key = keys.split("+")
        # The event a keyboard makes. System Events' own keyCode does not reach the
        # menus' shortcuts reliably.
        flags = sum({"cmd": 0x100000, "shift": 0x20000, "ctrl": 0x40000}[m] for m in modifiers)
        self.script(f"for (const down of [true, false]) {{ const e = $.CGEventCreateKeyboardEvent(null, {self.CODES[key]}, down);"
                    f"$.CGEventSetFlags(e, {flags}); $.CGEventPost(0, e); delay(0.05); }}")

    def text(self, text):
        self.script("function run(a) { for (const c of a[0]) { se.keystroke(c); delay(0.02); } }", text)

    def pointer(self, x, y, button=None):
        kind = {None: 6 if getattr(self, "held", False) else 5, "down": 1, "up": 2}[button]
        self.held = button == "down" or (button is None and getattr(self, "held", False))
        self.script(f"$.CGEventPost(0, $.CGEventCreateMouseEvent(null, {kind}, {{x: {x}, y: {y}}}, 0))")

    def drag(self, start, end):
        # One script, because starting one for every movement takes a quarter of a second.
        self.script("""function run(a) {
  const [x0, y0, x1, y1] = a.map(Number);
  const send = (kind, x, y) => { $.CGEventPost(0, $.CGEventCreateMouseEvent(null, kind, {x: x, y: y}, 0)); delay(0.03); };
  for (let i = 10; i >= 0; i--) send(5, x0 + i * 2, y0);
  delay(0.4);
  send(1, x0, y0);
  for (let i = 1; i <= 24; i++) send(6, x0 + (x1 - x0) * i / 24, y0 + (y1 - y0) * i / 24);
  delay(0.3);
  send(2, x1, y1);
}""", *(str(value) for value in (*start, *end)))

    def tree(self, window):
        return json.loads(self.script("""
function run(a) {
  const out = [];
  const read = (f, other) => { try { const v = f(); return v === null || v === undefined ? other : v; } catch (e) { return other; } };
  const w = app.windows().find(w => w.title() === a[0]);
  for (const e of w ? [w].concat(w.entireContents()) : []) {
    const p = read(() => e.position(), [0, 0]), s = read(() => e.size(), [0, 0]);
    out.push({role: read(() => e.role(), ''), name: String(read(() => e.title(), '') || read(() => e.description(), '')),
      value: String(read(() => e.value(), '')).slice(0, 4000), box: [p[0], p[1], s[0], s[1]], focused: read(() => e.focused(), false)});
  }
  return JSON.stringify(out);
}""", window))

    def libraries(self):
        # The path is the last column and may contain spaces.
        lines = run("vmmap", "-w", str(self.pid)).splitlines()
        return sorted({line[line.index(" /") + 1:].strip() for line in lines if ".dylib" in line and " /" in line})

    def picture(self, path):
        run("screencapture", "-x", str(path))

    def answer_save_dialog(self, path):
        # The panel opens on the document's folder with its name filled in. Cmd+A
        # must select that name, and not the text of the document behind the panel.
        main = self.windows()[0][0]
        self.text("wrong ")
        self.chord("cmd+a")
        time.sleep(0.3)
        self.text(path.name)
        time.sleep(0.5)
        field = next((item for item in self.tree(main) if item["role"] == "AXTextField" and item["focused"]), None)
        if not field or not path.name.startswith(field["value"] or "-"):
            raise AssertionError(f"typing a name into the Save panel gave {field and field['value']!r}")
        self.chord("enter")

    def close(self, window):
        self.focus(window)
        self.script("function run(a) { const w = app.windows().find(w => w.title() === a[0]); w.buttons.whose({subrole: 'AXCloseButton'})[0].click(); }", window)


class Check:
    def __init__(self, package, out):
        self.package, self.out = package, out
        self.results, self.process, self.desktop = [], None, None

    def step(self, name, action):
        started = time.monotonic()
        try:
            detail = action()
        except Exception as error:  # noqa: BLE001 - every failure belongs in the report
            self.results.append({"check": name, "passed": False, "detail": f"{type(error).__name__}: {error}"})
            print(f"FAIL  {name}: {error}", flush=True)
            if self.desktop:
                self.picture("failure")
                try:
                    trees = {title: self.desktop.tree(window) for window, title, _ in self.desktop.windows()}
                    (self.out / "failure-tree.json").write_text(json.dumps(trees, indent=1), encoding="utf-8")
                except Exception as nested:  # noqa: BLE001
                    print("      no accessibility tree:", nested)
            return False
        self.results.append({"check": name, "passed": True, "detail": detail or ""})
        print(f"ok    {name}{': ' + str(detail) if detail else ''} ({time.monotonic() - started:.1f} s)", flush=True)
        return True

    def picture(self, name):
        try:
            self.desktop.picture(self.out / f"{name}.png")
        except Exception as error:  # noqa: BLE001
            print("      no picture:", error)

    # The package itself.

    def unpack(self):
        archives = [path for path in self.package.iterdir() if path.name.endswith((".zip", ".tar.gz"))]
        if len(archives) != 1:
            raise AssertionError(f"expected one archive, found {[path.name for path in archives]}")
        archive = archives[0]
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        if f"{digest}  {archive.name}" not in (self.package / "SHA256SUMS.txt").read_text():
            raise AssertionError("the archive does not match SHA256SUMS.txt")
        # A space and a letter outside ASCII, as in many people's account names.
        self.home = pathlib.Path(tempfile.mkdtemp(prefix="Scratchpad chéck ")).resolve()
        apps = self.home / "apps"
        apps.mkdir()
        if SYSTEM == "darwin":
            run("ditto", "-x", "-k", str(archive), str(apps))
            self.app = apps / "Scratchpad.app"
            self.executable = self.app / "Contents/MacOS/Scratchpad"
            self.manifest = self.app / "Contents/Resources/alicorn-package.json"
        else:
            if SYSTEM == "windows":
                with zipfile.ZipFile(archive) as source:
                    source.extractall(apps)
            else:
                run("tar", "-xzf", str(archive), "-C", str(apps))
            self.app = apps / "Scratchpad"
            self.executable = self.app / ("Scratchpad.exe" if SYSTEM == "windows" else "Scratchpad")
            self.manifest = self.app / "alicorn-package.json"
        return f"{archive.name}, {archive.stat().st_size / 1e6:.1f} MB"

    def machine(self):
        present = [name for name in BUILD_TOOLS if shutil.which(name)]
        # The application's PATH is cut down below, so these cannot help it.
        return "build tools on this machine: " + (", ".join(present) or "none")

    def contents(self):
        manifest = json.loads(self.manifest.read_text(encoding="utf-8-sig"))
        by_name = {path.name: path for path in self.app.rglob("*") if path.is_file()}
        self.bundled = {}
        for entry in manifest["dependencies"]["bundled"]:
            path = by_name.get(pathlib.PurePosixPath(entry["name"]).name)
            if path is None or hashlib.sha256(path.read_bytes()).hexdigest() != entry["sha256"].lower():
                raise AssertionError(f"{entry['name']} is missing or differs from the manifest")
            self.bundled[path.name.lower()] = path
        if manifest["dependencies"].get("runtimePrerequisites"):
            raise AssertionError(f"the package expects an installed runtime: {manifest['dependencies']['runtimePrerequisites']}")
        build = json.loads(next(self.app.rglob("scratchpad-build-manifest.json")).read_text(encoding="utf-8"))
        missing = [name for name in build["licenses"] if not by_name.get(pathlib.PurePosixPath(name).name)]
        notices = [name for name in by_name if any(word in name.upper() for word in ("LICENSE", "COPYING", "NOTICE", "OFL", "AUTHORS", "COPYRIGHT"))]
        empty = [name for name in notices if by_name[name].stat().st_size == 0]
        for needed in ("wgpu-native", "AccessKit", "SDL", "Alicorn", "Caliber", "Rust-crates", "Twemoji", "Go-", "Odin"):
            if not any(name.startswith(needed) for name in notices):
                missing.append(needed)
        if missing or empty:
            raise AssertionError(f"missing notices {missing}, empty notices {empty}")
        return f"{len(self.bundled)} libraries match the manifest, {len(notices)} notices"

    # The running application.

    def launch(self):
        self.workspace = self.home / "work"
        elsewhere, profile = self.home / "elsewhere", self.home / "profile"
        for directory in (self.workspace, elsewhere, profile):
            directory.mkdir()
        (self.workspace / "notes.txt").write_text("first line\n", encoding="utf-8", newline="\n")
        (self.workspace / "other.md").write_text("# Other\n", encoding="utf-8", newline="\n")
        environment = {key: value for key, value in os.environ.items() if key not in LEAKS and not key.startswith("SCRATCHPAD_")}
        self.logs = profile / "logs"
        environment.update(SCRATCHPAD_CONFIG_DIR=str(profile), SCRATCHPAD_DIAGNOSTICS_DIR=str(self.logs),
                           SCRATCHPAD_ALICORN_WORKSPACE=str(self.workspace))
        if SYSTEM == "windows":
            root = os.environ["SystemRoot"]
            environment.update(PATH=f"{root}\\System32;{root}", APPDATA=str(profile), LOCALAPPDATA=str(profile))
        else:
            environment.update(PATH="/usr/bin:/bin")
            if SYSTEM == "linux":
                environment.update(HOME=str(self.home), XDG_CONFIG_HOME=str(profile))
        self.process = subprocess.Popen([str(self.executable)], cwd=elsewhere, env=environment,
                                        stdout=open(self.out / "launch.txt", "wb"), stderr=subprocess.STDOUT)
        self.desktop = {"windows": Windows, "darwin": Mac, "linux": Linux}[SYSTEM](self.process)

        def ready():
            if self.process.poll() is not None:
                raise SystemExit(f"the application ended with {self.process.returncode}\n{(self.out / 'launch.txt').read_text(errors='replace')}\n{self.log()}")
            return self.desktop.windows()

        self.main = until(ready, "a window", 60)[0][0]
        until(lambda: "[alicorn-webgpu] adapter backend=" in self.log(), "a WebGPU adapter", 30)
        self.desktop.focus(self.main)
        if hasattr(self.desktop, "fit"):
            self.desktop.fit(self.main)
        time.sleep(1)
        return f"started from {elsewhere}"

    def log(self):
        logs = sorted(self.logs.glob("session-*.log")) if self.logs.exists() else []
        return logs[-1].read_text(encoding="utf-8", errors="replace") if logs else ""

    def find(self, window, predicate):
        return next((item for item in self.desktop.tree(window) if predicate(item)), None)

    def accessibility(self):
        items = until(lambda: (tree := self.desktop.tree(self.main)) and len(tree) > 10 and tree, "an accessibility tree", 30)
        if "native semantics are unavailable" in self.log():
            raise AssertionError("the application reported that its accessibility bridge did not start")
        named = sum(1 for item in items if item["name"])
        return f"{len(items)} elements, {named} named; {self.window_identity(self.main)}"

    def window_identity(self, window):
        """A screen reader hears the window's own name, and finds it where it is."""
        title = next(name for handle, name, _ in self.desktop.windows() if handle == window)
        tree = self.desktop.tree(window)
        if not tree or tree[0]["name"] != title:
            raise AssertionError(f"the window {title!r} is announced as {tree and tree[0]['name']!r}")
        if SYSTEM == "linux":
            wrong = [item for item in tree if item["box"][2] > 0 and any(abs(a - b) > 1 for a, b in zip(item["box"], item["screen"]))]
            if wrong:
                raise AssertionError(f"{len(wrong)} elements are reported at the wrong place on the screen, such as {wrong[0]}")
        return f"announced as {title!r}"

    def libraries(self):
        loaded = [pathlib.Path(path) for path in self.desktop.libraries()]
        wrong, seen = [], set()
        for path in loaded:
            if expected := self.bundled.get(path.name.lower()):
                seen.add(path.name.lower())
                if path.resolve() != expected.resolve():
                    wrong.append(str(path))
        if wrong:
            raise AssertionError(f"loaded from outside the package: {wrong}")
        if missing := set(self.bundled) - seen:
            raise AssertionError(f"in the package but never loaded: {sorted(missing)}")
        system = {"windows": (os.environ.get("SystemRoot", "C:\\Windows").lower(),), "darwin": ("/usr/lib/", "/system/"),
                  "linux": ("/usr/lib", "/lib")}[SYSTEM]
        foreign = [str(path) for path in loaded if self.home not in path.resolve().parents and not str(path).lower().startswith(system)]
        return f"{len(seen)} from the package" + (f"; also {foreign}" if foreign else ", the rest from the system")

    def type(self, text):
        self.desktop.text(text)
        time.sleep(0.5)

    def save(self, path, expected):
        self.desktop.chord(MODIFIER + "+s")
        until(lambda: path.read_text(encoding="utf-8") == expected, f"{path.name} saved as {expected!r}")

    def edit(self):
        self.desktop.chord(MODIFIER + "+p")
        time.sleep(1)
        if not self.find(self.main, lambda item: item["focused"]):
            raise AssertionError("Quick Open did not take the focus")
        self.type("notes")
        self.desktop.chord("enter")
        until(lambda: self.find(self.main, lambda item: "first line" in item["value"]), "the document in the accessibility tree")
        self.desktop.chord(MODIFIER + "+a")
        self.type("typed in the package")
        until(lambda: self.find(self.main, lambda item: "typed in the package" in item["value"]), "the typed text in the accessibility tree")
        self.save(self.workspace / "notes.txt", "typed in the package")
        self.picture("editing")

    def file_dialog(self):
        before = {window for window, _, _ in self.desktop.windows()}
        target = self.copy = self.workspace / "copy.txt"
        self.desktop.chord(MODIFIER + "+shift+s")
        dialog = until(lambda: next((w for w in self.desktop.windows() if w[0] not in before), None), "the system's Save dialog", 30)
        time.sleep(1.5)
        self.picture("file-dialog")
        self.desktop.answer_save_dialog(target)
        until(lambda: target.exists() and target.read_text(encoding="utf-8") == "typed in the package", "the file named in the dialog", 30)
        return f"saved through {dialog[1]!r}"

    def unsaved_dialog(self):
        self.desktop.focus(self.main)
        # No click: Save As must leave the keyboard in the document.
        self.type(" unsaved")
        until(lambda: self.find(self.main, lambda item: "package unsaved" in item["value"]), "the new text in the accessibility tree")
        self.desktop.close(self.main)
        cancel = until(lambda: self.find(self.main, lambda item: item["name"] == "Cancel"), "the question about unsaved text")
        self.picture("unsaved-dialog")
        x, y, width, height = cancel["box"]
        self.click(x + width / 2, y + height / 2)
        until(lambda: not self.find(self.main, lambda item: item["name"] == "Cancel"), "the question closing")
        if self.process.poll() is not None:
            raise AssertionError("Cancel closed the application")
        self.desktop.chord(MODIFIER + "+s")
        until(lambda: "unsaved" in (self.copy).read_text(encoding="utf-8"), "saving after Cancel")

    def click(self, x, y):
        self.desktop.pointer(x, y)
        time.sleep(0.2)
        self.desktop.pointer(x, y, "down")
        time.sleep(0.1)
        self.desktop.pointer(x, y, "up")
        time.sleep(0.3)

    def detach_tab(self):
        tab = until(lambda: self.find(self.main, lambda item: ("tab" in item["role"].lower() or item["role"] == "AXRadioButton") and "copy.txt" in item["name"] and item["box"][2] > 0),
                    "the document's tab")
        x, y, width, height = tab["box"]
        area = next(shape for window, _, shape in self.desktop.windows() if window == self.main)
        start = (x + width / 3, y + height / 2)
        end = (start[0] + 40, area[1] + area[3] + 40)
        before = {window for window, _, _ in self.desktop.windows()}
        self.desktop.drag(start, end)
        moved = next(shape for window, _, shape in self.desktop.windows() if window == self.main)[:2] != area[:2]
        if moved:
            raise AssertionError("dragging the tab moved the whole window")
        return until(lambda: next((w for w in self.desktop.windows() if w[0] not in before), None), "a second window", 30)[0]

    def second_window(self):
        second = self.detach_tab()
        time.sleep(1.5)
        editor = until(lambda: self.find(second, lambda item: "unsaved" in item["value"]), "the document in the second window's accessibility tree", 30)
        self.picture("two-windows")
        self.desktop.focus(second)
        x, y, width, height = editor["box"]
        self.click(x + width / 2, y + min(height / 2, 12))
        self.desktop.chord("end")
        self.type(", then in a second window")
        text = "typed in the package unsaved, then in a second window"
        self.save(self.copy, text)
        # Each of these must act on this window's document.
        for keys, expected in (("a+x", ""), ("v+v", text + text), ("z", text), ("a+c", text), ("v+v", text + text), ("z+z", text)):
            for key in keys.split("+"):
                self.desktop.chord(MODIFIER + "+" + key)
                time.sleep(0.4)
            self.save(self.copy, expected)
        identity = self.window_identity(second)
        self.desktop.close(second)
        until(lambda: len(self.desktop.windows()) == 1, "the second window closing")
        if self.process.poll() is not None:
            raise AssertionError("closing the second window ended the application")
        until(lambda: len(self.desktop.tree(self.main)) > 10, "the first window's accessibility tree afterwards")
        # The document is back in its tab with the keyboard, without a click, and the
        # first window takes the very next press.
        time.sleep(1)
        self.desktop.chord("end")
        self.type(" and back")
        self.save(self.copy, text + " and back")
        self.desktop.close(self.detach_tab())
        until(lambda: len(self.desktop.windows()) == 1, "the second window closing again")
        return identity

    def quit(self):
        self.desktop.focus(self.main)
        self.desktop.close(self.main)
        code = self.process.wait(timeout=30)
        log = self.log()
        if code != 0 or "session.clean_exit" not in log:
            raise AssertionError(f"exit code {code}, clean exit logged: {'session.clean_exit' in log}")
        faults = [line for line in log.splitlines() if "FATAL" in line or "uncaptured device error" in line]
        if faults:
            raise AssertionError(f"the log has {faults[:3]}")

    def everything(self):
        try:
            if not (self.step("unpack outside the checkout", self.unpack) and self.step("libraries and notices", self.contents)):
                return
            self.step("machine", self.machine)
            if not self.step("launch", self.launch):
                return
            ready = self.step("accessibility", self.accessibility)
            self.step("libraries in use", self.libraries)
            if ready and self.step("edit and save", self.edit):
                self.step("system file dialog", self.file_dialog) and self.step("unsaved text dialog", self.unsaved_dialog) \
                    and self.step("second window", self.second_window)
            self.step("quit", self.quit)
        finally:
            if self.process and self.process.poll() is None:
                self.process.kill()
                self.process.wait()
            if self.process:
                (self.out / "session.log").write_text(self.log(), encoding="utf-8")
            shutil.rmtree(getattr(self, "home", self.out / "none"), ignore_errors=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("package", type=pathlib.Path, help="directory that `alicorn-dev package` wrote")
    parser.add_argument("--out", type=pathlib.Path, required=True, help="new directory for the report and pictures")
    arguments = parser.parse_args()
    arguments.out.mkdir(parents=True, exist_ok=True)
    check = Check(arguments.package.resolve(), arguments.out.resolve())
    check.everything()
    expected = 11
    passed = len(check.results) == expected and all(result["passed"] for result in check.results)
    (arguments.out / "report.json").write_text(json.dumps({"system": SYSTEM, "passed": passed, "checks": check.results}, indent=2), encoding="utf-8")
    print(f"{'passed' if passed else 'FAILED'}: {sum(result['passed'] for result in check.results)} of {expected} checks")
    sys.exit(not passed)


if __name__ == "__main__":
    main()
