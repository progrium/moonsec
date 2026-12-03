# telecons

Low-latency remote desktop and game streaming core in Zig, with networking from
Rust [iroh](https://github.com/n0-computer/iroh) through a small in-repo shim.

Design and plan: [docs/design.md](docs/design.md). Wire protocol: [spec/wire-v0.md](spec/wire-v0.md) (audio: [spec/audio-v0.md](spec/audio-v0.md); pairing: [spec/pairing-v0.md](spec/pairing-v0.md); lossless tiles for sharp text: [spec/refine-v0.md](spec/refine-v0.md)). Spike write-ups, code and results:
[spikes/](spikes) (status table in the design doc's "Spike status" section).

Zig is pinned to **0.17.1** in CI (`build.zig.zon` `minimum_zig_version` is 0.17.0).

## Using it

`zig build install-telecons` builds `zig-out/bin/telecons` (it builds the shim with cargo).
On Windows and macOS it has the OS backends; on Linux add `-Dabi-system=true` (with the
libraries in platform/client/build.zig and platform/host/linux/build.zig).

```sh
desktop$ telecons pair                    # once: shows a QR code, a ticket and a PIN for 120 s
laptop$  telecons pair TELECONS1:...      # asks for the PIN if the ticket has no secret
desktop$ telecons share                   # until Ctrl-C; --pair to pair while sharing
desktop$ telecons pair                    # while sharing: the share pairs it, it connects at once
laptop$  telecons connect desktop         # by name or ID prefix; no name with one paired host
telecons devices                          # paired hosts and clients; rm, allow ID view, rename
telecons displays | windows               # what `share --display N` / `--window ID|pick` takes
telecons status                           # version, features, state directory, device ID
telecons help                             # every option
```

When the stream changes, `-v` says why. It adds full stats every 2 s and the rate
log: each resolution step on the ladder with its reason (a cap, too few bits per pixel, or
spare bits on the rung above), the controller's state behind the budget, each rate cut and
its cause (delay rising, loss, queue drain, competing traffic), loss-policy changes, path
changes, and each reconfigure with where it came from. `-vv` or `TELECONS_LOG` turn on more:

```sh
telecons share -v                            # stats plus the rate log
TELECONS_LOG=rate=debug,iroh=debug telecons share   # LEVEL or scope=LEVEL; iroh= is the Rust side
telecons connect desktop --json              # one JSON object per line: events, stats and logs
```

Defaults live in `config.toml` in the state directory (`telecons status` prints both):
top-level keys, then `[share]`, `[connect]` or `[pair]`, then `[host.NAME]` for `connect`;
`$TELECONS_RELAY` and the command line win over it. Keys are the long options:

```toml
relay = "https://relay.example.net"   # default | off | your relay's URL
name = "desktop"
[share]
codec = "hevc"
max_clients = 2
[connect]
fullscreen = true
[host.desktop]
max_size = "2560x1440"
```

The CLI ([app/cli.zig](app/cli.zig)) runs on the C ABI's layer, so it is the same code path
as apps that embed telecons. The lab tools (sim runs, the soak, the gate peers, the test
pattern) are `telecons dev ...` (`telecons dev help`; the old spellings still work).
`zig build test-cli` runs the CLI end to end over iroh on loopback.

```
/include       telecons.h, the public C ABI (spec/c-abi-v1.md)
/abi           the C ABI's tests, ABI dump and build
/examples      a small C host and client on the C ABI
/ios           a one-file Swift iOS/iPadOS client on the C ABI (TELECONS_BACKEND_APP)
/core          pure Zig core (sans-I/O)
/transport     PacketPipe, iroh binding, sim pipe
/codec         libopus built from source and its Zig binding
/platform      host/{windows,macos,linux}, client/{windows,macos,linux,web}
/shim          Rust crate wrapping iroh (Cargo.lock, rust-toolchain.toml)
/shim-web      Rust wasm-bindgen crate for the browser
/web           browser client glue (TypeScript)
/spec          versioned wire protocol spec
/sim           simulation harness and scenarios
/relay         self-hosted iroh-relay: config, container, systemd unit
/tools         latency probe, netem scripts, interop harness
/docs          design doc
/spikes        time-boxed spikes S1–S9
```

## Quick start

```sh
zig build test            # core unit tests (pure Zig, no Rust needed)
zig build check-wasm      # compile the core for wasm32 (and libopus for wasm32-wasi)
zig build test-audio      # libopus binding + audio stream scenarios over the sim
zig build audio-sim -Doptimize=safe   # audio scenario table at full length
zig build check-opus      # cross-compile libopus for every target
zig build test-shim       # build the shim with cargo, run its loopback tests and the Phase 1 gate
zig build gate-sim        # Phase 1 gate over the simulated network only (two processes, no Rust)
zig build gate            # Phase 1 gate over iroh (loopback) and the sim; `-- run iroh --seed 3` etc.
zig build test-app        # Phase 2 host and client apps over the in-process sim
zig build soak            # one hour of simulated LAN streaming, fails on any freeze
zig build telecons -- run all   # host and client processes over iroh and the sim (builds the shim)
zig build test-cli        # the telecons CLI: share, connect, pair, devices over iroh on loopback
zig build test-pair       # pairing (QR ticket, PIN) and session admission over iroh (part of test-shim)
zig build abi             # the C ABI: zig-out/include/telecons.h, zig-out/lib/libtelecons.{a,so}
zig build test-abi        # C test over the sim, C++ check, ABI dump (part of `zig build test`)
zig build examples        # examples/host.c and examples/client.c on the shared library
zig build echo            # builds the shim with cargo, links it, runs the loopback datagram echo
zig build echo -- selftest --relay -n 50   # same, but through n0's public relays
```

To run your own relay (container or systemd), see [relay/README.md](relay/README.md).

See [shim/README.md](shim/README.md) for the shim ABI, build modes and the S1 results.

The Phase 1 gate ([tools/gate](tools/gate/main.zig)) starts a host and a client process that
exchange stream-tagged datagrams through the core (video through the packetizer with NACK
retransmits, audio, input with acks, transport feedback driving the rate controller, whose
pacing rate goes back to the transport) over `PacketPipe`: once over iroh, once over the
simulated network, where the parent process is the hub that owns the network. Each side
checks every byte it received and the other side's counts; CI runs it on every target.

Apps in any language embed telecons through the public C ABI: [include/telecons.h](include/telecons.h),
designed in [spec/c-abi-v1.md](spec/c-abi-v1.md) (1.0 draft), with tests and examples in
[abi/](abi/README.md) and [examples/](examples).

The Phase 2 session spine ([app/](app/README.md)) runs a host and a client over any platform
backend ([platform/api.zig](platform/api.zig)); the synthetic backend streams a self-checking
test pattern, so it runs end to end on any machine.
