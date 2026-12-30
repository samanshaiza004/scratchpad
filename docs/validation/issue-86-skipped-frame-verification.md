# Scratchpad #86: skipped-frame correctness verification

## Purpose

Alicorn's `ALICORN_VERIFY_SKIPPED_FRAMES` compile-time option hashes the
renderer-facing retained paint after each published frame. If a later step
would skip presentation while that paint hash changed, Alicorn panics. This
turns missing presentation invalidation into a reproducible correctness
failure during development.

The normal Scratchpad debug build stays unchanged. To enable the check for one
development build, set the environment variable or pass the driver option:

```sh
ALICORN_VERIFY_SKIPPED_FRAMES=true ./tools/alicorn.sh run
./tools/alicorn.sh build --verify-skipped-frames
```

PowerShell:

```powershell
$env:ALICORN_VERIFY_SKIPPED_FRAMES = 'true'
.\tools\alicorn.ps1 run
.\tools\alicorn.ps1 build --verify-skipped-frames
```

The driver translates this setting to Odin's
`-define:ALICORN_VERIFY_SKIPPED_FRAMES=true`. It is compile-time behavior, so
passing only an environment variable to the finished executable does not turn
verification on. The driver rejects verified release and package builds.
Release artifacts and timing baselines therefore keep the content-hash work
out of their measured and shipped code paths.

## Correctness path

On native Windows or macOS, run:

```sh
./tools/alicorn.sh smoke --verify-presentation
```

PowerShell uses the same smoke option:

```powershell
.\tools\alicorn.ps1 smoke --verify-presentation
```

The command prints the debug build mode, profile mode, effective compile-time
define, and each titlebar mode. Its runtime-only fixture reports that it does
not use a user profile; the native application runs use isolated temporary
profiles.
It then:

1. Runs Alicorn's focused runtime presentation and lifecycle tests with
   verification enabled. This temporary test package retains
   `runtime/presentation_need_test.odin` and excludes unrelated runtime test
   files that print timing baselines. Its synthetic host steps cover first
   presentation, unchanged
   descriptions and worker wakes, semantics-only changes, paint and interaction
   changes, retained motion, caret phases, GPU-surface payloads, hidden/restored
   surfaces, resize, DPI scale, content inset, image-resource changes, and
   appearance updates.
2. Builds and runs a deliberate fault fixture. The fixture directly changes
   renderer-visible paint while omitting Alicorn's display-dirty notification.
   The command succeeds only when the verified runtime fails with the expected
   “skipped a frame whose content had changed” panic. The probe is extracted
   into a temporary directory from the selected Alicorn commit; it does not
   edit the dependency checkout.
3. Builds Scratchpad twice in debug mode, with custom titlebar enabled and
   disabled, and launches each against generated documents and isolated,
   temporary profiles. The native lifecycle/recovery smoke checks the actual
   application startup, worker wake, save/restore, and orderly shutdown paths.
   It hashes the user's real Scratchpad profile before and after and fails if
   the validation run changed it.

The native Windows and macOS workflow also runs the complete Scratchpad
frontend TestUI suite with `--verify-skipped-frames`. This includes
`test_floating_document_and_main_window_stay_current` and
`test_editing_shortcuts_work_in_the_second_window`, which describe and step a
secondary TestUI window while the Alicorn verifier is compiled in. These tests
exercise the application's secondary-window runtime path under TestUI; they do
not establish native multi-window platform behavior.

## Secondary-window acceptance gap

The native smoke command itself does not open a second native window. Its two
generated documents exercise session state and are not evidence of a second
window. The full frontend TestUI workflow covers a secondary logical window,
but TestUI does not establish native multi-window platform behavior. A
deterministic secondary native-window case remains an acceptance item.

The native frontend workflow runs this command on its Windows and macOS jobs.
The command requires one of those desktop hosts because it launches the actual
native frontend. Headless CI can still run the regular `test` command, with
`--verify-skipped-frames` when the full frontend test suite should also use the
diagnostic.

## Validation record

The current candidate pins Alicorn `a5dfcc0ca1ec740ab248d8b9a76ae1ee49e70bd3`.
On the local macOS host, `./tools/alicorn.sh test --verify-skipped-frames`
passed the Go and bridge checks plus all 335 frontend tests in both titlebar
configurations. The native smoke's focused Alicorn runtime tests and deliberate
missed-invalidation probe passed. Its Scratchpad launch could not present a
frame because macOS reported the new window hidden (`Hidden=61`); therefore the
custom/native-titlebar application lifecycle portion is not locally validated.
Hosted Windows, macOS, and Linux acceptance remains pending for the pushed
candidate.

## Hash limitations

This is an invalidation diagnostic, not a pixel-comparison oracle. The hash
covers serialized retained paint commands and selected resolved data used by
those commands. In the current implementation, text includes its shaped run
and glyph records, geometry includes its payload revision, and semantic surface
paint includes its resolved material and effect-layer data. Images include
their command and resolved dimensions, not a hash of every decoded pixel.

The check does not rasterize or compare GPU output. It cannot establish that a
shader, texture upload, native titlebar, platform compositor, color-management
path, or external host overlay produced the expected pixels. A change to
resource content that is not represented by the fields in the hash can escape
the check; a 64-bit hash also has the ordinary theoretical possibility of a
collision. Existing presentation-input tracking (such as image-release and
font generations, viewport, scale, and accessibility appearance) remains
responsible for changes outside retained paint commands. Use native visual
review or a dedicated readback test when the acceptance criterion is pixel
correctness.

The verifier is intentionally slow and runs only on skipped frames in this
development configuration. It is useful for correctness runs, not for frame
timing or performance baselines.
