# iOS / iPadOS and tvOS clients (sketch)

A minimal telecons client for iPhone and iPad, and one for Apple TV, on the public C ABI
([include/telecons.h](../include/telecons.h)). The iPhone and iPad app can also share its
own screen with paired devices. The Swift files:

- [TeleconsShared.swift](TeleconsShared.swift): what both apps use. The library wrapper,
  audio, video decode, the video view with the host's pointer drawn over it, and gamepads.
- [TeleconsClient.swift](TeleconsClient.swift): the iPhone and iPad screens and input
  (touch, the iPad pointer, keyboards, pointer lock).
- [TeleconsTV.swift](TeleconsTV.swift): the Apple TV screens and input (the Siri Remote,
  gamepads, keyboards). See [Apple TV](#apple-tv) below.
- [TeleconsShare.swift](TeleconsShare.swift), [TeleconsShareCommon.swift](TeleconsShareCommon.swift)
  and [TeleconsBroadcast.swift](TeleconsBroadcast.swift): an iPhone or iPad sharing its own
  screen with paired devices, view only. See [Sharing this screen](#sharing-this-screen).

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
  next key from the bar or the keyboard (Ctrl, then c, is Ctrl-C).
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

## Sharing this screen

An iPhone or iPad can also be the host: paired devices watch its screen (and hear its
apps), view only, since iOS has no way to take another device's mouse and keys. The
connect screen's last section, "Share this iPad's screen" (or iPhone's), has:

- **Start sharing**: the system's broadcast button (`RPSystemBroadcastPickerView`), preset
  to the app's extension. Tapping it (or its label) starts the system's 3-second
  countdown, then the screen is shared until it is tapped again or stopped from the
  status bar or Control Center (where the same broadcast can also be started, under
  Screen Recording). Below it: who is watching now.
- **Pair a device…**: a pairing window like `telecons pair` on a computer, open for 120 s:
  a QR code and its ticket (with Copy), and the address ticket with a PIN. On a computer,
  `telecons pair TELECONS1:...` with the ticket (or the address ticket, then the PIN). It
  works whether or not the screen is being shared.

Then, while the screen is shared, `telecons connect <name>` on the computer (the name is
the device's, e.g. "iPad"), or the saved host in another Telecons app, watches it. Up to
4 devices watch at once, sharing one encode.

How it works:

- iOS lets an app capture the whole screen only from a **broadcast upload extension**,
  a separate process that runs while the user broadcasts. So `TeleconsBroadcast.appex`
  (in the app's `PlugIns`) is the host: ReplayKit hands it each screen picture (only when
  the screen changes, up to about 30 a second) and the apps' audio (`.audioApp`; the
  microphone is not shared). It turns the picture upright (ReplayKit's are in the
  screen's native portrait orientation, with an orientation attachment) with
  `VTPixelRotationSession`, and hands it to the library.
- The library runs the host on **`TELECONS_BACKEND_APP`** (new, `TELECONS_FEATURE_APP_HOST`,
  [spec/c-abi-v1.md](../spec/c-abi-v1.md), "App host backend"): pictures go in with
  `telecons_host_submit_frame`, and the library calls `on_encode` with the one to encode
  next, the codec the client decodes (HEVC or H.264), the size (the rate controller
  lowers it on a weak link), the bitrate, and whether to make a keyframe. `AppEncoder`
  encodes it synchronously with VideoToolbox (low-latency settings as the macOS host's:
  real time, no B-frames, no periodic keyframes; H.264 with low-latency rate control) and
  returns Annex B. The app's audio is converted to 48 kHz stereo float
  (`AVAudioConverter`) and handed in with `telecons_host_submit_audio`. Everything else
  (iroh, pairing, admission, rate control, loss recovery, several viewers on one encode)
  is the library's, as on a computer.
- The **App Group** joins the app and the extension. The host's state directory (its own
  device key and paired clients, separate from the client's) is in the group's
  container, so both are the same host to every client. Darwin notifications and the
  group's `UserDefaults` carry the rest: the extension says it is sharing (a heartbeat
  every 2 s), who is watching, and the pairing window's ticket and PIN; the app asks it to
  open or close a pairing window. When nothing is shared, the app opens a host of its own
  for the pairing window, and closes it when sharing starts (one endpoint per key).

### Building with the extension

`make sim` builds the extension into the app, with the App Group
(`group.<bundle ID>`) in ad hoc signatures. The simulator shows the UI, but broadcasting
there may not deliver pictures; try it on a device.

A device build needs a second App ID and profile for the extension, and an App Group in
both (developer.apple.com, Certificates, Identifiers & Profiles):

1. Identifiers > + > App Groups: `group.xyz.progrium.telecons` (any ID; the Makefile reads
   it from the profiles).
2. Identifiers: the app's App ID (`xyz.progrium.telecons`), edit, tick **App Groups**,
   Configure, pick the group. Save (the existing profile goes invalid).
3. Identifiers > + > App IDs > App: `xyz.progrium.telecons.broadcast` (the app's ID plus a
   suffix: iOS refuses an extension whose ID doesn't start with the app's), with **App
   Groups** ticked and the same group.
4. Profiles: regenerate the app's iOS App Development profile (Edit, Save, Download), and
   make one for the extension's App ID the same way.
5. Build:

   ```sh
   make device PROFILE=~/Downloads/Telecons.mobileprovision \
               EXT_PROFILE=~/Downloads/TeleconsBroadcast.mobileprovision
   ```

   It prints the extension's bundle ID and the group. It stops if the extension's ID
   doesn't start with the app's, or the two profiles don't name the same group.

Without `EXT_PROFILE` the app builds as before, and the share section says what it needs.

What to check on the first device run (none of this has been compiled or run yet):

- The Swift files compile (`TeleconsShare.swift`, `TeleconsShareCommon.swift`,
  `TeleconsBroadcast.swift`), and the extension links with `-e _NSExtensionMain`.
- The picker starts our extension (its `preferredExtension` is the app's bundle ID plus
  `.broadcast`), and the extension stays under the system's memory limit for broadcast
  extensions (about 50 MB): the library, iroh and the encoder are all in it. If it is
  killed, the status bar's recording indicator stops; Console.app shows the jetsam
  reason. Lower `ShareHost.maxViewers` or the bitrate if so.
- The rotation: a landscape iPad should show landscape on the computer. If it is
  upside down or sideways, swap `kVTRotation_CW90` and `kVTRotation_CCW90` in
  `Rotator.upright`.
- Audio from a video app reaches the computer (ReplayKit's app audio is 16-bit, sometimes
  big-endian; `AVAudioConverter` should take either).
- Local network: the extension has its own `NSLocalNetworkUsageDescription`; the prompt
  may come from the app or the extension the first time.

## Apple TV

[TeleconsTV.swift](TeleconsTV.swift) is the same client with TV input. On a TV the input
is the Siri Remote and gamepads, and the host is usually a desktop, so "Gamepad controls
mouse" is on by default there.

- **Gamepads**: as on iOS (the shared `Gamepads`), with the library's mouse mode: the left
  stick moves the pointer, A / B / X click, the right stick scrolls, and holding Start +
  Back switches to passthrough and back. Holding **LB + RB + Start** for a second leaves
  the stream (Start + Back is the mode chord, so this one leaves Back out). **LB + RB +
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

- **Screen sharing not compiled yet**, nor run. See "What to check on the first device
  run" under [Sharing this screen](#sharing-this-screen). Known limits: view only;
  recovery is by IDR only (no long-term references through `on_encode` yet); the stream
  is 30 fps at most; while the app's own pairing host hands over to a starting broadcast,
  both run with the one key for a moment.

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
- **Keyboard edge cases**: iPadOS keeps Cmd-Tab and similar shortcuts. The on-screen
  keyboard's mapping is US layout only.
