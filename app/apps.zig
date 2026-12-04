//! The host and client apps: a platform backend bundle, a session and a `PacketPipe`,
//! wired into the pipeline (docs/design.md, "Threading").
//!
//! Two ways to drive the same code:
//!   - `tick(now)` runs every stage once on the caller's thread with non-blocking calls.
//!     The in-process sim and the soak use it in virtual time, where nothing may block.
//!   - `runThreaded` gives the media stage (capture+encode, or decode+present) its own
//!     thread next to the network thread. One mutex guards the session; the slow backend
//!     calls run outside it.
//!
//! Display changes (Phase 5) happen on the media stage, which owns capture and encoder:
//! before each frame the host applies a client's display select, a rate-ladder step, or
//! a new size the capture delivered (the display changed mode), by restarting capture
//! and configuring the encoder, then tells the session (`onReconfigured`). It also polls
//! the backend's display list about once a second. The client's decode stage configures
//! the decoder and presenter again when a frame of a new size comes up.
//!
//! Idle refinement (core/still, design "Refine when idle"): when capture has had nothing new
//! for `refine_after_us`, the capture stage repeats the last picture as a few refine frames
//! with falling QP caps (`EncodeParams.refine_qp`), one per frame interval, the last marked
//! a long-term reference; new content stops the sequence and an IDR or refresh restarts
//! it. A step waits while the rate side says no (`HostSession.refineOk`). Only with an
//! encoder that has `caps.refine`. `Refiner` is shared with the multi-user host.
//!
//! Audio rides the network stage: when the backend has an audio source (host) or sink
//! (client), the Opus stage (codec/opus/stage.zig) encodes 10 ms frames from the source
//! and sends them on the audio stream, and the client renders from its jitter buffer
//! into the sink, keeping about one frame queued. Both calls are non-blocking.
const std = @import("std");
const log = std.log.scoped(.host);
const core = @import("core");
const api = @import("platform");
const pipe_mod = @import("pipe");
const HostSession = @import("host_session.zig").HostSession;
const ClientSession = @import("client_session.zig").ClientSession;
const host_session = @import("host_session.zig");
const client_session = @import("client_session.zig");
const audio_stage = @import("audio_stage");
const clipboard = @import("clipboard");
const clipsync = @import("clipsync.zig");
const control = @import("control.zig");
const qprefine = @import("qprefine.zig");

const proto = core.proto;

const Io = std.Io;
const Micros = i64;

pub const HostOptions = struct {
    fps: u32 = 60,
    bitrate_bps: u64 = 10_000_000,
    slices: u8 = 4,
    /// The codec the host prefers. A client without it gets the next one both ends have
    /// (HEVC, H.264, AV1, in that order), as `negotiate` picks.
    codec: api.Codec = .passthrough,
    /// Prefer 4:4:4 (sharp coloured text) and 10-bit when the client decodes them; send
    /// HDR10 when the display is in HDR mode and the client's display is too.
    yuv444: bool = false,
    ten_bit: bool = false,
    hdr: bool = true,
    display: u32 = 0,
    /// Share one window instead of the display (`api.CaptureConfig.window`); 0: the display.
    /// A client's select of another display leaves the window for that display.
    window: u64 = 0,
    /// Bring `window` to the front when the session starts (`api.CaptureConfig.focus_window`).
    focus_window: bool = false,
    width: u32 = 0,
    height: u32 = 0,
    /// Re-send the last picture when nothing went out for this long, so a
    /// static desktop keeps streaming (and a lost frame on it still gets repaired).
    repeat_after_us: Micros = 100_000,
    /// Idle refinement: sharpen a still screen with refine frames (when the encoder has
    /// `caps.refine`), after this much stillness.
    refine: bool = true,
    refine_after_us: Micros = 150_000,
    /// Stream the backend's audio source, if it has one.
    audio: bool = true,
    session: struct { peer_timeout_us: Micros = 5_000_000, pace: bool = true, rate_control: bool = false, loss_policy: bool = false } = .{},
    /// What is on screen, for the rate controller's encoder share (host_session.Content).
    content: host_session.Content = .desktop,
    /// Override the encoder share of the rate target, in (0, 1]; null: by `content`.
    encoder_share: ?f64 = null,
    /// Hold video while the path is stalled (host_session.Config.pause_on_stall).
    pause_on_stall: bool = true,
    /// The reliable control stream next to the pipe (spec/control-v0.md). Null: no
    /// control channel, so no clipboard sync.
    control_stream: ?pipe_mod.ByteStream = null,
    /// The system clipboard to sync over the control channel (platform/clipboard).
    clipboard: ?clipboard.Clipboard = null,
    clipboard_poll_us: Micros = 250_000,
    /// Poll the backend's display list this often (0: only at start).
    display_poll_us: Micros = 1_000_000,
    /// What the connected device may do (input, clipboard), asked again on every
    /// reconnect. Null: everything (lab runs, the sim).
    perms: ?control.PermsSource = null,
    /// Send lossless tiles of still cells to clients that ask (core/refine).
    tiles: bool = false,
    tile_engine: core.refine.host.Config = .{},
    /// Send keep-sharp metadata to clients that ask (core/sharp): they hold a sharp copy
    /// of unchanged cells through quality and resolution drops.
    sharp: bool = false,
    /// Regional refine (core/qpmap): QP maps on still blocks when the encoder takes them.
    qp_refine: bool = true,
    qp_refine_cfg: core.qpmap.Config = .{},
};

