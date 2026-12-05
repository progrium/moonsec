# iOS / iPadOS and tvOS clients (sketch)

A minimal telecons client for iPhone and iPad, and one for Apple TV, on the public C ABI
([include/telecons.h](../include/telecons.h)). Three Swift files:

- [TeleconsShared.swift](TeleconsShared.swift): what both apps use. The library wrapper,
  audio, video decode, the video view with the host's pointer drawn over it, and gamepads.
- [TeleconsClient.swift](TeleconsClient.swift): the iPhone and iPad screens and input
  (touch, the iPad pointer, keyboards, pointer lock).
- [TeleconsTV.swift](TeleconsTV.swift): the Apple TV screens and input (the Siri Remote,
  gamepads, keyboards). See [Apple TV](#apple-tv) below.

Status: **draft**. The ABI addition it needs is implemented and tested over the loopback.
The tvOS app has not been compiled yet.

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

## What the iOS app does

- **Video**: it splits Annex B into NAL units, rebuilds the `CMVideoFormatDescription`
  when the SPS/PPS (and the VPS for HEVC) change, and decodes into NV12 IOSurface
  buffers. `VTDecompressionSessionDecodeFrame` runs without the async flag, so it is
  synchronous. Each picture is then enqueued on an `AVSampleBufferDisplayLayer` with
  `DisplayImmediately` (no timebase, no pacing). It offers H.264 always and HEVC where
  `VTIsHardwareDecodeSupported`. `max_width`/`max_height` are the screen's pixels.
- **Touch** (direct mode): one finger moves the pointer there and holds the left button,
  a two-finger tap is a right click, a two-finger drag scrolls (12 units per point, so 10
  points make a notch), a three-finger tap shows the on-screen keyboard, and a
  three-finger long press leaves the stream. A four-finger tap (or Cmd-I) shows the stats
  overlay: video size, frames, loss and rtt; frames shown per second, freezes, the
  longest gap and decode failures; the library's decode, present and glass-to-glass
  times and VideoToolbox's own decode time (p50/p95 ms); then audio packets received,
  frames decoded, seconds played and whether the audio engine is running.
- **iPad pointer**: hover gives absolute moves, clicks are touches of type
  `.indirectPointer` (secondary button = right), and trackpad scrolling uses the same pan.
  A two-finger drag or trackpad scroll keeps going after the fingers lift and slows down
  at UIScrollView's `.normal` rate, until a touch, a pointer move or another scroll stops
  it. A mouse wheel scrolls by its notches, with no momentum. Cmd-Esc toggles pointer lock (`prefersPointerLocked`); while it is on, `GCMouse`
  deltas go out as relative motion for games.
- **Keyboard**: hardware keys come through `pressesBegan`/`Ended`. `UIKey.keyCode` is
  already a USB HID usage, so it goes out unmapped, modifiers included. iPad keyboards
  (the Magic Keyboard among them) have no Esc key: **Cmd-.** sends Escape (with Cmd let go
  on the host first), or iPadOS can turn Caps Lock into Escape under Settings > General >
  Keyboard > Hardware Keyboard > Modifier Keys. The software keyboard (`UIKeyInput`) maps
  characters back to US-layout key presses with Shift, and has a bar above it with the
  keys it lacks: Esc, Tab, the arrows, and Ctrl, Alt, Cmd and Shift, which latch for the
  next key from the bar or the keyboard (Ctrl, then c, is Ctrl-C). A double tap locks a
  modifier down (orange) until it is tapped again, so keys can go under it: Cmd double
  tapped, then Tab, Tab, then Cmd again is Cmd-Tab through the host's app switcher.
- **Control menu**: the first button on that bar (the "…" circle) opens a menu with
  **Full keyboard**, **Gamepad controls mouse**, **On-screen gamepad** and **Disconnect**.
  The full keyboard (`FullKeyboardView`, TeleconsControls.swift) replaces the system one
  with a US PC layout: Esc, F1-F12 and Delete, the number and letter rows, Caps Lock,
  Return, both Shifts, Ctrl, Alt, Cmd, Space and the arrows. Its keys go down when touched
  and up when let go, so the host's key repeat works and keys can be held; the modifiers
  latch as on the bar, and its bottom-left key is the same menu. Gamepad controls mouse is
  the same switch as D-pad Up + LB + RB and Cmd-G (the icon shows). The on-screen gamepad
  (`VirtualGamepadView`) puts the keyboard away and draws a pad over the stream: left
  stick with the D-pad above it, A/B/X/Y with the right stick above it, LT/LB and RB/RT in
  the top corners, Back and Start at the top in the middle. It is sent as the next pad
  after any physical ones, through the same `Gamepads.sendPad`, so mouse mode and the app's
  chords work on it without a controller. Touches between its controls still reach the
  stream, and touches on them never start the stream's gestures (two thumbs on two sticks
  are not a scroll). Three-finger tap, then the menu, takes it away again.
