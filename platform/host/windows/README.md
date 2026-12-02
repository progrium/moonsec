# platform/host/windows

The Windows host backend: `openHost(allocator, options)` in [host.zig](host.zig)
returns a `platform.HostBackend` (see [../../api.zig](../../api.zig)).

| Object | Implementation | File |
| --- | --- | --- |
| `Capture` | Desktop Duplication (`IDXGIOutputDuplication`), copied into our own BGRA texture and released at once | capture.c |
| `Encoder` | NVENC through `nvEncodeAPI64.dll` loaded at run time; Media Foundation's software H.264 MFT as the fallback | enc_nvenc.c, enc_mf.c, enc.c |
| `AudioSource` | WASAPI loopback of the default render endpoint, 48 kHz float, event driven | audio.c |
| `InputInjector` | `SendInput`: keys by scan code from HID usages, buttons, wheel, relative and absolute motion. Gamepads: a virtual wired Xbox 360 pad (or DS4 where that fails) per client pad on ViGEmBus, on a worker thread | input.c, vigem.c |
| `Clock` | `QueryPerformanceCounter` | ../../windows/msw.c |

C code follows [../../windows/README.md](../../windows/README.md): COM in C against Zig's
bundled mingw-w64 headers, and Zig sees only [host_win.h](host_win.h).

## Gamepads

Client pads become virtual wired Xbox 360 pads (045E:028E) through the
[ViGEmBus](https://github.com/nefarius/ViGEmBus) driver, so XInput, DirectInput,
Windows.Gaming.Input and SDL games all see them. Telecons does not ship or
install the driver: users who want gamepads install its signed setup once from the
[ViGEmBus releases](https://github.com/nefarius/ViGEmBus/releases) (Windows 10 and 11,
x64 and ARM64). Sunshine and DS4Windows users usually have it already. The project is
retired upstream but the signed driver still installs and works.

[vigem.c](vigem.c) speaks the bus's IOCTL protocol directly (the Xbox 360 and DS4 subsets
of ViGEmClient, MIT), so there is no C++ dependency.

The bus is a kernel driver and can stall: when a pad's own driver fails to install, a
request can stay pending for good. So the host never talks to it from the thread that
captures, encodes and sends. A worker thread (`msw_pads`) owns the bus; the injector only
posts each slot's wanted state and logs the events the worker reports back. Every IOCTL
has a deadline (2 s, 15 s for a pad to become ready, 0.5 s for a report); a request that
misses it is cancelled, and a bus that misses one is left alone for the rest of the
session.

The bus is opened on the first pad connect. Without the driver the host logs one warning
with the download link, drops pad input, and tries the bus again on a connect at least
10 s later, so installing it mid-session works. Each pad slot plugs in on its first
snapshot, gets a report only when its state changes, and unplugs when the client pad
disconnects or the host closes.

The first pad is tried as an Xbox 360 pad. If that fails to plug in (Windows Server has
no xusb22 driver, so the pad shows "failed install" in Device Manager) the host tries a
DualShock 4 pad (054C:05C4), a plain HID device that Server can install; whichever works
is used for every later pad. DirectInput, Windows.Gaming.Input, SDL and Steam read a DS4;
XInput-only games do not. If neither type plugs in, or the bus misses a deadline, the
host logs one error line and drops pad input for the rest of the session instead of
retrying. Rumble is not sent back: the client pad protocol has no force feedback yet.

A Windows client on the same machine as the host would see the host's virtual pads
through XInput as ordinary Xbox pads; unlike the Linux host's pads they cannot be told
apart by name.

## Displays

`Capture.displays` (and `listDisplays`, which needs no device) lists the outputs of the
device's adapter that are attached to the desktop. Ids are output indexes, what
`CaptureConfig.display` and `msw_dup_create` take, so index 0 is not always the primary
(`primary` says which is). Sizes and refresh rates are the current mode's
(`EnumDisplaySettingsW`, then the display configuration's exact rate), positions are on
the virtual desktop, and names are the monitor's EDID name from `DisplayConfigGetDeviceInfo`
("Built-in Display" for a laptop panel). Outputs on another adapter, such as the other GPU
of a hybrid laptop, are not listed: this device cannot duplicate them.

## Encoders

- **NVENC** (`.nvenc`): P1 preset with ultra-low-latency tuning, CBR with a one-frame VBV,
  infinite GOP, no B-frames, `repeatSPSPPS`, up to 4 slices. Bitrate changes go through
  `nvEncReconfigureEncoder` without an IDR. Long-term references use "per picture" mode
  with two slots: a frame is marked every 15 frames (and on every IDR and refresh), never
  over the newest acked slot, and `ltr_refresh` references the newest acked one. Its token
  is the frame number. The header is vendored in [third_party/nvenc](../../../third_party/nvenc)
  (SDK 12.0, driver 522.25 or newer). The session, settings and long-term references are
  [platform/nvenc](../../nvenc/README.md), shared with the Linux host; enc_nvenc.c adds the
  DLL, the D3D11 device and textures. **Not yet run on an NVIDIA GPU**; S8's NVENC rows
  will check it.
- **Media Foundation software H.264** (`.mf_software`): the sync MFT that `MFTEnumEx`
  finds first, normally the Microsoft H.264 Video Encoder. Low-latency mode, CBR,
  baseline profile, no B-frames, one GOP per hour, `ForceKeyFrame` for IDRs, and
  `MeanBitRate` changed while streaming. No LTR, so `ltr_refresh` becomes an IDR. Frames
  are read back and converted to NV12 (BT.709, limited range) on the CPU. It's the CI path
  and the last fallback, not a fast path.
- `.auto` tries NVENC first, then Media Foundation. AMF and oneVPL come later.

## Running without a GPU (CI)

The windows-2022 runner has no GPU, no display output that DXGI can duplicate (adapter 0
is the Microsoft Basic Render Driver) and no audio endpoint. There, open with
`.driver = .warp, .encoder = .mf_software`: capture's `start` returns `Unsupported`, and
the encoder runs on textures the caller fills (`msw_texture_create` / `msw_texture_fill`).

`zig build test-win` runs [test.zig](test.zig). Tests for missing hardware print `skip`;
`TELECONS_REQUIRE=mf,input` (set in CI) turns the named skips into failures. The names are
`dup`, `mf`, `nvenc`, `audio`, `input` and `vigem`.

## Not done yet

- Rotated outputs (`DXGI_OUTDUPL_DESC.Rotation`) and HDR (`DuplicateOutput1`).
- Cursor: the pointer position and shape are kept (`msw_dup_pointer_shape`), but the
  platform interface has no cursor channel yet.
- Hardware Media Foundation encoders (async MFTs on D3D11 textures), AMF and oneVPL.
- Real timing: capture, encode and SendInput latency need a Windows GPU host (S6).