/// The encode stage's side of lossless tiles: each captured frame's damage into the
/// engine (the backend's, or hashed when it reports none and the frame is in memory),
/// and after the encode, the cells the engine wants read from the frame before release.
pub const TileReader = struct {
    hasher: ?core.damage.Hasher = null,
    buf: [core.refine.wire.cell_size * core.refine.wire.cell_size * 4]u8 = undefined,
    stats: struct { reads: u64 = 0, read_errors: u64 = 0, hashed: u64 = 0 } = .{},

    pub fn deinit(t: *TileReader) void {
        if (t.hasher) |*h| h.deinit();
    }

    /// The frame's damage: what the backend reported, nothing for a repeat, else a hash
    /// of its cells when the pixels are in memory, else null (unknown). Call outside the
    /// session lock (hashing reads the whole frame); valid until the next call.
    pub fn damage(t: *TileReader, gpa: std.mem.Allocator, f: *const api.CapturedFrame) ?[]const api.Rect {
        if (f.repeat) return &.{};
        if (f.damage) |d| return d;
        const cpu = f.image.cpu orelse return null;
        if (f.image.format != .bgra8) return null;
        if (t.hasher) |h| if (h.width != f.image.width or h.height != f.image.height) {
            t.hasher.?.deinit();
            t.hasher = null;
        };
        if (t.hasher == null) t.hasher = core.damage.Hasher.init(gpa, f.image.width, f.image.height, core.refine.wire.cell_size) catch return null;
        t.stats.hashed += 1;
        return t.hasher.?.diff(cpu.data, cpu.stride);
    }

    /// After the frame's encode was committed (under the session lock): read and offer
    /// the cells the engine wants, from `f` (still unreleased).
    pub fn read(t: *TileReader, e: *core.refine.Engine, cap: api.Capture, f: *const api.CapturedFrame) void {
        if (f.image.width != e.grid.width or f.image.height != e.grid.height) return;
        if (f.image.color == .hdr10) return;
        if (f.cursor) |c| if (c.visible and c.x >= 0 and c.y >= 0) {
            e.pointer = .{ .x = @intCast(c.x), .y = @intCast(c.y) };
        };
        var want: [32]u32 = undefined;
        const n = e.wanted(&want);
        for (want[0..n]) |c| {
            const r = e.grid.cellRect(c);
            cap.readRect(f, r, &t.buf) catch {
                t.stats.read_errors += 1;
                continue;
            };
            e.offer(c, &t.buf, @as(usize, r.w) * 4);
            t.stats.reads += 1;
        }
    }
};

/// Keep-sharp across a rate-ladder step (core/sharp): capture restarts at the new size and
/// can't say what changed meanwhile, so the last picture before the step and the first
/// after it are compared block by block in the sharp space (`core.sharp.host.Signature`).
pub const SharpBridge = struct {
    before: ?core.sharp.host.Signature = null,
    pending: bool = false,
    bits: [core.sharp.wire.bytesFor(core.sharp.wire.max_cells)]u8 = undefined,
    stats: struct { signed: u64 = 0, bridged: u64 = 0, failed: u64 = 0 } = .{},

    pub fn deinit(b: *SharpBridge) void {
        if (b.before) |*s| s.deinit();
        b.before = null;
    }

    /// Before the step's capture restart: sign the last captured picture.
    pub fn beforeStep(b: *SharpBridge, gpa: std.mem.Allocator, cap: api.Capture, t: *const core.sharp.Tracker) void {
        b.deinit();
        b.pending = false;
        if (!t.usable()) return;
        const f = (cap.repeatLast() catch null) orelse return;
        defer cap.release(&f);
        b.before = sign(gpa, cap, &f, t.width, t.height) catch {
            b.stats.failed += 1;
            return;
        };
        b.stats.signed += 1;
        b.pending = true;
    }

    /// True while the next captured frame is the first after a step: hand it to `afterStep`
    /// instead of `Tracker.observe`.
    pub fn due(b: *const SharpBridge) bool {
        return b.pending;
    }

    /// The first frame after the restart: the cells that changed across it go to the
    /// tracker. Anything that can't be compared counts as every cell changed.
    pub fn afterStep(b: *SharpBridge, gpa: std.mem.Allocator, cap: api.Capture, f: *const api.CapturedFrame, t: *core.sharp.Tracker) void {
        b.pending = false;
        defer b.deinit();
        const before = if (b.before) |*s| s else return t.markAll();
        if (before.width != t.width or before.height != t.height) return t.markAll();
        var after = sign(gpa, cap, f, t.width, t.height) catch {
            b.stats.failed += 1;
            return t.markAll();
        };
        defer after.deinit();
        const nb = core.sharp.wire.bytesFor(t.cells);
        before.diff(&after, b.bits[0..nb]);
        t.bridge(b.bits[0..nb]);
        b.stats.bridged += 1;
    }

    fn sign(gpa: std.mem.Allocator, cap: api.Capture, f: *const api.CapturedFrame, w: u32, h: u32) !core.sharp.host.Signature {
        if (f.image.color == .hdr10) return error.Unsupported;
        const fw = f.image.width;
        const fh = f.image.height;
        if (fw == 0 or fh == 0) return error.Unsupported;
        var s = try core.sharp.host.Signature.init(gpa, w, h);
        errdefer s.deinit();
        const strip = 16;
        const buf = try gpa.alloc(u8, @as(usize, fw) * 4 * strip);
        defer gpa.free(buf);
        var y: u32 = 0;
        while (y < fh) : (y += strip) {
            const n = @min(strip, fh - y);
            try cap.readRect(f, .{ .x = 0, .y = y, .w = fw, .h = n }, buf);
            s.addRows(fw, fh, y, n, buf, @as(usize, fw) * 4);
        }
        return s;
    }
};

/// A repeat goes out now: stamp it with the time it is sent, not its picture's capture
/// time (which can be seconds old on a still screen), so the client doesn't drop it as
/// stale and the encode-latency stats stay true.
pub fn restamp(f: ?api.CapturedFrame, now: Micros) ?api.CapturedFrame {
    var r = f orelse return null;
    r.capture_start_us = now;
    r.captured_us = now;
    return r;
}