- **Gamepads**: `GCExtendedGamepad` to the XInput button bits and axes of
  `telecons_input`, for up to 4 pads. They reach the host as gamepads, or, in the library's
  gamepad mouse mode (`telecons_session_set_gamepad_mode`), as mouse and arrow keys: left
  stick moves the pointer, right stick scrolls (left trigger slows both), A / B / X click
  left / right / middle, LB / RB are back / forward. The connect screen's "Gamepad
  controls mouse" switch sets it for the next session. During a session, holding **D-pad
  Up + LB + RB** for a second switches modes, and so does Cmd-G; a mouse or gamepad icon
  shows in the middle of the stream for a moment when the mode changes, and the switch
  follows the last choice. The host never sees those three buttons while they are held
  together, nor any of them afterwards until it is let go. (The library's own Start + Back
  chord is turned off, `TELECONS_CLIENT_NO_GAMEPAD_CHORD`, so Start and Back reach the host
  as themselves.) The video from a Mac has no cursor in it, so in
  mouse mode the app draws an arrow where the gamepad put the host's pointer
  (`telecons_session_pointer`), and fades it out 1.5 s after the pad goes idle. The app
  turns off iOS's own gestures on Menu, Options and Home (`preferredSystemGestureState`),
  which otherwise hold back those presses (screenshots, recording) before the host gets
  them.
  Holding **D-pad Down + LB + RB** for a second switches to the next saved host: the
  stream ends and the app connects to the host after this one in pairing order (oldest
  first, wrapping around; hosts with no saved address are skipped). The host never sees
  those three buttons while they are held together. With no other saved host, a notice
  says so and the stream carries on. The same chord works on Apple TV.
- **Saved hosts**: the connect screen lists the hosts this device paired with (the
  library's `paired-hosts` list, through `telecons_client_paired_hosts`), by the name each
  host gave when pairing (its computer name unless set), with when this app last connected
  to it, most recent first. Tapping one connects with a ticket made from the host's saved
  address; the trash button forgets it (`telecons_client_forget_host`, after a
  confirmation). Pairing adds one. If a host's address changed (a restart on another port
  or network), connecting once with its new ticket saves the new address, and the list
  works again. The Apple TV app has the same list, focused first.
- **Lifecycle**: it pairs with a QR ticket, or an address ticket plus PIN, and connects
  from the saved hosts or with a ticket. A background trip suspends the sockets. The session redials for
  up to 60 s on its own ("Reconnect" in spec/c-abi-v1.md), and after that
  `SESSION_ENDED` returns to the connect screen.

## Keep-sharp

Both apps ask for keep-sharp ([spec/sharp-v0.md](../spec/sharp-v0.md),
`TELECONS_CLIENT_KEEP_SHARP`) when the device has Metal. `SharpKeeper` keeps a sharp copy of
the picture at the stream's top size as two GPU textures (the NV12 Y and CbCr planes), and
follows each frame's `telecons_sharp_plan`:

- `COPY` cells: a compute pass scales the decoded planes into the copy (bilinear when the
  stream is on a lower rung).
- When any cell is `HOLD`: a second pass writes an NV12 buffer at the top size, the held
  cells from the copy and the rest from the scaled video, and that buffer goes to the
  display layer instead of the decoded one (with its colour attachments). Planes are
  copied as they are, so held and live cells convert to RGB the same way.
- Otherwise the decoded picture is shown as before; only the copy pass runs.

It waits for the GPU each frame (about a millisecond) so the copy is current before the
next plan. While cells are held a small sparkle badge shows in the top right corner of the
picture, and stays 1.5 s after the hold ends, so a drop the copy covered is visible.

**Untested**: written without a Mac. Not compiled, not run. Expect bridging fixes around
`telecons_sharp_plan.ops` and the Metal source string on the first build, and check on a
device that held cells line up with live ones (no seam at cell edges) and that the badge
appears when the stream drops a rung (`telecons share -v` logs the ladder step).

## Apple TV

[TeleconsTV.swift](TeleconsTV.swift) is the same client with TV input. On a TV the input
is the Siri Remote and gamepads, and the host is usually a desktop, so "Gamepad controls
mouse" is on by default there.

- **Gamepads**: as on iOS (the shared `Gamepads`), with the library's mouse mode: the left
  stick moves the pointer, A / B / X click, the right stick scrolls, and holding **D-pad
  Up + LB + RB** for a second switches to passthrough and back (as on iOS, with the same
  icon). Holding **LB + RB + Start** for a second leaves the stream. **LB + RB +
  Back** shows or hides the stats overlay (as on iOS). **D-pad Down + LB + RB** held for a
  second switches to the next saved host (as on iOS).
- **Siri Remote** (a `GCMicroGamepad` with absolute d-pad values): the touch surface is a
  trackpad. A swipe moves the host's pointer, and a quick flick moves it further. Clicking
  the touch surface is the left button, held for as long as the click, so click-and-swipe
  drags. Play/Pause is a right click, and swiping while holding Play/Pause scrolls.
  Holding Play/Pause still for a second shows or hides the stats overlay. Back
  (Menu) is Escape, and holding it for a second leaves the stream. The remote sends
  absolute positions (`TELECONS_INPUT_MOVE_ABS`) from wherever the pointer is
  (`telecons_session_pointer`), so the remote and a gamepad in mouse mode move the same
  pointer, and the cursor overlay (drawn twice as large as on iOS) follows both.
- **Keyboards**: `GCKeyboard`. `GCKeyCode` is a USB HID usage, as `UIKey.keyCode` is on
  iOS, so keys go out unmapped. Cmd-G switches the gamepad mode.
- The stream screen is a `GCEventViewController` with `controllerUserInteractionEnabled`
  off. Every remote and pad press goes to GameController and the host, not to UIKit, so
  Back doesn't dismiss the stream or quit the app. The connect screen is a normal focus
  UI. `GCSupportsControllerUserInteraction` in [Info-tvOS.plist](Info-tvOS.plist) lets a
  gamepad move the focus there too. tvOS has no `UISwitch`, so the gamepad setting is a
  button that says whether it is on.
- Typing the ticket: the text fields open the TV's full-screen keyboard, which a nearby
  iPhone can also type into (or paste into) from its keyboard notification.
- `max_width`/`max_height` are the TV's output mode in pixels (1920x1080 or 3840x2160).

## Building it

