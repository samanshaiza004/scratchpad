# Scratchpad consumer packages

Build a local consumer package from the pinned Alicorn and Caliber revisions:

```powershell
.\tools\alicorn.ps1 package --version 0.3.0
```

```sh
./tools/alicorn.sh package --version 0.3.0
```

The command always builds optimized production artifacts. It defaults to a
platform-specific directory under `out/packages/`; pass `--out` to choose a
different child directory under `out/`. Re-running the same command replaces
only an output directory carrying Scratchpad's package marker. It never
overwrites an unrelated directory.

The Windows x64 artifact is a portable ZIP containing a GUI-subsystem
`Scratchpad.exe` with the Scratchpad ICO embedded as a PE icon resource, the Go
backend, Caliber, SDL3, wgpu-native, the Visual C++ runtime that Caliber and
wgpu-native import, and license files. The Linux x64 artifact is a
`.tar.gz` holding one directory with the program and its libraries side by
side. The macOS arm64 artifact is a
Finder-launchable `Scratchpad.app` in a ZIP, with `Scratchpad.icns` in
`Contents/Resources` and `CFBundleIconFile` set in `Info.plist`. Alicorn's
platform packagers audit native imports/load paths before the ZIP is created.
The command then extracts the ZIP into a temporary unrelated directory and
smokes that copy with a clean working directory.

Each output includes `release-manifest.json` and `SHA256SUMS.txt`. The archive
contains `alicorn-package.json`, `scratchpad-build-manifest.json`, and the
applicable license texts. The manifest records source and dependency revisions,
Go runtime modules, native audit results, and the archive hash.

`tools/verify_package.py` uses a finished package the way a person would. It
unpacks the archive outside the checkout, starts it with an empty profile and
the system's own `PATH`, checks that every bundled library was loaded from the
package, reads the accessibility tree, types and saves, answers the system's
Save dialog and the question about unsaved text, and works in a second window:

```sh
python tools/verify_package.py out/packages/<name> --out out/package-check
```

It uses the real keyboard and pointer, so leave the computer alone for the
minute it takes. The Consumer package candidates workflow runs it on machines
that have the package and none of the tools that built it.

## Platform requirements

- Every platform: Go with cgo, Rust/Cargo, and the Odin compiler used by the
  pinned Alicorn revision.
- Windows: 64-bit Go, MSVC/Windows SDK, and 64-bit MinGW-w64 for cgo.
- macOS: Apple Silicon, Xcode Command Line Tools, CMake, `curl`, and `tar`.
  The package command downloads SDL 3.4.20 from the pinned upstream release,
  verifies its SHA-256, and builds the shared runtime that Alicorn requires.
- Linux: x64, `patchelf`, CMake, Ninja, and the X11, Wayland and D-Bus
  development packages that SDL's build looks for. The exact list is in
  `.github/workflows/package-candidate.yml`. A package needs at least the glibc
  of the machine that built it; the manifest records the version as
  `minimumGlibc`. Build on the oldest distribution you support.

The Linux packager reads what the linker recorded in every image. A library
named by its path on the build machine becomes a plain file name, any search path
other than `$ORIGIN` is dropped, and the package is refused if a path outside it
is left or a library is neither bundled nor part of the base system. With the
hosted build there is nothing to rewrite. A `RUNPATH` to the Odin SDK, which
Alicorn's own `tools/common.sh` adds for its examples, would be caught here.

macOS packaging ad-hoc signs the final app after all dependency path rewriting,
then verifies the signature and the extracted ZIP. Ad-hoc signing is not
Developer ID signing and does not notarize the app. Gatekeeper may still ask
you to approve a test build. Do not disable Gatekeeper to test this package.

In consumer builds, native-host output is captured in the per-user
`startup.log` before SDL initialization so early host failures can be diagnosed
without a console. Scratchpad backend startup errors also appear in the first
window and are written to that log. A missing or corrupted load-time DLL/dylib
can fail before application code runs; the package import/load-path audit is
the check for that case.

These commands build candidate packages only. They do not tag a version,
publish a GitHub Release, notarize, or install the application.

The source icon artwork and wordmarks are in `assets/branding/`. Windows
frontend builds use `assets/branding/Scratchpad.rc` to embed the icon resource;
the Windows build needs Odin's normal resource-compiler toolchain available.