/// Idle refinement on the capture stage, for `HostApp` and `MultiHostApp`: decides when a
/// repeat should be a refine step, fills its `EncodeParams`, and follows what was encoded.
pub const Refiner = struct {
    on: bool,
    still: core.still.Still,
    /// The step chosen for the repeat `grab` returned, until it is encoded.
    step: ?core.still.Step = null,

    pub fn init(o: HostOptions, caps: api.EncoderCaps) Refiner {
        var cfg = core.still.Config.forFps(o.fps);
        cfg.refine_after_us = o.refine_after_us;
        return .{ .on = o.refine and caps.refine, .still = .init(cfg) };
    }

    /// Capture had nothing new: a step may be due by now (before asking the session).
    pub fn mayBeDue(r: *const Refiner, now: Micros) bool {
        if (!r.on) return false;
        const t = r.still.wakeAt() orelse return false;
        return now >= t;
    }

    /// Picks the step for the next repeat; `ok` is the session's `refineOk`.
    pub fn pick(r: *Refiner, now: Micros, ok: bool) bool {
        r.step = if (r.on) r.still.due(now, ok) else null;
        return r.step != null;
    }

    /// Sets the refine fields of `p` for frame `f` when a step was picked for it and the
    /// frame is not a recovery frame. True when it did.
    pub fn apply(r: *Refiner, f: *const api.CapturedFrame, p: *api.EncodeParams, ltr: bool) bool {
        const st = r.step orelse return false;
        if (!f.repeat or p.force != .none) {
            r.step = null;
            return false;
        }
        p.refine_qp = st.qp;
        p.force_ltr = st.last and ltr;
        return true;
    }

    /// After the encode: `ef` is what came out (null: dropped, so the step is tried again
    /// later), `applied` what `apply` said.
    pub fn after(r: *Refiner, f: *const api.CapturedFrame, ef: ?*api.EncodedFrame, applied: bool, now: Micros) void {
        defer r.step = null;
        const e = ef orelse return;
        if (applied) {
            e.refine = true;
            r.still.onRefined(now);
        } else if (!f.repeat) r.still.onContent(now);
        if (e.keyframe or e.ltr_refresh) r.still.onRecovery(now);
    }
};

