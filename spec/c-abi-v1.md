# telecons public C ABI v1

Status: **1.0 draft**, Nov 2026. Not frozen. Header: [include/telecons.h](../include/telecons.h).
Implementation: [app/abi.zig](../app/abi.zig). Tests and the ABI dump: [abi/](../abi/README.md).
Design context: [docs/design.md](../docs/design.md), "Architecture" (layer 1, the public C ABI).

The ABI lets an app in any language embed a telecons host or client: create one with a key
store and relay settings, pair, connect by ticket, run sessions, exchange input and
clipboard text, and read telemetry. It is a thin layer over the same host and client apps
the `telecons` tool runs ([app/apps.zig](../app/apps.zig)), so the tool and the ABI share one
code path.

## Names

Every symbol starts with `telecons_` (functions, types) or `TELECONS_` (constants). The
design doc's `host_*`, `client_*`, `session_*` and `telemetry_*` groups are
`telecons_host_*`, `telecons_client_*`, `telecons_session_*` and `telecons_session_telemetry`;
the prefix keeps them from colliding with other C libraries in the same process.

Constants are `#define`s and fields that hold them are fixed-width integers (`uint32_t`,
`int32_t`), never C `enum` types, whose size the C standard leaves to the compiler.

## Versioning

- `TELECONS_ABI_VERSION` is what the caller compiled against; `telecons_version()` is the
  library that loaded, both as `(major << 16) | (minor << 8) | patch`. A caller works with
  any library of the same major version.
- **Within 1.x the ABI only grows.** Allowed: new functions, new constants (new event
  types, input kinds, flags, status codes), and new fields at the end of a struct that
  starts with `struct_size`. Not allowed: removing or renaming anything, changing a
  function's signature, changing a field's offset, size or meaning, or reusing a value.
- **`struct_size`.** Every struct that crosses the boundary in either direction and may
  grow starts with `uint32_t struct_size`, which the caller sets to `sizeof` the struct it
  compiled with. The library reads only that many bytes of an input struct (fields past it
  are treated as zero, the default) and writes only that many bytes of an output struct.
  So an app built against 1.0 runs on a 1.3 library, and an app built against 1.3 runs on
  a 1.0 library as long as it leaves the 1.3 fields at zero. 1.0 refuses a struct smaller
  than 1.0's layout with `TELECONS_ERR_INVALID`.
- **Frozen structs** (no `struct_size`): `telecons_video_format`, `telecons_input`,
  `telecons_stage_stats`, `telecons_display_info`. They are embedded in other structs or
  passed in arrays, so they never change; new needs get new structs.
- **Zero is the default.** Every config field means "default" at zero, so
  `memset(&cfg, 0, sizeof cfg); cfg.struct_size = sizeof cfg;` is a working config.
- `telecons_features()` says what this build can do (`TELECONS_FEATURE_*`): a function the
  build lacks still exists and returns `TELECONS_ERR_UNSUPPORTED`, so the symbol table is
  the same for every build of 1.x.

The ABI dump test ([abi/](../abi/README.md)) enforces this: struct sizes and field
offsets, constant values and the function list are compared with the committed
`abi/abi-v1.txt`, and `abi/include_check.cpp` pins every function's signature.

## Handles and lifetimes

Four opaque handles: `telecons_host`, `telecons_client`, `telecons_session` (one host-client
stream) and `telecons_loopback` (an in-process simulated network).

- `*_create` returns a handle; `*_destroy` frees it and everything under it. Destroying a
  host or client closes its sessions (the peer gets a bye) and joins its threads.
- A session belongs to its host or client. It stays valid after it ends, so the app can
  read its final telemetry, until `telecons_session_release` or the parent's destroy.
  Releasing an open session closes it first.
- Every function checks its handle and returns `TELECONS_ERR_INVALID` for NULL or a handle
  of the wrong kind; `*_destroy(NULL)` does nothing. Using a handle after it is freed is
  undefined, as in any C API.

## Errors

Functions return `telecons_status`: `TELECONS_OK` (0) or a negative `TELECONS_ERR_*`.
`telecons_last_error` copies a one-line description of the calling thread's last failure
(thread-local, never cleared by success, not changed by `telecons_last_error` itself).
`telecons_status_string` names a code. The poll functions return 1 (an event), 0 (none) or
a negative status; `telecons_session_state` returns a state or a negative status.