There is no Xcode project, as in [NineSwift](https://github.com/progrium/NineSwift): a
[Makefile](Makefile) builds the libraries with zig, compiles the shared Swift file and
the platform's own with `swiftc` against `include/telecons.h`, puts `Telecons.app`
together with [Info.plist](Info.plist) (or [Info-tvOS.plist](Info-tvOS.plist)) and signs
it. You need macOS with Xcode installed (for the iOS and tvOS SDKs, `simctl` and
`devicectl`), Zig, and rustup. The Rust iOS and tvOS targets are listed in
[shim/rust-toolchain.toml](../shim/rust-toolchain.toml), so rustup installs them with the
pinned toolchain the first time cargo runs in `shim/`.

For the tvOS simulator, Xcode also needs the tvOS platform (`xcodebuild -downloadPlatform
tvOS`, or Xcode > Settings > Components).

Then, from `ios/`:

```sh
make sim       # iOS simulator build, boots an iPad simulator, installs and launches
make           # just build/iOS-simulator/Telecons.app
make device PROFILE=path/to/Telecons.mobileprovision   # a connected iPhone or iPad

make tvsim     # tvOS simulator build, boots an Apple TV simulator, installs and launches
make tv        # just build/tvOS-simulator/Telecons.app
make tvdevice PROFILE=path/to/TeleconsTV.mobileprovision   # a paired Apple TV
```

The `tv` targets are the others with `OS=tvos` (`make OS=tvos sim` is `make tvsim`). In
the tvOS simulator, the Siri Remote is Window > Show Apple TV Remote.

`make` first runs `zig build abi-static -Dtarget=aarch64-ios.16.0[-simulator]
-Doptimize=fast --prefix ../zig-out-ios-<platform>` (`aarch64-tvos.17.0[-simulator]` and
`../zig-out-tvos-<platform>` for tvOS). It builds `libtelecons.a`, and runs
cargo for `libiroh_shim.a`. build.zig finds the SDK with `xcrun` (the device or simulator
one, from the target). `SDK_PATH=...` (zig's `-Dsdk`) picks another. Don't pass
`--sysroot` too: the linker puts it in front of the SDK paths again, and they come out
doubled.

A device build needs an Apple Development signing identity and a development provisioning
profile for the device (developer.apple.com: an App ID, the device, an iOS App Development
profile, or a tvOS App Development profile for an Apple TV). The bundle ID and
entitlements are read from the profile. `SIGN_ID` and `DEVICE` override the identity and
device it picks. `make udid` (`make tvudid`) prints the UDIDs of the paired devices.

### On an Apple TV

No Xcode project is involved. Xcode is only used once, to pair the TV with the Mac.

1. **Pair the TV.** Mac and TV on the same network. On the TV: Settings > Remotes and
   Devices > Remote App and Devices. In Xcode: Window > Devices and Simulators; the TV
   shows up under Discovered, select it and Pair, and type the code the TV shows. Leave
   the TV on that settings screen until Xcode has finished preparing it (the first time
   it copies debug symbols, which takes a few minutes).
2. **Get its UDID.** `make tvudid` prints it with the TV's name (it is also the
   Identifier in Xcode's Devices window). `xcrun devicectl list devices` lists the TV
   too, but its Identifier column is a CoreDevice id, not the UDID.
3. **Make the profile** on [developer.apple.com](https://developer.apple.com/account/resources):
   - Devices > +: platform tvOS, a name, and the UDID.
   - Identifiers: the App ID from the iPad build (`xyz.progrium.telecons`) works for tvOS
     too, App IDs aren't per platform. Otherwise +, App IDs, App, explicit bundle ID.
   - Profiles > +: Development, **tvOS App Development**, that App ID, your Apple
     Development certificate (the one in your keychain), the Apple TV. Download it, for
     example to `~/Downloads/TeleconsTV.mobileprovision`.
4. **Build, install and launch:**

   ```sh
   make tvdevice PROFILE=~/Downloads/TeleconsTV.mobileprovision
   ```

   It prints the bundle ID, the device and the signing identity it chose. The device is
   the paired Apple TV in the profile that is reachable now; if more than one could be
   meant, it lists them and stops. `DEVICE=<name, Identifier or UDID>` (from `xcrun
   devicectl list devices` or `make tvudid`) picks one; if
   your keychain has more than one Apple Development identity, add `SIGN_ID=<hash from
   security find-identity -v -p codesigning>` (it must be a certificate the profile
   includes). With a wildcard profile, `BUNDLE_ID=...` sets the bundle ID.

The app stays on the TV after that and opens from the Home screen. A development profile
expires after a year (free accounts: 7 days); make a new one the same way, then run
`make tvdevice` again. An iPad is the same with `make udid`, an iOS App Development
profile and `make device`.

What it links: `libtelecons.a`, `libopus.a` (Zig doesn't merge it into libtelecons.a),
and `libiroh_shim.a`, plus UIKit, AVFoundation, VideoToolbox, CoreMedia, CoreVideo,
GameController, Security, CoreFoundation, SystemConfiguration, Network, `-lobjc`,
`-liconv` and `-lresolv`. `zig build abi-static` installs the three archives and the
header, and nothing else.

Two of iroh's dependencies don't compile for iOS or tvOS as published, because `libc`
gives some Apple definitions to macOS only, and their iOS code paths were not enabled for
tvOS. `shim/Cargo.toml` patches in fixed copies:
- `netdev` 0.46.3 uses `in6_ifreq` ([third_party/netdev/PATCHED.md](../third_party/netdev/PATCHED.md)).
- `netwatch` 0.19.3 uses the routing-socket constants `RTM_*`/`RTAX_*`
  ([third_party/netwatch/PATCHED.md](../third_party/netwatch/PATCHED.md)).

How far this has been checked without a Mac: on Linux, with `zig cc` standing in for
Xcode's clang and Zig's Darwin headers for the SDK, the whole shim compiles for
`aarch64-apple-ios`, `aarch64-apple-ios-sim`, `aarch64-apple-tvos` and
`aarch64-apple-tvos-sim`. `zig build abi-static` produces all three archives for all four
targets, with every object marked for its platform (tvOS 17.0, or the tvOS simulator).
They have no duplicate symbols, and everything they leave undefined is in libSystem or the
frameworks above. Not checked: the final link and the Swift compile, which need the real
SDK. On tvOS the shim uses the same SystemConfiguration calls as on iOS
(`SCDynamicStore*`, `SCNetworkInterfaceCopyAll`, `SCPreferencesCreate`), which the SDK
headers mark macOS only; if the tvOS link can't find one, that is where to look.

Info.plist covers the local network prompt (`NSLocalNetworkUsageDescription`), pointer
clicks as touches (`UIApplicationSupportsIndirectInputEvents`), full screen, and no
scene manifest. If iroh's mDNS local discovery is turned on later, the app also needs the
multicast entitlement (`com.apple.developer.networking.multicast`).

## Known gaps and risks

- **tvOS not compiled yet.** The libraries build for both tvOS targets (above); the Swift
  side and the final link need a Mac. The Siri Remote's pointer speed (a full swipe moves
  about 60% of the stream's width, faster when flicked) is a first guess to tune on a TV.
  There is no on-screen keyboard during a tvOS stream yet: text goes in from a Bluetooth
  keyboard, or a gamepad's mouse mode clicks.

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
- **Key storage**: the device key is a 0600 file under Application Support (iOS) or
  Caches (tvOS, where apps can't write Application Support on a real device; the files
  are mirrored into UserDefaults so a cache purge doesn't lose the pairing). The Keychain
  store from spec/pairing-v0.md is still to come.
- **Keyboard edge cases**: iPadOS keeps Cmd-Tab and similar shortcuts from a hardware
  keyboard. Option-Tab (Shift-Option-Tab backwards) is the app switcher on every host:
  a Mac host turns it into Cmd-Tab, and the bar's locked Cmd (double tap) works too. The on-screen
  keyboard's mapping is US layout only.
