# WebGPU renderer

Scratchpad draws with Alicorn's WebGPU renderer and nothing else.
[`app_host.odin`](../../../frontends/alicorn/app_host.odin) passes the
application's callbacks to `alicorn:ui/webgpu.run`. SDL3 still opens windows and
handles input, menus and dialogs.

There is no fallback, so a WebGPU problem cannot hide behind another renderer. If
no adapter or device is available, the application writes the reason to its log
(`Scratchpad/logs` in the configuration directory) and stops. Nothing is shown on
screen yet. SDL_GPU was removed after `0ab87ed`; Alicorn keeps it as its
reference renderer.

## Graphics API

wgpu picks the adapter and API: Metal on macOS, Vulkan on Linux, and Vulkan or
D3D12 on Windows. On Windows the choice can be made at launch:

```powershell
.\out\alicorn\scratchpad-alicorn.exe --backend=d3d12
```

```powershell
.\tools\alicorn.ps1 smoke --backend=vulkan
```

`diagnostics.json`, written by `--diagnostics`, names the API and adapter in use.

## Native library

Every build defines `WGPU_SHARED=true` and carries the shared `wgpu-native`
library beside the executable. The static one cannot be linked: it and AccessKit
both define `rust_eh_personality`. `cmd/alicorn-dev` copies the library from the
Odin installation. Odin ships it for Windows; on macOS and Linux Alicorn's
`tools/setup_macos_wgpu_native.sh` and `tools/setup_linux_wgpu_native.sh` install
it. `cmd/alicorn-dev` has no entry for Intel Macs.

`package` carries this library with its two licences and the notices of the Rust
crates inside it. See the [packaging guide](../../../packaging/README.md).

## Compared with SDL_GPU

Measured on 2026-12-22, before SDL_GPU was removed, with
`tools/measure_frontend.py`: release build of `0ab87ed`, Windows 10, RTX 2080
SUPER, a 1216x799 window and a 20,000-line Go file. Each cell is the median and,
in brackets, the range.

| | SDL_GPU (D3D12) | WebGPU, D3D12 | WebGPU, Vulkan | Runs |
| --- | ---: | ---: | ---: | ---: |
| Window visible, ms | 490 (427–748) | 547 (496–711) | 680 (611–1299) | 4 |
| Private memory, file open, MB | 389 (382–401) | 618 (608–625) | 618 (604–618) | 3–4 |
| GPU memory, MB | 76 | 191 | 238 (238–243) | 3–4 |
| CPU per typed character, ms | 69 (69–70) | 67 (65–70) | 64 (60–68) | 2 |
| CPU per Page Down, ms | 16 (15–16) | 16 (16–16) | 18 (17–19) | 2 |
| Idle CPU and GPU | under 1% | under 1% | under 1% | 4 |

- **Memory is the cost of the change:** about 230 MB more private memory, and
  two and a half to three times the GPU memory.
- Launch is slower through Vulkan, which is what wgpu picks on this machine.
- Typing and paging cost about the same, because most of that CPU is Scratchpad's
  own work, not the renderer's.
- The `editing` scene was identical, pixel for pixel.

Only two runs per renderer kept keyboard focus while typing, so read those rows
as "no large difference". The first launch after a restart, an integrated GPU,
mixed display scales, device loss and long sessions were not measured.
`frame_*` in `diagnostics.json` cannot be compared between the two: SDL_GPU
counted the wait for input, and WebGPU does not.

## Known problem: a launch sometimes stalls

On the same machine, a few launches stopped for between 3 and more than 20
seconds while wgpu looked for an adapter or created the device. It happened with
both Vulkan and D3D12, in short episodes while other builds were running, and
once made the smoke check time out. Later, 86 launches in a row took about 0.6
seconds each. The cause is not known. If a launch hangs, the last
`[alicorn-webgpu]` line in the terminal shows which step it reached.

On 2026-12-28 a small program that only creates the instance, adapter and device
started 80 times while the test suite compiled (processor about 40% busy). None
stalled. A whole start took 0.2 s with Vulkan (worst 0.45 s) and 0.4 s with D3D12
(worst 1.4 s), and D3D12 spends most of it looking for an adapter. So a busy
processor alone does not explain the stall, and it is still open.