pub const HostApp = struct {
    be: api.HostBackend,
    s: HostSession,
    opts: HostOptions,
    size: api.Size,
    slices: u8,
    ltr: bool,
    last_frame_us: ?Micros = null,
    audio: ?*HostAudio = null,
    clip: ?clipsync.Sync = null,
    /// Regional refine (QP maps), on the media stage.
    qp: qprefine.Refiner,
    /// What capture runs at now: display, frame rate, and whether at the display's own
    /// size (the top of the ladder) or scaled. `cap` is the client's latest size and rate cap.
    display: u32,
    /// The window capture runs on (0: the display), and its size when captured at its
    /// own size (the ladder's top), which stands in for the display's size.
    window: u64 = 0,
    window_size: ?api.Size = null,
    fps: u32,
    /// The size capture was last asked for (0: its own) and whether in HDR. HDR capture
    /// runs only while the stream's format is HDR10: an SDR stream from PQ frames would
    /// show washed out (VideoToolbox converts the bits without tone mapping), so capture
    /// switches to SDR when the client's hello negotiates SDR (`syncCaptureHdr`).
    req_w: u32 = 0,
    req_h: u32 = 0,
    capture_hdr: bool = false,
    cap: struct { width: u32 = 0, height: u32 = 0, fps: u32 = 0 } = .{},
    next_display_poll: Micros = 0,
    tiles: TileReader = .{},
    sharp: SharpBridge = .{},
    refiner: Refiner,
    stats: struct { capture_timeouts: u64 = 0, encode_errors: u64 = 0, inject_errors: u64 = 0, reconfigure_errors: u64 = 0 } = .{},

    pub fn init(gpa: std.mem.Allocator, be: api.HostBackend, o: HostOptions, p: pipe_mod.PacketPipe) !HostApp {
        const size = try be.capture.start(.{ .display = o.display, .window = o.window, .focus_window = o.focus_window, .fps = o.fps, .width = o.width, .height = o.height, .hdr = o.hdr });
        errdefer be.capture.stop();
        const caps = be.encoder.caps();
        if (!caps.codecs.has(o.codec)) return error.Unsupported;
        const slices = @min(o.slices, caps.max_slices);
        try be.encoder.configure(.{ .codec = o.codec, .width = size.width, .height = size.height, .fps = o.fps, .bitrate_bps = o.bitrate_bps, .slices = slices, .ltr = caps.ltr });
        var order: api.format.Order = .{};
        for ([_]api.Codec{ o.codec, .hevc, .h264, .av1, .passthrough }) |c| {
            if (caps.codecs.has(c)) order.add(@backingInt(c));
        }
        var app: HostApp = .{ .be = be, .s = undefined, .opts = o, .size = size, .slices = slices, .ltr = caps.ltr, .display = o.display, .fps = o.fps, .window = o.window, .req_w = o.width, .req_h = o.height, .capture_hdr = size.color == .hdr10, .qp = .init(gpa, o.qp_refine_cfg), .refiner = .init(o, caps) };
        if (o.window != 0 and o.width == 0 and o.height == 0) app.window_size = size;
        var s = try HostSession.init(gpa, .{
            .negotiate = .{
                .encoder = api.effectiveFormats(caps.codecs, caps.coded),
                .preference = .{
                    .codecs = order,
                    .yuv444 = o.yuv444,
                    .ten_bit = o.ten_bit,
                    .hdr = o.hdr,
                    .source_is_hdr = size.color == .hdr10,
                    .source_hdr = size.hdr,
                },
            },
            .codec = o.codec,
            .display = o.display,
            .width = size.width,
            .height = size.height,
            .fps = o.fps,
            .bitrate_bps = o.bitrate_bps,
            .slices = slices,
            .ltr = caps.ltr,
            .pace = o.session.pace,
            .rate_control = o.session.rate_control,
            .content = o.content,
            .encoder_share = o.encoder_share,
            .peer_timeout_us = o.session.peer_timeout_us,
            .loss_policy = o.session.loss_policy,
            .pause_on_stall = o.pause_on_stall,
            .control = .{ .perms = o.perms },
            .tiles = o.tiles,
            .tile_engine = o.tile_engine,
            .sharp = o.sharp,
        }, p);
        var dl: [core.display.DisplayList.max_displays]api.DisplayInfo = undefined;
        if (be.capture.displays(&dl)) |n| s.setDisplays(dl[0..n], be.clock.now()) else |_| {}
        app.s = s;
        app.next_display_poll = be.clock.now() + o.display_poll_us;
        errdefer app.s.deinit();
        if (o.control_stream) |cs| try app.s.control.attach(cs);
        if (o.clipboard) |cb| app.clip = .{ .cb = cb, .interval_us = o.clipboard_poll_us };
        if (o.audio) if (be.audio) |src| {
            app.audio = try HostAudio.init(gpa, src);
        };
        return app;
    }

    pub fn deinit(a: *HostApp) void {
        a.tiles.deinit();
        a.sharp.deinit();
        a.be.capture.stop();
        if (a.audio) |au| au.deinit();
        a.qp.deinit();
        a.s.deinit();
    }

    /// Network stage: pipe, timers, input injection. Call with the session lock held.
    fn network(a: *HostApp, now: Micros) void {
        a.s.step(now);
        if (a.clip) |*y| y.pump(a.s.gpa, &a.s.control, now);
        if (a.audio) |au| au.pump(&a.s, now);
        while (a.s.popAction()) |p| {
            if (a.be.input) |inj| inj.inject(p.action) catch {
                a.stats.inject_errors += 1;
            };
            a.s.onInjected(p.time, a.be.clock.now());
        }
    }

    fn grab(a: *HostApp, timeout_us: Micros, lock: ?Lock) api.Error!?api.CapturedFrame {
        a.refiner.step = null;
        if (try a.be.capture.acquire(timeout_us)) |f| return f;
        a.stats.capture_timeouts += 1;
        const last = a.last_frame_us orelse return null;
        const now = a.be.clock.now();
        if (a.refiner.mayBeDue(now)) {
            if (lock) |l| l.lock();
            const ok = a.s.refineOk(now);
            if (lock) |l| l.unlock();
            if (a.refiner.pick(now, ok)) return restamp(try a.be.capture.repeatLast(), now);
        }
        if (now - last < a.opts.repeat_after_us) return null;
        return restamp(try a.be.capture.repeatLast(), now);
    }

    /// One encode, given a captured frame: the lock is taken around the session calls only.
    fn encodeOne(a: *HostApp, f: *const api.CapturedFrame, lock: ?Lock) void {
        if (f.image.width != a.size.width or f.image.height != a.size.height) {
            // The display changed mode under the capture: encode at the new size from here.
            const sz: api.Size = .{ .width = f.image.width, .height = f.image.height };
            if (a.configureEncoder(sz, a.fps)) {
                // A window captured at its own size was resized: that is its size now.
                if (a.window_size != null) a.window_size = sz;
                a.size = sz;
                if (lock) |l| l.lock();
                a.s.onReconfigured(.{ .width = sz.width, .height = sz.height, .fps = a.fps, .display = a.display, .why = .mode }, a.be.clock.now());
                if (lock) |l| l.unlock();
            } else |_| {
                a.stats.reconfigure_errors += 1;
                return;
            }
        }
        const dmg = if (a.opts.tiles or a.opts.sharp) a.tiles.damage(a.s.gpa, f) else null;
        // The first frame after a ladder step: what changed across the restart.
        const bridging = !f.repeat and a.sharp.due();
        if (bridging) {
            if (lock) |l| l.lock();
            const t = a.s.sharpTracker();
            if (lock) |l| l.unlock();
            if (t) |tr| a.sharp.afterStep(a.s.gpa, a.be.capture, f, tr) else a.sharp.pending = false;
        }
        if (lock) |l| l.lock();
        const live = a.s.streaming();
        const change = if (live) a.s.takeFormat() else null;
        const bitrate = a.s.bitrate_bps;
        var params = if (live) a.s.encodeParams() else api.EncodeParams{};
        const qp_ok = live and a.opts.qp_refine and a.s.refineOk(a.be.clock.now());
        if (a.s.tileEngine()) |e| e.capture(dmg);
        if (!bridging) if (a.s.sharpTracker()) |t| t.observe(f.image.width, f.image.height, dmg);
        if (lock) |l| l.unlock();
        // Regional refine sees every frame's damage, streamed or not. A codec change
        // below changes the caps' block size, which starts the ledger over next frame.
        a.qp.observe(a.be.encoder.caps(), f);
        if (!live) return;
        const refining = change == null and a.refiner.apply(f, &params, a.ltr);
        if (change) |c| a.be.encoder.configure(.{
            .codec = c.codec,
            .format = c.format,
            .width = f.image.width,
            .height = f.image.height,
            .fps = a.fps,
            .bitrate_bps = bitrate,
            .slices = a.slices,
            .ltr = a.ltr,
        }) catch {
            if (lock) |l| l.lock();
            defer if (lock) |l| l.unlock();
            a.stats.encode_errors += 1;
            a.s.onEncodeDropped();
            a.s.abort("the encoder rejected the negotiated codec or format");
            return;
        };
        a.qp.plan(&params, qp_ok);
        const r = a.be.encoder.encode(f, params);
        if (lock) |l| l.lock();
        defer if (lock) |l| l.unlock();
        a.qp.commit(if (r) |ef| ef else |_| null, a.s.refineOk(a.be.clock.now()));
        if (r) |ef_| {
            if (ef_) |ef_v| {
                var ef = ef_v;
                const now = a.be.clock.now();
                a.refiner.after(f, &ef, refining, now);
                a.s.onEncoded(ef, f, now);
                a.last_frame_us = now; // when it went out: a repeat keeps its picture's capture time
                if (a.s.tileEngine()) |e| a.tiles.read(e, a.be.capture, f);
            } else {
                a.refiner.after(f, null, refining, a.be.clock.now());
                a.s.onEncodeDropped();
            }
        } else |_| {
            a.stats.encode_errors += 1;
            a.s.onEncodeDropped();
        }
    }

    fn configureEncoder(a: *HostApp, sz: api.Size, fps: u32) api.Error!void {
        try a.be.encoder.configure(.{ .codec = a.s.codec, .format = a.s.format, .width = sz.width, .height = sz.height, .fps = fps, .bitrate_bps = a.s.bitrate_bps, .slices = a.slices, .ltr = a.ltr });
    }

    /// Restart capture on `display` at `width`×`height` (0: its own size) and `fps`, and
    /// configure the encoder for what capture delivers. On failure, capture goes back to
    /// what it was.
    /// A window being shared stays shared while `display` is the current one; another
    /// display leaves it.
    fn restart(a: *HostApp, display: u32, width: u32, height: u32, fps: u32) api.Error!api.Size {
        a.be.capture.stop();
        const window = if (display == a.display) a.window else 0;
        const sz = a.be.capture.start(.{ .display = display, .window = window, .fps = fps, .width = width, .height = height, .hdr = a.capture_hdr }) catch |e| {
            a.size = a.be.capture.start(.{ .display = a.display, .window = a.window, .fps = a.fps, .width = a.req_w, .height = a.req_h, .hdr = a.capture_hdr }) catch return e;
            return e;
        };
        try a.configureEncoder(sz, fps);
        a.size = sz;
        a.req_w = width;
        a.req_h = height;
        if (window == 0) {
            a.window_size = null;
        } else if (width == 0 and height == 0) a.window_size = sz;
        a.window = window;
        a.display = display;
        a.fps = fps;
        a.last_frame_us = null;
        return sz;
    }

    /// The display's own size, if listed; for the current display while a window is
    /// shared, the window's.
    fn displaySize(a: *HostApp, id: u32) ?api.Size {
        if (a.window != 0 and id == a.display) return a.window_size orelse a.size;
        var dl: [core.display.DisplayList.max_displays]api.DisplayInfo = undefined;
        const n = a.be.capture.displays(&dl) catch return if (id == a.display) a.size else null;
        for (dl[0..n]) |d| if (d.id == id) return .{ .width = d.width, .height = d.height };
        return null;
    }

    /// Media stage, before each frame: poll the display list, apply a select or a ladder
    /// step. The lock is taken around the session calls only.
    /// Capture in HDR only while the stream is HDR10 (see `capture_hdr`). Started in HDR
    /// to learn whether the source is; the first SDR hello switches it off, an HDR10 one
    /// back on. Before the next grab, so no frame of the old capture is held.
    fn syncCaptureHdr(a: *HostApp, lock: ?Lock) void {
        if (!a.opts.hdr) return;
        if (lock) |l| l.lock();
        const want = a.s.format.color == .hdr10;
        if (lock) |l| l.unlock();
        if (want == a.capture_hdr) return;
        a.capture_hdr = want; // once per change, even if the restart fails
        const sz = a.restart(a.display, a.req_w, a.req_h, a.fps) catch {
            a.stats.reconfigure_errors += 1;
            return;
        };
        if (lock) |l| l.lock();
        defer if (lock) |l| l.unlock();
        a.s.onReconfigured(.{ .width = sz.width, .height = sz.height, .fps = a.fps, .display = a.display, .rebase_ladder = false, .why = .color }, a.be.clock.now());
    }

    fn applyChanges(a: *HostApp, lock: ?Lock) void {
        a.syncCaptureHdr(lock);
        const now = a.be.clock.now();
        var dl: [core.display.DisplayList.max_displays]api.DisplayInfo = undefined;
        const listed: ?usize = if (a.opts.display_poll_us > 0 and now >= a.next_display_poll) blk: {
            a.next_display_poll = now + a.opts.display_poll_us;
            break :blk a.be.capture.displays(&dl) catch null;
        } else null;
        if (lock) |l| l.lock();
        if (listed) |n| a.s.setDisplays(dl[0..n], now);
        const sel = a.s.takeSelect();
        const rung = a.s.takeReconfigure();
        if (lock) |l| l.unlock();
        if (sel) |q| return a.applySelect(q, lock);
        if (rung) |r| a.applyRung(r, lock);
    }

    fn applySelect(a: *HostApp, q: core.display.SelectDisplay, lock: ?Lock) void {
        const id = if (q.display == core.display.keep_display) a.display else q.display;
        const fps = if (q.max_fps != 0) @min(a.opts.fps, q.max_fps) else a.opts.fps;
        // Never past what the client's hello said its decoder takes.
        if (lock) |l| l.lock();
        const m = a.s.clientMax(q.max_width, q.max_height);
        if (lock) |l| l.unlock();
        a.cap = .{ .width = m.width, .height = m.height, .fps = q.max_fps };
        const sz: ?api.Size = if (a.displaySize(id)) |full| blk: {
            const f = core.display.fit(full.width, full.height, m.width, m.height);
            // Its own size: capture follows the display's mode. Else ask capture to scale.
            const native = f.width == full.width and f.height == full.height;
            break :blk a.restart(id, if (native) 0 else f.width, if (native) 0 else f.height, fps) catch null;
        } else null;
        if (lock) |l| l.lock();
        defer if (lock) |l| l.unlock();
        const now = a.be.clock.now();
        if (sz) |s| {
            a.s.onReconfigured(.{ .width = s.width, .height = s.height, .fps = fps, .display = id, .request = q.request }, now);
        } else {
            a.stats.reconfigure_errors += 1;
            a.s.onSelectFailed(q.request, now);
        }
    }

    fn applyRung(a: *HostApp, r: core.rate.ladder.Rung, lock: ?Lock) void {
        // The ladder's top rung is the capture's top size; anything below it is scaled.
        const top = a.s.ladder.rungs[0];
        const native = r.width == top.width and r.height == top.height and a.cap.width == 0 and a.cap.height == 0;
        if (lock) |l| l.lock();
        const tracker = a.s.sharpTracker();
        if (lock) |l| l.unlock();
        // The tracker is only touched on this (the encode) thread outside the lock.
        if (tracker) |t| a.sharp.beforeStep(a.s.gpa, a.be.capture, t);
        const sz = a.restart(a.display, if (native) 0 else r.width, if (native) 0 else r.height, r.fps) catch {
            a.stats.reconfigure_errors += 1;
            a.sharp.pending = false;
            return;
        };
        if (lock) |l| l.lock();
        defer if (lock) |l| l.unlock();
        a.s.onReconfigured(.{ .width = sz.width, .height = sz.height, .fps = r.fps, .display = a.display, .rebase_ladder = false, .why = .ladder }, a.be.clock.now());
    }

    /// Run every stage once, without blocking.
    pub fn tick(a: *HostApp) void {
        a.network(a.be.clock.now());
        if (!a.s.streaming()) return;
        a.applyChanges(null);
        const f = (a.grab(0, null) catch |e| return a.onCaptureError(e, null)) orelse return;
        defer a.be.capture.release(&f);
        a.encodeOne(&f, null);
    }

    /// A capture error. `error.Closed` while sharing a window: the window is gone, so
    /// there is nothing left to stream; leave, and the client hears why. Anything else
    /// (or a display, which a restart may bring back) is retried by the caller.
    fn onCaptureError(a: *HostApp, e: api.Error, lock: ?Lock) void {
        if (e != error.Closed or a.window == 0) return;
        if (lock) |l| l.lock();
        defer if (lock) |l| l.unlock();
        if (a.s.ended()) return;
        log.info("the shared window closed; ending the session", .{});
        a.s.closeFor(a.be.clock.now(), .source_closed, "the shared window closed");
    }

    pub fn nextWake(a: *const HostApp, now: Micros) Micros {
        return a.s.nextWake(now);
    }

    pub fn done(a: *const HostApp) bool {
        return a.s.ended();
    }

    /// Network thread here, capture+encode on its own thread, until the session ends.
    pub fn runThreaded(a: *HostApp, io: Io) !void {
        var mu: Io.Mutex = .init;
        return a.runThreadedWith(io, .{ .mu = &mu, .io = io }, null);
    }

    /// `runThreaded` under the caller's lock, which the caller also takes around its own
    /// calls into the session, with `hook` run under it after every network step.
    pub fn runThreadedWith(a: *HostApp, io: Io, lock: Lock, hook: ?Hook) !void {
        var stop: std.atomic.Value(bool) = .init(false);
        var media = try io.concurrent(hostMedia, .{ a, lock, &stop });
        defer {
            stop.store(true, .release);
            media.await(io);
        }
        netLoop(HostApp, a, io, lock, hook);
    }

    fn hostMedia(a: *HostApp, lock: Lock, stop: *std.atomic.Value(bool)) void {
        while (!stop.load(.acquire)) {
            lock.lock();
            const live = a.s.streaming();
            lock.unlock();
            if (!live) {
                lock.io.sleep(.fromMilliseconds(2), .awake) catch {};
                continue;
            }
            a.applyChanges(lock);
            const interval = @divTrunc(1_000_000, @as(Micros, @max(a.fps, 1)));
            const f = (a.grab(interval, lock) catch |e| {
                a.onCaptureError(e, lock);
                lock.io.sleep(.fromMilliseconds(2), .awake) catch {};
                continue;
            }) orelse continue;
            a.encodeOne(&f, lock);
            a.be.capture.release(&f);
        }
    }
};

