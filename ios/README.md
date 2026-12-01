# iOS / iPadOS client (sketch)

A minimal telecons client for iPhone and iPad in one Swift file,
[TeleconsClient.swift](TeleconsClient.swift), on the public C ABI
([include/telecons.h](../include/telecons.h)). Status: **draft, not yet built on a Mac**.
The ABI addition it needs is implemented and tested over the loopback; the Swift side has
not been compiled.

## Shape

```
UIKit app (TeleconsClient.swift)                         libtelecons.a + libiroh_shim.a
---------------------------------                        ------------------------------
ConnectViewController  ticket + PIN, Pair / Connect  ->  telecons_client_pair / _connect
StreamView             AVSampleBufferDisplayLayer
  touches, hover, pan  -> telecons_input (abs move,  ->  telecons_session_send_input
  presses (HID usages)    buttons, scroll, keys)
Gamepads               GCController, GCMouse (lock)  ->  telecons_session_send_input
VideoDecoder           VideoToolbox, synchronous     <-  on_video(access unit), on the
                       -> enqueue on the layer            library's decode thread
Telecons               poll thread -> main queue     <-  telecons_client_poll_event
```

The library already does everything hard: iroh, pairing, the jitter buffer, NACK/FEC,
LTR recovery, rate control, clock sync and telemetry. What an iOS app has to add is
decode, present and input, so that is all this file does.

## The one ABI gap, and the fix: `TELECONS_BACKEND_APP`

Before this change a C ABI client could only use `SYNTHETIC` (test pattern) or `SYSTEM`
(the OS backend opens its own window). iOS has no system client backend, and `on_frame`
only hands out pictures after the backend decoded them. So the app could not get the
bitstream. This branch adds, in a 1.x-compatible way (fields appended, a 1.0-sized config
still accepted):

- `TELECONS_BACKEND_APP` (client only) and `TELECONS_FEATURE_APP_BACKEND`.
- `telecons_client_config.on_video(ctx, const telecons_access_unit *)` and `video_ctx`.
  Called on the decode thread with each reassembled frame, in order: codec, Annex B bytes
  (parameter sets in band on keyframes), keyframe flag, size, format, capture and receive
  times.
- It returns `TELECONS_VIDEO_SHOWN`, `TELECONS_VIDEO_SKIPPED`, or a negative value for a
  failed decode. A failure is the same `CodecFailed` the OS decoders report, so the
  library's freeze and recovery path (refresh from an acked LTR, or an IDR) runs unchanged.
- No OS input on this backend. Input goes through `telecons_session_send_input` as it
  already does.
