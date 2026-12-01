# core/rate

The host's rate controller: S11's `gcc-hybrid`
([spikes/s11-capacity-estimation](../../spikes/s11-capacity-estimation/README.md),
design doc "Rate control"). It is libwebrtc's delay-based GCC on our own
one-way delays, with burst grouping, plus two additions:

- **Frame-train capacity estimate** (`TrainCap`). The 300 ms median of each
  frame's receive dispersion measures the bottleneck rate. It sets the pacing
  rate and lets the target jump to 0.85× the estimate when there has been no
  recent decrease (at most 3× per jump, once per 500 ms, not within 2 s of a
  decrease).
- **Standing-queue drain.** When min OWD over 20 ms sits more than 30 ms
  above the 10 s minimum for 150 ms, the rate is cut to drain the queue in
  about 200 ms. If the queue doesn't fall within 1.5 s, a loss-based flow is
  filling it, and the drain switches off for 10 s.
- **Cuts while under-sending.** Delay-based cuts (the drain and trendline
  overuse) scale from the acked rate divided by the measured send share
  (bytes sent over the last 500 ms / target), not from the acked rate alone,
  so an app-limited or stalled stream isn't cut to its own trickle. When the
  sender is putting out under 0.67x its usual share and the transport RTT
  hasn't risen by at least half the apparent queue (over a two-window 10 s
  minimum), the delay is taken as late stamps from a capture or encode
  stall, not a queue, and the cut is skipped (logged as "no cut: delay rose
  but the RTT didn't"). A real queue shows in the RTT and still cuts.

S11b's real-qdisc runs added three more (all on by default; see
[the rerun](../../spikes/s11b-kernel-bottlenecks/README.md#rerun-with-the-follow-ups)):

- **Competing-flow mode.** When the drain gives up (after 1.5 s, or after
  600 ms if its cuts haven't moved the queue), a loss-based flow is holding
  a queue we can't drain. Until that queue goes, a delay overuse cuts only
  if the queue grows 20 ms past the level it had at the give-up; each loss
  event cuts by `beta` (at most once per queue-inflated RTT), and the rate
  regains the cut within about 1 s, then grows at least a packet per RTT
  per RTT, like a TCP. Underuse doesn't hold the rate, pacing drops to
  1.5x the target (frames paced at link rate are what overflow a shared
  FIFO), and the OWD baseline is frozen so the 10 s minimum can't climb
  onto the foreign queue. The mode ends after two 500 ms windows of mean
  queueing under 30 ms, and hands back to the drain every 20 s as a
  recheck (restoring its rate if the queue is still foreign), so a lone
  flow on a bloated link can't stay in it.
- **Loss rule below 10%.** Over 500 ms windows, loss above 2% while mean
  queueing is above 5 ms cuts to (1 - loss/2) x the acked rate. The queue
  condition keeps random loss on an empty path (FEC's job) from cutting.
- **Keeping the train estimate alive.** The target is floored where a
  frame still has 4 packets (2.9 Mbit/s at 60 fps), while the link last
  measured at least twice that. Every 500 ms one frame is paced at 2x the
  pacing rate (`onFrame`, `pacingAt`), only when the pacer has no backlog
  and the frame isn't oversized: a probe that speeds up a scene-change
  frame's backlog, or the old rate's queue after a drop, cost 8% of
  utilization in S11's sim. Probe frames and the frame after them stay out
  of the delay signals. The two newest probe samples (the lower of them)
  can raise the estimate above the median, so under fair queueing the
  train sees the link free up instead of reading our share forever.

Two more keep a still screen from pinning the stream low after a cut (a
desktop sends little while nothing moves, and GCC caps its increase at 1.5x
the acked rate, so a cut target never grew back and the ladder stayed at its
bottom rung):

- **App-limited ceiling** (`app_limited_ceil_bps`, off by default; the host
  sets it to its start rate). While 1.5x the acked rate is below the rate, the
  rate grows by `app_limited_increase` (1.2x a second) up to the ceiling,
  ignoring the acked cap and the app-limited link-capacity estimate. A busy
  frame afterwards that the link can't carry is an ordinary overuse.
- **Path restart.** `onPathChange(restart_bps)` raises the target to at least
  `restart_bps`. The host passes its start rate on a move to a direct path,
  so cuts a slow relay made don't carry over.

`app_share` is the share of the target the encoder sends. The acked-rate
rules divide by it, so an app-limited stream isn't read as a smaller link.

## API

```zig
const c = try gpa.create(core.rate.Controller); // ~2.5 MB of history: heap it
c.reset(.{ .app_share = 0.6 });                  // defaults are S11's tuning
c.onSent(seq, send_us, size, frame_id, last_of_frame);  // as each packet leaves the pacer
c.onFeedbackMsg(now_us, feedback_view);          // a decoded proto.Feedback
c.onFrame(now_us, frame_id, frame_bytes);       // as each frame enters the pacer
pipe.setPacingRate(@intFromFloat(c.pacingAt(now_us))); // after feedback and each frame
encoder.setBitrate(c.encoderBps());              // = app_share × targetBps()
```

### The ladder

`Ladder` (`ladder.zig`) turns `encoderBps()` into encoder settings, in the
design's order: bitrate, then resolution, then frame rate.

```zig
var l = core.rate.Ladder.init(.{ .width = 1920, .height = 1080, .fps = 60 });
const req = l.update(now_us, c.encoderBps(), .{ .max_bitrate_bps = relay_cap, .max_height = 720, .fec_overhead = 0.2 });
if (req.bitrate_bps != 0) params.bitrate_bps = req.bitrate_bps;   // no keyframe
if (req.reconfigure) |r| { encoder.configure(... r.width, r.height, r.fps ...); c.setFrameRate(@floatFromInt(r.fps)); }
```

Rungs are the capture size, then 1440/1080/900/720/540/432/360 lines below
it at full frame rate, then 45 and 30 fps at the smallest size. It steps down
when bits per pixel fall under 0.05 for 1 s, jumping straight to the first
rung with enough bits so a halving costs one keyframe. It steps up when the
next rung up would get 0.08, held 4 s, straight to the highest rung that would
(so coming back from the bottom is one keyframe too), with at least 2 s
between reconfigures. Coming back, frame rate returns before resolution.
`Limits` are relay mode's caps (bitrate, a height it moves under at once) and
the FEC overhead the budget leaves room for. The thresholds are a guess for
low-latency H.264; `codec_factor` scales them for HEVC/AV1 (the host uses 0.65), and check
them against NVENC's ladder test (does a resolution change force an IDR, how
many frames to settle) on the Windows host.

`app/host_session.zig` runs it with `rate_control` (`--rate-control` on the
sim CLI): bitrates go out in `EncodeParams.bitrate_bps`, and resolution and
frame-rate steps wait in `takeReconfigure` for the app. Applying a resize also
needs the client to take a new config mid-stream, which it doesn't yet.

`onArrivals` takes (seq, arrival) pairs directly, and `onFeedback` takes
results already joined with send records. `telemetry()` returns estimator
state for logs and the overlay. Everything is sans-I/O and builds for wasm32.

| File | What |
| --- | --- |
| `controller.zig` | `Controller`: joins feedback, runs GCC and the train estimate, outputs the three rates; train floor and probe frames |
| `gcc.zig` | GCC (grouping, trendline, adaptive threshold, AIMD, loss cap), train jump, standing-queue drain, competing-flow mode, loss rule |
| `train.zig` | Frame-train capacity estimate, with probe-frame samples |
| `ladder.zig` | Bitrate → resolution → frame-rate ladder |
| `owd.zig` | Standing queue from one-way delays |
| `acked.zig` | Received bitrate over 500 ms |
| `history.zig` | Send records, joined with feedback; gaps count as lost |
| `loop_test.zig` | Closed-loop tests over a small wired bottleneck |

## Checked against S11

1. **On S11's own simulator, bit-exact** (before the S11b follow-ups below changed it). With `core/rate` swapped in for the
   spike's `est.zig`, all 440 runs in S11's matrix (8 scenarios, 11 variants,
   5 seeds) give byte-identical `summary.csv` rows. Driving the full
   `Controller` API (send history, feedback join) is also identical, with one
   deliberate change: the train estimate's 300 ms window ends at the newest
   arrival the host has seen. The spike used the simulator's true client-clock
   "now", which a real host doesn't know. That moves Wi-Fi medians by up to
   0.08 of capacity, in both directions (wifi-steps 0.74 to 0.79, wifi-fade
   0.76 to 0.72); the wired rows don't move.
2. **On the shared sim harness** (`transport/sim.zig`, `sim/rate.zig`). The
   controller drives `PacketPipe`, and feedback travels as encoded
   `proto.Feedback` datagrams. `zig build sim-rate -- --check` runs S11's
   eight scenarios, 5 seeds each, and fails if a median leaves S11's bands.
   CI runs this check. Medians (ours, then S11's):

| scenario | variant | est | util | train | q p50 | q p99 | frame p50 | frame p99 | lost | start ms | down ms | peak ms | drain ms | up ms |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| wired-steps | gcc-hybrid | 0.86 | 0.89 | 1.00 | 2.2 | 10.8 | 15.9 | 95.6 | 1 | 1200 | 300 | 187 | 700 | 1600 |
| wired-steps | S11 gcc-hybrid | 0.86 | 0.88 | | 2.1 | 10.8 | 15.9 | 95.5 | | 1600 | 300 | | 800 | 1700 |
| wired-60ms | gcc-hybrid | 0.86 | 0.88 | 1.00 | 2.2 | 14.7 | 15.9 | 92.8 | 6 | 1200 | 300 | 200 | 900 | 1600 |
| wired-60ms | S11 gcc-hybrid | 0.86 | 0.88 | | 2.1 | 13.3 | 15.7 | 98.8 | | 1700 | 300 | | 900 | 1800 |
| wifi-steps | gcc-hybrid | 0.76 | 0.77 | 1.02 | 3.7 | 52.7 | 13.9 | 89.8 | 0 | 1700 | 300 | 93 | 4300 | 1800 |
| wifi-steps | S11 gcc-hybrid | 0.74 | 0.73 | | 3.6 | 53.0 | 13.7 | 82.7 | | 1300 | 300 | | 1700 | 1800 |
| wifi-lan | gcc-hybrid | 0.72 | 0.75 | 1.02 | 3.6 | 44.0 | 13.7 | 72.2 | 27 | 1700 | 300 | 103 | 3100 | 1800 |
| wifi-lan | S11 gcc-hybrid | 0.75 | 0.76 | | 3.6 | 47.8 | 14.2 | 78.9 | | 1600 | 300 | | 4300 | 1600 |
| wifi-fade | gcc-hybrid | 0.73 | 0.75 | 1.02 | 3.7 | 70.3 | 13.5 | 92.9 | 29 | 1200 | – | – | – | – |
| wifi-fade | S11 gcc-hybrid | 0.76 | 0.75 | | 3.5 | 91.1 | 13.8 | 98.2 | | 1700 | – | | – | – |
| wifi-udp-cross | gcc-hybrid | 0.68 | 0.72 | 0.96 | 3.9 | 51.6 | 11.3 | 70.2 | 63 | 1700 | – | – | – | – |
| wifi-udp-cross | S11 gcc-hybrid | 0.68 | 0.70 | | 3.6 | 51.6 | 11.4 | 63.1 | | 1600 | – | | – | – |
| wifi-tcp | gcc-hybrid | 0.81 | 0.85 | 1.01 | 4.8 | 80.0 | 19.5 | 102.7 | 20 | 1700 | – | – | – | – |
| wifi-tcp | S11 gcc-hybrid | 0.55 | 0.55 | | 3.8 | 65.0 | 17.9 | 87.3 | | 1300 | – | | – | – |
| wifi-bursts | gcc-hybrid | 0.56 | 0.56 | 1.03 | 3.7 | 56.4 | 11.0 | 73.1 | 1 | 3000 | – | – | – | – |
| wifi-bursts | S11 gcc-hybrid | 0.57 | 0.57 | | 3.6 | 62.6 | 11.2 | 78.5 | | 3400 | – | | – | – |

`gcc-hybrid-enc60` (`app_share` 0.6) is in the same output and within bands too.

These are with the S11b follow-ups on. Wired rows match S11 within a few
percent; on Wi-Fi accuracy and queueing match within seed noise. Two
differences:

- **Against Reno we now get 0.81 of fair share** (S11: 0.55, this module
  before the follow-ups: 0.69). That is competing-flow mode working; the
  check's upper band for `wifi-tcp` is a fair share instead of S11 + 0.2.
- **Startup on Wi-Fi is 1.7 s against S11's 1.3 s median**: a radio stall
  during the first jumps reads as overuse, and the 2 s jump gate after a
  decrease holds the target there.

The `drain ms` column on Wi-Fi is dominated by stalls pushing the 100 ms p95
over 20 ms, so it is noisy in S11 too (1.7 to 4.4 s between variants).

```sh
zig build test                                       # unit and closed-loop tests
zig build sim-rate -Doptimize=fast             # the table above
zig build sim-rate -Doptimize=fast -- --check  # what CI runs
zig build sim-rate -Doptimize=fast -- --scenario s11-wifi-tcp --seeds 1 --trace out.csv
```

## Not ported

- S11's queue-delay-target controller (`qdelay`). S11 suggested keeping it
  behind the same interface until the real Wi-Fi run picks one. It is about
  80 lines and can be added when that data is in.
- A way into competing-flow mode for BBR-like flows whose queue stays under
  the drain's 30 ms. A trigger on "repeated overuse cuts that don't empty the
  queue" (`competing_overuses`, off) also fires on simulated Wi-Fi stalls and
  fills the buffer, so it stays off until a better signal turns up.