pub const ClientOptions = struct {
    mode: api.PresentMode = .lowest_latency,
    windowed: bool = true,
    session: client_session.Config = .{},
    /// Content identity for the freeze detector, from the presented frame. Default: frame id.
    content_ctx: ?*anyopaque = null,
    contentFn: ?*const fn (ctx: ?*anyopaque, f: *const api.DecodedFrame) u64 = null,
    overlay_interval_us: Micros = 100_000,
    /// Play the audio stream into the backend's sink, if it has one.
    audio: bool = true,
    /// The reliable control stream next to the pipe (spec/control-v0.md). Null: no
    /// control channel, so no clipboard sync.
    control_stream: ?pipe_mod.ByteStream = null,
    /// The system clipboard to sync over the control channel (platform/clipboard).
    clipboard: ?clipboard.Clipboard = null,
    clipboard_poll_us: Micros = 250_000,
    /// Scripted display selects, by time since streaming started (tests and `telecons peer`).
    switches: []const Switch = &.{},
};

pub const Switch = struct { after_us: Micros, display: u32 };

pub const ClientApp = struct {
    be: api.ClientBackend,
    s: ClientSession,
    opts: ClientOptions,
    configured: bool = false,
    quit: bool = false,
    overlay: api.Overlay = .{ .telemetry = .{} },
    next_overlay: Micros = 0,
    audio: ?*ClientAudio = null,
    /// Multi-user presence line for the overlay (`setPresence`).
    presence_buf: [80]u8 = undefined,
    presence_len: u8 = 0,
    clip: ?clipsync.Sync = null,
    streaming_since: ?Micros = null,
    next_switch: usize = 0,
    stats: struct { decode_errors: u64 = 0, present_errors: u64 = 0 } = .{},

    /// The overlay's multi-user line (`core.multi.View.presence`); empty for none.
    pub fn setPresence(a: *ClientApp, text: []const u8) void {
        const n = @min(text.len, a.presence_buf.len);
        @memcpy(a.presence_buf[0..n], text[0..n]);
        a.presence_len = @intCast(n);
    }

    pub fn init(gpa: std.mem.Allocator, be: api.ClientBackend, o: ClientOptions, p: pipe_mod.PacketPipe) !ClientApp {
        var cfg = o.session;
        const caps = be.decoder.caps();
        cfg.codecs = caps.codecs;
        cfg.formats = api.effectiveFormats(caps.codecs, caps.coded);
        cfg.display = be.display;
        // Tiles only where the presenter can composite them.
        cfg.tiles = cfg.tiles and be.presenter.hasTiles();
        // Keep-sharp only where the decoder (an app's) keeps the copy.
        cfg.sharp = cfg.sharp and caps.sharp;
        var au: ?*ClientAudio = null;
        if (o.audio) if (be.audio) |sink| {
            au = try ClientAudio.init(gpa, sink);
            cfg.audio_ctx = au;
            cfg.onAudio = ClientAudio.onAudio;
        };
        errdefer if (au) |x| x.deinit();
        var app: ClientApp = .{ .be = be, .s = try ClientSession.init(gpa, cfg, p), .opts = o, .audio = au };
        errdefer app.s.deinit();
        if (o.control_stream) |cs| try app.s.control.attach(cs);
        if (o.clipboard) |cb| app.clip = .{ .cb = cb, .interval_us = o.clipboard_poll_us };
        return app;
    }

    pub fn deinit(a: *ClientApp) void {
        a.s.deinit();
        if (a.audio) |au| au.deinit();
    }

    fn network(a: *ClientApp, now: Micros) void {
        // Input is polled only while streaming: before the host's config there is no one
        // to send it to, and the source keeps (or drops) it by its own rules.
        if (a.be.input) |src| if (a.s.state == .streaming) {
            var evs: [64]api.InputEvent = undefined;
            const n = src.poll(&evs) catch 0;
            for (evs[0..n]) |e| {
                if (e.what == .quit) a.quit = true else a.s.onInput(e);
            }
        };
        if (a.quit) a.s.close(now);
        if (a.s.state == .streaming) {
            const t0 = a.streaming_since orelse blk: {
                a.streaming_since = now;
                break :blk now;
            };
            const sw = a.opts.switches;
            while (a.next_switch < sw.len and now - t0 >= sw[a.next_switch].after_us) : (a.next_switch += 1)
                a.s.selectDisplay(sw[a.next_switch].display, 0, 0, 0, now);
        }
        a.s.step(now);
        if (a.clip) |*y| y.pump(a.s.gpa, &a.s.control, now);
        if (a.audio) |au| if (a.s.state == .streaming) au.render(a.be.clock.now());
    }

    /// Configure the decoder and presenter once the host's config is in. Later changes
    /// (mid-stream configs, or a multi-user host re-picking the format) reach `configureFor`
    /// frame by frame through `takeDecoderConfig`.
    fn configure(a: *ClientApp) bool {
        if (a.configured) return true;
        const c = a.s.config orelse return false;
        if (!a.configureFor(c)) return false;
        a.configured = true;
        return true;
    }

    /// Decoder and presenter for `c` (first config, or a mid-stream one: the decoder
    /// starts afresh, the window keeps going at the new size).
    fn configureFor(a: *ClientApp, c: @import("wire.zig").Config) bool {
        a.be.decoder.configure(.{ .codec = c.codec, .width = c.width, .height = c.height, .format = c.format }) catch {
            a.s.close(a.be.clock.now());
            return false;
        };
        a.be.presenter.configure(.{ .width = c.width, .height = c.height, .mode = a.opts.mode, .windowed = a.opts.windowed, .format = c.format }) catch {
            a.s.close(a.be.clock.now());
            return false;
        };
        a.s.decoderConfigured(c);
        return true;
    }

    /// Decode and present one frame. Returns false when there was none.
    fn mediaOne(a: *ClientApp, lock: ?Lock) bool {
        if (lock) |l| l.lock();
        const ok = a.configure();
        var au_ = if (ok) a.s.nextAccessUnit() else null;
        if (au_ != null) if (a.s.takeDecoderConfig()) |c| {
            if (!a.configureFor(c)) au_ = null;
        };
        const now = a.be.clock.now();
        if (now >= a.next_overlay) {
            a.overlay = a.s.overlay(now);
            a.overlay.presence = a.presence_buf[0..a.presence_len];
            a.next_overlay = now + a.opts.overlay_interval_us;
        }
        const ov = a.overlay;
        var au = au_ orelse {
            if (lock) |l| l.unlock();
            return false;
        };
        const plan = a.s.sharpPlan(au.frame_id);
        if (lock) |l| l.unlock();
        if (plan) |*p| au.sharp = p;
        const r = a.be.decoder.decode(&au);
        const decoded_at = a.be.clock.now();
        const df = r catch {
            a.stats.decode_errors += 1;
            if (lock) |l| l.lock();
            a.s.onDecoded(au.frame_id, false, decoded_at);
            a.s.sharpUndo();
            if (lock) |l| l.unlock();
            return true;
        } orelse {
            if (lock) |l| l.lock();
            a.s.sharpUndo();
            if (lock) |l| l.unlock();
            return true;
        };
        defer a.be.decoder.release(&df);
        if (lock) |l| l.lock();
        const tu = a.s.tilePresent(au.frame_id);
        if (lock) |l| l.unlock();
        if (tu) |u| a.be.presenter.tiles(&u) catch {
            a.stats.present_errors += 1;
        };
        const pr = a.be.presenter.present(&df, &ov);
        const content = if (a.opts.contentFn) |f| f(a.opts.content_ctx, &df) else df.frame_id;
        if (lock) |l| l.lock();
        defer if (lock) |l| l.unlock();
        a.s.onDecoded(au.frame_id, true, df.decoded_us);
        if (pr) |p| a.s.onPresented(au.frame_id, p.presented_us, content) else |_| {
            a.stats.present_errors += 1;
        }
        return true;
    }

    pub fn tick(a: *ClientApp) void {
        a.network(a.be.clock.now());
        while (a.mediaOne(null)) {}
    }

    pub fn nextWake(a: *ClientApp, now: Micros) Micros {
        return a.s.nextWake(now);
    }

    pub fn done(a: *const ClientApp) bool {
        return a.s.ended();
    }

    pub fn runThreaded(a: *ClientApp, io: Io) !void {
        var mu: Io.Mutex = .init;
        return a.runThreadedWith(io, .{ .mu = &mu, .io = io }, null);
    }

    /// As `HostApp.runThreadedWith`.
    pub fn runThreadedWith(a: *ClientApp, io: Io, lock: Lock, hook: ?Hook) !void {
        var stop: std.atomic.Value(bool) = .init(false);
        var media = try io.concurrent(clientMedia, .{ a, lock, &stop });
        defer {
            stop.store(true, .release);
            media.await(io);
        }
        netLoop(ClientApp, a, io, lock, hook);
    }

    fn clientMedia(a: *ClientApp, lock: Lock, stop: *std.atomic.Value(bool)) void {
        while (!stop.load(.acquire)) {
            if (!a.mediaOne(lock)) lock.io.sleep(.fromMicroseconds(500), .awake) catch {};
        }
    }
};

