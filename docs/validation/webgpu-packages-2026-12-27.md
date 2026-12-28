# WebGPU packages, 2026-12-27

Can someone who never built Scratchpad unpack a release archive and use it?

`tools/verify_package.py` answers that with a finished archive. It unpacks into a
temporary directory whose name has a space and an accented letter, starts the
application with an empty profile, the system's own `PATH` and an unrelated working
directory, and then works it with real key presses and pointer movements. The
"Consumer package candidates" workflow runs it on machines that did not build the
package.

## Results

Packages of `99980592` (Alicorn) and `197cd964` (Caliber), version 0.3.0.

| Check | Windows Server (hosted) | Ubuntu 22.04 container | Ubuntu 26.04 container | macOS 15 arm64 (hosted) |
| --- | --- | --- | --- | --- |
| Unpacks; every library matches the manifest; notices present | pass | pass | pass | pass |
| Starts and draws with WebGPU | pass | pass | pass | pass |
| Accessibility tree, read through the system's interface | UI Automation | AT-SPI | AT-SPI | AX |
| Every bundled library, and no other copy, is loaded from the package | 5 | 4 | 4 | 4 |
| Quick Open, typing, saving | pass | pass | pass | pass |
| The system's Save dialog | pass | pass (zenity) | pass (zenity) | pass |
| The question about unsaved text, and Cancel | pass | pass | pass | pass |
| A tab dragged out into a second window, edited and saved there | pass | pass | pass | **fail** |
| Clean exit | pass | pass | pass | pass |

The Linux containers have no Go, Rust or Odin; they add only a window manager, the
Vulkan loader with Mesa's software driver, the accessibility bus, zenity and X11's
client libraries. The hosted Windows and macOS machines have Go and Rust installed;
the application cannot reach them through `PATH`, and the list of loaded libraries
shows that it did not use them.

On macOS the drag moved the whole window by exactly the distance the pointer
travelled, and no second window opened. The macOS run used the same packages; hosted
Macs were scarce, so it was completed once on macOS 15, and on macOS 26 only as far
as saving.

On Windows the same archive format also passed every check on a desktop PC with an
NVIDIA graphics card.

## What stopped a package from working elsewhere

- **Windows.** `wgpu_native.dll` and `caliber_ffi.dll` import `VCRUNTIME140.dll`,
  which is not part of Windows. The package now carries it. Alicorn's packager had
  not noticed, because it followed imports from the executable and the backend is
  loaded while the application runs; it now reads every bundled library.
- **Linux.** Alicorn's `tools/common.sh` links its examples with a `RUNPATH` to the
  Odin SDK. Scratchpad's build does not use it: the linker recorded plain library
  names and `$ORIGIN` for the executable and the backend. The packager now reads
  these entries from every image and refuses anything that points outside the
  package.

## Attribution

The notices cover the Go modules that the shipped backend contains, the Rust crates
compiled into wgpu-native, AccessKit and Caliber, the Rust standard library, SDL,
fonts, icons, Twemoji, and MinGW's runtime on Windows. A package without a required
notice is not written.

## Limits

- Linux needs glibc 2.34. It was tested under X11, with software Vulkan. Wayland
  and hardware drivers were not tried.
- macOS packages are ad-hoc signed and not notarized. Windows packages are not signed.
- No screen reader was used; the check reads the tree that one would read.
- Checked on hosted machines, not on a person's own clean computer.

## Found on the way, not fixed here

- On macOS, dragging a tab that sits in the title bar moves the window. The input was
  synthetic; a hand on a real Mac should confirm it. Until it is fixed there is no way
  to open a second window there.
- On macOS, the Save panel suggests the workspace folder's name, one level up, because
  Save As passes the folder as the starting location. Cmd+A in the panel selects the
  document's text and not the name.
- After Save As, a tab named "Missing document" stays for the old file and the editor
  loses the keyboard focus, so what is typed next goes nowhere.
- Select All (Ctrl+A) does nothing in a second window.
- On Linux, positions in the accessibility tree are relative to the window, not to
  the screen. Every window's accessible name is "Alicorn" on Windows and Linux.
- The first window is larger than a 1024×768 screen.
