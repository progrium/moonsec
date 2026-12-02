# netdev 0.46.3, patched

crates.io `netdev` 0.46.3 (MIT), used by iroh through `netwatch`. It is vendored here only
for one fix, applied through `[patch.crates-io]` in `shim/Cargo.toml`:

- `src/os/darwin/ipv6_addr_flags.rs`: `libc` defines `in6_ifreq` for macOS only, so the
  crate did not compile for iOS (`aarch64-apple-ios`). The ioctl now runs on macOS only,
  and iOS returns default (no) IPv6 address flags.
- tvOS: every `target_os = "ios"` cfg (the iOS interface, DNS and link-speed code, and its
  dependencies in `Cargo.toml`) also takes `target_os = "tvos"`, so the crate builds for
  `aarch64-apple-tvos` and `-tvos-sim` the same way as for iOS.

Drop this copy and the patch entry once an upstream netdev release that `netwatch`
accepts builds for iOS.