// ---------------------------------------------------------------------------
// Audio stage glue

/// The host's audio: 10 ms of PCM from the source at a time, through Opus and the audio
/// sender, onto the session's audio stream.
pub const HostAudio = struct {
    gpa: std.mem.Allocator,
    src: api.AudioSource,
    stage: audio_stage.HostAudio,
    channels: u8,
    out: audio_stage.HostAudio.Out = .{},
    pcm: [frame_samples * 2]f32 = undefined,
    fill: usize = 0,
    first_us: Micros = 0,
    stats: struct { frames: u64 = 0, datagrams: u64 = 0, errors: u64 = 0 } = .{},

    pub const frame_samples = 480;

    pub fn init(gpa: std.mem.Allocator, src: api.AudioSource) !*HostAudio {
        const fmt = try src.start(.{});
        errdefer src.stop();
        if (fmt.rate != api.audio_rate or fmt.channels == 0 or fmt.channels > 2) return error.Unsupported;
        const h = try gpa.create(HostAudio);
        errdefer gpa.destroy(h);
        h.* = .{ .gpa = gpa, .src = src, .channels = fmt.channels, .stage = try audio_stage.HostAudio.init(gpa, .{ .encoder = .{ .channels = fmt.channels }, .frame_samples = frame_samples }) };
        return h;
    }

    pub fn deinit(h: *HostAudio) void {
        h.src.stop();
        h.stage.deinit(h.gpa);
        h.gpa.destroy(h);
    }

    /// The session stamps the envelope seq when it sends, so the stage's is a placeholder.
    fn noSeq(_: void) u32 {
        return 0;
    }

    /// Read what the source has, encode every complete frame, send it while streaming.
    /// `s` is a `HostSession` or a `MultiHost` (which sends to every streaming client).
    pub fn pump(h: *HostAudio, s: anytype, now: Micros) void {
        const want = @as(usize, frame_samples) * h.channels;
        while (true) {
            const c = h.src.read(h.pcm[h.fill..want], 0) catch {
                h.stats.errors += 1;
                return;
            };
            if (c.frames == 0) return;
            if (h.fill == 0) h.first_us = c.time_us;
            h.fill += c.frames * h.channels;
            if (h.fill < want) continue;
            h.fill = 0;
            if (!s.streaming()) continue;
            h.stage.encode(h.pcm[0..want], @intCast(@max(0, h.first_us)), {}, noSeq, &h.out) catch {
                h.stats.errors += 1;
                continue;
            };
            h.stats.frames += 1;
            for (0..h.out.n) |i| {
                const dg = h.out.datagram(i);
                var d = proto.wire.Decoder.init(dg);
                const env = proto.Envelope.decode(&d) catch unreachable;
                s.sendAudio(env.kind, dg[proto.Envelope.size..], now);
                h.stats.datagrams += 1;
            }
        }
    }
};