## Buffers and strings

- The caller owns every buffer. The library copies input strings during the call and never
  keeps a caller pointer (config strings included).
- String outputs take `(char *buf, size_t cap, size_t *len)`: `*len` is always set to the
  full length without the NUL; when `cap <= *len` the call returns
  `TELECONS_ERR_BUFFER_TOO_SMALL` and writes nothing, so `(NULL, 0, &len)` asks for the size.
- Strings are UTF-8 and NUL-terminated; clipboard text is passed with an explicit length.
- Fixed-size `char` arrays in output structs (`peer_id`, tickets, PIN) are always
  NUL-terminated.

## Threads

- **Every function is thread-safe.** Each host and client has one mutex; every call on it,
  on its sessions, and its sessions' network stages take it.
- **iroh sessions run on the library's threads**: a network thread and a media thread per
  session (capture+encode on a host, decode+present on a client), as `HostApp/ClientApp
  .runThreaded` does for the `telecons` tool, plus one accept thread per listening host.
- **Loopback sessions run in virtual time on the caller's thread**, inside
  `telecons_loopback_advance`, so tests are deterministic and need no sleeps.
- **Callbacks** (`notify`, `on_frame`) run on a library thread, or inside
  `telecons_loopback_advance`, possibly with the host's or client's mutex held. They must
  return quickly and must not call telecons functions. They only signal the app (wake an
  event loop, copy a picture).
- `*_destroy` must not run at the same time as another call on the same handle.

## Events: polling, with a wake-up callback

Everything that happens asynchronously comes as an event on the host's or client's queue,
taken with `telecons_host_poll_event` / `telecons_client_poll_event` (optionally waiting up
to `timeout_ms`). An app that has its own event loop sets `notify` in the config: it is
called when the queue goes from empty to non-empty, and the app drains the queue from its
own thread.

