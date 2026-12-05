# platform/host/macos

The macOS host backend (design doc, Phase 4): `openHost` in [host.zig](host.zig) returns a
`platform.HostBackend`.

| Object | macOS API | Notes |
| --- | --- | --- |
| `Capture` | ScreenCaptureKit (`SCStream` on a display or one window) | NV12 by default; `Image.gpu` is a `CVPixelBufferRef` |
| `Encoder` | VideoToolbox | low-latency encoder with LTR by default (S7b, S8) |
| `AudioSource` | ScreenCaptureKit system audio | 48 kHz f32, this process excluded |
| `InputInjector` | CGEvent | HID usages to virtual key codes in [keymap.zig](keymap.zig) |
| `Clock` | `mach_absolute_time` | microseconds |

## Binding approach

The framework code is Objective-C (ARC) in small `.m` files compiled by `zig build`.
Zig sees only [mh.h](mh.h), a plain C ABI with no framework headers, translated with
`addTranslateC`. Core Foundation objects cross as `void *`. This mirrors the Windows
backends (C files behind `msw.h`).

- `common.m`: clock, per-thread error messages, TCC checks, displays, pixel buffers.
- `capture.m`: ScreenCaptureKit video.
- `audio.m`: ScreenCaptureKit audio.
- `encode.m`: VideoToolbox encoder, plus a small decoder the tests use to check output.
- `input.m`: CGEvent injection.

## Capture

`SCStream` hands frames to a serial queue; the handler keeps only the newest complete
frame in a one-slot mailbox, and `acquire` takes it, waiting up to the caller's timeout.
A consumer that falls behind never sees a backlog: the older frame is released at once
(counted as `replaced`), so SCK's surface pool never runs dry.

Timestamps: `captured_us` is `SCStreamFrameInfoDisplayTime` (the vsync the frame belongs
to), on the bundle clock, but never later than when the frame arrived. S7 saw display
times a few ms *after* delivery; clamping keeps capture-to-encode latency non-negative.
Late frames are tolerated: a frame that arrives more than two frame intervals after its
display time is still delivered (it is the newest picture) and counted as `late`; a frame
whose display time is not after the previous one's is dropped as `stale`. Idle frames (no
change on screen) are not delivered, so `acquire` returns null and the app repeats with
`repeatLast`. If the stream stops (display reconfigured, sleep), `acquire` restarts it once
and returns null. `Capture.stats()` has the counters.

## Encoder

Created by probing VideoToolbox in this order, taking the first that works:

1. Low-latency (`EnableLowLatencyRateControl`) on hardware, with `EnableLTR`,
   `RealTime=true` and `ExpectedFrameRate=1000`. This is the S7b default: ~8.6 ms p99 HEVC
   at 1080p60 on an M3 Max, with LTR refresh recovering every loss without an IDR.
2. Low-latency, any encoder (software allowed).
3. The regular encoder, `RealTime=false` (S7: faster, but no LTR, so recovery is IDR).
4. The regular encoder in software.

In a VM (`kern.hv_vmm_present`, like the macos-15 CI runner) `auto` tries the regular
encoder first: there it is the paravirtualized hardware encoder, while the low-latency one
runs in software and drops most frames. `UsingHardwareAcceleratedVideoEncoder` can't make
that call, because the low-latency encoder reports "no" on real Apple silicon too (S7b),
where it runs on the hardware encoder.

`EncoderOptions.mode` pins one path and `require_hardware` refuses software. All paths
use no frame reordering, no periodic keyframes, and `PrioritizeEncodingSpeedOverQuality`.
VideoToolbox emits length-prefixed NAL units; the backend converts to Annex B and puts the
parameter sets in front of every keyframe. One slice per frame (VideoToolbox has no slice
count). A frame the low-latency rate control drops (S7b finding 6) comes back as null,
unless it can be coded again coarser (below).

Big changes: the low-latency rate control judges a frame after coding it, and a whole new
picture (a window switch, a page of dense text) can come out at several hundred KB. It
then drops that picture and every repeat of it until its budget has room, which froze the
screen for 100 to 550 ms per window switch at 10 Mbit/s and 2218x1440 (the mac harness on
an M3 Max, macOS 15.8; real Cmd-Tab between two dense windows: up to ~700 ms). So where
the session takes `BaseFrameQP`, a dropped frame is coded again at once at a coarse QP
(`coarse_qp`, adapted so the frame is about 100 ms of the bitrate) and goes out; the rate
control's next frames and idle refinement sharpen it. Not for a frame asking for a
keyframe, nor before the first frame out, nor (with LTR) before the client acked an LTR,
where the encoder fails the re-code. A byte allowance (half the bitrate, up to half a
second of it) bounds the overshoot under sustained motion, where drops are the rate
control doing its job. `mh_enc_output.coarse` marks such a frame and
`mh_enc_info.coarse_frames` counts them.

LTR: each output frame's `RequireLTRAcknowledgementToken` is `EncodedFrame.ltr_token`;
`EncodeParams.acked_ltr_tokens` go in as `AcknowledgedLTRTokens`; `Force.ltr_refresh` is
`ForceLTRRefresh` (an IDR when LTR is off).

