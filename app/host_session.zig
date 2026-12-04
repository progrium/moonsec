//! Host side of a streaming session: the network stage of the host app.
//!
//! Sans-I/O like the core. `step(now)` drains the pipe and runs timers; the app's
//! capture/encode stage calls `encodeParams` before each encode and `onEncoded` (or
//! `onEncodeDropped`) after, and the input stage takes actions with `popAction`. Under
//! threads the app holds one lock around every call; capture and encode run outside it.
//!
//! Host to client: video shards (packetized frames, NACKed shards resent from history),
//! config, clock pongs, input acks, bye. Client to host: hello, transport feedback (to the
//! rate controller, which sets pacing), NACKs, frame acks (to core/recovery), clock pings
//! and reports, input events, bye.
//!
//! With `loss_policy` on, `core.media.Policy` picks the loss recovery per path: NACK on
//! short RTTs, Reed-Solomon parity sized from transport-feedback loss on long ones, and
//! relay mode (no FEC, caps for the rate ladder) on relayed paths. `lossDecision` is the
//! current choice. Off, every NACK is answered and no parity is sent (Phase 2).
//!
//! Path changes and drops (Phase 3): when the pipe reports the selected path stalled (no
//! ack progress), video stops going out, since it would only be lost or queue up stale
//! behind a dead path; when acks resume or the path changes, the next frame is a recovery
//! frame. A path change also restarts the rate controller's delay and capacity estimates,
//! and a new connection (a reconnecting pipe's `conn_epoch`) gets the pacing rate again.
//! With a pipe that can reconnect, silence ends the session only after
//! `reconnect_timeout_us`, so the client has time to come back.
//!
//! Phase 2 runs at a fixed encoder bitrate. The rate controller still runs on the client's
//! feedback for pacing and the overlay: the pipe paces at its rate, but never below
//! `pace_floor` × the bitrate, so a frame always leaves faster than the encoder makes it.
//!
//! Displays and mid-stream configs (Phase 5): the app hands the session its display list
//! (`setDisplays`); the session sends it to the client, and the client's `select_display`
//! waits in `takeSelect` for the app to apply (restart capture on that display, at most
//! the client's size and frame rate). Every change of size, frame rate or display (a
//! select, a ladder step, the host's own display changing mode) goes through
//! `onReconfigured`: a new config epoch that takes effect at the next frame, which is an
//! IDR. The config and display list are repeated until the client acks them.
//!
//! With `rate_control` (Phase 3) the controller drives the encoder through the ladder
//! (core/rate/ladder.zig): bitrate changes go out in `EncodeParams.bitrate_bps`, and
//! resolution or frame-rate steps wait in `takeReconfigure` for the app to apply with
//! `Encoder.configure`. With `loss_policy`, relay mode's caps and the FEC share bound it (`setLimits` otherwise). Every frame also goes
//! through `Controller.onFrame`, so probe frames leave at the probe rate.
//!
//! Multi-user (app/multi_host.zig): with `shared`, the session is one client's peer of a
//! `MultiHost` that owns the encoder side. The peer keeps its own pipe, pacing, rate
//! estimate, NACK/FEC policy, stall handling and input stream; recovery (`rec`) is the
//! multi host's, acks go through its `AckJoin`, and frames arrive through `sendFrame`.
const std = @import("std");
const core = @import("core");
const api = @import("platform");
const pipe_mod = @import("pipe");
const wire = @import("wire.zig");
const control = @import("control.zig");
const pathlog = @import("pathlog.zig");

const proto = core.proto;
const media = core.media;
const ratelog = @import("ratelog.zig");
const rate = core.rate;
const recovery = core.recovery;
const telemetry = core.telemetry;
const clock = core.clock;
const refine = core.refine;
const PacketPipe = pipe_mod.PacketPipe;
const Micros = i64;

/// What a host streams, which sets the rate controller's encoder share.
pub const Content = enum {
    /// Desktop work: the most bitrate (sharpest text and video) at about a frame interval
    /// of transport delay per frame, with idle refinement and tiles for still text.
    desktop,
    /// Games and other latency-first content: about 30% less bitrate for about 40% less
    /// frame delay (S11: 16 ms to 10 ms frame p50 at 60 fps).
    game,

    /// The encoder share for this content (`Config.encoder_share` overrides it).
    pub fn encoderShare(c: Content) f64 {
        return switch (c) {
            .desktop => 1.0,
            .game => 0.7,
        };
    }
};

pub const Config = struct {
    /// The codec and format to stream, and the encoder is configured with. With
    /// `negotiate`, only the start: each hello picks them anew.
    codec: api.Codec = .passthrough,
    format: api.VideoFormat = .{},
    /// Pick codec and format per client from the encoder's caps, the hello and the host's
    /// preferences (platform/format.zig). Null: `codec` and `format` are fixed, and a
    /// client that cannot decode them is turned away.
    negotiate: ?Negotiate = null,
    width: u32,
    height: u32,
    fps: u32 = 60,
    bitrate_bps: u64 = 10_000_000,
    slices: u8 = 4,
    /// The display being streamed (`DisplayInfo.id`).
    display: u32 = 0,
    /// The encoder has long-term references (`EncoderCaps.ltr`).
    ltr: bool = true,
    /// Apply a pacing rate to the pipe.
    pace: bool = true,
    /// Drive the encoder bitrate from the rate controller through the ladder, starting
    /// at `bitrate_bps`. Off: `bitrate_bps` is fixed, as in Phase 2.
    rate_control: bool = false,
    /// What is on screen, for the rate controller's encoder share (`encoderShare`).
    content: Content = .desktop,
    /// The share of the rate controller's target the encoder sends, in (0, 1]; null: by
    /// `content`. Frame transport time is about this share x the target's share of the
    /// link x the frame interval (S11), so a lower share trades bitrate for frame delay.
    encoder_share: ?f64 = null,
    /// The pipe never paces below this × the encoder bitrate: a frame then takes at most
    /// 1/pace_floor of a frame interval to leave. The controller's rate (link capacity
    /// from frame trains) is used when it is higher.
    pace_floor: f64 = 4.0,
    /// Shards kept for retransmission, by age.
    retransmit_age_us: u64 = 250_000,
    /// A shard is resent at most once per this long, however many NACKs name it: after an
    /// outage the NACKs repeat every RTT while the resends are still queued in the pacer.
    retransmit_interval_us: u64 = 20_000,
    /// Choose NACK, FEC or relay mode per path (`core.media.policy`).
    loss_policy: bool = false,
    policy: media.policy.Config = .{},
    /// End the session when nothing arrives from the client for this long.
    peer_timeout_us: Micros = 5_000_000,
    /// ...or this long when the pipe can reconnect (the client redials after a drop).
    reconnect_timeout_us: Micros = 60_000_000,
    /// End a session whose client never says hello within this long. Without it a
    /// connection that goes quiet before its hello (a client that redials as it quits)
    /// would hold a client slot until the host stops, and with `--max-clients 1` every
    /// other device would be turned away.
    hello_timeout_us: Micros = 10_000_000,
    /// Hold video while the pipe reports the selected path stalled, and send a recovery
    /// frame when it recovers (see the file comment).
    pause_on_stall: bool = true,
    /// A stall reported this soon after a path change is the new path's backlog of probes
    /// and keep-alives (S5c lab: ~90 ms after a switch to the relay), not a dead path.
    stall_grace_us: Micros = 250_000,
    /// Repeat an unacked config or display list this often (plus the RTT).
    config_resend_us: Micros = 100_000,
    /// Byes sent when leaving, `bye_interval_us` apart.
    byes: u8 = 3,
    bye_interval_us: Micros = 20_000,
    /// One client's peer of a `MultiHost` (see the file comment): `rec` is shared and not
    /// owned, frame acks go through `join`, the multi host runs the ladder and the encoder.
    shared: bool = false,
    /// The reliable control channel (spec/control-v0.md): clipboard and the features built
    /// on it. It runs once the app attaches a stream (`control.attach`).
    control: control.Config = .{},
    /// Offer lossless tiles (core/refine) to clients that advertise them. With `shared`,
    /// the multi host owns the engine and hands it over with `setTileEngine`.
    tiles: bool = false,
    tile_engine: refine.host.Config = .{},
    tile_peer: refine.host.PeerConfig = .{},
    /// No tiles on a relayed path below this target rate.
    tile_relay_min_bps: f64 = 2_000_000,
    /// Send keep-sharp metadata (core/sharp, spec/sharp-v0.md) to clients that ask: per
    /// frame, its quality and the cells it changed in the stream's top-size space. With
    /// `shared`, the multi host owns the tracker and hands it over with `setSharpTracker`.
    sharp: bool = false,

    /// The encoder's share of the rate controller's target: `encoder_share` clamped to
    /// [0.3, 1], else `content`'s.
    pub fn encoderShare(c: Config) f64 {
        const v = c.encoder_share orelse return c.content.encoderShare();
        if (!(v > 0)) return c.content.encoderShare();
        return std.math.clamp(v, 0.3, 1.0);
    }
};

pub const Negotiate = struct {
    /// What the encoder offers (`api.effectiveFormats` of its caps).
    encoder: api.FormatCaps,
    preference: api.format.Preference,
};