Why polling rather than one callback per event: the app chooses the thread its code runs
on, no callback can re-enter the library and deadlock, and bindings for languages with
their own runtimes (Go, C#, Swift, JS via N-API) don't need to make foreign threads call
into managed code. The one data callback, `on_frame`, exists because a picture is only
valid during the call.

| Event | Who | Fields |
| --- | --- | --- |
| `SESSION_STARTED` | both | `session`, `format`, `width`, `height` |
| `SESSION_ENDED` | both | `session`, `code` = `TELECONS_END_*`, `end_detail` = `TELECONS_BYE_*` (after 1.0: why the bye, the peer's with `PEER_CLOSED` or this side's with `CLOSED`; `SOURCE_CLOSED` when a host sharing one window ended the session because the window closed) |
| `FORMAT_CHANGED` | both | `session`, `format`, `width`, `height` |
| `INPUT` | host with `TELECONS_HOST_APP_INPUT` | `session`, `input` |
| `CLIPBOARD` | both, `TELECONS_CLIPBOARD_APP` | `session` (text via `telecons_session_clipboard_get`) |
| `PATH_CHANGED` | both | `session`, `code` 1 relayed / 0 direct |
| `PAIRED` | host | `peer_id`, `peer_name` |
| `PAIR_FAILED` | host | `peer_id`, `code` = `TELECONS_PAIR_FAIL_*` |
| `PAIR_CLOSED` | host | `code` = devices paired in the window |
| `REFUSED` | host | `peer_id`; `code` 1 when refused for being busy |
| `INPUT_OWNER` | both, multi-user | `session` holding input (host: the member's; client: its own, NULL when another member or the host's user holds it); `code` = the holder's member id, 0 for the host's user |

`time_us` is the local monotonic clock (the loopback's virtual clock for loopback
sessions). Releasing a session drops its queued events.

## Hosts and clients

`telecons_host_config` and `telecons_client_config` carry:

- **Backend**: `TELECONS_BACKEND_SYNTHETIC` (test pattern, passthrough codec; what tests
  and examples use) or `TELECONS_BACKEND_SYSTEM` (the OS's capture, encoder, decoder and
  presenter; `TELECONS_FEATURE_SYSTEM_BACKEND`). System sessions run in real time, so
  they need iroh: the loopback refuses them with `TELECONS_ERR_UNSUPPORTED`. What each OS
  opens is in [app/system.zig](../app/system.zig):

  | OS | Host | Client |
  | --- | --- | --- |
  | Linux | ScreenCast portal + PipeWire capture, VAAPI then libx264 (NVENC when the Linux NVENC backend joins the picker), PipeWire audio, uinput | libavcodec (VAAPI, software), a Wayland + EGL window, PipeWire, evdev |
  | Windows | Desktop Duplication, NVENC then Media Foundation, WASAPI loopback, SendInput | Media Foundation / D3D11VA, a flip-model swapchain, WASAPI, Raw Input and XInput |
  | macOS | ScreenCaptureKit, VideoToolbox, CGEvent | VideoToolbox, a Metal window (made on the main thread, which must run its run loop, or poll events there: `telecons_client_poll_event` on the main thread handles AppKit's events while it waits), CoreAudio, GameController |

  A client can also take `TELECONS_BACKEND_APP` (`TELECONS_FEATURE_APP_BACKEND`): the
  app decodes and shows the video itself, and a host (`TELECONS_FEATURE_APP_HOST`): the
  app captures and encodes it. See "App backend" and "App host backend" below.
  A Linux host with a state directory keeps the portal's restore token there
  (`screencast.token`), so the user approves screen sharing once. Audio is left out when
  the OS has no audio service rather than failing the session.
- **Identity and key store**: `state_dir` holds the device key (`identity.key`, 0600)
  and the paired-device lists, as `telecons --state-dir` does
  ([pairing-v0.md](pairing-v0.md), "Key storage"). NULL is the per-user default
  directory (`$TELECONS_STATE_DIR`, else the OS config directory); `""` is a fresh key in
  memory and nothing saved. `telecons_host_id` / `telecons_client_id` give the endpoint ID.
- **Relay**: `relay_mode` is `DISABLED` (direct paths only, binds on loopback unless
  `bind_addr` says otherwise), `DEFAULT` (n0's public relays and discovery) or `CUSTOM`
  (`relay_url` only, with `relay_ca_pem` for a self-hosted relay's private CA).
- **Host stream settings**: preferred `codec` (0: the backend's best of HEVC, H.264, AV1),
  `fps`, start `bitrate_bps`, `display`, a capture size hint, and flags:
  `YUV444`, `TEN_BIT`, `NO_HDR` (format preferences for the per-client negotiation of
  [platform/format.zig](../platform/format.zig)), `RATE_CONTROL`, `LOSS_POLICY`,
  `NO_AUDIO`, `APP_INPUT`, `INSECURE_NO_PAIRING`.
- **Client settings**: the `codecs` to offer (mask; 0: all the decoder has), a maximum
  size, `NO_AUDIO`, `NO_OS_INPUT`, `FULLSCREEN`, `INSECURE_NO_PAIRING`, and the `on_frame`
  callback.

## Transports

**iroh** (`TELECONS_FEATURE_IROH`). `telecons_host_listen` binds and starts accepting;
`telecons_host_ticket` gives a telecons address ticket (`TELECONS1:...`, the host's ID plus
its iroh address). `telecons_client_connect(ticket)` dials, checks the host's ID against
the ticket, asks for admission ([pairing-v0.md](pairing-v0.md), "Admission"), and starts
the session. A bare iroh ticket also works (no ID check). Every connection goes through
admission; a host admits only clients on its allowlist, others get `TELECONS_ERR_REFUSED`
and the host a `REFUSED` event, and a client connects only to hosts it paired with. The
`INSECURE_NO_PAIRING` flags turn this off on either side, for tests and labs only.
(`REQUIRE_PAIRED`, which used to opt in, is still accepted and now means the default.)
`telecons_host_set_permissions(host, peer_id, TELECONS_PERM_*)` sets what a paired client may
do besides watching: `INPUT` (its input is applied) and `CLIPBOARD`; new pairings get `ALL`.
It is saved with the allowlist and applies to the client's live session at once (the
clipboard: messages are dropped at once, the feature goes from the next channel).

**Loopback** (`TELECONS_FEATURE_LOOPBACK`). `telecons_loopback_create` makes an in-process
simulated network ([transport/sim.zig](../transport/sim.zig)) with a profile (`CLEAN`,
`LAN`, `WAN`); `telecons_host_listen_loopback` and `telecons_client_connect_loopback`
attach one host and one client; `telecons_loopback_advance` runs both for a stretch of
virtual time. For tests and for trying the API without a network.

## Pairing

`telecons_host_pair_begin` opens a window (length, number of devices, QR and/or PIN) and
returns the QR ticket (with a one-time secret), the address ticket and the PIN to show.
The host's accept thread serves pairing requests next to admission, so the host keeps
streaming while the window is open. `telecons_client_pair(ticket, pin)` runs the client
side and blocks until it is done. Both ends save the other to their allowlists in
`state_dir`. Protocol: [pairing-v0.md](pairing-v0.md).
`telecons_client_paired_hosts` lists the hosts a client paired with (ID, the name the
host gave, when, and an address ticket from the saved address), for an app's host list;
`telecons_client_forget_host` removes one. A connect with a telecons ticket for a paired
host saves that ticket's address as the host's, so a host whose address changed needs its
new ticket once.

## Sessions

- **State**: `CONNECTING` (host: waiting for hello; client: waiting for config),
  `STREAMING`, `ENDED`. End reasons: `CLOSED` (this side), `PEER_CLOSED` (bye from the
  peer), `TIMEOUT`, `TRANSPORT`, `FAILED` (no common codec, backend failure).
- **Input** goes client to host: `telecons_session_send_input` with a `telecons_input`
  (key by USB HID usage, mouse button, scroll, relative or absolute motion, gamepad state
  in XInput layout). It rides the input stream with redundancy
  ([input-clock-v0.md](input-clock-v0.md)). The host injects it through its backend, or
  with `APP_INPUT` hands it to the app as `INPUT` events (for an app that drives its own
  content, such as a game).
- **Gamepad mode** (client): `telecons_session_set_gamepad_mode` picks what the session
  does with gamepads, the backend's own and those sent with `telecons_session_send_input`.
  `TELECONS_GAMEPAD_PASSTHROUGH` (the default) sends them as gamepads.
  `TELECONS_GAMEPAD_MOUSE` keeps the host's pad connected but idle and turns the pad into
  mouse and key input in the client's core (core/input/padmouse.zig): left stick moves the
  pointer (radial deadzone, response curve, a speed ramp held at full deflection, left
  trigger for precision), right stick scrolls in quarter-notch steps (up to 120 notches a second; the left trigger slows it too), A / B / X are the
  left / right / middle buttons, LB / RB back / forward, the d-pad the arrow keys. Hosts
  see ordinary mouse and keyboard input, so they need nothing new. Holding Start + Back
  for 0.5 s on any pad switches modes too (`TELECONS_CLIENT_NO_GAMEPAD_CHORD` turns that
  off). Every change, by the chord or the call, is a `GAMEPAD_MODE` event with the new
  mode in `code`, for the app's indicator. Buttons held across a change are ignored
  until released, so the chord or a held A doesn't leak into the new mode.
  `telecons_session_gamepad_mode` reads it. Once the stream's size is known, the pointer
  moves as absolute positions from wherever the app's own absolute moves left it, so
  `telecons_session_pointer` can tell the app where the host's pointer is (with how long
  the pad has been idle) for a cursor it draws: the video from some hosts, macOS among
  them, has none.
- **Clipboard** ([control-v0.md](control-v0.md)): `TELECONS_CLIPBOARD_SYSTEM` syncs the OS
  clipboard; `TELECONS_CLIPBOARD_APP` gives the app `telecons_session_clipboard_set` (its
  copy, sent to the peer) and `telecons_session_clipboard_get` (the peer's latest), with a
  `CLIPBOARD` event when the peer's text arrives.
- **Format**: `telecons_session_format` gives the negotiated codec, chroma, bit depth,
  colour space and size; `FORMAT_CHANGED` reports a change.
- **Reconnect** (iroh): a session outlives a dropped connection. When the connection
  closes, or nothing arrives from the host for 2 s, the client dials the host again from
  the ticket, checks it is the same host and asks for admission again, as on its first
  connection. The host's accept loop admits the new connection and hands it to the live
  session of the same client endpoint (it does not count against `max_clients`), a
  multi-user member included. The session stays `STREAMING` throughout, with no events;
  `reconnects` in the telemetry counts the new connections. A session ends only after
  60 s with no connection (`TIMEOUT`), or when the host refuses the client on a redial
  (the client's session then times out). A close still sends a bye, so the peer ends
  at once. The timeouts are fixed in this draft.

## Telemetry

`telecons_session_telemetry` fills a snapshot: state, end reason, format and size, encoder
bitrate, pacing rate, RTT, relayed/stalled/clock-synced flags, frame counters (sent or
presented, lost, keyframes, refreshes, retransmits, FEC parity, freezes and the longest
gap), input events, path changes and reconnects, and per-stage latency over the recent
window (count, min, mean, p50, p95, p99, max) for `CAPTURE`, `ENCODE`, `NETWORK`,
`DECODE`, `PRESENT`, `TOTAL` (glass to glass) and `INPUT`. Host-side stages are filled on
the host's session, client-side ones on the client's; cross-clock stages need the clock
offset (`TELECONS_TELEMETRY_CLOCK_SYNCED`). `stages` has 8 slots so 1.x can add one stage
without growing the struct; `stage_count` says how many are filled.

## Multi-user

A host with `max_clients` above 1 (up to 32) streams to that many clients at once over
iroh ([multi-user-v0.md](multi-user-v0.md), [app/multi_host.zig](../app/multi_host.zig)):
one capture and one encode, sent to every member, in the best codec and format all of
them decode. Each member is its own `telecons_session` on the host, with its own events,
telemetry and clipboard; a client past the cap is refused as busy (`REFUSED`, `code` 1).
The stream starts with the first member and stops when the last one leaves; the next
client starts it again. Loopback sessions are always one client.

- Input follows the owner policy: one member holds input at a time (the first member
  that joins gets it), other members' input is dropped. `telecons_host_give_input(host,
  session)` hands it to a member, or back to the host's user with NULL;
  `telecons_session_request_input` (client) asks for it, which the roster shows to the
  owner and the host. `INPUT_OWNER` reports every change on both sides. With
  `APP_INPUT`, each `INPUT` event names the member it came from (NULL for the key
  releases the host sends when input changes hands).
- Every member may take input (a per-device permission in the allowlist is a
  follow-up), and the policy is always `owner`; `everyone` and `view_only` are not
  exposed yet.
- Clients always advertise the multi-user feature, so they get rosters from any
  multi-user host.

## Displays

`telecons_host_displays` lists the host's displays ([display-v0.md](display-v0.md)).
`index` is the backend's display id, the value `telecons_host_config.display` takes;
`hdr` is 0 until backends report it, and `name` is at most 24 bytes from the backend.

- While a session streams, the list is the one its capture last reported (polled about
  once a second, so a plugged-in display shows up).
- With none streaming, the synthetic backend lists its display at the configured size.
  The system backend lists the OS's displays without opening capture, the encoder or
  input: on Windows the outputs of the first adapter (DXGI), on macOS the active
  displays (main first). Linux returns `UNSUPPORTED` until a session streams, because
  Wayland shows the monitors only through the ScreenCast portal's dialog; the list is
  then the monitors the user shared there.
- Ids are indexes into the backend's list (0 is the first listed, which on Windows is
  not always the primary; `primary` says which is).
- `TELECONS_FEATURE_DISPLAYS` is set in every build.

Not exposed yet (open questions on naming and events): the client's view of the host's
list and its display select, and an event when the list changes. Multi-user hosts refuse
selects.

## Windows

`telecons_host_config.window` shares one window instead of a display
(`TELECONS_FEATURE_WINDOWS`, set in builds whose system backend can on this OS). It came
after 1.0: a config whose `struct_size` ends before it is still taken, with `window` 0.

- macOS: an id from `telecons_host_windows`, which lists the normal on-screen windows of
  other apps that ScreenCaptureKit can capture (the id is the CGWindowID; frames in
  points). Capture follows the window wherever it is and whatever covers it; at its own
  size (no `width`/`height` hint) the stream follows its resizes, which reach the client
  as a mid-stream size change, like a display mode change. Absolute pointer moves land
  on the window's frame where it is at that moment. `TELECONS_WINDOW_PICK` is
  `UNSUPPORTED` (no picker yet). The list needs Screen Recording permission.
- Linux: `TELECONS_WINDOW_PICK` only. The ScreenCast portal's dialog offers windows
  instead of monitors and the user picks one; Wayland gives apps no window ids, so
  `telecons_host_windows` is `UNSUPPORTED` and any other id is too. The window choice is
  not saved as a restore token (the token file keeps the monitor choice), so an
  unattended host asks each time it starts a session. The portal does not say where the
  window is, so absolute pointer moves are dropped while a window is shared; keys,
  buttons, wheel and relative motion still go to the desktop.
- `TELECONS_HOST_FOCUS_WINDOW` brings the shared window to the front when a session
  starts (not on the capture restarts after it), so keys reach it: on macOS its app is
  made frontmost and the window raised and made main through Accessibility (which input
  injection needs anyway), falling back to activating the app with AppKit. A window that
  will not come forward is logged, not an error. Linux ignores it: Wayland lets no app
  focus another app's window.
- Windows and the synthetic backend: `telecons_host_create` returns `UNSUPPORTED` for a
  non-zero `window`.
- A client's select of another display (when that is exposed) leaves the window for that
  display; the display list still describes the host's displays.

## Lossless tiles

`TELECONS_HOST_TILES` makes a host send exact 64×64 tiles of still screen areas, in
bandwidth the video leaves free, to clients that ask; `TELECONS_CLIENT_TILES` makes a
client ask, when its backend's presenter has a tile layer (the system backends on Linux,
Windows and macOS do), and draw them over the video until the video changes there
([refine-v0.md](refine-v0.md)). Both are off by default in this draft. Pictures given to
`on_frame` are the decoded video only and never include tiles.

## Linking

- `zig build abi` installs `include/telecons.h`, `lib/libtelecons.a` and the shared
  `libtelecons.so` / `.dylib` / `.dll`, with iroh. The shared library carries everything;
  a static link also needs `libiroh_shim.a` (installed next to it) and the shim's system
  libraries (see `linkShim` in [build.zig](../build.zig)).
- `zig build abi-sim` builds `libtelecons-sim` without iroh (loopback only), which needs no
  Rust; the ABI tests link it.
- `-Dabi-system=true|false` puts the OS backends into both libraries. On by default for
  Windows targets and on macOS hosts; on Linux it needs the libraries listed in
  [platform/client/build.zig](../platform/client/build.zig) and
  [platform/host/linux/build.zig](../platform/host/linux/build.zig), so it is off by
  default there. A library built with them links the OS's media libraries (Linux:
  libavcodec, libva, Wayland, EGL, GLES, PipeWire, D-Bus).
- On Windows, define `TELECONS_SHARED` before including the header when linking the DLL.

## Implemented in this draft

| Area | Status |
| --- | --- |
| Version, features, errors, strings, struct_size | done |
| Host and client on the synthetic backend | done |
| System backends (`TELECONS_BACKEND_SYSTEM`) | done: built in with `-Dabi-system` (default on for Windows and macOS). Linux runs end to end in `zig build test-abi-system` under a headless Weston (portal capture, libx264, software decode, EGL window); Windows cross-compiles; macOS is untested here (no SDK) |
| Loopback transport | done |
| iroh: listen, ticket, connect, admission (pairing required unless `INSECURE_NO_PAIRING`) | done |
| Pairing (QR and PIN), key store in `state_dir` | done |
| Reconnect after a dropped connection | done over iroh (client redials with admission, the host hands the connection to the live session; one-client and multi-user hosts); `abi/test_reconnect.c` |
| Events, notify, frame callback | done |
| Input both ways incl. gamepads | done |
| Gamepad as mouse (`telecons_session_set_gamepad_mode`, Start + Back chord) | done; `abi/test_loopback.c` |
| Clipboard (app and system) | done |
| Codec and format preferences | done (per-client negotiation, #36) |
| Telemetry and per-stage latency | done |
| Multi-user (#38) | done over iroh (owner policy, every member may control); `abi/test_multi.c`, and on the OS backends in `test-abi-system -- multi` |
| Displays (#37) | listing: `telecons_host_displays` (synthetic backend, and any backend that lists while streaming); selecting from the client is not exposed |
| Windows | `telecons_host_config.window`, `telecons_host_windows`: macOS by id, Linux through the portal's picker (`test-abi-system -- window` under headless.sh); Windows not yet |

## Freeze

The header is marked 1.0 (this document's status, the `-draft` suffix dropped from
`telecons_version_string`, and `abi/abi-v1.txt` frozen) when:

1. Jeff has reviewed the header.
2. The Phase 5 PRs it wraps have merged (#31, #36 and #38 have; #37 has not) and their
   features are wired or confirmed as declared above.
3. At least one system backend runs through the ABI on real hardware.

Open questions for that review:

1. **Prefix.** `telecons_host_create` rather than the design doc's bare `host_create`.
2. **Events.** Polling with a `notify` wake-up, rather than one callback per event type.
3. **Key store.** Only `state_dir` now. Keychain or DPAPI stores, or an app-supplied key
   store (load/store callbacks), would be a 1.x config field.
4. **Pictures.** The system backend presents in its own window; `on_frame` hands the app
   the picture too. Is a "render into my surface" mode (the app passes a window or
   texture) needed for 1.0, or is it a 1.x addition?
5. **Multi-user policy.** Only the owner policy, and every member may control. Should
   the config pick the policy (`everyone`, `view_only`) and a per-device "may control"
   in 1.0, or later?

## App backend

`TELECONS_BACKEND_APP` is a client backend for apps that bring their own decoder and
screen: iOS, iPadOS and tvOS ([ios/](../ios/README.md)), Android, game engines.
It came after 1.0. `telecons_client_config` grew `on_video` and `video_ctx` at its end, and
a config whose `struct_size` ends before them is still taken, with both NULL.

- `on_video(ctx, au)` is required with this backend (`INVALID` without it) and is called
  on the library's decode thread, in frame order. `telecons_access_unit` carries the
  frame's whole bitstream (Annex B for H.264 and HEVC, with parameter sets in band on
  keyframes; a temporal unit for AV1), the codec, `keyframe`, the stream's size and
  `telecons_video_format`, the host's capture time and the client's receive time. It is
  valid during the call.
- The callback decodes and queues the picture for the screen before it returns, and
  returns `TELECONS_VIDEO_SHOWN`, `TELECONS_VIDEO_SKIPPED` (no picture, not an error), or
  a negative value when the frame did not decode. A failure is handled like an OS
  decoder's: the client freezes until a refresh from an acknowledged long-term reference
  or a keyframe, which it asks the host for.
- The decoder offers H.264, HEVC and AV1. Narrow that with `codecs` to what the device
  decodes. Formats are 8-bit 4:2:0 SDR.
- `on_frame` still runs after each shown frame, with no pixels or GPU image. The
  telemetry's decode stage covers the callback, and `presented_us` is when it returned.
- The library reads no OS input (send it with `telecons_session_send_input`) and plays no
  audio itself. Hosts take the backend with `on_encode` (next section).
- Audio (`TELECONS_FEATURE_APP_AUDIO`): with `TELECONS_CLIENT_APP_AUDIO` the client asks
  the host for audio and decodes it into a ring of about 340 ms, which the app drains with
  `telecons_session_read_audio(session, out, frames)` from its audio output callback:
  48 kHz stereo interleaved float, silence for whatever is missing, and the number of
  frames that were audio. It takes no lock and never blocks, so it is safe on a real-time
  audio thread. The library keeps the jitter buffer's low water (10 ms) queued beyond the
  last read's size, so whatever period the device uses plays without gaps. A reader
  that falls more than 100 ms behind skips to the newest audio. Without the flag the host
  is not asked for audio, as before. Stop reading before `telecons_session_release`.
- Telemetry (after 1.0, at the struct's end): `audio` (1 when this side has an audio
  stage), `audio_frames` (host: Opus frames sent; client: decoded), `audio_packets`
  (host: sent; client: received), `audio_errors`, and `audio_played` (frames
  `telecons_session_read_audio` returned as audio). `telecons share --stats` and
  `telecons connect --stats` print them.
- Buffering adapts to glitches. Each frame that arrives after its slot played raises the
  jitter target by 10 ms (up to 100 ms), and 10 s without one lowers it by 5 ms, back to
  20 ms. Each `telecons_session_read_audio` that comes up short raises the ring's
  cushion by 5 ms (up to 100 ms), and 10 s of audio without one lowers it by 1 ms.
  Telemetry counts `audio_underruns`, `audio_concealed` and `audio_late`, and
  `audio_buffer_us` is the buffering now (jitter target plus cushion).
- Telemetry, after the audio fields: `encoder_drops` (host) counts captured frames the
  encoder dropped instead of sending, as the low-latency rate control does with frames it
  cannot fit. `telecons share -v --stats` prints it next to the frames sent.
- It runs over iroh and the loopback alike.

## App host backend

`TELECONS_BACKEND_APP` on a host (`TELECONS_FEATURE_APP_HOST`) is for devices whose
screen only the app can capture, and whose encoder only the app can reach: iPhone and
iPad, where a ReplayKit broadcast extension gets the screen
([ios/README.md](../ios/README.md), "Sharing this screen"). It came after 1.0:
`telecons_host_config` grew `on_encode`, `encode_ctx`, `release_image`, `encode_codecs`
and `reserved1` at its end; a config that ends before them is taken with them zero (and
then this backend is `INVALID`, as it is without `on_encode`).

- **Pictures.** `telecons_host_submit_frame(host, image)` hands in the newest picture,
  from any thread, streaming or not: `telecons_app_image` names its size (upright, as it
  should show) and an opaque handle (a retained `CVPixelBufferRef`, say). On
  `TELECONS_OK` the library owns the handle and ends with
  `release_image(encode_ctx, handle)`; on an error the app keeps it. The library encodes
  the newest picture it has when the encoder is free, so pictures that come faster are
  released unencoded. It keeps the last picture to repeat while the screen is still
  (its idle repeats) and to start the next session with, since a capture that only
  sends changes would leave a new client blank. A picture of another size (a rotation)
  changes the stream's size, as a display mode change does. Before the first picture the
  stream starts at the config's `width` x `height`, or 1280x720.
- **Encoding.** `on_encode(encode_ctx, request, out)` runs on the library's encode thread,
  synchronously. `telecons_encode_request` has the codec (H.264 or HEVC, from
  `encode_codecs`, 0 meaning both, and the client's decoder), the stream's size (scale
  the picture to it when it differs: the rate controller's ladder lowers it), frame rate
  and bitrate target, `keyframe` (an IDR now: loss recovery, a new client), `reconfigure`
  (the codec, size or frame rate changed, or a new stream started: start a fresh encoder
  session), the picture's handle and submitted size, and its capture time. The app fills
  `telecons_encoded` with an Annex B access unit (parameter sets in band on keyframes)
  that stays valid until the next call, and returns `TELECONS_ENCODE_OK`,
  `TELECONS_ENCODE_DROPPED` (nothing this time, as a rate-controlled encoder does), or a
  negative value; after a failure the next request asks for a keyframe. There are no
  long-term references, so recovery is by IDR.
- **Audio.** Unless `NO_AUDIO`, `telecons_host_submit_audio(host, pcm, frames)` hands in
  48 kHz stereo interleaved float; about 340 ms is held while a stream runs, and nothing
  when none does.
- **Input.** The library injects nothing. With `APP_INPUT` client input arrives as
  `TELECONS_EVENT_INPUT`; otherwise it is dropped.
- **Sessions.** One-client and multi-user hosts alike (`max_clients`: one capture and
  encode for every member), over iroh and the loopback. The host's session events now
  also carry the client's `peer_id`, and its `peer_name` when it is paired, for any
  backend.
- Tests: `abi/test_loopback.c` (`test_app_host`: pictures before a client, a still
  screen, a rotation, a failed encode, every picture released once) and
  `abi/test_multi.c` (two app-backend clients on one app host over iroh).