Idle refinement (`EncodeParams.refine_qp`, core/still): each session is probed for a
per-frame QP (`mh_enc_info.refine`, logged as `refine` when the encoder is picked). Where
the session reports `SupportsBaseFrameQP` (low-latency sessions on recent macOS) the
refine frame carries `BaseFrameQP`; else, where the session takes `MaxAllowedFrameQP`
(macOS 12+), that is set to the refine QP for the frame and lifted after it. The keys are
looked up at run time, so an SDK or macOS without them builds and reports `caps.refine`
off, as before. VideoToolbox picks its own long-term references, so `force_ltr` (make the
last refine step an LTR) has no equivalent; a loss after refinement refreshes against the
last acked LTR as usual. `zig build test-mac` checks that a refined repeat of a still
frame is coded much larger than a plain one, without a keyframe.

### Rate ladder hooks

`EncodeParams.bitrate_bps` sets `AverageBitRate` before the frame: no keyframe (S8).
`Encoder.configure` keeps the session when only bitrate or frame rate change and makes a
new one for a new codec, size or LTR setting (the next frame is a keyframe). Frames of
another size than configured are scaled to it with a `VTPixelTransferSession`, so a ladder
step needs nothing but `configure`. `Host.applyRung(rung)` (from
`HostSession.takeReconfigure`) also resizes the capture stream so SCK does the scaling.

## Input

Keys are posted by virtual key code (layout-independent, like HID usages); modifier keys
go out as `kCGEventFlagsChanged` and every event carries the held modifiers. Held buttons
turn motion into drags; repeated clicks in place within the double-click interval count up.
Relative motion sets the delta fields games read and moves the cursor, clamped to the
displays. Absolute positions map 0..65535 onto the captured display (`Options.display`
until capture starts).

**Option-Tab is Cmd-Tab** (`keymap.AppSwitch`). iPadOS keeps Cmd-Tab and Shift-Cmd-Tab
from a hardware keyboard, and macOS keeps them from the Mac client's window, so the host
takes Option-Tab instead: the first Tab with only Option (and Shift) held lets Option go
and holds Command, more Tabs (Shift-Tab backwards) walk the app switcher, and letting go of
Option lets Command go and picks the app. Linux and Windows hosts leave Alt-Tab alone,
since it is their switcher already. A Mac host never sees a real Option-Tab.

## Windows

`listWindows` lists the normal (layer 0) on-screen windows of other apps that
ScreenCaptureKit can capture (Screen Recording needed): ids are CGWindowIDs, what
`CaptureConfig.window` takes; frames are points in the global display space. With a
window, the stream's filter is `initWithDesktopIndependentWindow:`, so the window is
captured wherever it is and whatever covers it. With no size hint the frame size is the
window's pixels (its frame times the backing scale of the display under it), and
`acquire` checks the window's size about four times a second and updates the stream when
it was resized; the app then sees frames of the new size. Absolute moves land on the
window's frame where it is at that moment (`mh_input_set_window`). With
`CaptureConfig.focus_window` (the app sets it when a session starts), `start` brings the
window forward (`mh_window_focus`): its app frontmost and the window raised and made main
through Accessibility, or the app activated with AppKit when Accessibility is not granted.
The same check, at any size, sees the window close: once the window server no longer
lists it, `acquire` stops the stream and returns `error.Closed` (also when the stream
stopped first), and the app ends the session with a `source_closed` bye.

## Displays

`Capture.displays` (and `listDisplays`, which needs no bundle or permission) lists the
active displays in `CGGetActiveDisplayList` order, main display first: ids are indexes in
that order, what `CaptureConfig.display` takes. Sizes are the mode's pixels, positions
are points in the global display space, names are NSScreen's `localizedName`, and the
refresh rate is the mode's (NSScreen's maximum for built-in panels, whose mode says 0).
## Gamepads

Gamepads are dropped. A virtual HID gamepad (`IOHIDUserDevice` or Core HID's
`HIDVirtualDevice`) needs the `com.apple.developer.hid.virtual.device` entitlement, which
Apple grants on request to a paid developer account and which has no development
variant, so nothing without it can create one or test it. Apple also says the
GameController framework ignores virtual HID devices, so games that read pads through
GCController would not see one even then; SDL and IOKit HID readers might. This waits on
Apple granting the entitlement.

## Permissions

Capture and audio need Screen Recording; injection needs Accessibility. `openHost` does
not prompt. `screenCaptureAllowed()` and `postEventAllowed()` check without prompting;
without the permission capture fails to start (logged with what to grant) and the system
drops injected events.

## Build steps

- `zig build test-mac` (macOS): compiles the `.m` files and runs [test.zig](test.zig).
  The VideoToolbox tests run anywhere; capture, audio and input skip without permission.
  `TELECONS_REQUIRE=capture,audio,input,hardware,ltr` turns those skips into failures.
- `zig build check-mac` (any host): type-checks the Zig side for aarch64 and x86_64 macOS.
- `zig build build-test-mac`: installs the test binary to `zig-out/mac-test/` (CI runs it
  directly to keep every test's report in the log).

CI (`.github/workflows/macos.yml`) runs the tests on macos-15 and writes which
VideoToolbox encoders the runner has to the job summary.
