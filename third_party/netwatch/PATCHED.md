# netwatch 0.19.3, patched

crates.io `netwatch` 0.19.3 (MIT OR Apache-2.0, n0), iroh's network monitor. It is vendored
here only for one fix, applied through `[patch.crates-io]` in `shim/Cargo.toml`:

- `libc` leaves the <net/route.h> constants (`RTM_*`, `RTAX_*`, `RTF_*`, `RTA_IFP`) out on
  iOS, so the routing-socket code shared by macOS and iOS (`src/interfaces/bsd.rs`,
  `src/interfaces/bsd/macos.rs`, `src/netmon/bsd.rs`) did not compile for
  `aarch64-apple-ios`. `src/libc_rt.rs` is `libc` plus those constants on iOS, with
  xnu's values (the same as macOS), and those three files use it in place of `libc`.
- tvOS: every `target_os = "ios"` cfg (the `bsd` alias in `build.rs`, the routing-socket
  code, the netmon actor, `libc_rt.rs` and the SystemConfiguration dependencies in
  `Cargo.toml`) also takes `target_os = "tvos"`, so it builds for `aarch64-apple-tvos` and
  `-tvos-sim` the same way as for iOS.

Drop this copy and the patch entry once a netwatch release that iroh accepts builds for
iOS.
