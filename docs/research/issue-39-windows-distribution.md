# Scratchpad #39 — Windows distribution decision

**Status:** research and decision record; no packaging behavior changed
**Observed:** 2026-12-29
**Scope:** compare the existing portable ZIP, a per-user installer, a self-extracting launcher, and a genuine single-runtime EXE. Caliber and the production package path remain unchanged.

## Decision

Keep the audited portable ZIP as the supported baseline and fallback. Proceed with one small, optional **per-user installer prototype** over the already-audited package tree. Do not adopt an extracting launcher: it adds runtime extraction, cache, integrity, cleanup, and antivirus behavior without a demonstrated need beyond the installer's one-download experience. Keep a genuine single-runtime executable as a research goal only; the current architecture has several separate native runtime boundaries, and the existing static-SDL result does not remove them.

This is a decision about what to test next, not a release-format change. The installer should carry the same files and manifest as the audited package. It must not rebuild or replace any backend, alter Caliber, or weaken the dependency audit.

## Evidence inspected

The most recent retained shared-SDL Windows package artifact is from the package workflow for Scratchpad commit [`2f843bc`](https://github.com/samanshaiza004/scratchpad/commit/2f843bc3d8a534ca6911816e071fd6ed78a00132), run [52482795361](https://github.com/samanshaiza004/scratchpad/actions/runs/52482795361). Its Windows package build and Windows package-use jobs passed. The overall run is marked failed because the macOS package-use job was cancelled; this does not change the Windows job results.

The artifact manifest identifies Scratchpad `2f843bc`, Alicorn `890d5774a38fa1b498c39c81facf4fbcda668a7c`, Caliber `197cd964cc7265bc60df599a6b8562eac7c75f3a`, SDL 3.4.22 shared, and WebGPU `29.0.1.1` shared. It reports passing native dependency audit, relocated archive launch, and notices checks. The current worktree's newer Alicorn pin (`7e9e07c`) is not represented by this artifact, so these figures are a measured baseline for the available package, not a claim about a rebuilt package at the new pin.

The downloaded Windows ZIP and its manifest report:

| Measurement | Observed |
| --- | ---: |
| ZIP size | 14,339,976 bytes (13.68 MiB) |
| SHA-256 | `a905619104bca452f0648253d9e56b23a2794cb169a0bf2019d5791181e86c67` |
| Expanded file bytes | 41,882,326 bytes (39.94 MiB) |
| ZIP entries | 60, including directories and duplicated top-level/resource notices |
| `Scratchpad.exe` | 12,527,104 bytes |
| `SDL3.dll` | 2,876,416 bytes |
| `scratchpad_backend.dll` | 13,928,448 bytes |
| `caliber_ffi.dll` | 164,352 bytes |
| `wgpu_native.dll` | 9,117,696 bytes |
| `vcruntime140.dll` | 176,488 bytes |

The DLL entries above are private package dependencies. Windows system DLL imports are expected and are not counted as private payload. The archive also includes resources, build/dependency manifests, and license notices. The values were read from the workflow artifact and ZIP directory; they are not estimates.

There is a second useful, but **not directly comparable**, data point. The opt-in static-SDL package from [run 52184113671](https://github.com/samanshaiza004/scratchpad/actions/runs/52184113671) was built from Scratchpad `6562fb6` and Alicorn `99980592`. Its ZIP is 14,295,151 bytes, with 41,767,997 expanded file bytes. It has no `SDL3.dll`, but still contains `scratchpad_backend.dll`, `caliber_ffi.dll`, `wgpu_native.dll`, and `vcruntime140.dll`. The source revision and SDL version differ from the shared package above, so the size delta is not an SDL-only comparison. The result establishes that static SDL removes one sidecar; it does not establish a single-runtime executable.

The previous published v0.2.0 shared-SDL Windows ZIP was 21,109,488 bytes, with 38,214,455 expanded bytes. That package predates WebGPU packaging and is historical context, not the current size baseline. The package architecture and consumer workflow are described in [`packaging/README.md`](../../packaging/README.md) and [`docs/validation/webgpu-packages-2026-12-28.md`](../validation/webgpu-packages-2026-12-28.md).

No installer or self-extracting launcher has been built. Startup time, installer build time, cold/warm launch latency, install/upgrade duration, and process working-set peak are not available from the package reports. Do not infer them from build logs or the archive size.

## Comparison

| Format | What the user downloads and runs | Fit with the package architecture | Main costs and risks | Decision |
| --- | --- | --- | --- | --- |
| Portable ZIP | The existing ZIP; user extracts it and starts `Scratchpad.exe`. | Directly uses the audited, relocated package and its manifests. No installer state or special launcher is required. | User chooses an extraction location and handles replacement/upgrade. Shortcuts and uninstall are manual. | Keep as baseline and fallback. |
| Per-user installer EXE | One Setup EXE; it installs the same multi-file app under the current user's profile and can create Start-menu shortcuts. | A thin installation layer over the package's `app` tree. Inno Setup supports non-administrative install mode with `PrivilegesRequired=lowest`; the app remains a set of audited files. | Requires an installer definition and upgrade/uninstall tests. The installer is still a bundle of files, and without code signing it may still get Windows reputation prompts. | Prototype next. Adopt only if the lifecycle tests pass and the measured download/install tradeoff is acceptable. |
| Self-extracting launcher | One EXE which expands private files on launch and then starts Scratchpad. | Reuses the same payload but introduces a runtime extraction/cache layer outside the current package model. | Must select a per-user versioned directory, verify contents, publish atomically, handle concurrent launches and locked files, clean old versions, and explain failures. Security software may treat an extracting launcher differently. It still does not become one runtime binary. | No-go for now. Revisit only if users need one-file portable launch without a conventional install. |
| Genuine single-runtime EXE | One PE executable; normal Windows system DLL imports remain possible. No private dependency DLL is extracted at runtime. | Would require a successful final link across the Go bridge, Caliber, Odin/Alicorn, SDL, WebGPU, AccessKit, and resources. | This crosses several independent toolchains and current shared-library seams. A fragile ABI, unsafe callbacks/lifetimes, or an unpacking stub would fail the definition. Size and startup cost are unknown. | Research only; no feasibility claim. |

### Why the installer is the next experiment

The package already has the difficult consumer guarantees: pinned dependency provenance, notices, import/load-path audits, a GUI-subsystem executable, and a relocated launch smoke. An installer can test the missing consumer experience—installation, shortcuts, upgrade, and uninstall—without changing how the app is linked or loaded. Inno Setup's per-user mode is explicitly non-elevating when configured with `PrivilegesRequired=lowest`; it must be tested under a standard account, not assumed safe from the directive alone. See [Inno Setup's `PrivilegesRequired` documentation](https://jrsoftware.org/inno-setup/documentation/topic_setup_privilegesrequired.htm).

The installer is not a substitute for signing. The current Windows package is unsigned, and the distribution proposal does not claim to remove SmartScreen or antivirus warnings.

## Static-link boundary

The current build creates the Go backend as a C-shared library; the Odin frontend loads it at runtime. Caliber's crate declares `staticlib` as an output type, but its consumption by the Windows final linker has not been proven here. Alicorn's static native-link recipe can provide static SDL and AccessKit inputs; Scratchpad's static-SDL package verifies those inputs but leaves the Go backend, Caliber FFI, and WebGPU as DLLs. The WebGPU package is currently shared because the static library and AccessKit both define `rust_eh_personality` ([renderer notes](../frontends/alicorn/WEBGPU-RENDERER.md)).

A genuine single-runtime experiment therefore needs a sequence of small proofs:

1. Build a tiny foreign caller against Caliber's Windows `staticlib`; record the target triple, CRT, linker, required native libraries, and `dumpbin /DEPENDENTS` output.
2. Probe the existing Go bridge as `c-archive` with the exact exported calls and ABI. Exercise Go runtime initialization, callbacks, stop/restart, threads, and error/panic behavior from a foreign executable.
3. Resolve WebGPU's static-link conflict with AccessKit in an isolated probe. Do not mask duplicate symbols or change runtime ownership as a packaging workaround.
4. Only after all three pass, attempt the full link and inspect both normal and delayed imports. Any private DLL remaining at load time or extracted at runtime means the result is not a genuine single-runtime executable.

These probes do not authorize changes to Caliber or Alicorn in this deliverable. A concrete defect in either dependency should become a separate proposal to its owning project.

## Falsifiable next experiment: per-user installer

Run this on Windows x64 from the Scratchpad checkout after the updated Alicorn pin has been rebuilt. The first two commands are existing entry points and establish the baseline:

```powershell
.\tools\alicorn.ps1 package --version 0.3.0 --out out\packages\issue39-windows
python .\tools\verify_package.py out\packages\issue39-windows --out out\issue39-package-check
```

Then create one minimal, reviewable Inno Setup definition that takes `out\packages\issue39-windows\app` as input and installs its contents under `{localappdata}\Programs\Scratchpad`. The definition should preserve package manifests and notices, create a Start-menu shortcut, avoid writing application data into the install directory, and set `PrivilegesRequired=lowest`. Example compiler invocation for that follow-up prototype (the `.iss` file does not exist yet):

```powershell
$Iscc = Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'
$Package = (Resolve-Path '.\out\packages\issue39-windows').Path
& $Iscc "/DAppSource=$Package\app" '/DAppVersion=0.3.0' `
  "/O$Package\installer" '.\packaging\windows\Scratchpad.iss'
if ($LASTEXITCODE -ne 0) { throw "ISCC failed: $LASTEXITCODE" }
```

Use a clean standard Windows account, an empty profile, the system `PATH`, and a checkout-independent working directory. Install from a source path containing spaces. Check that Setup does not request elevation, starts no console, creates the expected shortcut, and that each installed file's SHA-256 matches the corresponding audited input. Exercise edit/save, Markdown rendering, theme switching, session restoration, keyboard/IME, and the UI Automation tree. Upgrade from the previous prototype version, then uninstall and confirm app files and shortcuts are removed while user documents and preferences remain.

Record these values for the ZIP baseline and installer separately:

- download bytes and installed/extracted bytes;
- package/installer build time and clean install/upgrade/uninstall duration;
- ten cold and ten warm launches, with median and p95 from process start to an accessible visible main window;
- process working-set peak during launch and an ordinary editing session;
- private loaded-module paths, checked against the install directory and Windows system directories;
- exact artifact hashes, install path (including spaces), elevation prompts, and each behavior check's pass/fail result.

**Pass/fail rule:** the installer prototype passes only if a clean install and a version upgrade both work without elevation on the tested standard account, the application launches successfully 10/10 times, all installed payload hashes match the audited package, all listed editing/accessibility scenarios pass, and uninstall preserves user data. If any condition fails, keep the ZIP as the sole supported format and record the failure. If they all pass, compare the measured download and lifecycle costs before deciding whether to publish both formats. Do not infer a size or launch win in advance.

## Reproduction and source records

- Current shared package command: `tools/alicorn.ps1 package --version 0.3.0 --out out\packages\issue39-windows`.
- Existing relocated-package consumer checks: `tools/verify_package.py` and the Windows `use-package` job in [run 52482795361](https://github.com/samanshaiza004/scratchpad/actions/runs/52482795361).
- Static-SDL package artifact and manifest: [run 52184113671](https://github.com/samanshaiza004/scratchpad/actions/runs/52184113671).
- Current package implementation: [`cmd/alicorn-dev/package.go`](../../cmd/alicorn-dev/package.go), [`cmd/alicorn-dev/main.go`](../../cmd/alicorn-dev/main.go), and [`cmd/alicorn-dev/native_link_recipe.go`](../../cmd/alicorn-dev/native_link_recipe.go).
- Original scope and acceptance requirements: [Scratchpad issue #39](https://github.com/samanshaiza004/scratchpad/issues/39).