- Audio with `TELECONS_CLIENT_APP_AUDIO`: the library decodes the host's Opus into a ring,
  and the app pulls 48 kHz stereo float with `telecons_session_read_audio` from its audio
  callback (lock-free; silence where audio is missing). `AudioPlayer` does that from an
  `AVAudioSourceNode` render block, with the audio session on `.playback` (the silent
  switch doesn't mute it) and a 5 ms IO buffer.

`abi/test_loopback.c` (`test_app_backend`) streams the synthetic host to an app-backend
client over the simulated LAN for 3 s. It checks that every frame arrives in order with its
size and codec, and that a frame the app fails to decode is recovered from, with no
freezes and frames still flowing. It also checks that a 1.0-sized config is still taken and
that a host or a missing `on_video` is refused. `zig build test-abi` passes, with the ABI
dump regenerated (the only layout change is the struct growing at its end). `test_app_audio`
pulls the synthetic host's tone 5 ms at a time for 2 s and checks that every period is
full and the tone gets through.

Why not an iOS `SYSTEM` backend instead (porting `platform/client/macos`)? `macc_decode.m`
and `macc_present.m` would mostly port, but the window and input code is AppKit. An app
would also need a way to hand its `CAMetalLayer` or view to the library, which is another
ABI addition, and the result is a lot of Objective-C, not one Swift file. The app backend
is smaller, and other embedders can use it too (Android MediaCodec, a game engine, a
custom renderer). An iOS system backend can still come later for lower present latency
(Metal, `CAMetalDisplayLink`) and the tile layer.

## What the Swift file does

- **Video**: it splits Annex B into NAL units, rebuilds the `CMVideoFormatDescription`
  when the SPS/PPS (and the VPS for HEVC) change, and decodes into NV12 IOSurface
  buffers. `VTDecompressionSessionDecodeFrame` runs without the async flag, so it is
  synchronous. Each picture is then enqueued on an `AVSampleBufferDisplayLayer` with
  `DisplayImmediately` (no timebase, no pacing). It offers H.264 always and HEVC where
  `VTIsHardwareDecodeSupported`. `max_width`/`max_height` are the screen's pixels.
- **Touch** (direct mode): one finger moves the pointer there and holds the left button,
  a two-finger tap is a right click, a two-finger drag scrolls (12 units per point, so 10
  points make a notch), a three-finger tap shows the on-screen keyboard, and a
  three-finger long press leaves the stream.
- **iPad pointer**: hover gives absolute moves, clicks are touches of type
  `.indirectPointer` (secondary button = right), and trackpad scrolling uses the same pan.
  A two-finger drag or trackpad scroll keeps going after the fingers lift and slows down
  at UIScrollView's `.normal` rate, until a touch, a pointer move or another scroll stops
  it. A mouse wheel scrolls by its notches, with no momentum. Cmd-Esc toggles pointer lock (`prefersPointerLocked`); while it is on, `GCMouse`
  deltas go out as relative motion for games.
- **Keyboard**: hardware keys come through `pressesBegan`/`Ended`. `UIKey.keyCode` is
  already a USB HID usage, so it goes out unmapped, modifiers included. The software
  keyboard (`UIKeyInput`) maps characters back to US-layout key presses with Shift.
- **Gamepads**: `GCExtendedGamepad` to the XInput button bits and axes of
  `telecons_input`, for up to 4 pads. They reach the host as gamepads, or, in the library's
  gamepad mouse mode (`telecons_session_set_gamepad_mode`), as mouse and arrow keys: left
  stick moves the pointer, right stick scrolls (left trigger slows both), A / B / X click
  left / right / middle, LB / RB are back / forward. The connect screen's "Gamepad
  controls mouse" switch sets it for the next session. During a session, holding Start
  (Menu) + Back (Options) for half a second switches modes, and so does Cmd-G; a badge at
  the top shows while mouse mode is on, and the switch follows the last choice. The video from a Mac has no cursor in it, so in
  mouse mode the app draws an arrow where the gamepad put the host's pointer
  (`telecons_session_pointer`), and fades it out 1.5 s after the pad goes idle. The app
  turns off iOS's own gestures on Menu, Options and Home (`preferredSystemGestureState`),
  which otherwise hold back those presses (screenshots, recording) so the chord never
  arrives.
- **Lifecycle**: it pairs with a QR ticket, or an address ticket plus PIN, and connects
  with the saved ticket. A background trip suspends the sockets. The session redials for
  up to 60 s on its own ("Reconnect" in spec/c-abi-v1.md), and after that
  `SESSION_ENDED` returns to the connect screen.

## Building it

There is no Xcode project, as in [NineSwift](https://github.com/progrium/NineSwift): a
[Makefile](Makefile) builds the libraries with zig, compiles the Swift file with `swiftc`
against `include/telecons.h`, puts `Telecons.app` together with [Info.plist](Info.plist)
and signs it. You need macOS with Xcode installed (for the iOS SDKs, `simctl` and
`devicectl`), Zig, and the Rust iOS targets, once:

```sh
cd shim && rustup target add aarch64-apple-ios aarch64-apple-ios-sim && cd ..
```

Then, from `ios/`:

```sh
make sim       # simulator build, boots an iPad simulator, installs and launches
make           # just build/iOS-simulator/Telecons.app
make device PROFILE=path/to/Telecons.mobileprovision   # a connected iPhone or iPad
```

`make` first runs `zig build abi-static -Dtarget=aarch64-ios.16.0[-simulator]
-Doptimize=fast --prefix ../zig-out-ios-<platform>`. It builds `libtelecons.a`, and runs
cargo for `libiroh_shim.a`. build.zig finds the SDK with `xcrun` (the device or simulator
one, from the target). `SDK_PATH=...` (zig's `-Dsdk`) picks another. Don't pass
`--sysroot` too: the linker puts it in front of the SDK paths again, and they come out
doubled.

A device build needs an Apple Development signing identity and a development provisioning
profile for the device (developer.apple.com: an App ID, the device, an iOS App Development
profile). The bundle ID and entitlements are read from the profile. `SIGN_ID` and `DEVICE`
override the identity and device it picks.

What it links: `libtelecons.a`, `libopus.a` (Zig doesn't merge it into libtelecons.a),
and `libiroh_shim.a`, plus UIKit, AVFoundation, VideoToolbox, CoreMedia, CoreVideo,
GameController, Security, CoreFoundation, SystemConfiguration, Network, `-lobjc`,
`-liconv` and `-lresolv`. `zig build abi-static` installs the three archives and the
header, and nothing else.

Two of iroh's dependencies don't compile for iOS as published, because `libc` gives some
Apple definitions to macOS only. `shim/Cargo.toml` patches in fixed copies:
- `netdev` 0.46.3 uses `in6_ifreq` ([third_party/netdev/PATCHED.md](../third_party/netdev/PATCHED.md)).
- `netwatch` 0.19.3 uses the routing-socket constants `RTM_*`/`RTAX_*`
  ([third_party/netwatch/PATCHED.md](../third_party/netwatch/PATCHED.md)).

How far this has been checked without a Mac: on Linux, with `zig cc` standing in for
Xcode's clang and Zig's Darwin headers for the SDK, the whole shim compiles for
`aarch64-apple-ios` and `aarch64-apple-ios-sim`. `zig build abi-static` produces all three
archives for both targets. They have no duplicate symbols, and everything they leave
undefined is in libSystem or the frameworks above. Not checked: the final link and the
Swift compile, which need the real SDK.

Info.plist covers the local network prompt (`NSLocalNetworkUsageDescription`), pointer
clicks as touches (`UIApplicationSupportsIndirectInputEvents`), full screen, and no
scene manifest. If iroh's mDNS local discovery is turned on later, the app also needs the
multicast entitlement (`com.apple.developer.networking.multicast`).

## Known gaps and risks

- **Not compiled yet.** Expect a few Swift and C bridging fixes on the first build:
  how the macro constants import (`TELECONS_VIDEO_FAILED` is written as `-1`), and the
  optionality of the function-pointer fields.
- **Audio**: no lip-sync alignment against the video yet, and no handling of audio
  interruptions (a call) beyond a route change restarting the engine.
- **AV1** (A17 Pro and M3 or newer) needs an `av1C` built from the sequence header OBU.
  **10-bit and HDR10** need `x420` output and EDR on the layer.
- **Present timing**: `presented_us` is when the picture was enqueued, not when it reached
  the glass. `AVSampleBufferDisplayLayer.enqueue` is deprecated from iOS 18 in favour of
  its `sampleBufferRenderer`, which works the same way.
- **Network changes** (Wi-Fi to cellular): the shim has `iroh_endpoint_network_change`,
  but the C ABI doesn't expose it. An `NWPathMonitor` hook would want a
  `telecons_client_network_changed`.
- **Key storage**: the device key is a 0600 file under Application Support. The Keychain
  store from spec/pairing-v0.md is still to come.
- **Keyboard edge cases**: iPadOS keeps Cmd-Tab and similar shortcuts. The on-screen
  keyboard's mapping is US layout only.