/// A codec and format for the app to configure the encoder with (`takeFormat`).
pub const FormatChange = struct { codec: api.Codec, format: api.VideoFormat };

pub const State = enum { waiting, streaming, ended };

pub const End = enum { none, client_bye, peer_timeout, pipe_closed, closed, failed };

pub const Stats = struct {
    frames: u64 = 0,
    keyframes: u64 = 0,
    refreshes: u64 = 0,
    encode_drops: u64 = 0,
    repeats: u64 = 0,
    /// Idle-refinement frames sent (video flag `refine`), counted in `repeats` too.
    refines: u64 = 0,
    bytes: u64 = 0,
    shards: u64 = 0,
    parity_shards: u64 = 0,
    nacks: u64 = 0,
    /// NACKs not answered because the policy said FEC only.
    nacks_ignored: u64 = 0,
    retransmits: u64 = 0,
    feedback: u64 = 0,
    frame_acks: u64 = 0,
    recovery_requests: u64 = 0,
    pings: u64 = 0,
    inputs_applied: u64 = 0,
    /// Input events dropped because the device lacks the input permission.
    inputs_denied: u64 = 0,
    hellos: u64 = 0,
    sessions: u64 = 0,
    /// Times a hello changed the codec or format.
    format_changes: u64 = 0,
    /// The pipe's selected path changed / its connection was replaced.
    path_changes: u64 = 0,
    reconnects: u64 = 0,
    /// Times video was held for a stalled path, and the frames not sent meanwhile.
    stall_pauses: u64 = 0,
    stall_frames: u64 = 0,
    /// Longest hold, us.
    stall_longest_us: Micros = 0,
    /// Mid-stream configs (epochs after the first), of which display switches and
    /// changes the host's display made; display selects from the client; repeats of an
    /// unacked config or display list.
    reconfigures: u64 = 0,
    display_switches: u64 = 0,
    mode_changes: u64 = 0,
    selects: u64 = 0,
    config_resends: u64 = 0,
    display_lists: u64 = 0,
    malformed: u64 = 0,
    unknown: u64 = 0,
    /// Lossless tiles: damage messages, tile pieces and their bytes, acks and resyncs.
    tile_damage: u64 = 0,
    /// Keep-sharp messages sent.
    sharp_messages: u64 = 0,
    tile_pieces: u64 = 0,
    tile_bytes: u64 = 0,
    tile_acks: u64 = 0,
    tile_resyncs: u64 = 0,
};

/// A change the app applied to capture and encoder (`onReconfigured`).
pub const Reconfigured = struct {
    width: u32,
    height: u32,
    fps: u32,
    display: u32,
    /// The client's select this answers, if any.
    request: ?u32 = null,
    /// The new size is the top of the rate ladder (a new display, a mode change, a client
    /// cap); false for a ladder step, which keeps the ladder where it is.
    rebase_ladder: bool = true,
    /// `.color`: capture switched between SDR and HDR for the negotiated format.
    why: enum { select, ladder, mode, color } = .select,
};

const display_mod = core.display;
const DisplayInfo = display_mod.DisplayInfo;

const Pending = struct { action: core.input.Action, time: Micros };

