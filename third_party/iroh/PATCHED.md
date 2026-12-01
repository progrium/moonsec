# iroh 1.4.1, patched

crates.io `iroh` 1.4.1 (MIT OR Apache-2.0, n0). It is vendored here only for one fix, applied
through `[patch.crates-io]` in `shim/Cargo.toml`: the S5c re-punch patch
([spikes/s5c-idle-timeout](../../spikes/s5c-idle-timeout/README.md#the-re-punch-patch),
`iroh-repunch.patch` there), all in `src/socket/remote_map/remote_state.rs`.

- Stock iroh hole-punches again only when candidates change, on the 60 s upgrade check or on a
  major network change, and rate-limits rounds to one per 5 s. After the 300 ms path idle
  timeout closes the direct path on a short outage, none of that happens, so a session sat on
  the relay for 21–57 s (S5c; 9–60 s in S5b). Relay mode caps the bitrate at 6 Mbit/s and
  prefers 720p, so the stream looked degraded for most of a minute.
- With the patch, losing the last IP path to a remote starts a NAT traversal round at once,
  ignoring the rate limit, and retries after 250 ms, 500 ms, 1 s, then every 2 s, until an IP
  path is open again or 15 s have passed; then stock behaviour resumes. In S5c's two-NAT lab
  this brought sessions back to direct 0.13–1.07 s after the outage ended, for all 92 closes,
  at 75, 150 and 250 ms RTT.
- Only the dialing side starts rounds in iroh, so the client is the side that needs it. Both
  sides carry it because both link the same shim.

Not yet checked (from S5c): several connections to one remote, a remote that really moved,
interaction with portmapper and relay changes. Nothing is upstream.

The rest of the crate is unchanged from crates.io (`tests/` and `examples/` kept so the
manifest's targets resolve). Drop this copy and the patch entry once an iroh release that the
shim accepts re-punches after a path close on its own.