/// The client's audio: datagrams into the jitter buffer, and frames out of it into the
/// sink whenever the sink holds less than `low_water` frames.
pub const ClientAudio = struct {
    gpa: std.mem.Allocator,
    sink: api.AudioSink,
    stage: audio_stage.ClientAudio,
    channels: u8,
    /// One rendered frame (up to 60 ms stereo), and how much of it the sink has taken.
    buf: [audio_stage.ClientAudio.max_frame_samples * 2]f32 = undefined,
    pending: []const f32 = &.{},
    stats: struct { received: u64 = 0, rendered: u64 = 0, errors: u64 = 0 } = .{},
    /// Adaptive jitter buffer: the receiver's target starts at its configured value and
    /// grows by `late_step_us` for each frame that arrives after its slot played (network
    /// jitter beyond the target), up to `max_target_us`; after `calm_us` without one it
    /// shrinks by `calm_step_us`, back down to the start.
    target_min_us: Micros = 0,
    last_late: u64 = 0,
    calm_since: ?Micros = null,

    pub const low_water = 480;
    pub const late_step_us: Micros = 10_000;
    pub const calm_step_us: Micros = 5_000;
    pub const calm_us: Micros = 10_000_000;
    pub const max_target_us: Micros = 100_000;

    fn init(gpa: std.mem.Allocator, sink: api.AudioSink) !*ClientAudio {
        const fmt = try sink.start(.{});
        errdefer sink.stop();
        if (fmt.rate != api.audio_rate or fmt.channels == 0 or fmt.channels > 2) return error.Unsupported;
        const c = try gpa.create(ClientAudio);
        errdefer gpa.destroy(c);
        c.* = .{ .gpa = gpa, .sink = sink, .channels = fmt.channels, .stage = try audio_stage.ClientAudio.init(gpa, fmt.channels, .{}) };
        c.target_min_us = c.stage.rx.cfg.target_us;
        return c;
    }

    fn deinit(c: *ClientAudio) void {
        c.sink.stop();
        c.stage.deinit(c.gpa);
        c.gpa.destroy(c);
    }

    fn onAudio(ctx: ?*anyopaque, env: proto.Envelope, payload: []const u8, recv_us: Micros) void {
        const c: *ClientAudio = @ptrCast(@alignCast(ctx.?));
        c.stats.received += 1;
        c.stage.onMessage(env, payload, recv_us);
    }

    fn adapt(c: *ClientAudio, now: Micros) void {
        const cfg = &c.stage.rx.cfg;
        const late = c.stage.rx.stats.late;
        const since = c.calm_since orelse now;
        if (late > c.last_late) {
            c.last_late = late;
            cfg.target_us = @min(cfg.target_us + late_step_us, max_target_us);
            c.calm_since = now;
        } else if (now - since >= calm_us) {
            cfg.target_us = @max(cfg.target_us - calm_step_us, c.target_min_us);
            c.calm_since = now;
        } else if (c.calm_since == null) c.calm_since = now;
    }

    /// The receiver's current jitter target.
    pub fn targetUs(c: *const ClientAudio) Micros {
        return c.stage.rx.cfg.target_us;
    }

    fn render(c: *ClientAudio, now: Micros) void {
        c.adapt(now);
        while (true) {
            if (c.pending.len > 0) {
                const n = c.sink.write(c.pending) catch {
                    c.stats.errors += 1;
                    c.pending = &.{};
                    return;
                };
                c.pending = c.pending[n * c.channels ..];
                if (c.pending.len > 0) return;
            }
            if (c.sink.queued() >= low_water) return;
            const r = c.stage.render(now, &c.buf) catch {
                c.stats.errors += 1;
                return;
            };
            if (r.samples == 0) return;
            c.stats.rendered += 1;
            c.pending = c.buf[0 .. r.samples * c.channels];
        }
    }

    pub fn bufferStats(c: *const ClientAudio) @TypeOf(c.stage.rx.stats) {
        return c.stage.rx.stats;
    }
};

/// Called under the session lock after each network step (the C ABI's event checks).
pub const Hook = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque) void,
};

pub const Lock = struct {
    mu: *Io.Mutex,
    io: Io,

    pub fn lock(l: Lock) void {
        l.mu.lockUncancelable(l.io);
    }
    pub fn unlock(l: Lock) void {
        l.mu.unlock(l.io);
    }
};

/// The network thread: step the session, sleep until it next has work (at most 1 ms, since
/// datagrams can arrive any time and the pipes have no wakeup handle yet).
fn netLoop(comptime App: type, a: *App, io: Io, lock: Lock, hook: ?Hook) void {
    while (true) {
        lock.lock();
        a.network(a.be.clock.now());
        if (hook) |h| h.f(h.ctx);
        const done = a.s.ended();
        const now = a.be.clock.now();
        const wait = a.s.nextWake(now) - now;
        lock.unlock();
        if (done) return;
        if (wait > 0) io.sleep(.fromMicroseconds(@min(wait, 1000)), .awake) catch {};
    }
}