pub const HostSession = struct {
    gpa: std.mem.Allocator,
    /// The control channel; the app attaches its stream and feeds the clipboard.
    control: control.Control,
    cfg: Config,
    pipe: PacketPipe,
    state: State = .waiting,
    end: End = .none,
    reason: []const u8 = "",
    /// The reason our byes carry (`closeFor`), or the client's bye said (`client_bye`).
    bye_reason: wire.ByeReason = .done,
    stats: Stats = .{},
    path: pipe_mod.PathStats = .{},

    seq: u64 = 0,
    nonce: ?u32 = null,
    last_rx_us: ?Micros = null,
    /// When `step` first ran (`hello_timeout_us` counts from it).
    first_step_us: ?Micros = null,
    next_frame_id: u32 = 0,
    in_encoder: bool = false,
    byes_left: u8 = 0,
    next_bye: Micros = 0,
    close_why: []const u8 = "closed",
    last_pacing: u64 = 0,
    /// Host minus client clock, from the client's reports.
    offset: ?Micros = null,

    /// Path and connection the pipe last reported (null until the first stats).
    path_epoch: ?u32 = null,
    conn_epoch: u32 = 0,
    /// Video held for a stalled path since this time; the first frame not sent.
    paused_at: ?Micros = null,
    paused_from: ?u32 = null,
    log: pathlog.Log = .{},
    path_changed_at: ?Micros = null,

    packetizer: media.Packetizer = .{},
    parity_buf: *media.ParityBuffer,
    policy: media.Policy,
    decision: ?media.policy.Decision = null,
    history: media.History,
    ctl: *rate.Controller,
    ladder: rate.Ladder,
    limits: rate.ladder.Limits = .{},
    /// The encoder's bitrate now, and a change not yet handed to it.
    bitrate_bps: u64,
    pending_bitrate: u64 = 0,
    pending_reconfigure: ?rate.ladder.Rung = null,
    /// Logs the controller's rate cuts by cause (app/ratelog.zig).
    cut_watch: ratelog.CutWatch = .{},
    /// The codec and format being streamed (and named in config), and a change the
    /// encoder has not been configured with yet.
    codec: api.Codec,
    format: api.VideoFormat,
    pending_format: bool = false,
    /// With `cfg.shared`: what the client's last hello said it decodes and shows, and that
    /// hello, held until the multi host has picked the format every member can take
    /// (`setFormat`, then `answerHello`).
    client: ?api.format.Member = null,
    hello: ?wire.Hello = null,
    rec: *recovery.Host,
    input_rx: core.input.Receiver = .{},
    actions: std.Deque(Pending) = .empty,
    tele: *telemetry.Telemetry(512),
    /// With `cfg.shared`: the multi host's ack intersection and this peer's member bit.
    join: ?*core.multi.AckJoin = null,
    join_bit: u5 = 0,

    /// Config epoch and its first frame; what the client acked.
    epoch: u32 = 0,
    first_frame: u32 = 0,
    acked_epoch: ?u32 = null,
    /// Newest select applied (0 = none), and one waiting for the app.
    request_applied: u32 = 0,
    pending_select: ?display_mod.SelectDisplay = null,
    /// The largest picture the client's hello said it takes (0: no cap), for every select
    /// the app applies (`clientMax`): a decoder that tops out at 1080p (an Apple TV HD)
    /// never gets a bigger stream, whatever the display, a later select or the ladder.
    client_max: struct { width: u32 = 0, height: u32 = 0 } = .{},
    displays: [display_mod.DisplayList.max_displays]DisplayInfo = undefined,
    n_displays: usize = 0,
    display_gen: u32 = 0,
    acked_gen: ?u32 = null,
    next_resend: Micros = 0,

    /// Lossless tiles: the engine (owned unless `cfg.shared`), this client's sender, and
    /// whether the client's hello asked for tiles.
    tiles: ?*refine.Engine = null,
    tile_peer: refine.Peer,
    /// Keep-sharp: the tracker (owned unless `cfg.shared`), and whether this client asked.
    sharp: ?*core.sharp.Tracker = null,
    sharp_on: bool = false,
    tiles_on: bool = false,

    pub fn init(gpa: std.mem.Allocator, cfg: Config, p: PacketPipe) !HostSession {
        return initWith(gpa, cfg, p, null);
    }

    /// A `shared` peer: recovery is the multi host's `rec`.
    pub fn initPeer(gpa: std.mem.Allocator, cfg: Config, p: PacketPipe, rec: *recovery.Host, join: *core.multi.AckJoin, bit: u5) !HostSession {
        std.debug.assert(cfg.shared);
        var s = try initWith(gpa, cfg, p, rec);
        s.join = join;
        s.join_bit = bit;
        return s;
    }

    fn initWith(gpa: std.mem.Allocator, cfg: Config, p: PacketPipe, shared_rec: ?*recovery.Host) !HostSession {
        var history = try media.History.init(gpa, .{ .max_age_us = cfg.retransmit_age_us, .min_interval_us = cfg.retransmit_interval_us, .capacity = 8192 });
        errdefer history.deinit(gpa);
        const ctl = try gpa.create(rate.Controller);
        errdefer gpa.destroy(ctl);
        if (cfg.rate_control) {
            const start: f64 = @floatFromInt(cfg.bitrate_bps);
            ctl.reset(.{ .gcc = .{ .start_bps = start, .app_limited_ceil_bps = start }, .fps = @floatFromInt(cfg.fps), .app_share = cfg.encoderShare() });
        } else ctl.reset(.{});
        const ladder = rate.Ladder.init(.{ .width = cfg.width, .height = cfg.height, .fps = cfg.fps });
        const rec = shared_rec orelse blk: {
            const r = try gpa.create(recovery.Host);
            r.* = recovery.Host.init(.{ .ltr = cfg.ltr });
            break :blk r;
        };
        errdefer if (shared_rec == null) gpa.destroy(rec);
        const tele = try gpa.create(telemetry.Telemetry(512));
        errdefer gpa.destroy(tele);
        tele.* = .init();
        const pb = try gpa.create(media.ParityBuffer);
        var control_ = try control.Control.init(gpa, .host, cfg.control);
        errdefer control_.deinit();
        var engine: ?*refine.Engine = null;
        if (cfg.tiles and !cfg.shared) {
            const e = try gpa.create(refine.Engine);
            errdefer gpa.destroy(e);
            e.* = try refine.Engine.init(gpa, cfg.tile_engine, cfg.width, cfg.height, 0);
            engine = e;
        }
        errdefer if (engine) |e| {
            e.deinit();
            gpa.destroy(e);
        };
        var tracker: ?*core.sharp.Tracker = null;
        if (cfg.sharp and !cfg.shared) {
            const t = try gpa.create(core.sharp.Tracker);
            errdefer gpa.destroy(t);
            t.* = try core.sharp.Tracker.init(gpa, cfg.width, cfg.height);
            tracker = t;
        }
        return .{
            .tiles = engine,
            .sharp = tracker,
            .tile_peer = refine.Peer.init(gpa, cfg.tile_peer),
            .gpa = gpa,
            .control = control_,
            .cfg = cfg,
            .pipe = p,
            .history = history,
            .ctl = ctl,
            .ladder = ladder,
            .bitrate_bps = cfg.bitrate_bps,
            .codec = cfg.codec,
            .format = cfg.format,
            .rec = rec,
            .tele = tele,
            .parity_buf = pb,
            .packetizer = .{ .parity_buf = pb },
            .policy = .init(cfg.policy),
        };
    }

    pub fn deinit(s: *HostSession) void {
        s.control.deinit();
        s.tile_peer.deinit();
        if (!s.cfg.shared) if (s.tiles) |e| {
            e.deinit();
            s.gpa.destroy(e);
        };
        if (!s.cfg.shared) if (s.sharp) |t| {
            t.deinit();
            s.gpa.destroy(t);
        };
        s.history.deinit(s.gpa);
        s.gpa.destroy(s.ctl);
        if (!s.cfg.shared) s.gpa.destroy(s.rec);
        s.gpa.destroy(s.tele);
        s.gpa.destroy(s.parity_buf);
        s.actions.deinit(s.gpa);
    }

    pub fn streaming(s: *const HostSession) bool {
        return s.state == .streaming and s.byes_left == 0;
    }

    pub fn ended(s: *const HostSession) bool {
        return s.state == .ended;
    }

    fn finish(s: *HostSession, e: End, why: []const u8) void {
        if (s.state == .ended) return;
        s.state = .ended;
        s.control.close();
        s.end = e;
        s.reason = why;
    }

    /// End the session at once, failed (the app could not go on: the encoder refused).
    pub fn abort(s: *HostSession, why: []const u8) void {
        s.finish(.failed, why);
    }

    /// Leave: send byes, then end.
    pub fn close(s: *HostSession, now: Micros) void {
        s.closeFor(now, .done, "closed");
    }

    /// Leave with a reason the client hears in its bye (`source_closed`: the shared window
    /// went away) and `why` as this side's end reason.
    pub fn closeFor(s: *HostSession, now: Micros, reason: wire.ByeReason, why: []const u8) void {
        if (s.state == .ended or s.byes_left > 0) return;
        s.bye_reason = reason;
        s.close_why = why;
        s.byes_left = s.cfg.byes;
        s.next_bye = now;
        if (s.byes_left == 0) s.finish(.closed, why);
    }

    fn envSeq(s: *const HostSession) u32 {
        return @truncate(s.seq);
    }

    fn sendRaw(s: *HostSession, dg: []const u8) void {
        s.pipe.send(dg) catch |e| switch (e) {
            error.Closed => return s.finish(.pipe_closed, "pipe closed"),
            error.TooLarge => return s.finish(.failed, "datagram too large for the pipe"),
        };
        s.seq += 1;
    }

    fn sendOther(s: *HostSession, stream: proto.StreamId, kind: u8, payload: []const u8, now: Micros) void {
        var buf: [proto.max_datagram]u8 = undefined;
        const dg = wire.message(&buf, stream, kind, s.envSeq(), payload);
        s.ctl.onSent(s.seq, now, @intCast(dg.len), s.next_frame_id, false);
        s.sendRaw(dg);
    }

    fn sendConfig(s: *HostSession, now: Micros) void {
        var b: [wire.Config.len]u8 = undefined;
        (wire.Config{
            .nonce = s.nonce.?,
            .codec = s.codec,
            .format = s.format,
            .slices = s.cfg.slices,
            .fps = @intCast(s.cfg.fps),
            .width = s.cfg.width,
            .height = s.cfg.height,
            .bitrate_bps = s.bitrate_bps,
            .epoch = s.epoch,
            .first_frame = s.first_frame,
            .display = s.cfg.display,
            .request = s.request_applied,
        }).encode(&b);
        s.sendOther(.control_fast, @backingInt(wire.Kind.config), &b, now);
        if (s.n_displays > 0) s.sendDisplayList(now);
        s.next_resend = now + s.cfg.config_resend_us + @max(s.path.rtt_us, 0);
    }

    fn sendDisplayList(s: *HostSession, now: Micros) void {
        var b: [proto.max_datagram - proto.Envelope.size]u8 = undefined;
        const out = (display_mod.DisplayList{ .gen = s.display_gen, .current = s.cfg.display, .displays = s.displays[0..s.n_displays] }).encode(&b) catch unreachable;
        s.sendOther(.control_fast, @backingInt(wire.Kind.display_list), out, now);
        s.stats.display_lists += 1;
    }

    /// The host's displays, from `Capture.displays` (call it again whenever; a list that
    /// differs from the last is sent to the client). At most `DisplayList.max_displays`.
    pub fn setDisplays(s: *HostSession, list: []const DisplayInfo, now: Micros) void {
        const l = list[0..@min(list.len, s.displays.len)];
        if (display_mod.sameList(l, s.displays[0..s.n_displays])) return;
        @memcpy(s.displays[0..l.len], l);
        s.n_displays = l.len;
        s.display_gen +%= 1;
        if (s.state == .streaming and s.nonce != null) s.sendDisplayList(now);
    }

    /// A display select from the client, once, for the app to apply (then `onReconfigured`
    /// with its `request`, or `onSelectFailed`).
    /// A select's size caps (0: none) tightened to what the client's hello allows.
    pub fn clientMax(s: *const HostSession, max_width: u32, max_height: u32) struct { width: u32, height: u32 } {
        return .{ .width = tighter(max_width, s.client_max.width), .height = tighter(max_height, s.client_max.height) };
    }

    fn tighter(a: u32, b: u32) u32 {
        if (a == 0) return b;
        if (b == 0) return a;
        return @min(a, b);
    }

    /// Whether the stream is bigger than the client's hello allows.
    fn overClientMax(s: *const HostSession) bool {
        const m = s.client_max;
        return (m.width != 0 and s.cfg.width > m.width) or (m.height != 0 and s.cfg.height > m.height);
    }

    pub fn takeSelect(s: *HostSession) ?display_mod.SelectDisplay {
        if (!s.canReconfigure()) return null;
        defer s.pending_select = null;
        return s.pending_select;
    }

    /// A new config may start only after a frame of the current one went out: frames carry
    /// no epoch, so two configs starting at the same frame would be ambiguous to a client
    /// that has heard of only the first.
    fn canReconfigure(s: *const HostSession) bool {
        return s.epoch == 0 or s.next_frame_id != s.first_frame;
    }

    /// The app could not apply the select (unknown display, capture failed): the stream
    /// carries on as it was, and the next config tells the client its request is done.
    pub fn onSelectFailed(s: *HostSession, request: u32, now: Micros) void {
        s.request_applied = request;
        if (s.nonce != null) s.sendConfig(now);
    }

    /// The app changed capture and encoder (see `Reconfigured`): a new config epoch from
    /// the next frame on, which is an IDR, sent to the client until it acks.
    pub fn onReconfigured(s: *HostSession, r: Reconfigured, now: Micros) void {
        const switched = r.display != s.cfg.display;
        ratelog.reconfigured(s.cfg.width, s.cfg.height, s.cfg.fps, r.width, r.height, r.fps, switch (r.why) {
            .select => if (switched) "the client switched display" else "the client's size or rate cap",
            .ladder => "rate ladder step",
            .mode => "captured frames changed size (display mode change)",
            .color => "capture switched between SDR and HDR for the stream's format",
        }, r.rebase_ladder);
        s.cfg.width = r.width;
        s.cfg.height = r.height;
        s.cfg.fps = r.fps;
        s.cfg.display = r.display;
        if (r.request) |q| s.request_applied = q;
        s.epoch +%= 1;
        s.first_frame = s.next_frame_id;
        s.stats.reconfigures += 1;
        if (switched) s.stats.display_switches += 1;
        if (r.why == .mode) s.stats.mode_changes += 1;
        if (r.rebase_ladder) {
            s.ladder = rate.Ladder.init(.{ .width = r.width, .height = r.height, .fps = r.fps });
            s.pending_reconfigure = null;
        }
        s.ctl.setFrameRate(@floatFromInt(r.fps));
        if (!s.cfg.shared) if (s.tiles) |e| e.reset(r.width, r.height, s.epoch) catch {
            e.deinit();
            s.gpa.destroy(e);
            s.tiles = null;
        };
        // A ladder step keeps the sharp space (the client's copy stays good); anything else
        // (another display, a mode or colour change) starts a new one.
        if (!s.cfg.shared and r.why != .ladder) if (s.sharp) |t| t.reset(r.width, r.height) catch {
            t.deinit();
            s.gpa.destroy(t);
            s.sharp = null;
        };
        // The decoder is configured afresh at the new size: nothing before this frame is a
        // valid reference.
        if (s.next_frame_id > 0 or s.nonce != null)
            s.rec.onRecoveryRequest(.{ .first_missing = s.next_frame_id, .want_idr = true });
        if (s.nonce != null and s.state == .streaming) s.sendConfig(now);
    }

    pub fn step(s: *HostSession, now: Micros) void {
        s.control.step();
        if (s.state == .ended) return;
        var buf: [2048]u8 = undefined;
        while (s.state != .ended) {
            const r = s.pipe.recv(&buf) catch |e| switch (e) {
                error.Closed => return s.finish(.pipe_closed, "pipe closed"),
                error.BufferTooSmall => {
                    s.stats.malformed += 1;
                    continue;
                },
            };
            const got = r orelse break;
            s.last_rx_us = now;
            s.onDatagram(buf[0..got.len], now);
        }
        if (s.state == .ended) return;
        s.path = s.pipe.stats();
        if (s.cfg.rate_control) s.ctl.onRtt(now, s.path.rtt_us);
        s.onPathState(now);
        s.pumpTiles(now);
        if (s.byes_left > 0 and now >= s.next_bye) {
            s.sendOther(.control_fast, @backingInt(wire.Kind.bye), &.{@backingInt(s.bye_reason)}, now);
            s.byes_left -= 1;
            s.next_bye = now + s.cfg.bye_interval_us;
            if (s.byes_left == 0) return s.finish(.closed, s.close_why);
        }
        if (s.state == .streaming and s.byes_left == 0 and now >= s.next_resend) {
            if (s.unacked()) {
                s.sendConfig(now);
                s.stats.config_resends += 1;
            }
        }
        if (s.state == .waiting) {
            const since = s.first_step_us orelse blk: {
                s.first_step_us = now;
                break :blk now;
            };
            if (now - since > s.cfg.hello_timeout_us) return s.finish(.peer_timeout, "no hello from the client");
        }
        if (s.state == .streaming) if (s.last_rx_us) |t| {
            const limit = if (s.pipe.canReconnect()) s.cfg.reconnect_timeout_us else s.cfg.peer_timeout_us;
            if (now - t > limit) return s.finish(.peer_timeout, "no datagrams from the client");
        };
    }

    /// React to what the pipe reports about its path: a new connection, a new path, a stall.
    fn onPathState(s: *HostSession, now: Micros) void {
        const p = s.path;
        const last = s.path_epoch orelse {
            s.path_epoch = p.path_epoch;
            s.conn_epoch = p.conn_epoch;
            s.log.start = now;
            return;
        };
        if (p.conn_epoch != s.conn_epoch) {
            // A new connection: what was in flight on the old one is gone, and it paces
            // from scratch. Start the new path's estimates and send a recovery frame.
            s.conn_epoch = p.conn_epoch;
            s.path_epoch = p.path_epoch;
            s.stats.reconnects += 1;
            s.path_changed_at = now;
            s.log.add(now, .reconnect, p.relayed);
            ratelog.pathChange("reconnected", p.relayed, s.restartBps(p));
            s.ctl.onPathChange(s.restartBps(p));
            s.last_pacing = 0;
            s.applyPacing(now);
            s.resumeVideo(now, true);
        } else if (p.path_epoch != last) {
            s.path_epoch = p.path_epoch;
            s.stats.path_changes += 1;
            s.path_changed_at = now;
            s.log.add(now, .path, p.relayed);
            ratelog.pathChange("path changed", p.relayed, s.restartBps(p));
            s.ctl.onPathChange(s.restartBps(p));
            // A path closed under a stall: what we sent since is lost.
            if (s.paused_at != null) s.resumeVideo(now, false);
        }
        if (!s.cfg.pause_on_stall) return;
        const settling = if (s.path_changed_at) |t| now - t < s.cfg.stall_grace_us else false;
        if (p.stalled and !settling and s.paused_at == null and s.state == .streaming) {
            s.paused_at = now;
            s.paused_from = null;
            s.stats.stall_pauses += 1;
            s.log.add(now, .stall, p.relayed);
        } else if (!p.stalled and s.paused_at != null) {
            s.resumeVideo(now, false);
            s.log.add(now, .resume_, p.relayed);
        }
    }

    /// The rate a new path starts from at least: the start rate on a direct path, so a
    /// target that a relay (or the stall before the switch) cut down comes back at once
    /// instead of waiting on a still screen to prove the link; on a relay, where it is.
    fn restartBps(s: *const HostSession, p: pipe_mod.PathStats) f64 {
        if (!s.cfg.rate_control or p.relayed) return 0;
        return @floatFromInt(s.cfg.bitrate_bps);
    }

    /// Send video again; the frames held (or, with `lost_in_flight`, any recent frame) are
    /// missing at the client, so the next frame repairs the picture: an LTR refresh when
    /// the client has acked a reference, else an IDR.
    fn resumeVideo(s: *HostSession, now: Micros, lost_in_flight: bool) void {
        if (s.paused_at) |t| s.stats.stall_longest_us = @max(s.stats.stall_longest_us, now - t);
        const held = s.paused_from != null;
        s.paused_at = null;
        s.paused_from = null;
        // Ask for the frame after the last one emitted: a recovery frame emitted while held
        // never left, so it must not count as one in flight.
        if ((held or lost_in_flight) and s.state == .streaming and s.next_frame_id > 0)
            s.rec.onRecoveryRequest(.{ .first_missing = s.next_frame_id, .want_idr = false });
    }

    /// The client has not acked the current config or display list.
    fn unacked(s: *const HostSession) bool {
        const config = s.acked_epoch == null or s.acked_epoch.? != s.epoch;
        const list = s.n_displays > 0 and (s.acked_gen == null or s.acked_gen.? != s.display_gen);
        return config or list;
    }

    pub fn nextWake(s: *const HostSession, now: Micros) Micros {
        var t = now + 5_000;
        if (s.state == .streaming and s.unacked()) t = @min(t, s.next_resend);
        if (s.byes_left > 0) t = @min(t, s.next_bye);
        if (s.tilesLive()) if (s.tiles) |e| if (s.tile_peer.wants(e)) {
            t = @min(t, now + 1_000);
        };
        return @max(t, now);
    }

    fn onDatagram(s: *HostSession, dg: []const u8, now: Micros) void {
        const m = proto.decode(dg) catch {
            s.stats.malformed += 1;
            return;
        };
        switch (m) {
            .feedback => |f| {
                s.ctl.onFeedbackMsg(now, f.feedback);
                s.cut_watch.check(s.ctl.telemetry(now));
                s.policy.onCounts(@intCast(now), f.feedback.count, f.feedback.count - f.feedback.received);
                s.stats.feedback += 1;
                if (s.cfg.rate_control and !s.cfg.shared) s.updateLadder(now);
                s.applyPacing(now);
            },
            .frame_ack => |a| {
                s.stats.frame_acks += 1;
                if (a.ack.flags.recovery_needed) s.stats.recovery_requests += 1;
                if (s.join) |j| {
                    recovery.wire.applyFrameAck(j.member(s.join_bit, s.rec), a.ack);
                } else recovery.wire.applyFrameAck(s.rec, a.ack);
            },
            .video_shard => s.stats.unknown += 1,
            .other => |o| s.onOther(m, o.envelope, o.payload, now),
        }
    }

    fn applyPacing(s: *HostSession, now: Micros) void {
        if (!s.cfg.pace) return;
        const floor = s.cfg.pace_floor * @as(f64, @floatFromInt(s.bitrate_bps));
        const p: u64 = @intFromFloat(@max(s.ctl.pacingAt(now), s.ctl.capacityBps() orelse 0, floor));
        if (p != s.last_pacing) {
            s.pipe.setPacingRate(p);
            s.last_pacing = p;
        }
    }

    fn updateLadder(s: *HostSession, now: Micros) void {
        // With the loss policy on, its caps and FEC share bound the ladder.
        if (s.decision) |d| s.limits = .{
            .max_bitrate_bps = d.caps.max_bitrate_bps,
            .max_height = d.caps.max_height,
            .fec_overhead = d.overhead,
        };
        s.ladder.cfg.codec_factor = codecFactor(s.codec);
        const from = s.ladder.current();
        const req = s.ladder.update(now, s.ctl.encoderBps(), s.limits);
        if (req.reconfigure != null) ratelog.ladderStep(from, req, s.limits, s.ctl.telemetry(now));
        if (req.bitrate_bps != 0) {
            s.bitrate_bps = req.bitrate_bps;
            s.pending_bitrate = req.bitrate_bps;
        }
        if (req.reconfigure) |r| {
            s.pending_reconfigure = r;
            s.ctl.setFrameRate(@floatFromInt(r.fps));
        }
    }

    /// The ladder's bits-per-pixel thresholds are for low-latency H.264; HEVC and AV1
    /// look as good on about 0.65 of the bits (core/rate's README).
    fn codecFactor(c: api.Codec) f64 {
        return switch (c) {
            .hevc, .av1 => 0.65,
            else => 1.0,
        };
    }

    /// Caps for the ladder. With `loss_policy`, each update takes them from
    /// `lossDecision` (relay caps and the FEC share) instead.
    pub fn setLimits(s: *HostSession, l: rate.ladder.Limits) void {
        s.limits = l;
    }

    /// A resolution or frame-rate step the ladder wants, once: the app applies it with
    /// The codec and format a hello changed to, once: the app reconfigures the encoder
    /// before the next frame (the next frame is an IDR either way: a new client, or
    /// `onHello` asked recovery for one).
    pub fn takeFormat(s: *HostSession) ?FormatChange {
        if (!s.pending_format) return null;
        s.pending_format = false;
        return .{ .codec = s.codec, .format = s.format };
    }

    /// `Encoder.configure` (expect a keyframe). Only with `rate_control`.
    pub fn takeReconfigure(s: *HostSession) ?rate.ladder.Rung {
        if (!s.canReconfigure()) return null;
        defer s.pending_reconfigure = null;
        return s.pending_reconfigure;
    }

    fn onOther(s: *HostSession, m: proto.Message, env: proto.Envelope, payload: []const u8, now: Micros) void {
        switch (env.stream) {
            .control_fast => {
                if (media.nack.parse(m) catch {
                    s.stats.malformed += 1;
                    return;
                }) |it_| {
                    var it = it_;
                    s.stats.nacks += 1;
                    if (s.decision) |d| if (!d.nack) {
                        s.stats.nacks_ignored += 1;
                        return;
                    };
                    while (it.next()) |mseq| if (s.history.resend(mseq, @intCast(now))) |shard| {
                        s.sendShard(shard, now);
                        s.stats.retransmits += 1;
                    };
                    return;
                }
                if (env.kind == @backingInt(proto.ControlFastKind.tile_ack)) return s.onTileAck(payload, now);
                switch (@as(wire.Kind, @fromBackingInt(@intCast(env.kind)))) {
                    .hello => s.onHello(wire.Hello.decode(payload) orelse {
                        s.stats.malformed += 1;
                        return;
                    }, now),
                    .bye => if (s.state != .waiting) {
                        s.bye_reason = if (payload.len > 0) @fromBackingInt(payload[0]) else .done;
                        s.finish(.client_bye, "client left");
                    },
                    .select_display => {
                        const sel = display_mod.SelectDisplay.decode(payload) orelse {
                            s.stats.malformed += 1;
                            return;
                        };
                        if (s.state != .streaming) return;
                        // Repeats of a request applied or waiting are copies in flight.
                        if (!display_mod.newer(sel.request, s.request_applied)) return;
                        if (s.cfg.shared) {
                            // Members of a multi-user session share one encode, of the
                            // host's display: refuse, so the client stops asking.
                            s.stats.selects += 1;
                            return s.onSelectFailed(sel.request, now);
                        }
                        if (s.pending_select) |p| if (!display_mod.newer(sel.request, p.request)) return;
                        s.pending_select = sel;
                        s.stats.selects += 1;
                    },
                    .config_ack => {
                        const a = display_mod.ConfigAck.decode(payload) orelse {
                            s.stats.malformed += 1;
                            return;
                        };
                        if (s.nonce == null or a.nonce != s.nonce.?) return;
                        s.acked_epoch = a.epoch;
                        s.acked_gen = a.display_gen;
                    },
                    .clock_report => {
                        const r = wire.ClockReport.decode(payload) orelse {
                            s.stats.malformed += 1;
                            return;
                        };
                        s.offset = r.offset_us;
                    },
                    else => {
                        if (env.kind == @backingInt(clock.Kind.clock_ping)) {
                            const ping = clock.Ping.decode(payload) catch {
                                s.stats.malformed += 1;
                                return;
                            };
                            s.stats.pings += 1;
                            var b: [clock.Pong.wire_len]u8 = undefined;
                            clock.respond(ping, now, now).encode(&b);
                            s.sendOther(.control_fast, @backingInt(clock.Kind.clock_pong), &b, now);
                        } else s.stats.unknown += 1;
                    },
                }
            },
            .input => {
                if (env.kind != @backingInt(core.input.Kind.events)) return;
                var actions: [core.input.Receiver.max_actions]core.input.Action = undefined;
                const n = s.input_rx.process(payload, &actions) catch {
                    s.stats.malformed += 1;
                    return;
                };
                // A view-only device: acknowledged (so the client stops resending), not applied.
                const allowed = if (s.cfg.control.perms) |pm| pm.read().input else true;
                if (!allowed) s.stats.inputs_denied += n;
                for (actions[0..if (allowed) n else 0]) |a| {
                    const t: Micros = switch (a) {
                        .key => |k| k.time,
                        .button => |b| b.time,
                        .scroll => |sc| sc.time,
                        else => 0,
                    };
                    s.actions.pushBack(s.gpa, .{ .action = a, .time = t }) catch {};
                }
                var ack: [core.input.ack_wire_len]u8 = undefined;
                core.input.encodeAck(s.input_rx.nextExpected(), &ack);
                s.sendOther(.input, @backingInt(core.input.Kind.ack), &ack, now);
            },
            else => s.stats.unknown += 1,
        }
    }

    fn onHello(s: *HostSession, h: wire.Hello, now: Micros) void {
        s.stats.hellos += 1;
        s.tiles_on = s.cfg.tiles and h.tiles & refine.wire.caps_qoi != 0;
        s.sharp_on = s.cfg.sharp and h.tiles & core.sharp.wire.caps_sharp != 0;
        s.client_max = .{ .width = h.max_width, .height = h.max_height };
        const decodable = h.decodable();
        if (s.cfg.shared) {
            // One encode for every member: the multi host picks the format.
            s.client = .{ .dec = decodable, .display = h.display };
            s.hello = h;
            return;
        }
        var codec = s.codec;
        var fmt = s.format;
        if (s.cfg.negotiate) |n| {
            const c = api.format.negotiate(n.preference, n.encoder, decodable, h.display) orelse
                return s.finish(.failed, "no codec both the encoder and the client's decoder have");
            codec = @fromBackingInt(@intCast(c.codec));
            fmt = c.format;
        } else if (!decodable.get(@backingInt(s.cfg.codec)).supports(s.cfg.format)) {
            return s.finish(.failed, "client cannot decode the host's codec");
        }
        const changed = codec != s.codec or !fmt.eql(s.format);
        if (changed) {
            s.codec = codec;
            s.format = fmt;
            s.pending_format = true;
            s.stats.format_changes += 1;
        }
        // Bigger than the client takes: rescale before the first frame if the app gets to
        // it in time (a select of the current display, which the app caps with
        // `clientMax`; it rebases the ladder there).
        if (s.pending_select == null and s.overClientMax())
            s.pending_select = .{ .request = s.request_applied, .display = display_mod.keep_display };
        s.startStream(h, changed, now);
    }

    /// Answer a hello: start (or restart) the stream and send the config.
    fn startStream(s: *HostSession, h: wire.Hello, changed: bool, now: Micros) void {
        if (s.nonce == null or s.nonce.? != h.nonce) {
            // A new session (or a restarted client): start from a keyframe.
            const first = s.nonce == null;
            s.nonce = h.nonce;
            s.acked_epoch = null;
            s.acked_gen = null;
            if (first) s.first_frame = s.next_frame_id;
            s.stats.sessions += 1;
            // A peer joining a shared stream mid-way has no reference either.
            if (!first or (s.cfg.shared and s.next_frame_id > 0)) s.rec.onRecoveryRequest(.{ .first_missing = s.next_frame_id, .want_idr = true });
        } else if (changed) {
            s.rec.onRecoveryRequest(.{ .first_missing = s.next_frame_id, .want_idr = true });
        }
        s.state = .streaming;
        s.sendConfig(now);
    }

    /// With `cfg.shared`: the codec and format the multi host's encoder now streams. A
    /// member already streaming gets a new config (the multi host asks for the IDR, once
    /// for everyone). Returns whether it changed.
    pub fn setFormat(s: *HostSession, codec: api.Codec, fmt: api.VideoFormat, now: Micros) bool {
        std.debug.assert(s.cfg.shared);
        if (codec == s.codec and fmt.eql(s.format)) return false;
        s.codec = codec;
        s.format = fmt;
        s.stats.format_changes += 1;
        if (s.state == .streaming and s.nonce != null and s.byes_left == 0) s.sendConfig(now);
        return true;
    }

    /// With `cfg.shared`: answer the hello held for the multi host (after `setFormat`).
    pub fn answerHello(s: *HostSession, now: Micros) void {
        std.debug.assert(s.cfg.shared);
        const h = s.hello orelse return;
        s.hello = null;
        if (s.state == .ended) return;
        s.startStream(h, false, now);
    }

    // --- encode stage ---------------------------------------------------

    /// What the encoder should do with the next frame. Pair with `onEncoded` or `onEncodeDropped`.
    pub fn encodeParams(s: *HostSession) api.EncodeParams {
        std.debug.assert(!s.in_encoder);
        s.in_encoder = true;
        const d = s.rec.nextEncode();
        defer s.pending_bitrate = 0;
        return .{ .force = switch (d.force) {
            .none => .none,
            .ltr_refresh => .ltr_refresh,
            .idr => .idr,
        }, .acked_ltr_tokens = d.acked_tokens, .bitrate_bps = s.pending_bitrate };
    }

    /// Room for an idle-refinement step (core/still) on this client's path: the video is
    /// not held for a stall, and with rate control the controller is calm (not cutting for
    /// overuse, draining a queue or capped by loss). The regional and tile refiners use
    /// the same test.
    pub fn refineOk(s: *const HostSession, now: Micros) bool {
        if (s.state != .streaming or s.paused_at != null) return false;
        if (s.cfg.rate_control and !s.ctl.calm(now)) return false;
        return true;
    }

    pub fn onEncodeDropped(s: *HostSession) void {
        std.debug.assert(s.in_encoder);
        s.in_encoder = false;
        s.rec.onEncodeDropped();
        s.stats.encode_drops += 1;
    }

    /// An encoded frame from the encode stage: packetize and send it now.
    pub fn onEncoded(s: *HostSession, ef: api.EncodedFrame, cf: *const api.CapturedFrame, now: Micros) void {
        std.debug.assert(s.in_encoder);
        s.in_encoder = false;
        if (s.state != .streaming) {
            s.rec.onEncodeDropped();
            return;
        }
        const id = s.next_frame_id;
        if (!s.cfg.shared) if (s.tiles) |e| e.commit(id);
        const flags = s.rec.onEncoded(id, ef.ltr_token, ef.keyframe);
        if (!s.cfg.shared) if (s.sharp) |t| commitSharp(t, id, flags, ef, s.bitrate_bps, s.cfg.fps, s.cfg.width, s.cfg.height);
        if (s.sendFrame(id, flags, ef, cf, now)) s.rec.setRetryWindow(s.retryWindow());
    }

    /// Recovery's retry window for this client's path: about one RTT in frames, plus one.
    pub fn retryWindow(s: *const HostSession) u32 {
        const rtt: u64 = if (s.path.rtt_us > 0) @intCast(s.path.rtt_us) else 20_000;
        return @intCast(rtt * s.cfg.fps / 1_000_000 + 2);
    }

    /// Packetize and send frame `id`, which recovery already stamped with `flags`. The
    /// multi host calls this on every streaming peer; `onEncoded` does for one client.
    /// False when the frame did not go out (held for a stalled path, or the session failed).
    pub fn sendFrame(s: *HostSession, id: u32, flags: recovery.FrameFlags, ef: api.EncodedFrame, cf: *const api.CapturedFrame, now: Micros) bool {
        s.next_frame_id = id +% 1;
        var vflags: proto.video.Flags = .{ .keyframe = flags.keyframe, .ltr_refresh = flags.refresh, .ltr = ef.ltr_token != null, .new_config = s.epoch != 0 and id == s.first_frame, .refine = ef.refine and !flags.keyframe and !flags.refresh };
        if (!ef.keyframe and ef.ltr_refresh) vflags.ltr_refresh = true;
        const cap: u64 = @bitCast(cf.captured_us);
        const enc: u64 = @bitCast(@max(ef.encoded_us, cf.captured_us));
        const n: u8 = @intCast(ef.slices.len);
        if (s.paused_at != null) {
            // The path is stalled: the frame counts as sent and lost, and the recovery
            // frame on resume repairs it.
            if (s.paused_from == null) s.paused_from = id;
            s.stats.stall_frames += 1;
            s.stats.frames += 1;
            if (flags.keyframe) s.stats.keyframes += 1;
            if (flags.refresh) s.stats.refreshes += 1;
            return false;
        }
        if (s.cfg.loss_policy) {
            const prev = s.decision;
            s.decision = s.policy.update(@intCast(now), .{
                .rtt_us = @intCast(@max(s.path.rtt_us, 0)),
                .frame_interval_us = 1_000_000 / @max(s.cfg.fps, 1),
                .relayed = s.path.relayed,
            });
            if (s.decision) |d| ratelog.decision(prev, d);
            s.packetizer.parity = s.policy.parity;
        }
        if (s.cfg.rate_control) {
            var total: usize = 0;
            for (ef.slices) |sl| total += sl.len;
            s.ctl.onFrame(now, id, total);
            s.applyPacing(now);
        }
        const tile_damage = s.tilesLive();
        if (tile_damage) s.sendTileDamage(id, now);
        const sharp = s.sharpLive();
        if (sharp) s.sendSharp(id, now);
        for (ef.slices, 0..) |sl, i| {
            if (sl.len == 0) continue;
            if (tile_damage) s.tile_peer.onVideo(now, sl.len);
            var it = s.packetizer.slice(.{
                .frame_id = id,
                .slice = @intCast(i),
                .slice_count = n,
                .flags = vflags,
                .capture_us = cap,
                .encode_done_us = enc,
                .ltr_token = ef.ltr_token orelse 0,
            }, sl) catch {
                s.finish(.failed, "encoded slice too large to packetize");
                return false;
            };
            while (it.next()) |shard| {
                s.history.record(shard, @intCast(now));
                s.sendShard(shard, now);
                s.stats.shards += 1;
                if (shard.header.shard >= shard.header.data_shards) s.stats.parity_shards += 1;
            }
            s.stats.bytes += sl.len;
        }
        // Again after the frame: a lost damage message would hide the client's tiles
        // until the next one, so it goes twice (it is small).
        if (tile_damage) s.sendTileDamage(id, now);
        if (sharp) s.sendSharp(id, now);
        s.stats.frames += 1;
        if (flags.keyframe) s.stats.keyframes += 1;
        if (flags.refresh) s.stats.refreshes += 1;
        if (cf.repeat) s.stats.repeats += 1;
        if (vflags.refine) s.stats.refines += 1;
        s.tele.record(.{ .frame_id = id, .capture_start = cf.capture_start_us, .captured = cf.captured_us, .encoded = ef.encoded_us }, null);
        return true;
    }

    // --- keep-sharp ---------------------------------------------------------

    /// With `cfg.shared`: the multi host's tracker (one per encode).
    pub fn setSharpTracker(s: *HostSession, t: ?*core.sharp.Tracker) void {
        std.debug.assert(s.cfg.shared);
        s.sharp = t;
    }

    /// The tracker, for the encode stage (`observe` each captured frame, `bridge` a ladder
    /// step's restart).
    pub fn sharpTracker(s: *HostSession) ?*core.sharp.Tracker {
        return if (s.cfg.sharp) s.sharp else null;
    }

    /// Keep-sharp metadata goes to this client: it asked, the host offers it, the stream
    /// is SDR and running.
    pub fn sharpLive(s: *const HostSession) bool {
        return s.sharp_on and s.sharp != null and s.state == .streaming and s.byes_left == 0 and s.format.color != .hdr10;
    }

    fn sendSharp(s: *HostSession, id: u32, now: Micros) void {
        const t = s.sharp orelse return;
        var b: [proto.max_datagram - proto.Envelope.size]u8 = undefined;
        const m = t.message(id, &b) orelse return;
        s.sendRefine(.sharp, m, now);
        s.stats.sharp_messages += 1;
    }

    // --- lossless tiles ---------------------------------------------------

    /// With `cfg.shared`: the multi host's engine (one per encode).
    pub fn setTileEngine(s: *HostSession, e: ?*refine.Engine) void {
        std.debug.assert(s.cfg.shared);
        s.tiles = e;
    }

    /// The engine, for the encode stage (`capture` before an encode; `wanted`/`offer` after).
    pub fn tileEngine(s: *HostSession) ?*refine.Engine {
        return if (s.cfg.tiles) s.tiles else null;
    }

    /// Tiles go to this client: it asked, the host offers them, the stream is SDR (HDR10
    /// gets none in v0) and running.
    pub fn tilesLive(s: *const HostSession) bool {
        return s.tiles_on and s.tiles != null and s.state == .streaming and s.byes_left == 0 and s.format.color != .hdr10;
    }

    fn sendRefine(s: *HostSession, kind: proto.RefineKind, body: []const u8, now: Micros) void {
        var buf: [proto.max_datagram]u8 = undefined;
        const dg = wire.message(&buf, .refine, @backingInt(kind), s.envSeq(), body);
        // Opportunistic for the rate controller: the delay estimate sees the queue tiles
        // build, but they are not the stream's rate or part of a frame's train.
        s.ctl.onSent(s.seq, now, @intCast(dg.len), rate.types.PacketResult.opportunistic, false);
        s.sendRaw(dg);
    }

    fn sendTileDamage(s: *HostSession, id: u32, now: Micros) void {
        const e = s.tiles orelse return;
        var b: [proto.max_datagram - proto.Envelope.size]u8 = undefined;
        const m = e.damageMessage(id, &b) orelse return;
        s.sendRefine(.damage, m, now);
        s.stats.tile_damage += 1;
    }

    fn onTileAck(s: *HostSession, payload: []const u8, now: Micros) void {
        var es: [refine.wire.TileAck.max_entries]refine.wire.AckEntry = undefined;
        const a = refine.wire.TileAck.decode(payload, &es) catch {
            s.stats.malformed += 1;
            return;
        };
        if (!s.tilesLive()) return;
        const e = s.tiles.?;
        s.stats.tile_acks += 1;
        if (s.tile_peer.onAck(e, a)) {
            var b: [proto.max_datagram - proto.Envelope.size]u8 = undefined;
            if (e.unionMessage(a.covered_to, &b)) |m| {
                s.sendRefine(.damage, m, now);
                s.stats.tile_resyncs += 1;
            }
        }
    }

    /// Send tile pieces while the pacer is idle and the path is calm, within the spare rate.
    fn pumpTiles(s: *HostSession, now: Micros) void {
        if (!s.tilesLive()) return;
        const e = s.tiles.?;
        const target: f64 = if (s.cfg.rate_control) s.ctl.targetBps() else @floatFromInt(s.bitrate_bps);
        var ok = s.paused_at == null and !s.path.stalled;
        if (s.cfg.rate_control and !s.ctl.calm(now)) ok = false;
        if (s.path.relayed and target < s.cfg.tile_relay_min_bps) ok = false;
        var round: usize = 0;
        while (true) {
            // Only into idle gaps: the pipe has nothing queued and no frame is still leaving.
            const idle = s.pipe.stats().send_queue_bytes == 0 and now >= s.ctl.pacer_busy_until_us;
            const path: refine.host.Path = .{
                .now = now,
                .ok = ok and idle,
                .target_bps = target,
                .rtt_us = @max(s.path.rtt_us, 0),
                .frame_us = @divTrunc(1_000_000, @as(i64, @max(s.cfg.fps, 1))),
            };
            var b: [proto.max_datagram - proto.Envelope.size]u8 = undefined;
            const body = s.tile_peer.next(e, path, round, &b) orelse break;
            s.sendRefine(.tile_piece, body, now);
            round += body.len;
            s.stats.tile_pieces += 1;
            s.stats.tile_bytes += body.len;
            if (s.state == .ended) return;
        }
    }

    fn sendShard(s: *HostSession, shard: media.Shard, now: Micros) void {
        var buf: [proto.max_datagram]u8 = undefined;
        const dg = proto.encodeVideoShard(&buf, s.envSeq(), shard.header, shard.payload) catch unreachable;
        const last = shard.header.slice + 1 == shard.header.slice_count and
            shard.header.group + 1 == shard.header.group_count and
            shard.header.shard + 1 == shard.header.shardCount();
        s.ctl.onSent(s.seq, now, @intCast(dg.len), shard.header.frame_id, last);
        s.sendRaw(dg);
    }

    /// Send one audio datagram (stream 2) with the session's transport-wide seq, so the
    /// rate controller and transport feedback see it. For the audio stage.
    pub fn sendAudio(s: *HostSession, kind: u8, payload: []const u8, now: Micros) void {
        if (s.state != .streaming) return;
        s.sendOther(.audio, kind, payload, now);
    }

    /// The loss policy's current choice (null before the first frame, or with
    /// `loss_policy` off): the mode, the FEC overhead and the caps for the rate ladder.
    pub fn lossDecision(s: *const HostSession) ?media.policy.Decision {
        return s.decision;
    }

    // --- input stage ----------------------------------------------------

    /// The next input action to inject, in order, with its client capture time.
    pub fn popAction(s: *HostSession) ?struct { action: core.input.Action, time: Micros } {
        const p = s.actions.popFront() orelse return null;
        return .{ .action = p.action, .time = p.time };
    }

    /// An action captured at client time `client_time` was injected at host time `now`.
    pub fn onInjected(s: *HostSession, client_time: Micros, now: Micros) void {
        s.stats.inputs_applied += 1;
        if (client_time == 0) return;
        if (s.offset) |off| s.tele.recordInput(client_time, now, off);
    }

    pub fn report(s: *const HostSession, w: *std.Io.Writer) !void {
        const st = s.stats;
        try w.print("host: {s}{s}{s}\n", .{ @tagName(s.end), if (s.reason.len > 0) ": " else "", s.reason });
        try w.print("  frames {d} (keyframes {d}, refreshes {d}, repeats {d}, refines {d}, encoder drops {d}), {d} MB in {d} shards\n", .{ st.frames, st.keyframes, st.refreshes, st.repeats, st.refines, st.encode_drops, st.bytes / 1_000_000, st.shards });
        var fb: [32]u8 = undefined;
        try w.print("  stream {s} {s}{s}\n", .{ @tagName(s.codec), s.format.name(&fb), if (st.format_changes > 1) " (changed by a hello)" else "" });
        if (s.decision) |d| try w.print("  loss policy: {s}, loss {d:.2}%, FEC overhead {d:.0}%, {d} parity shards, {d} NACKs ignored, {d} mode switches\n", .{ @tagName(d.mode), d.loss * 100, d.overhead * 100, st.parity_shards, st.nacks_ignored, s.policy.switches });
        try w.print("  NACKs {d} -> retransmits {d}; feedback {d}; frame acks {d} (recovery requests {d}); pings {d}; inputs {d} (denied {d})\n", .{ st.nacks, st.retransmits, st.feedback, st.frame_acks, st.recovery_requests, st.pings, st.inputs_applied, st.inputs_denied });
        if (st.reconfigures + st.selects > 0)
            try w.print("  configs: epoch {d}, {d} mid-stream ({d} display switches, {d} mode changes), {d} selects, {d} resends; stream {d}x{d}@{d} on display {d}\n", .{ s.epoch, st.reconfigures, st.display_switches, st.mode_changes, st.selects, st.config_resends, s.cfg.width, s.cfg.height, s.cfg.fps, s.cfg.display });
        if (s.tiles_on) if (s.tiles) |e| {
            const ps = s.tile_peer.stats;
            try w.print("  tiles: {d} encoded ({d} KB; {d} flat, {d} photo), {d} sent ({d} resent) in {d} pieces, {d} KB; {d} acked, {d} dropped, {d} resets, {d} resyncs; {d} damage messages\n", .{ e.stats.tiles, e.stats.tile_bytes / 1000, e.stats.flat, e.stats.photo, ps.tiles_sent, ps.resends, st.tile_pieces, st.tile_bytes / 1000, ps.acked, ps.dropped, ps.resets, st.tile_resyncs, st.tile_damage });
        };
        if (s.sharp_on) if (s.sharp) |t| try w.print("  keep-sharp: {d}x{d} space {d}, {d} frames ({d} all, {d} bridged across a ladder step), {d} messages\n", .{ t.width, t.height, t.space, t.stats.frames, t.stats.all_frames, t.stats.bridged, st.sharp_messages });
        if (st.path_changes + st.reconnects + st.stall_pauses > 0)
            try w.print("  path changes {d}, reconnects {d}; stalls {d} ({d} frames held, longest {d:.0} ms)\n", .{ st.path_changes, st.reconnects, st.stall_pauses, st.stall_frames, ms(st.stall_longest_us) });
        const snap = s.tele.snapshot();
        try printStage(w, "capture", snap.stage(.capture));
        try printStage(w, "encode", snap.stage(.encode));
        try printStage(w, "input", snap.stage(.input));
        try s.log.print(w, "host");
        const p = s.path;
        try w.print("  pipe: rtt {d} us, pacing {d} kbit/s, sent {d}, send drops {d}{s}\n", .{ p.rtt_us, p.pacing_bps / 1000, p.sent, p.send_drops, if (p.relayed) ", relayed" else "" });
    }
};

