//! Linux host backend, capture and audio: the platform interface's `Capture` and
//! `AudioSource` (platform/api.zig) on top of the C side in mlh.h. Input injection and the
//! encoders come from their own workstreams; `HostBackend` bundles are put together there.
//!
//!   Capture       xdg-desktop-portal ScreenCast (works on GNOME, KDE and wlroots
//!                 compositors, and is the only way a sandboxed or Wayland app may see
//!                 the screen), then the portal's PipeWire node as a video stream.
//!                 dma-buf when `Options.modifiers` is given and the compositor can
//!                 (`Image.gpu` is a `*const c.mlh_dmabuf`, frames stay on the GPU),
//!                 memfd/shared memory otherwise (`Image.cpu`, bgra8). The pointer comes
//!                 as metadata (`CapturedFrame.cursor`) unless `cfg.cursor` asks for it
//!                 in the picture. A newest-frame mailbox: frames that came while the
//!                 app was busy are dropped, not queued.
//!   AudioSource   A PipeWire capture stream on the default sink's monitor
//!                 (stream.capture.sink), f32 at 48 kHz.
//!
//! Unattended hosts: with `Options.token_path` set, the portal's restore token is stored
//! there after each start (tokens are single use by the spec, so the latest is kept) and
//! passed back on the next, with persist mode "until revoked", so the user approves
//! once and a restarted host captures without a dialog. Keep it next to the host's keys
//! (`tokenPath`).
//!
//! Frame times: `captured_us` is the producer's buffer timestamp when it is on our clock
//! (CLOCK_MONOTONIC, not after arrival), else the arrival time in the process callback.
//! PipeWire screen streams send nothing while the screen is static (damage-driven), so
//! the app keeps the stream alive with `repeatLast`, as on the other hosts.
//!
//! Damage (`CapturedFrame.damage`) comes from the producer's SPA_META_VideoDamage (GNOME
//! and KDE give it), united over the buffers the mailbox dropped; null when the producer
//! sends none. `readRect` copies a rectangle out of memory frames and linear dma-bufs
//! (mapped once per frame); a tiled dma-buf is `error.Unsupported`.
const std = @import("std");
const api = @import("platform");
pub const c = @import("mlh_c");

const log = std.log.scoped(.host_linux);

pub fn nowUs() api.Micros {
    return c.mlh_now_us();
}

pub const clock = api.clockFn(nowUs);

pub fn lastError() []const u8 {
    return std.mem.span(c.mlh_last_error());
}

/// Maps an mlh.h status to the platform error, logging the message.
pub fn check(what: []const u8, rc: c_int) api.Error!void {
    if (rc >= 0) return;
    // Missing pieces (no portal, no PipeWire, the user said no) are a warning: the app
    // decides whether that is fatal.
    switch (rc) {
        c.MLH_E_UNSUPPORTED, c.MLH_E_NODEVICE, c.MLH_E_DENIED => log.warn("{s}: {s}", .{ what, lastError() }),
        else => log.err("{s}: {s}", .{ what, lastError() }),
    }
    return switch (rc) {
        c.MLH_E_UNSUPPORTED, c.MLH_E_NODEVICE, c.MLH_E_DENIED => error.Unsupported,
        c.MLH_E_CLOSED => error.Closed,
        c.MLH_E_NOMEM => error.OutOfMemory,
        c.MLH_E_LOST => error.DeviceLost,
        else => error.BackendFailed,
    };
}

/// The restore token's file in a host state directory (app/pairing.zig's, next to
/// `identity.key`). Caller frees.
pub fn tokenPath(gpa: std.mem.Allocator, state_dir: []const u8) ![:0]u8 {
    return gpa.printSentinel("{s}/screencast.token", .{state_dir}, 0);
}

// ---------------------------------------------------------------------------
// Capture

pub const Persist = enum(u32) {
    none = c.MLH_PERSIST_NONE,
    /// While this process runs.
    transient = c.MLH_PERSIST_TRANSIENT,
    /// Until the user revokes it (needs `token_path` to be useful).
    permanent = c.MLH_PERSIST_PERMANENT,
};

pub const Options = struct {
    /// Where the portal's restore token lives (read before, written after each start).
    token_path: ?[:0]const u8 = null,
    persist: Persist = .permanent,
    /// DRM format modifiers the encoder can import; empty: memory frames only. For an
    /// encoder that maps linear buffers, `&.{c.MLH_MOD_LINEAR}`.
    modifiers: []const u64 = &.{},
    /// Let the user pick several monitors in the portal dialog (one stream each);
    /// `CaptureConfig.display` then indexes them and `displays` lists them. Off: one
    /// monitor.
    multiple: bool = false,
    /// How long `start` waits for the user to answer the portal's dialog.
    dialog_timeout_ms: u32 = 5 * 60 * 1000,
    /// How long `start` waits for PipeWire's format.
    format_timeout_ms: u32 = 5000,
};

pub const Capture = struct {
    opts: Options,
    portal: ?*c.mlh_portal = null,
    cap: ?*c.mlh_capture = null,
    cfg: api.CaptureConfig = .{},
    stream: c.mlh_stream_info = std.mem.zeroes(c.mlh_stream_info),
    size: api.Size = .{ .width = 0, .height = 0 },
    /// The C frame behind the frame that is out (for release).
    out: ?c.mlh_frame = null,
    /// Polls the portal's bus for a closed session about every second.
    next_poll_us: api.Micros = 0,
    /// The cursor setting the portal session was opened with (a new one needs a new session).
    portal_cursor: bool = false,
    /// Whether the portal session offered windows (`cfg.window`) rather than monitors; a
    /// change needs a new session.
    portal_window: bool = false,
    /// Each stream's size in pixels once it has been captured (the portal gives logical
    /// sizes, which differ under scaling), for `displays`. Cleared with the session.
    pixels: [max_streams]api.Size = @splat(.{ .width = 0, .height = 0 }),
    /// The damage of the frame that is out.
    damage: [c.MLH_DAMAGE_MAX]api.Rect = undefined,

    pub const max_streams = 16;

    pub fn init(opts: Options) Capture {
        return .{ .opts = opts };
    }

    pub fn deinit(self: *Capture) void {
        self.stop();
    }

    /// Starts capturing stream `cfg.display` of the portal session. A session that is
    /// still open is kept (another of the monitors the user picked, or a new size or
    /// rate, needs no dialog); `stop` ends it, and the next start opens a new one.
    ///
    /// `cfg.window` (any non-zero value: the portal has no window ids to give) makes the
    /// dialog offer windows instead of monitors, and the stream is the window the user
    /// picks; its frames follow the window's size. A window choice is not restored from
    /// the token file (that holds the monitor choice), so each new session asks.
    pub fn start(self: *Capture, cfg: api.CaptureConfig) api.Error!api.Size {
        self.stopStream();
        errdefer self.stop();
        if (self.portal) |p| {
            if (self.portal_cursor != cfg.cursor or self.portal_window != (cfg.window != 0) or c.mlh_portal_poll(p) < 0) self.closePortal();
        }
        if (self.portal == null) try self.openPortal(cfg);
        if (cfg.window != 0 and cfg.focus_window)
            log.info("the shared window is not brought to the front: Wayland lets no app focus another app's window", .{});
        const p = self.portal.?;
        const n = c.mlh_portal_stream_count(p);
        // One stream per chosen monitor; `display` indexes them (`displays`), and
        // anything past the end is the first.
        const idx: u32 = if (cfg.display < n) cfg.display else 0;
        if (idx != cfg.display) log.warn("no portal stream {d} (the user picked {d}); capturing the first", .{ cfg.display, n });
        _ = c.mlh_portal_stream(p, idx, &self.stream);
        var fd: c_int = -1;
        try check("OpenPipeWireRemote", c.mlh_portal_pipewire_fd(p, &fd));
        const cc: c.mlh_capture_config = .{
            .fd = fd,
            .node_id = self.stream.node_id,
            .fps = cfg.fps,
            .modifiers = if (self.opts.modifiers.len > 0) self.opts.modifiers.ptr else null,
            .n_modifiers = @intCast(self.opts.modifiers.len),
            .cursor_meta = @intFromBool(c.mlh_portal_cursor_mode(p) == c.MLH_CURSOR_METADATA),
            .timeout_ms = self.opts.format_timeout_ms,
        };
        var h: ?*c.mlh_capture = null;
        try check("PipeWire capture", c.mlh_capture_start(&cc, &h));
        self.cap = h;
        var w: u32 = 0;
        var ht: u32 = 0;
        c.mlh_capture_size(h, &w, &ht);
        self.cfg = cfg;
        self.size = .{ .width = w, .height = ht };
        if (idx < max_streams) self.pixels[idx] = self.size;
        self.next_poll_us = nowUs() + std.time.us_per_s;
        return self.size;
    }

    fn openPortal(self: *Capture, cfg: api.CaptureConfig) api.Error!void {
        const window = cfg.window != 0;
        // The token file is the monitor choice's; a window session neither uses nor
        // replaces it, and lasts while this process runs.
        const token_path = if (window) null else self.opts.token_path;
        var token_buf: [512]u8 = undefined;
        var token: ?[*:0]const u8 = null;
        if (token_path) |p| {
            if (c.mlh_token_load(p.ptr, &token_buf, token_buf.len) == c.MLH_OK) token = @ptrCast(&token_buf);
        }
        const po: c.mlh_portal_options = .{
            .restore_token = token,
            .persist_mode = if (window) @min(@backingInt(self.opts.persist), c.MLH_PERSIST_TRANSIENT) else @backingInt(self.opts.persist),
            .cursor_mode = if (cfg.cursor) c.MLH_CURSOR_EMBEDDED else c.MLH_CURSOR_METADATA,
            .multiple = @intFromBool(self.opts.multiple and !window),
            .timeout_ms = self.opts.dialog_timeout_ms,
            .types = if (window) c.MLH_SOURCE_WINDOW else c.MLH_SOURCE_MONITOR,
        };
        var p: ?*c.mlh_portal = null;
        try check("ScreenCast portal", c.mlh_portal_open(&po, &p));
        self.portal = p;
        self.portal_window = window;
        if (token_path) |path| {
            if (c.mlh_portal_restore_token(p)) |t| {
                if (c.mlh_token_store(path.ptr, t) < 0) log.warn("restore token not saved: {s}", .{lastError()});
            } else if (self.opts.persist != .none) {
                log.info("the portal gave no restore token (ScreenCast v{d}); the next start will ask again", .{c.mlh_portal_version(p)});
            }
        }
        self.portal_cursor = cfg.cursor;
        self.pixels = @splat(.{ .width = 0, .height = 0 });
    }

    fn toFrame(self: *Capture, f: *const c.mlh_frame, start_us: api.Micros) api.CapturedFrame {
        var img: api.Image = .{ .width = f.width, .height = f.height, .format = .bgra8 };
        if (f.data != null and f.height > 0) {
            const d = f.data.?;
            const len = @as(usize, f.stride) * (f.height - 1) + @as(usize, f.width) * 4;
            img.cpu = .{ .data = d[0..len], .stride = f.stride };
        }
        if (f.kind == c.MLH_FRAME_DMABUF) img.gpu = @ptrCast(@constCast(f.dmabuf));
        var out: api.CapturedFrame = .{
            .image = img,
            .seq = f.seq,
            .capture_start_us = @min(start_us, f.arrived_us),
            .captured_us = f.pts_us,
            .repeat = f.repeat != 0,
            .damage = damageRects(f, &self.damage),
        };
        if (f.has_cursor != 0) {
            const cur = f.cursor;
            out.cursor = .{
                .visible = cur.visible != 0,
                .x = cur.x,
                .y = cur.y,
                .hot_x = cur.hot_x,
                .hot_y = cur.hot_y,
                .serial = cur.serial,
                .bitmap = if (cur.bitmap) |b| .{
                    .width = cur.width,
                    .height = cur.height,
                    .format = .bgra8,
                    .cpu = .{ .data = b[0 .. @as(usize, cur.stride) * cur.height], .stride = cur.stride },
                } else null,
            };
        }
        return out;
    }

    fn pollPortal(self: *Capture) api.Error!void {
        const now = nowUs();
        if (now < self.next_poll_us) return;
        self.next_poll_us = now + std.time.us_per_s;
        if (self.portal) |p| {
            const rc = c.mlh_portal_poll(p);
            if (rc == c.MLH_E_LOST and self.portal_window) return self.windowGone("the ScreenCast session closed");
            try check("ScreenCast session", rc);
        }
    }

    /// Sharing a window, the stream or the portal session ended: the compositor ends
    /// them when the window closes (or the user stops sharing it). Stop capturing;
    /// `acquire` reports `error.Closed` from here on and the app ends the session.
    fn windowGone(self: *Capture, why: []const u8) api.Error {
        log.info("the shared window is gone ({s}); stopping capture", .{why});
        self.stop();
        return error.Closed;
    }

    /// A new picture, or a repeat of the last one with the cursor moved (`repeat` set).
    pub fn acquire(self: *Capture, timeout_us: api.Micros) api.Error!?api.CapturedFrame {
        const h = self.cap orelse return error.Closed;
        std.debug.assert(self.out == null);
        try self.pollPortal();
        const start_us = nowUs();
        var f: c.mlh_frame = undefined;
        const rc = c.mlh_capture_acquire(h, timeout_us, &f);
        if (rc == c.MLH_TIMEOUT) return null;
        if (rc == c.MLH_E_LOST and self.portal_window) return self.windowGone("the stream ended");
        try check("capture acquire", rc);
        self.out = f;
        return self.toFrame(&f, start_us);
    }

    pub fn repeatLast(self: *Capture) api.Error!?api.CapturedFrame {
        const h = self.cap orelse return error.Closed;
        std.debug.assert(self.out == null);
        const start_us = nowUs();
        var f: c.mlh_frame = undefined;
        const rc = c.mlh_capture_repeat(h, &f);
        if (rc == c.MLH_TIMEOUT) return null;
        try check("capture repeat", rc);
        self.out = f;
        var fr = self.toFrame(&f, start_us);
        fr.capture_start_us = start_us;
        fr.captured_us = start_us;
        return fr;
    }

    /// Copies `rect` of the frame that is out as bgra8 rows (api.Capture.VTable.readRect).
    pub fn readRect(self: *Capture, frame: *const api.CapturedFrame, rect: api.Rect, out: []u8) api.Error!void {
        const h = self.cap orelse return error.Closed;
        const f = &(self.out orelse return error.Closed);
        if (frame.seq != f.seq) return error.Closed;
        const row = @as(usize, rect.w) * 4;
        if (out.len < row * rect.h) return error.Unsupported;
        const rc = c.mlh_capture_read_rect(h, f, rect.x, rect.y, rect.w, rect.h, out.ptr, @intCast(row));
        if (rc == c.MLH_E_UNSUPPORTED) return error.Unsupported;
        try check("capture read_rect", rc);
    }

    pub fn release(self: *Capture, _: *const api.CapturedFrame) void {
        if (self.out) |*f| {
            if (self.cap) |h| c.mlh_capture_release(h, f);
        }
        self.out = null;
    }

    /// Stops the stream and ends the portal session.
    pub fn stop(self: *Capture) void {
        self.stopStream();
        self.closePortal();
    }

    fn stopStream(self: *Capture) void {
        self.release(undefined);
        if (self.cap) |h| c.mlh_capture_destroy(h);
        self.cap = null;
    }

    fn closePortal(self: *Capture) void {
        if (self.portal) |p| c.mlh_portal_close(p);
        self.portal = null;
    }

    /// The monitors the user shared through the portal (one stream each; `multiple`
    /// lets them pick several), as displays whose ids are stream indexes. Wayland gives
    /// an app no other view of the outputs, so there is no list before the first `start`
    /// (`error.Unsupported`). Sizes are in pixels for streams captured so far and in the
    /// compositor's logical units for the rest; positions are logical.
    pub fn displays(self: *Capture, out: []api.DisplayInfo) api.Error!usize {
        const p = self.portal orelse return error.Unsupported;
        var k: usize = 0;
        const n = c.mlh_portal_stream_count(p);
        var i: u32 = 0;
        while (i < n and k < out.len) : (i += 1) {
            var si: c.mlh_stream_info = undefined;
            if (c.mlh_portal_stream(p, i, &si) < 0) continue;
            const px: api.Size = if (i < max_streams) self.pixels[i] else .{ .width = 0, .height = 0 };
            if (streamDisplay(i, &si, px)) |d| {
                out[k] = d;
                k += 1;
            }
        }
        return k;
    }

    pub fn stats(self: *Capture) c.mlh_capture_stats {
        var s: c.mlh_capture_stats = std.mem.zeroes(c.mlh_capture_stats);
        if (self.cap) |h| c.mlh_capture_get_stats(h, &s);
        return s;
    }

    /// The portal stream being captured (its node, position and size in the desktop).
    pub fn streamInfo(self: *const Capture) c.mlh_stream_info {
        return self.stream;
    }

    pub fn portalVersion(self: *const Capture) u32 {
        return if (self.portal) |p| c.mlh_portal_version(p) else 0;
    }

    pub fn cursorMode(self: *const Capture) u32 {
        return if (self.portal) |p| c.mlh_portal_cursor_mode(p) else 0;
    }

    pub fn iface(self: *Capture) api.Capture {
        return api.bind(api.Capture, Capture, self);
    }
};