pub fn printStage(w: *std.Io.Writer, name: []const u8, st: telemetry.StageStats) !void {
    if (st.count == 0) return w.print("  {s: <8} -\n", .{name});
    try w.print("  {s: <8} p50 {d:.2} ms  p95 {d:.2}  p99 {d:.2}  max {d:.2}  (n {d})\n", .{
        name,
        ms(st.p50),
        ms(st.p95),
        ms(st.p99),
        ms(st.max),
        st.count,
    });
}

fn ms(us: Micros) f64 {
    return @as(f64, @floatFromInt(us)) / 1000.0;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

/// A pipe the test writes the client's datagrams into and reads the host's back from.
const TestPipe = struct {
    in: [8][Recv.cap]u8 = undefined,
    in_len: [8]usize = undefined,
    n_in: usize = 0,
    configs: [8]wire.Config = undefined,
    n_configs: usize = 0,

    const Recv = struct {
        const cap = 256;
    };

    fn push(t: *TestPipe, kind: wire.Kind, payload: []const u8) void {
        const m = wire.message(&t.in[t.n_in], .control_fast, @backingInt(kind), 0, payload);
        t.in_len[t.n_in] = m.len;
        t.n_in += 1;
    }
    fn hello(t: *TestPipe, h: wire.Hello) void {
        var b: [wire.Hello.len]u8 = undefined;
        h.encode(&b);
        t.push(.hello, &b);
    }

    fn send(p: *anyopaque, d: []const u8) pipe_mod.SendError!void {
        const t: *TestPipe = @ptrCast(@alignCast(p));
        var dec = proto.wire.Decoder.init(d);
        const env = proto.Envelope.decode(&dec) catch return;
        if (env.stream == .control_fast and env.kind == @backingInt(wire.Kind.config)) {
            t.configs[t.n_configs % 8] = wire.Config.decode(dec.rest()).?;
            t.n_configs += 1;
        }
    }
    fn recv(p: *anyopaque, b: []u8) pipe_mod.RecvError!?pipe_mod.Received {
        const t: *TestPipe = @ptrCast(@alignCast(p));
        if (t.n_in == 0) return null;
        const n = t.in_len[0];
        @memcpy(b[0..n], t.in[0][0..n]);
        for (1..t.n_in) |i| {
            t.in[i - 1] = t.in[i];
            t.in_len[i - 1] = t.in_len[i];
        }
        t.n_in -= 1;
        return .{ .len = n, .recv_us = 0 };
    }
    fn setRate(_: *anyopaque, _: u64) void {}
    fn stats(_: *anyopaque) pipe_mod.PathStats {
        return .{};
    }
    fn max(_: *anyopaque) usize {
        return 1200;
    }
    const vt = PacketPipe.VTable{ .send = send, .recv = recv, .setPacingRate = setRate, .stats = stats, .maxDatagramSize = max };
};

test "each hello negotiates the codec and format; a change waits for the app and forces an IDR" {
    var tp: TestPipe = .{};
    const enc = api.effectiveFormats(.{ .h264 = true, .hevc = true, .av1 = true }, .{
        .h264 = .{ .yuv420_8 = true, .yuv444_8 = true },
        .hevc = api.Formats.all,
        .av1 = .{ .yuv420_8 = true, .yuv420_10 = true, .hdr10 = true },
    });
    var s = try HostSession.init(testing.allocator, .{
        .codec = .hevc,
        .width = 1920,
        .height = 1080,
        .negotiate = .{ .encoder = enc, .preference = .{ .codecs = .of(&.{ 2, 1, 3 }), .yuv444 = true, .source_is_hdr = true } },
    }, .{ .ptr = &tp, .vtable = &TestPipe.vt });
    defer s.deinit();

    // An HEVC 4:4:4 client with an SDR display: HEVC 4:4:4 8-bit.
    tp.hello(.{ .nonce = 1, .codecs = .{ .h264 = true, .hevc = true }, .formats = .{ .hevc = .{ .yuv420_8 = true, .yuv444_8 = true } } });
    s.step(1000);
    try testing.expect(s.streaming());
    try testing.expectEqual(@as(usize, 1), tp.n_configs);
    try testing.expectEqual(api.Codec.hevc, tp.configs[0].codec);
    try testing.expectEqual(api.format.Chroma.yuv444, tp.configs[0].format.chroma);
    const fc = s.takeFormat().?;
    try testing.expectEqual(api.format.Chroma.yuv444, fc.format.chroma);
    try testing.expectEqual(@as(?FormatChange, null), s.takeFormat());
    // The same hello again: the same config, nothing for the app.
    tp.hello(.{ .nonce = 1, .codecs = .{ .h264 = true, .hevc = true }, .formats = .{ .hevc = .{ .yuv420_8 = true, .yuv444_8 = true } } });
    s.step(2000);
    try testing.expectEqual(@as(?FormatChange, null), s.takeFormat());
    try testing.expectEqual(@as(usize, 2), tp.n_configs);

    // A new client: AV1 only, HDR display. AV1 10-bit HDR10, and an IDR.
    tp.hello(.{ .nonce = 2, .codecs = .{ .av1 = true }, .formats = .{ .av1 = .{ .yuv420_8 = true, .yuv420_10 = true, .hdr10 = true } }, .display = .{ .hdr10 = true } });
    s.step(3000);
    const c = tp.configs[2];
    try testing.expectEqual(api.Codec.av1, c.codec);
    try testing.expectEqual(api.ColorSpace.hdr10, c.format.color);
    try testing.expectEqual(@as(u8, 10), c.format.bit_depth);
    try testing.expectEqual(api.HdrMetadata.default_hdr10, c.format.hdr.?);
    try testing.expectEqual(api.Codec.av1, s.takeFormat().?.codec);
    try testing.expectEqual(api.Force.idr, s.encodeParams().force);
    s.onEncodeDropped();
    try testing.expectEqual(@as(u64, 2), s.stats.format_changes);

    // An old client (16-byte hello, H.264 only): H.264 8-bit 4:2:0 SDR.
    var old: [wire.Hello.len]u8 = undefined;
    (wire.Hello{ .nonce = 3, .codecs = .{ .h264 = true } }).encode(&old);
    tp.push(.hello, old[0..wire.Hello.base_len]);
    s.step(4000);
    try testing.expectEqual(api.Codec.h264, tp.configs[3].codec);
    try testing.expect(tp.configs[3].format.eql(.{}));

    // A client with nothing in common is turned away.
    tp.hello(.{ .nonce = 4, .codecs = .{ .passthrough = true } });
    s.step(5000);
    try testing.expect(s.ended());
    try testing.expectEqual(End.failed, s.end);
}

test "a hello's size caps rescale a bigger stream and bound every select" {
    var tp: TestPipe = .{};
    var s = try HostSession.init(testing.allocator, .{ .codec = .h264, .width = 3024, .height = 1964 }, .{ .ptr = &tp, .vtable = &TestPipe.vt });
    defer s.deinit();

    // An Apple TV HD: 1920x1080 at most. The app gets a select of the current display.
    tp.hello(.{ .nonce = 1, .codecs = .{ .h264 = true }, .max_width = 1920, .max_height = 1080 });
    s.step(1000);
    try testing.expect(s.streaming());
    const q = s.takeSelect().?;
    try testing.expectEqual(display_mod.keep_display, q.display);
    try testing.expectEqual(@as(u32, 0), q.request);
    const m = s.clientMax(q.max_width, q.max_height);
    try testing.expectEqual(@as(u32, 1920), m.width);
    try testing.expectEqual(@as(u32, 1080), m.height);
    const f = display_mod.fit(3024, 1964, m.width, m.height);
    try testing.expect(f.width <= 1920 and f.height <= 1080);
    // A client's own cap tighter than the hello's wins; a looser one doesn't.
    try testing.expectEqual(@as(u32, 720), s.clientMax(0, 720).height);
    try testing.expectEqual(@as(u32, 1080), s.clientMax(3840, 2160).height);

    // Once rescaled, the same hello asks for nothing more.
    s.onReconfigured(.{ .width = f.width, .height = f.height, .fps = 60, .display = 0, .request = q.request }, 2000);
    tp.hello(.{ .nonce = 1, .codecs = .{ .h264 = true }, .max_width = 1920, .max_height = 1080 });
    s.step(3000);
    try testing.expectEqual(@as(?display_mod.SelectDisplay, null), s.pending_select);
}

test "a hello without caps leaves the size alone" {
    var tp: TestPipe = .{};
    var s = try HostSession.init(testing.allocator, .{ .codec = .h264, .width = 3024, .height = 1964 }, .{ .ptr = &tp, .vtable = &TestPipe.vt });
    defer s.deinit();
    tp.hello(.{ .nonce = 1, .codecs = .{ .h264 = true } });
    s.step(1000);
    try testing.expect(s.streaming());
    try testing.expectEqual(@as(?display_mod.SelectDisplay, null), s.pending_select);
}

test "a session whose client never says hello ends, so it frees its client slot" {
    var tp: TestPipe = .{};
    var s = try HostSession.init(testing.allocator, .{ .codec = .h264, .width = 640, .height = 360 }, .{ .ptr = &tp, .vtable = &TestPipe.vt });
    defer s.deinit();
    s.step(1_000);
    s.step(1_000 + s.cfg.hello_timeout_us);
    try testing.expectEqual(State.waiting, s.state);
    s.step(2_000 + s.cfg.hello_timeout_us);
    try testing.expectEqual(State.ended, s.state);
    try testing.expectEqual(End.peer_timeout, s.end);
}

/// Stamps frame `id` in the keep-sharp tracker with its kind and quality (one encode: the
/// multi host calls it once for every member).
pub fn commitSharp(t: *core.sharp.Tracker, id: u32, flags: recovery.FrameFlags, ef: api.EncodedFrame, bitrate_bps: u64, fps: u32, width: u32, height: u32) void {
    const refresh = flags.refresh or (ef.ltr_refresh and !ef.keyframe);
    const refine_ = ef.refine and !flags.keyframe and !refresh;
    const q = core.sharp.host.quality(.{
        .bitrate_bps = bitrate_bps,
        .fps = fps,
        .stream_width = width,
        .stream_height = height,
        .width = t.width,
        .height = t.height,
        .keyframe = flags.keyframe,
        .refresh = refresh,
        .refine = refine_,
    });
    t.commit(id, q, .{ .keyframe = flags.keyframe, .refresh = refresh, .refine = refine_ });
}