/// A C frame's damage as platform rectangles in `buf` (null when unknown).
pub fn damageRects(f: *const c.mlh_frame, buf: *[c.MLH_DAMAGE_MAX]api.Rect) ?[]const api.Rect {
    const d = f.damage orelse return null;
    const n = @min(f.n_damage, buf.len);
    for (d[0..n], buf[0..n]) |r, *o| o.* = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
    return buf[0..n];
}

/// Portal stream `index` as a display: `pixels` when known (it has been captured), else
/// the portal's logical size; null when neither is there. The first stream is primary.
pub fn streamDisplay(index: u32, si: *const c.mlh_stream_info, pixels: api.Size) ?api.DisplayInfo {
    const known = pixels.width > 0 and pixels.height > 0;
    if (!known and (si.width <= 0 or si.height <= 0)) return null;
    var d: api.DisplayInfo = .{
        .id = index,
        .width = if (known) pixels.width else @intCast(si.width),
        .height = if (known) pixels.height else @intCast(si.height),
        // "-1" when the portal gave no position.
        .x = @max(si.x, 0),
        .y = @max(si.y, 0),
        .primary = index == 0,
    };
    var buf: [api.DisplayInfo.name_max]u8 = undefined;
    const kind = switch (si.source_type) {
        2 => "Window",
        4 => "Virtual display",
        else => "Monitor",
    };
    d.setName(std.mem.print(&buf, "{s} {d}", .{ kind, index + 1 }) catch kind);
    return d;
}

// ---------------------------------------------------------------------------
// Audio

pub const AudioOptions = struct {
    /// Ring between PipeWire's thread and the reader.
    ring_ms: u32 = 500,
    /// Graph quantum to ask for (frames at 48 kHz: 256 = 5.3 ms).
    quantum: u32 = 256,
    /// A node to capture instead of the default sink's monitor.
    target: ?[:0]const u8 = null,
};

pub const AudioSource = struct {
    opts: AudioOptions,
    a: ?*c.mlh_audio = null,
    channels: u8 = 2,

    pub fn init(opts: AudioOptions) AudioSource {
        return .{ .opts = opts };
    }

    pub fn start(s: *AudioSource, fmt: api.AudioFormat) api.Error!api.AudioFormat {
        s.stop();
        var h: ?*c.mlh_audio = null;
        try check("PipeWire audio capture", c.mlh_audio_open(fmt.rate, fmt.channels, s.opts.ring_ms, s.opts.quantum, if (s.opts.target) |t| t.ptr else null, &h));
        s.a = h;
        s.channels = fmt.channels;
        return fmt;
    }

    pub fn read(s: *AudioSource, out: []f32, timeout_us: api.Micros) api.Error!api.AudioChunk {
        const h = s.a orelse return error.Closed;
        var got: u32 = 0;
        var t: i64 = 0;
        const frames: u32 = @intCast(out.len / s.channels);
        try check("audio read", c.mlh_audio_read(h, out.ptr, frames, timeout_us, &got, &t));
        return .{ .frames = got, .time_us = if (got > 0) t else nowUs() };
    }

    pub fn stop(s: *AudioSource) void {
        if (s.a) |h| c.mlh_audio_close(h);
        s.a = null;
    }

    pub const Info = struct { streaming: bool, quantum: u32, overruns: u64, queued: u32 };

    pub fn info(s: *AudioSource) ?Info {
        const h = s.a orelse return null;
        var st: c_int = 0;
        var q: u32 = 0;
        var o: u64 = 0;
        var qd: u32 = 0;
        c.mlh_audio_info(h, &st, &q, &o, &qd);
        return .{ .streaming = st != 0, .quantum = q, .overruns = o, .queued = qd };
    }

    pub fn iface(s: *AudioSource) api.AudioSource {
        return api.bind(api.AudioSource, AudioSource, s);
    }
};

// ---------------------------------------------------------------------------
// Input injection and the HostBackend bundle

/// uinput keyboard, mouse, absolute pointer and gamepads (input.zig).
pub const input = @import("input.zig");
/// Event codes, the key table and uinput devices (platform/linux/uinput.zig).
pub const uinput = @import("linux_uinput");
/// The `HostBackend` for `--host linux` (backend.zig).
pub const backend = @import("backend.zig");
