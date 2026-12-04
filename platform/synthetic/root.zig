//! The synthetic backend: the platform interface with no OS behind it, so the host and
//! client apps run end to end on any machine (CI, the sim, Linux over iroh).
//!
//!   Capture        renders the test pattern (platform/pattern.zig) stamped with the
//!                  capture clock and frame number, at the configured rate. It has N
//!                  fake displays of different sizes (`Options.displays`) to pick from,
//!                  and `setMode`/`addDisplay` change them mid-stream like a real
//!                  mode change or hotplug.
//!   Encoder        the passthrough codec: each access unit carries the pattern's stamp,
//!                  a CRC-32 of the pixels, reference bookkeeping (IDR, P, LTR, LTR
//!                  refresh), the coded format (chroma, bit depth, colour space, HDR
//!                  light levels) and deterministic filler that sizes it to the bitrate.
//!                  Every format of platform/format.zig, unless `Options` narrows it.
//!   Decoder        checks the filler, enforces references the way a real decoder does
//!                  (a P frame after a gap fails, a refresh needs its LTR), checks the
//!                  coded format against its config, re-renders the pattern and checks it
//!                  against the CRC.
//!   Presenter      reads the stamp back from the pixels, so every presented frame is
//!                  verified end to end; counts presents, unreadable frames and frames
//!                  whose colour space is not the configured one.
//!   InputSource    a scripted key press/release every `input_interval_us` and some motion.
//!   InputInjector  checks the keys arrive in the script's order.
//!   AudioSource    a stereo tone (440 Hz left, 660 Hz right) at 48 kHz, paced by the clock.
//!   AudioSink      a device that plays 48 kHz by the clock; counts underruns and how
//!                  much of what it played was the tone rather than silence.
const std = @import("std");
const api = @import("platform");
const core = @import("core");
const pattern = api.pattern;

const Micros = api.Micros;

/// Replays a committed H.264/HEVC stream as an encoder (for real decoders; web/testdata).
pub const fixture = @import("fixture.zig");

/// Sleeps the calling thread. Null in virtual time, where nothing may block.
pub const Sleeper = ?*const fn (ctx: ?*anyopaque, us: Micros) void;

// ---------------------------------------------------------------------------
// Passthrough access unit

pub const magic: u32 = 0x5450_534d; // "MSPT"
pub const header_len = 56;

/// The coded format as the access unit header carries it: chroma, bit depth and colour
/// space at bytes 5–7, HDR light levels at 44–47 (0 without metadata).
fn putFormat(f: api.VideoFormat, out: *[header_len]u8) void {
    out[5] = @backingInt(f.chroma);
    out[6] = f.bit_depth;
    out[7] = @backingInt(f.color);
    const m = f.hdr orelse return;
    std.mem.writeInt(u16, out[44..46], m.max_cll, .little);
    std.mem.writeInt(u16, out[46..48], m.max_fall, .little);
}

fn formatMatches(b: []const u8, f: api.VideoFormat) bool {
    const m = f.hdr orelse api.HdrMetadata{ .primaries = undefined, .white = undefined, .max_luminance = 0, .min_luminance = 0 };
    return b[5] == @backingInt(f.chroma) and b[6] == f.bit_depth and b[7] == @backingInt(f.color) and
        std.mem.readInt(u16, b[44..46], .little) == m.max_cll and std.mem.readInt(u16, b[46..48], .little) == m.max_fall;
}

pub const AuFlags = packed struct(u8) {
    keyframe: bool = false,
    ltr: bool = false,
    refresh: bool = false,
    /// An idle-refinement frame (`EncodeParams.refine_qp`), so the sim can count them.
    refine: bool = false,
    _r: u4 = 0,
};

pub const AuHeader = struct {
    flags: AuFlags,
    width: u32,
    height: u32,
    stamp: pattern.Stamp,
    /// Encoder's count of emitted frames.
    seq: u32,
    /// Seq of the frame this one references (itself for a keyframe).
    ref: u32,
    pixel_crc: u32,
    total_len: u32,
    ltr_token: u64,

    pub fn encode(h: AuHeader, out: *[header_len]u8) void {
        @memset(out, 0);
        std.mem.writeInt(u32, out[0..4], magic, .little);
        out[4] = @bitCast(h.flags);
        std.mem.writeInt(u32, out[8..12], h.width, .little);
        std.mem.writeInt(u32, out[12..16], h.height, .little);
        std.mem.writeInt(u64, out[16..24], h.stamp.time_us, .little);
        std.mem.writeInt(u32, out[24..28], h.stamp.frame, .little);
        std.mem.writeInt(u32, out[28..32], h.seq, .little);
        std.mem.writeInt(u32, out[32..36], h.ref, .little);
        std.mem.writeInt(u32, out[36..40], h.pixel_crc, .little);
        std.mem.writeInt(u32, out[40..44], h.total_len, .little);
        std.mem.writeInt(u64, out[48..56], h.ltr_token, .little);
    }

    pub fn decode(b: []const u8) ?AuHeader {
        if (b.len < header_len or std.mem.readInt(u32, b[0..4], .little) != magic) return null;
        return .{
            .flags = @bitCast(b[4]),
            .width = std.mem.readInt(u32, b[8..12], .little),
            .height = std.mem.readInt(u32, b[12..16], .little),
            .stamp = .{ .time_us = std.mem.readInt(u64, b[16..24], .little), .frame = std.mem.readInt(u32, b[24..28], .little) },
            .seq = std.mem.readInt(u32, b[28..32], .little),
            .ref = std.mem.readInt(u32, b[32..36], .little),
            .pixel_crc = std.mem.readInt(u32, b[36..40], .little),
            .total_len = std.mem.readInt(u32, b[40..44], .little),
            .ltr_token = std.mem.readInt(u64, b[48..56], .little),
        };
    }
};

fn filler(seq: u32, out: []u8) void {
    var prng = std.Random.DefaultPrng.init(0x5eed_0000 ^ @as(u64, seq) *% 0x9e3779b97f4a7c15);
    prng.random().bytes(out);
}

fn pixelCrc(px: []const u8) u32 {
    return std.hash.Crc32.hash(px);
}

fn stampTime(t: Micros) u64 {
    return @bitCast(t);
}

// ---------------------------------------------------------------------------
// Text panel

/// A static "text" panel on the left of the pattern, under the digits: glyph-like dark
/// marks (and a blue link colour) on a light page, the content lossless tiles are for.
/// With `period` frames > 0, one line of it changes every `period` frames (stamp.frame), so
/// tiles over it get damaged and sent again. Capture and decoder both draw it, so the
/// passthrough CRC still checks every pixel.
pub const TextPanel = struct {
    period: u32 = 0,

    pub const glyph_w = 6;
    pub const glyph_h = 10;

    pub fn rect(w: u32, h: u32) api.Rect {
        const bar_h = @max(h / 8, 4);
        const y0 = bar_h + h / 32 + h / 5 + h / 16;
        const y1 = h - h / 16;
        const x0 = w / 16;
        const x1 = w * 9 / 16;
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = if (y1 > y0) y1 - y0 else 0 };
    }

    fn rows(r: api.Rect) u32 {
        return r.h / glyph_h;
    }

    /// The line epoch `e` changes: lines in a stride, so consecutive changes land in
    /// different cells.
    fn lineOf(e: u32, n_rows: u32) u32 {
        return (e *% 7) % n_rows;
    }

    /// The epoch line `gy` last changed in (0: its first content).
    fn lineEpoch(t: TextPanel, gy: u32, n_rows: u32, frame: u32) u32 {
        if (t.period == 0 or n_rows == 0) return 0;
        var e = frame / t.period;
        var k: u32 = 0;
        while (e > 0 and k < n_rows) : ({
            e -= 1;
            k += 1;
        }) if (lineOf(e, n_rows) == gy) return e;
        return 0;
    }

    /// The line that changed at `frame` (null: none), for damage.
    pub fn changedLine(t: TextPanel, w: u32, h: u32, prev: u32, frame: u32) ?api.Rect {
        if (t.period == 0 or prev / t.period == frame / t.period) return null;
        const r = rect(w, h);
        const n = rows(r);
        if (n == 0) return null;
        // Several epochs passed: the whole panel may have changed.
        if (frame / t.period - prev / t.period != 1) return r;
        const gy = lineOf(frame / t.period, n);
        return .{ .x = r.x, .y = r.y + gy * glyph_h, .w = r.w, .h = glyph_h };
    }

    pub fn draw(t: TextPanel, px: []u8, w: u32, h: u32, stride: u32, frame: u32) void {
        const r = rect(w, h);
        const n = rows(r);
        const page = [4]u8{ 245, 248, 250, 255 };
        const ink = [4]u8{ 40, 30, 20, 255 };
        const link = [4]u8{ 200, 90, 20, 255 };
        var y: u32 = 0;
        while (y < r.h) : (y += 1) {
            const gy = y / glyph_h;
            const in_y = y % glyph_h;
            const ep = t.lineEpoch(gy, n, frame);
            const row = px[(r.y + y) * stride ..];
            var x: u32 = 0;
            while (x < r.w) : (x += 1) {
                const gx = x / glyph_w;
                const in_x = x % glyph_w;
                var hv: u64 = (@as(u64, gx) << 40) ^ (@as(u64, gy) << 20) ^ ep;
                hv = (hv ^ (hv >> 31)) *% 0x9e3779b97f4a7c15;
                hv ^= hv >> 29;
                // A glyph: a vertical stem, a bar across at one of three heights, and
                // sometimes a second stem (a few strokes on a page, like text).
                const blank = gy >= n or hv % 6 == 0 or in_x == glyph_w - 1 or in_y < 1 or in_y >= glyph_h - 1;
                const stem = @as(u32, @intCast(hv % 5));
                const bar = 1 + @as(u32, @intCast((hv >> 3) % 3)) * 3;
                const stem2 = if ((hv >> 6) % 3 == 0) @as(u32, @intCast((hv >> 8) % 5)) else stem;
                const on = !blank and (in_x == stem or in_x == stem2 or (in_y == bar and in_x < 5));
                const c = if (!on) page else if (gy % 5 == 3) link else ink;
                @memcpy(row[(r.x + x) * 4 ..][0..4], &c);
            }
        }
    }
};

// ---------------------------------------------------------------------------
// Capture

pub const Capture = struct {
    gpa: std.mem.Allocator,
    clock: api.Clock,
    sleeper: Sleeper,
    sleep_ctx: ?*anyopaque,
    width: u32 = 0,
    height: u32 = 0,
    interval_us: Micros = 16_667,
    buf: []u8 = &.{},
    seq: u64 = 0,
    next_due: ?Micros = null,
    last: ?api.CapturedFrame = null,
    out: bool = false,
    /// The fake displays; ids are indexes.
    display_list: [max_displays]api.DisplayInfo = undefined,
    n_displays: usize = 0,
    /// The display being captured, and whether the size follows its mode (no size asked).
    display: u32 = 0,
    native: bool = true,
    stats: struct { starts: u64 = 0, mode_follows: u64 = 0 } = .{},
    /// The "display" is in HDR mode: with `CaptureConfig.hdr`, frames are tagged HDR10 and
    /// `start` reports this metadata (the pixels stay the 8-bit pattern).
    hdr_display: ?api.HdrMetadata = null,
    color: api.ColorSpace = .sdr_bt709,
    /// Times (host clock) when the screen is still: `acquire` has nothing new, as a real
    /// backend reports a static desktop, so the app repeats and refines the last picture.
    still: []const StillWindow = &.{},
    /// Draw the text panel (the decoder must be told the same).
    text: ?TextPanel = null,
    /// Report each frame's damage, as a capture API does (else the app hashes cells).
    report_damage: bool = false,
    damage_buf: [8]api.Rect = undefined,
    prev_frame: ?u32 = null,

    pub const StillWindow = struct { from_us: Micros, until_us: Micros };

    fn isStill(c: *const Capture, now: Micros) bool {
        for (c.still) |w| if (now >= w.from_us and now < w.until_us) return true;
        return false;
    }

    pub const max_displays = 8;

    pub fn initDisplays(c: *Capture, sizes: []const api.Size) void {
        c.n_displays = 0;
        var x: i32 = 0;
        for (sizes[0..@min(sizes.len, max_displays)]) |sz| {
            var d: api.DisplayInfo = .{ .id = @intCast(c.n_displays), .width = sz.width, .height = sz.height, .refresh_mhz = 60_000, .x = x, .primary = c.n_displays == 0 };
            var nb: [24]u8 = undefined;
            d.setName(std.mem.print(&nb, "Synthetic {d}", .{c.n_displays + 1}) catch "Synthetic");
            c.display_list[c.n_displays] = d;
            c.n_displays += 1;
            x += @intCast(sz.width);
        }
    }

    pub fn displays(c: *Capture, out: []api.DisplayInfo) api.Error!usize {
        const n = @min(out.len, c.n_displays);
        @memcpy(out[0..n], c.display_list[0..n]);
        return n;
    }

    /// The display's mode changes (as if the user changed its resolution). A capture of
    /// it at its own size follows from the next frame.
    pub fn setMode(c: *Capture, id: u32, width: u32, height: u32) void {
        if (id >= c.n_displays) return;
        c.display_list[id].width = width;
        c.display_list[id].height = height;
    }

    /// A display is plugged in; returns its id.
    pub fn addDisplay(c: *Capture, size: api.Size) ?u32 {
        if (c.n_displays == max_displays) return null;
        const last = c.display_list[c.n_displays - 1];
        var d: api.DisplayInfo = .{ .id = @intCast(c.n_displays), .width = size.width, .height = size.height, .refresh_mhz = 60_000, .x = last.x + @as(i32, @intCast(last.width)) };
        d.setName("Synthetic hotplug");
        c.display_list[c.n_displays] = d;
        c.n_displays += 1;
        return d.id;
    }

    fn alloc(c: *Capture) api.Error!void {
        if (c.width < pattern.min_width or c.height < pattern.min_height) return error.Unsupported;
        if (c.buf.len > 0) c.gpa.free(c.buf);
        c.buf = &.{};
        c.buf = c.gpa.alloc(u8, c.width * c.height * 4) catch return error.OutOfMemory;
        c.prev_frame = null;
    }

    pub fn start(c: *Capture, cfg: api.CaptureConfig) api.Error!api.Size {
        if (cfg.display >= c.n_displays or cfg.window != 0) return error.Unsupported;
        const d = c.display_list[cfg.display];
        c.display = cfg.display;
        c.native = cfg.width == 0 or cfg.height == 0;
        c.width = if (c.native) d.width else cfg.width;
        c.height = if (c.native) d.height else cfg.height;
        try c.alloc();
        c.interval_us = @divTrunc(1_000_000, @as(Micros, @max(cfg.fps, 1)));
        c.next_due = null;
        c.last = null;
        c.stats.starts += 1;
        if (cfg.hdr) if (c.hdr_display) |m| {
            c.color = .hdr10;
            return .{ .width = c.width, .height = c.height, .color = .hdr10, .hdr = m };
        };
        c.color = .sdr_bt709;
        return .{ .width = c.width, .height = c.height };
    }

    pub fn acquire(c: *Capture, timeout_us: Micros) api.Error!?api.CapturedFrame {
        std.debug.assert(!c.out);
        if (c.buf.len == 0) return error.Closed;
        if (c.native) {
            const d = c.display_list[c.display];
            if (d.width != c.width or d.height != c.height) {
                c.width = d.width;
                c.height = d.height;
                try c.alloc();
                c.last = null;
                c.stats.mode_follows += 1;
            }
        }
        var now = c.clock.now();
        if (c.last != null and c.isStill(now)) {
            if (c.sleeper) |s| s(c.sleep_ctx, timeout_us);
            return null;
        }
        const due = c.next_due orelse now;
        if (now < due) {
            const s = c.sleeper orelse return null;
            if (due - now > timeout_us) {
                s(c.sleep_ctx, timeout_us);
                return null;
            }
            // Short sleeps: some hosts (macOS CI) overshoot long ones by many ms.
            while (now < due) {
                s(c.sleep_ctx, @min(due - now, 1000));
                now = c.clock.now();
            }
        }
        // Stay on the frame grid; skip slots we missed entirely.
        var next = due + c.interval_us;
        if (next <= now) next += (@divTrunc(now - next, c.interval_us) + 1) * c.interval_us;
        c.next_due = next;
        const start_us = now;
        const frame: u32 = @truncate(c.seq);
        pattern.render(c.buf, c.width, c.height, c.width * 4, .{ .time_us = stampTime(start_us), .frame = frame });
        if (c.text) |t| t.draw(c.buf, c.width, c.height, c.width * 4, frame);
        const f: api.CapturedFrame = .{
            .image = .{ .width = c.width, .height = c.height, .color = c.color, .cpu = .{ .data = c.buf, .stride = c.width * 4 } },
            .seq = c.seq,
            .capture_start_us = start_us,
            .captured_us = c.clock.now(),
            .damage = if (c.report_damage) c.damageSince(c.prev_frame, frame) else null,
        };
        c.prev_frame = frame;
        c.seq += 1;
        c.last = f;
        c.out = true;
        return f;
    }

    /// What changed since frame `prev` was drawn (null: everything): the barcode and
    /// digits band, the flash square, the motion bar's old and new columns (not where the
    /// text panel covers them), and a changed text line.
    fn damageSince(c: *Capture, prev_: ?u32, frame: u32) ?[]const api.Rect {
        const prev = prev_ orelse return null;
        const w = c.width;
        const h = c.height;
        var n: usize = 0;
        const bar_h = @max(h / 8, 4);
        const top = bar_h + h / 32 + h / 5;
        c.damage_buf[n] = .{ .x = 0, .y = 0, .w = w, .h = @min(top, h) };
        n += 1;
        const fl = @min(h / 4, w / 4);
        c.damage_buf[n] = .{ .x = w - fl, .y = h - fl, .w = fl, .h = fl };
        n += 1;
        const bar_w = @max(w / 64, 2);
        const panel: api.Rect = if (c.text != null) TextPanel.rect(w, h) else .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        for ([_]u32{ prev, frame }) |fr| {
            const bx = (fr % 64) * (w / 64);
            const col: api.Rect = .{ .x = bx, .y = top, .w = @min(bar_w, w - bx), .h = h -| top };
            if (panel.w > 0 and col.intersects(panel)) {
                c.damage_buf[n] = .{ .x = col.x, .y = top, .w = col.w, .h = panel.y -| top };
                c.damage_buf[n + 1] = .{ .x = col.x, .y = panel.y + panel.h, .w = col.w, .h = h -| (panel.y + panel.h) };
                n += 2;
            } else {
                c.damage_buf[n] = col;
                n += 1;
            }
        }
        if (c.text) |t| if (t.changedLine(w, h, prev, frame)) |r| {
            c.damage_buf[n] = r;
            n += 1;
        };
        return c.damage_buf[0..n];
    }

    pub fn repeatLast(c: *Capture) api.Error!?api.CapturedFrame {
        std.debug.assert(!c.out);
        var f = c.last orelse return null;
        f.repeat = true;
        c.out = true;
        return f;
    }

    pub fn release(c: *Capture, _: *const api.CapturedFrame) void {
        c.out = false;
    }

    pub fn stop(c: *Capture) void {
        if (c.buf.len > 0) c.gpa.free(c.buf);
        c.buf = &.{};
        c.last = null;
    }
};

// ---------------------------------------------------------------------------
// Encoder

pub const Encoder = struct {
    gpa: std.mem.Allocator,
    clock: api.Clock,
    cfg: ?api.EncoderConfig = null,
    buf: []u8 = &.{},
    slices: [16][]const u8 = undefined,
    seq: u32 = 0,
    last_seq: ?u32 = null,
    /// Long-term references marked and not yet invalidated by a keyframe: token -> seq.
    ltrs: [32]?struct { token: u64, seq: u32, acked: bool, forced: bool = false } = @splat(null),
    /// Mark every Nth frame as a long-term reference.
    ltr_interval: u32 = 30,
    /// Make a frame with seq in this set fail to "encode" (null): tests the drop path.
    drop_every: u32 = 0,
    /// Coded formats it offers for the passthrough codec.
    formats: api.Formats = api.Formats.all,
    /// Regional refine: the QP map block it reports (0: none), like H.264 macroblocks.
    qp_map_block: u16 = 16,
    /// Takes `EncodeParams.refine_qp` (caps.refine). Off: an encoder without it.
    refine: bool = true,
    stats: struct {
        frames: u64 = 0,
        keyframes: u64 = 0,
        refreshes: u64 = 0,
        dropped: u64 = 0,
        bytes: u64 = 0,
        configures: u64 = 0,
        /// Frames that came with a QP map, the blocks with an offset in them, and maps
        /// refused for a wrong size or a forced frame (the host must not send those).
        qp_maps: u64 = 0,
        qp_blocks: u64 = 0,
        qp_bad: u64 = 0,
        refines: u64 = 0,
        forced_ltrs: u64 = 0,
        last_refine_qp: u8 = 0,
        refreshes_from_forced: u64 = 0,
    } = .{},

    pub fn caps(e: *Encoder) api.EncoderCaps {
        return .{ .codecs = .{ .passthrough = true }, .ltr = true, .max_slices = 16, .cpu_input = true, .coded = .{ .passthrough = e.formats }, .qp_map = .{ .block = e.qp_map_block }, .refine = e.refine };
    }

    /// Counts a frame's QP map; one that doesn't fit the frame, or that comes with a forced
    /// frame, is a host bug the sim checks for.
    fn countQpMap(e: *Encoder, c: api.EncoderConfig, p: api.EncodeParams) void {
        const m = p.qp_map orelse return;
        const b: u32 = e.qp_map_block;
        if (b == 0 or m.block != b or m.cols != (c.width + b - 1) / b or m.rows != (c.height + b - 1) / b or
            m.offsets.len != @as(usize, m.cols) * m.rows or p.force != .none)
        {
            e.stats.qp_bad += 1;
            return;
        }
        e.stats.qp_maps += 1;
        for (m.offsets) |o| e.stats.qp_blocks += @intFromBool(o != 0);
    }

    pub fn configure(e: *Encoder, cfg: api.EncoderConfig) api.Error!void {
        if (cfg.codec != .passthrough) return error.Unsupported;
        if (cfg.slices == 0 or cfg.slices > e.slices.len) return error.Unsupported;
        if (!e.formats.supports(cfg.format)) return error.Unsupported;
        // A new format is a new sequence: it starts from a keyframe, with no references.
        if (e.cfg) |old| if (!old.format.eql(cfg.format)) {
            e.last_seq = null;
            e.ltrs = @splat(null);
        };
        e.cfg = cfg;
        e.stats.configures += 1;
    }

    fn frameBytes(e: *const Encoder, key: bool, refresh: bool, refine_qp: u8) usize {
        const c = e.cfg.?;
        const mean: f64 = @as(f64, @floatFromInt(c.bitrate_bps)) / 8.0 / @as(f64, @floatFromInt(@max(c.fps, 1)));
        // A refine step costs a few frame budgets, more for a lower QP cap (stage 1's
        // "within about four frame budgets").
        const refine_mult: f64 = if (refine_qp >= 24) 2.0 else if (refine_qp >= 16) 3.0 else 4.0;
        const mult: f64 = if (key) 2.0 else if (refresh) 1.5 else if (refine_qp != 0) refine_mult else 1.0;
        return @max(header_len + 16, @as(usize, @intFromFloat(mean * mult)));
    }

    fn ltrOf(e: *Encoder, token: u64) ?usize {
        for (e.ltrs, 0..) |l, i| if (l) |x| if (x.token == token) return i;
        return null;
    }

    pub fn encode(e: *Encoder, f: *const api.CapturedFrame, p: api.EncodeParams) api.Error!?api.EncodedFrame {
        var c = e.cfg orelse return error.Closed;
        const t0 = e.clock.now();
        if (p.bitrate_bps != 0) {
            c.bitrate_bps = p.bitrate_bps;
            e.cfg = c;
        }
        for (p.acked_ltr_tokens) |tok| if (e.ltrOf(tok)) |i| {
            e.ltrs[i].?.acked = true;
        };
        if (e.drop_every != 0 and (e.stats.frames + e.stats.dropped + 1) % e.drop_every == 0) {
            e.stats.dropped += 1;
            return null;
        }
        const img = f.image.cpu orelse return error.Unsupported;
        if (f.image.width != c.width or f.image.height != c.height) return error.Unsupported;
        // As the real encoders: PQ frames into an SDR encode (or SDR into HDR10) would show
        // with the wrong transfer, so the app must capture in the stream's dynamic range.
        if ((f.image.color == .hdr10) != (c.format.color == .hdr10)) return error.Unsupported;
        e.countQpMap(c, p);

        // Pick the reference.
        var key = e.last_seq == null or p.force == .idr;
        var refresh = false;
        var ref: u32 = e.last_seq orelse 0;
        if (!key and p.force == .ltr_refresh) {
            // Newest acked long-term reference.
            var best: ?u32 = null;
            var forced = false;
            for (e.ltrs) |l| if (l) |x| if (x.acked and (best == null or x.seq -% best.? < 1 << 31)) {
                best = x.seq;
                forced = x.forced;
            };
            if (best) |b| {
                ref = b;
                refresh = true;
                if (forced) e.stats.refreshes_from_forced += 1;
            } else key = true;
        }
        const seq = e.seq;
        if (key) {
            ref = seq;
            e.ltrs = @splat(null);
        }
        const refine_qp: u8 = if (e.refine and !key and !refresh) p.refine_qp else 0;
        const mark_ltr = key or seq % e.ltr_interval == 0 or p.force_ltr;
        const forced_mark = p.force_ltr and !key and seq % e.ltr_interval != 0;
        if (forced_mark) e.stats.forced_ltrs += 1;
        const token: u64 = if (mark_ltr) @as(u64, seq) + 1 else 0;
        if (mark_ltr) {
            // Replace the oldest slot.
            var slot: usize = 0;
            for (e.ltrs, 0..) |l, i| {
                if (l == null) {
                    slot = i;
                    break;
                }
                if (seq -% l.?.seq > seq -% e.ltrs[slot].?.seq) slot = i;
            }
            e.ltrs[slot] = .{ .token = token, .seq = seq, .acked = false, .forced = p.force_ltr };
        }

        const total = e.frameBytes(key, refresh, refine_qp);
        if (e.buf.len < total) {
            if (e.buf.len > 0) e.gpa.free(e.buf);
            e.buf = e.gpa.alloc(u8, @max(total, 64 * 1024)) catch return error.OutOfMemory;
        }
        const out = e.buf[0..total];
        const stride = c.width * 4;
        const rows = img.data[0 .. stride * c.height];
        const crc = if (img.stride == stride) pixelCrc(rows) else return error.Unsupported;
        const stamp = pattern.read(img.data, c.width, c.height, img.stride) orelse return error.CodecFailed;
        (AuHeader{
            .flags = .{ .keyframe = key, .ltr = mark_ltr, .refresh = refresh, .refine = refine_qp != 0 },
            .width = c.width,
            .height = c.height,
            .stamp = stamp,
            .seq = seq,
            .ref = ref,
            .pixel_crc = crc,
            .total_len = @intCast(total),
            .ltr_token = token,
        }).encode(out[0..header_len]);
        putFormat(c.format, out[0..header_len]);
        filler(seq, out[header_len..]);

        const n: usize = @min(c.slices, total / 64);
        const cut = total / @max(n, 1);
        for (0..@max(n, 1)) |i| {
            const lo = i * cut;
            const hi = if (i + 1 == @max(n, 1)) total else lo + cut;
            e.slices[i] = out[lo..hi];
        }
        e.seq +%= 1;
        e.last_seq = seq;
        e.stats.frames += 1;
        e.stats.bytes += total;
        if (key) e.stats.keyframes += 1;
        if (refresh) e.stats.refreshes += 1;
        if (refine_qp != 0) {
            e.stats.refines += 1;
            e.stats.last_refine_qp = refine_qp;
        }
        return .{
            .slices = e.slices[0..@max(n, 1)],
            .keyframe = key,
            .ltr_token = if (mark_ltr) token else null,
            .ltr_refresh = refresh,
            .refine = refine_qp != 0,
            .encode_start_us = t0,
            .encoded_us = e.clock.now(),
        };
    }

    pub fn deinit(e: *Encoder) void {
        if (e.buf.len > 0) e.gpa.free(e.buf);
        e.buf = &.{};
    }
};

// ---------------------------------------------------------------------------
// Decoder

pub const Decoder = struct {
    gpa: std.mem.Allocator,
    clock: api.Clock,
    cfg: ?api.DecoderConfig = null,
    buf: []u8 = &.{},
    check: []u8 = &.{},
    last_seq: ?u32 = null,
    /// Decoded long-term references (by seq).
    ltrs: [32]?u32 = @splat(null),
    ltr_next: usize = 0,
    out: bool = false,
    /// Coded formats it takes for the passthrough codec.
    formats: api.Formats = api.Formats.all,
    /// The host draws the text panel (Options.text).
    text: ?TextPanel = null,
    /// Keep-sharp (Options.sharp): follow `AccessUnit.sharp` with a copy the size of the
    /// sharp space, and check every held cell against the picture.
    sharp: ?SharpCopy = null,
    stats: struct { frames: u64 = 0, missing_ref: u64 = 0, corrupt: u64 = 0, wrong_format: u64 = 0 } = .{},

    pub fn caps(d: *Decoder) api.DecoderCaps {
        return .{ .codecs = .{ .passthrough = true }, .cpu_output = true, .coded = .{ .passthrough = d.formats }, .sharp = d.sharp != null };
    }

    pub fn configure(d: *Decoder, cfg: api.DecoderConfig) api.Error!void {
        if (cfg.codec != .passthrough) return error.Unsupported;
        if (!d.formats.supports(cfg.format)) return error.Unsupported;
        if (cfg.width < pattern.min_width or cfg.height < pattern.min_height) return error.Unsupported;
        // The dimensions come from the host: refuse a frame whose size (or row stride)
        // does not fit in a u32 instead of overflowing.
        const size = std.math.mul(u32, cfg.width, 4) catch return error.Unsupported;
        const total = std.math.mul(u32, size, cfg.height) catch return error.Unsupported;
        d.freeBufs();
        d.buf = d.gpa.alloc(u8, total) catch return error.OutOfMemory;
        d.check = d.gpa.alloc(u8, 64 * 1024) catch return error.OutOfMemory;
        d.cfg = cfg;
        d.last_seq = null;
        d.ltrs = @splat(null);
    }

    fn haveLtr(d: *const Decoder, seq: u32) bool {
        for (d.ltrs) |l| if (l == seq) return true;
        return false;
    }

    pub fn decode(d: *Decoder, au: *const api.AccessUnit) api.Error!?api.DecodedFrame {
        std.debug.assert(!d.out);
        const c = d.cfg orelse return error.Closed;
        const h = AuHeader.decode(au.data) orelse {
            d.stats.corrupt += 1;
            return error.CodecFailed;
        };
        if (h.total_len != au.data.len or h.width != c.width or h.height != c.height or h.flags.keyframe != au.keyframe) {
            d.stats.corrupt += 1;
            return error.CodecFailed;
        }
        // A stream in another format than the config named: the host's bug, and a real
        // decoder would produce garbage or fail.
        if (!formatMatches(au.data, c.format)) {
            d.stats.wrong_format += 1;
            d.stats.corrupt += 1;
            return error.CodecFailed;
        }
        // Filler, in chunks.
        var off: usize = header_len;
        var prng = std.Random.DefaultPrng.init(0x5eed_0000 ^ @as(u64, h.seq) *% 0x9e3779b97f4a7c15);
        while (off < au.data.len) {
            const n = @min(d.check.len, au.data.len - off);
            prng.random().bytes(d.check[0..n]);
            if (!std.mem.eql(u8, d.check[0..n], au.data[off..][0..n])) {
                d.stats.corrupt += 1;
                return error.CodecFailed;
            }
            off += n;
        }
        // References, as a real decoder would hold them.
        const ok_ref = if (h.flags.keyframe)
            true
        else if (h.flags.refresh)
            d.haveLtr(h.ref)
        else
            d.last_seq != null and d.last_seq.? == h.ref;
        if (!ok_ref) {
            d.stats.missing_ref += 1;
            return error.CodecFailed;
        }
        if (h.flags.keyframe) d.ltrs = @splat(null);
        pattern.render(d.buf, c.width, c.height, c.width * 4, h.stamp);
        if (d.text) |t| t.draw(d.buf, c.width, c.height, c.width * 4, h.stamp.frame);
        if (pixelCrc(d.buf) != h.pixel_crc) {
            d.stats.corrupt += 1;
            return error.CodecFailed;
        }
        if (d.sharp) |*sc| if (au.sharp) |p| sc.apply(d.gpa, p, d.buf, c.width, c.height);
        d.last_seq = h.seq;
        if (h.flags.ltr) {
            d.ltrs[d.ltr_next] = h.seq;
            d.ltr_next = (d.ltr_next + 1) % d.ltrs.len;
        }
        d.stats.frames += 1;
        d.out = true;
        return .{
            .frame_id = au.frame_id,
            .image = .{ .width = c.width, .height = c.height, .color = c.format.color, .cpu = .{ .data = d.buf, .stride = c.width * 4 } },
            .decoded_us = d.clock.now(),
        };
    }

    pub fn release(d: *Decoder, _: *const api.DecodedFrame) void {
        d.out = false;
    }

    fn freeBufs(d: *Decoder) void {
        if (d.buf.len > 0) d.gpa.free(d.buf);
        if (d.check.len > 0) d.gpa.free(d.check);
        d.buf = &.{};
        d.check = &.{};
    }

    pub fn deinit(d: *Decoder) void {
        d.freeBufs();
        if (d.sharp) |*sc| sc.deinit(d.gpa);
    }
};

/// The synthetic decoder's keep-sharp copy: what an app does (core/sharp), on the CPU with
/// nearest-neighbour scaling. A held cell must show what the picture shows there now, or
/// the copy is covering a change (the bug keep-sharp must never have): where the copy came
/// from a picture of the same size as this one, every held pixel is compared exactly.
pub const SharpCopy = struct {
    copy: []u8 = &.{},
    width: u32 = 0,
    height: u32 = 0,
    /// Per cell: the size of the picture its copy came from (0: none yet).
    src: []api.Size = &.{},
    stats: Stats = .{},

    pub const Stats = struct {
        plans: u64 = 0,
        copies: u64 = 0,
        /// Held cells, those checked (same size as the copy's picture), and pixels of
        /// checked cells that differ from the picture (must be 0).
        held: u64 = 0,
        checked: u64 = 0,
        wrong_pixels: u64 = 0,
        /// Held cells with no copy yet (must be 0).
        empty_holds: u64 = 0,
        oom: u64 = 0,
    };

    pub fn deinit(sc: *SharpCopy, gpa: std.mem.Allocator) void {
        gpa.free(sc.copy);
        gpa.free(sc.src);
        sc.copy = &.{};
        sc.src = &.{};
    }

    fn apply(sc: *SharpCopy, gpa: std.mem.Allocator, p: *const api.SharpPlan, pic: []const u8, pw: u32, ph: u32) void {
        sc.stats.plans += 1;
        if (p.reset or p.width != sc.width or p.height != sc.height) {
            sc.deinit(gpa);
            sc.copy = gpa.alloc(u8, @as(usize, p.width) * p.height * 4) catch {
                sc.stats.oom += 1;
                sc.width = 0;
                return;
            };
            sc.src = gpa.alloc(api.Size, p.ops.len) catch {
                gpa.free(sc.copy);
                sc.copy = &.{};
                sc.stats.oom += 1;
                sc.width = 0;
                return;
            };
            @memset(sc.src, .{ .width = 0, .height = 0 });
            sc.width = p.width;
            sc.height = p.height;
        }
        const cell = core.sharp.wire.cell_size;
        for (p.ops, 0..) |op, i| {
            const cx = (i % p.cols) * cell;
            const cy = (i / p.cols) * cell;
            const cw = @min(cell, p.width - cx);
            const ch = @min(cell, p.height - cy);
            if (op > @backingInt(api.SharpOp.hold)) {
                sc.stats.wrong_pixels += 1;
                continue;
            }
            switch (@as(api.SharpOp, @fromBackingInt(op))) {
                .video => {},
                .copy => {
                    sc.stats.copies += 1;
                    for (0..ch) |y| for (0..cw) |x| {
                        const sx = (cx + x) * pw / p.width;
                        const sy = (cy + y) * ph / p.height;
                        @memcpy(sc.copy[((cy + y) * p.width + cx + x) * 4 ..][0..4], pic[(sy * pw + sx) * 4 ..][0..4]);
                    };
                    sc.src[i] = .{ .width = pw, .height = ph };
                },
                .hold => {
                    sc.stats.held += 1;
                    if (sc.src[i].width == 0) {
                        sc.stats.empty_holds += 1;
                        continue;
                    }
                    if (sc.src[i].width != pw or sc.src[i].height != ph) continue;
                    sc.stats.checked += 1;
                    for (0..ch) |y| for (0..cw) |x| {
                        const sx = (cx + x) * pw / p.width;
                        const sy = (cy + y) * ph / p.height;
                        if (!std.mem.eql(u8, sc.copy[((cy + y) * p.width + cx + x) * 4 ..][0..3], pic[(sy * pw + sx) * 4 ..][0..3])) sc.stats.wrong_pixels += 1;
                    };
                },
            }
        }
    }
};

// ---------------------------------------------------------------------------
// Presenter

pub const Presenter = struct {
    clock: api.Clock,
    /// For the tile layer (null: no tiles).
    gpa: ?std.mem.Allocator = null,
    cfg: ?api.PresenterConfig = null,
    /// Stamp read back from the last presented picture, and its size.
    last_stamp: ?pattern.Stamp = null,
    last_size: ?api.Size = null,
    /// The lossless tile layer: bgra pixels and which of them are opaque, at the stream's
    /// size, and whether the last update said to draw it.
    layer: []u8 = &.{},
    covered: []bool = &.{},
    layer_size: api.Size = .{ .width = 0, .height = 0 },
    layer_visible: bool = false,
    stats: struct {
        presents: u64 = 0,
        unreadable: u64 = 0,
        overlays: u64 = 0,
        wrong_color: u64 = 0,
        /// Tile layer: updates and ops applied; presents that drew opaque tile pixels,
        /// and how many; pixels drawn that differ from the video under them (a stale or
        /// wrong tile on screen: the bug lossless tiles must never have), and the presents
        /// that had any. A put outside the layer is `tile_bad_ops`.
        tile_updates: u64 = 0,
        tile_puts: u64 = 0,
        tile_clears: u64 = 0,
        tile_presents: u64 = 0,
        tile_pixels: u64 = 0,
        tile_wrong_pixels: u64 = 0,
        tile_wrong_presents: u64 = 0,
        tile_bad_ops: u64 = 0,
        /// Opaque pixels in the layer at the last present (0 when hidden).
        tile_last_pixels: u64 = 0,
    } = .{},

    pub fn configure(p: *Presenter, cfg: api.PresenterConfig) api.Error!void {
        p.cfg = cfg;
    }

    pub fn present(p: *Presenter, f: *const api.DecodedFrame, o: ?*const api.Overlay) api.Error!api.Presented {
        if (p.cfg == null) return error.Closed;
        const img = f.image.cpu orelse return error.Unsupported;
        if (pattern.read(img.data, f.image.width, f.image.height, img.stride)) |s| {
            p.last_stamp = s;
        } else {
            p.last_stamp = null;
            p.stats.unreadable += 1;
        }
        if (o != null) p.stats.overlays += 1;
        if (f.image.color != p.cfg.?.format.color) p.stats.wrong_color += 1;
        p.checkTiles(f, img);
        p.stats.presents += 1;
        p.last_size = .{ .width = f.image.width, .height = f.image.height };
        return .{ .presented_us = p.clock.now() };
    }

    /// Optional presenter method: apply the update to the layer the next present draws.
    pub fn tiles(p: *Presenter, u: *const api.TileUpdate) api.Error!void {
        const gpa = p.gpa orelse return error.Unsupported;
        p.stats.tile_updates += 1;
        if (u.width != p.layer_size.width or u.height != p.layer_size.height) {
            p.freeLayer();
            const n = std.math.mul(usize, u.width, u.height) catch return error.Unsupported;
            p.layer = gpa.alloc(u8, n * 4) catch return error.OutOfMemory;
            p.covered = gpa.alloc(bool, n) catch {
                gpa.free(p.layer);
                p.layer = &.{};
                return error.OutOfMemory;
            };
            @memset(p.covered, false);
            p.layer_size = .{ .width = u.width, .height = u.height };
        }
        const w = u.width;
        for (u.ops) |op| switch (op) {
            .clear_all => {
                @memset(p.covered, false);
                p.stats.tile_clears += 1;
            },
            .clear => |r| {
                const c = r.clip(w, u.height);
                var y = c.y;
                while (y < c.y + c.h) : (y += 1) @memset(p.covered[y * w + c.x ..][0..c.w], false);
                p.stats.tile_clears += 1;
            },
            .put => |t| {
                const r = t.rect;
                if (r.x + r.w > w or r.y + r.h > u.height or t.pixels.len < @as(usize, r.w) * r.h * 4) {
                    p.stats.tile_bad_ops += 1;
                    continue;
                }
                var y: u32 = 0;
                while (y < r.h) : (y += 1) {
                    const at = (r.y + y) * w + r.x;
                    @memcpy(p.layer[at * 4 ..][0 .. r.w * 4], t.pixels[y * r.w * 4 ..][0 .. r.w * 4]);
                    @memset(p.covered[at..][0..r.w], true);
                }
                p.stats.tile_puts += 1;
            },
        };
        p.layer_visible = u.visible;
    }

    /// Every opaque tile pixel this present draws must equal the video pixel under it:
    /// the synthetic decoder's picture is exactly the captured one, so a difference is a
    /// tile shown over content that changed (or a wrong tile).
    fn checkTiles(p: *Presenter, f: *const api.DecodedFrame, img: api.Image.Cpu) void {
        p.stats.tile_last_pixels = 0;
        if (!p.layer_visible or p.covered.len == 0) return;
        if (f.image.width != p.layer_size.width or f.image.height != p.layer_size.height) {
            // A layer of another size is never drawn over this picture.
            return;
        }
        const w = p.layer_size.width;
        var shown: u64 = 0;
        var wrong: u64 = 0;
        var y: u32 = 0;
        while (y < p.layer_size.height) : (y += 1) {
            const row = img.data[y * img.stride ..];
            for (p.covered[y * w ..][0..w], 0..) |cov, x| {
                if (!cov) continue;
                shown += 1;
                const a = p.layer[(y * w + x) * 4 ..][0..3];
                if (!std.mem.eql(u8, a, row[x * 4 ..][0..3])) wrong += 1;
            }
        }
        if (shown == 0) return;
        p.stats.tile_presents += 1;
        p.stats.tile_pixels += shown;
        p.stats.tile_last_pixels = shown;
        if (wrong > 0) {
            p.stats.tile_wrong_pixels += wrong;
            p.stats.tile_wrong_presents += 1;
        }
    }

    fn freeLayer(p: *Presenter) void {
        const gpa = p.gpa orelse return;
        if (p.layer.len > 0) gpa.free(p.layer);
        if (p.covered.len > 0) gpa.free(p.covered);
        p.layer = &.{};
        p.covered = &.{};
        p.layer_size = .{ .width = 0, .height = 0 };
    }

    pub fn deinit(p: *Presenter) void {
        p.freeLayer();
    }
};

// ---------------------------------------------------------------------------
// Input

/// The `i`th scripted key event: HID usages 4.. (a, b, ...), press on even i, release on odd.
pub fn scriptKey(i: u64) struct { code: u16, down: bool } {
    return .{ .code = @intCast(4 + (i / 2) % 26), .down = i % 2 == 0 };
}

pub const InputSource = struct {
    clock: api.Clock,
    interval_us: Micros,
    /// Stop after this many key events (0: never).
    limit: u64 = 0,
    next_us: ?Micros = null,
    sent: u64 = 0,

    pub fn poll(s: *InputSource, out: []api.InputEvent) api.Error!usize {
        const now = s.clock.now();
        const due = s.next_us orelse {
            s.next_us = now + s.interval_us;
            return 0;
        };
        var n: usize = 0;
        if (now >= due and out.len >= 2 and (s.limit == 0 or s.sent < s.limit)) {
            const k = scriptKey(s.sent);
            out[0] = .{ .time_us = now, .what = .{ .key = .{ .code = k.code, .down = k.down } } };
            out[1] = .{ .time_us = now, .what = .{ .move_rel = .{ .dx = 3, .dy = -2 } } };
            n = 2;
            s.sent += 1;
            s.next_us = due + s.interval_us;
        }
        return n;
    }
};

pub const InputInjector = struct {
    keys: u64 = 0,
    wrong: u64 = 0,
    motion: [2]i64 = .{ 0, 0 },
    other: u64 = 0,

    pub fn inject(j: *InputInjector, a: @import("core").input.Action) api.Error!void {
        switch (a) {
            .key => |k| {
                const want = scriptKey(j.keys);
                if (k.code != want.code or k.down != want.down) j.wrong += 1;
                j.keys += 1;
            },
            .motion => |m| {
                j.motion[0] += m.dx;
                j.motion[1] += m.dy;
            },
            else => j.other += 1,
        }
    }
};

// ---------------------------------------------------------------------------
// Audio

pub const AudioSource = struct {
    clock: api.Clock,
    sleeper: Sleeper,
    sleep_ctx: ?*anyopaque,
    channels: u8 = 2,
    start_us: ?Micros = null,
    /// Frames handed out so far.
    produced: u64 = 0,
    stats: struct { frames: u64 = 0, skipped: u64 = 0 } = .{},

    pub const amplitude: f32 = 0.25;
    /// Never hand out more than this backlog; a reader that falls behind skips ahead.
    pub const max_backlog: u64 = api.audio_rate / 5;

    pub fn start(a: *AudioSource, fmt: api.AudioFormat) api.Error!api.AudioFormat {
        if (fmt.rate != api.audio_rate or fmt.channels == 0 or fmt.channels > 2) return error.Unsupported;
        a.channels = fmt.channels;
        a.start_us = a.clock.now();
        a.produced = 0;
        return fmt;
    }

    fn due(a: *const AudioSource, now: Micros) u64 {
        const el: u64 = @intCast(@max(0, now - a.start_us.?));
        return el * api.audio_rate / 1_000_000;
    }

    pub fn read(a: *AudioSource, out: []f32, timeout_us: Micros) api.Error!api.AudioChunk {
        if (a.start_us == null) return error.Closed;
        var now = a.clock.now();
        if (a.due(now) <= a.produced and timeout_us > 0) if (a.sleeper) |s| {
            s(a.sleep_ctx, @min(timeout_us, 1000));
            now = a.clock.now();
        };
        const d = a.due(now);
        if (d > a.produced + max_backlog) {
            a.stats.skipped += d - max_backlog - a.produced;
            a.produced = d - max_backlog;
        }
        const n: usize = @intCast(@min(d -| a.produced, out.len / a.channels));
        const t0 = a.start_us.? + @as(Micros, @intCast(a.produced * 1_000_000 / api.audio_rate));
        for (0..n) |i| {
            const k = a.produced + i;
            for (0..a.channels) |ch| out[i * a.channels + ch] = tone(k, @intCast(ch));
        }
        a.produced += n;
        a.stats.frames += n;
        return .{ .frames = n, .time_us = t0 };
    }

    pub fn stop(a: *AudioSource) void {
        a.start_us = null;
    }

    pub fn tone(k: u64, ch: u8) f32 {
        const hz: f64 = if (ch == 0) 440 else 660;
        const ph = @as(f64, @floatFromInt(k % api.audio_rate)) * hz / api.audio_rate;
        return amplitude * @as(f32, @floatCast(@sin(2 * std.math.pi * ph)));
    }
};

pub const AudioSink = struct {
    clock: api.Clock,
    channels: u8 = 2,
    started: bool = false,
    /// The device starts playing at the first write.
    play_start_us: ?Micros = null,
    played: u64 = 0,
    queue: u64 = 0,
    dry: bool = false,
    stats: struct {
        written: u64 = 0,
        /// Times the device ran dry after it started, and frames it had to play as silence.
        underruns: u64 = 0,
        underrun_frames: u64 = 0,
        /// Written frames louder than a tenth of the tone: the tone got through.
        loud: u64 = 0,
        max_queued: u64 = 0,
    } = .{},

    pub const capacity: u64 = api.audio_rate / 5;

    pub fn start(a: *AudioSink, fmt: api.AudioFormat) api.Error!api.AudioFormat {
        if (fmt.rate != api.audio_rate or fmt.channels == 0 or fmt.channels > 2) return error.Unsupported;
        a.channels = fmt.channels;
        a.started = true;
        return fmt;
    }

    fn advance(a: *AudioSink) void {
        const t0 = a.play_start_us orelse return;
        const el: u64 = @intCast(@max(0, a.clock.now() - t0));
        const target = el * api.audio_rate / 1_000_000;
        const want = target -| a.played;
        if (want > a.queue) {
            if (!a.dry) a.stats.underruns += 1;
            a.dry = true;
            a.stats.underrun_frames += want - a.queue;
            a.queue = 0;
        } else a.queue -= want;
        a.played = target;
    }

    pub fn write(a: *AudioSink, pcm: []const f32) api.Error!usize {
        if (!a.started) return error.Closed;
        a.advance();
        const n = @min(pcm.len / a.channels, capacity - a.queue);
        if (n == 0) return 0;
        if (a.play_start_us == null) a.play_start_us = a.clock.now();
        for (0..n) |i| {
            if (@abs(pcm[i * a.channels]) > AudioSource.amplitude / 10) a.stats.loud += 1;
        }
        a.queue += n;
        a.dry = false;
        a.stats.written += n;
        a.stats.max_queued = @max(a.stats.max_queued, a.queue);
        return n;
    }

    pub fn queued(a: *AudioSink) usize {
        a.advance();
        return @intCast(a.queue);
    }

    pub fn stop(a: *AudioSink) void {
        a.started = false;
    }
};

// ---------------------------------------------------------------------------
// Bundles

pub const Options = struct {
    clock: api.Clock,
    /// Null in virtual time.
    sleeper: Sleeper = null,
    sleep_ctx: ?*anyopaque = null,
    width: u32 = 640,
    height: u32 = 360,
    /// Host: the fake displays (display 0 is primary). Empty: one, `width`×`height`.
    displays: []const api.Size = &.{},
    /// Client: a scripted key event this often (0: none).
    input_interval_us: Micros = 25_000,
    input_limit: u64 = 0,
    /// Offer the audio source (host) and sink (client).
    audio: bool = true,
    /// Coded formats the encoder (host) and decoder (client) offer for passthrough.
    encoder_formats: api.Formats = api.Formats.all,
    decoder_formats: api.Formats = api.Formats.all,
    /// Host: the captured display is in HDR mode with this metadata (frames are HDR10
    /// when the app asks for HDR capture). Client: what its display shows.
    hdr_display: ?api.HdrMetadata = null,
    display: api.DisplayCaps = .{},
    /// Both sides: the host draws the text panel and the client's decoder expects it.
    text: ?TextPanel = null,
    /// Host: capture reports damage rects (else the app hashes cells).
    report_damage: bool = false,
    /// Client: the presenter has a tile layer (and the client asks for tiles).
    tiles: bool = true,
    /// Client: the decoder keeps a keep-sharp copy (and the client asks for keep-sharp
    /// metadata), checking every held cell against the picture.
    sharp: bool = false,
};

pub const Host = struct {
    gpa: std.mem.Allocator,
    capture: Capture,
    encoder: Encoder,
    injector: InputInjector = .{},
    audio: AudioSource,
    with_audio: bool,
    clock: api.Clock,

    pub fn backend(h: *Host) api.HostBackend {
        return .{
            .clock = h.clock,
            .capture = api.bind(api.Capture, Capture, &h.capture),
            .encoder = api.bind(api.Encoder, Encoder, &h.encoder),
            .input = api.bind(api.InputInjector, InputInjector, &h.injector),
            .audio = if (h.with_audio) api.bind(api.AudioSource, AudioSource, &h.audio) else null,
            .deinit_ptr = h,
            .deinitFn = deinitHost,
        };
    }

    fn deinitHost(p: ?*anyopaque) void {
        const h: *Host = @ptrCast(@alignCast(p.?));
        h.capture.stop();
        h.encoder.deinit();
        h.gpa.destroy(h);
    }
};

/// The presenter without its tile layer: a client that never asks for tiles.
const NoTiles = opaque {
    fn of(t: *NoTiles) *Presenter {
        return @ptrCast(@alignCast(t));
    }
    pub fn configure(t: *NoTiles, cfg: api.PresenterConfig) api.Error!void {
        return of(t).configure(cfg);
    }
    pub fn present(t: *NoTiles, f: *const api.DecodedFrame, o: ?*const api.Overlay) api.Error!api.Presented {
        return of(t).present(f, o);
    }
    pub fn deinit(t: *NoTiles) void {
        of(t).deinit();
    }
};

pub const Client = struct {
    gpa: std.mem.Allocator,
    decoder: Decoder,
    presenter: Presenter,
    input: InputSource,
    audio: AudioSink,
    clock: api.Clock,
    with_input: bool,
    with_audio: bool,
    display: api.DisplayCaps,

    pub fn backend(c: *Client) api.ClientBackend {
        return .{
            .clock = c.clock,
            .decoder = api.bind(api.Decoder, Decoder, &c.decoder),
            .presenter = if (c.presenter.gpa != null) api.bind(api.Presenter, Presenter, &c.presenter) else api.bind(api.Presenter, NoTiles, @ptrCast(&c.presenter)),
            .input = if (c.with_input) api.bind(api.InputSource, InputSource, &c.input) else null,
            .audio = if (c.with_audio) api.bind(api.AudioSink, AudioSink, &c.audio) else null,
            .display = c.display,
            .deinit_ptr = c,
            .deinitFn = deinitClient,
        };
    }

    fn deinitClient(p: ?*anyopaque) void {
        const c: *Client = @ptrCast(@alignCast(p.?));
        c.decoder.deinit();
        c.presenter.deinit();
        c.gpa.destroy(c);
    }
};

/// The synthetic host. Keep the pointer to read its stats; `backend().deinit()` frees it.
pub fn openHost(gpa: std.mem.Allocator, o: Options) !*Host {
    const h = try gpa.create(Host);
    h.* = .{
        .gpa = gpa,
        .clock = o.clock,
        .capture = .{ .gpa = gpa, .clock = o.clock, .sleeper = o.sleeper, .sleep_ctx = o.sleep_ctx, .hdr_display = o.hdr_display, .text = o.text, .report_damage = o.report_damage },
        .encoder = .{ .gpa = gpa, .clock = o.clock, .formats = o.encoder_formats },
        .audio = .{ .clock = o.clock, .sleeper = o.sleeper, .sleep_ctx = o.sleep_ctx },
        .with_audio = o.audio,
    };
    h.capture.initDisplays(if (o.displays.len > 0) o.displays else &.{.{ .width = o.width, .height = o.height }});
    return h;
}

pub fn openClient(gpa: std.mem.Allocator, o: Options) !*Client {
    const c = try gpa.create(Client);
    c.* = .{
        .gpa = gpa,
        .clock = o.clock,
        .decoder = .{ .gpa = gpa, .clock = o.clock, .formats = o.decoder_formats, .text = o.text, .sharp = if (o.sharp) .{} else null },
        .presenter = .{ .clock = o.clock, .gpa = if (o.tiles) gpa else null },
        .input = .{ .clock = o.clock, .interval_us = @max(o.input_interval_us, 1), .limit = o.input_limit },
        .with_input = o.input_interval_us > 0,
        .audio = .{ .clock = o.clock },
        .with_audio = o.audio,
        .display = o.display,
    };
    return c;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

var test_now: Micros = 1_000_000;
fn testClock() Micros {
    return test_now;
}

fn auOf(ef: api.EncodedFrame, buf: []u8, id: u32) api.AccessUnit {
    var n: usize = 0;
    for (ef.slices) |s| {
        @memcpy(buf[n..][0..s.len], s);
        n += s.len;
    }
    return .{ .codec = .passthrough, .frame_id = id, .data = buf[0..n], .keyframe = ef.keyframe, .capture_us = 0, .received_us = 0 };
}

test "capture, encode, decode, present round trip with references" {
    const gpa = testing.allocator;
    const clock = api.clockFn(testClock);
    const h = try openHost(gpa, .{ .clock = clock, .width = 160, .height = 90 });
    const hb = h.backend();
    defer hb.deinit();
    const c = try openClient(gpa, .{ .clock = clock, .width = 160, .height = 90 });
    const cb = c.backend();
    defer cb.deinit();

    const sz = try hb.capture.start(.{ .fps = 60 });
    try hb.encoder.configure(.{ .codec = .passthrough, .width = sz.width, .height = sz.height, .bitrate_bps = 2_000_000, .slices = 3 });
    try cb.decoder.configure(.{ .codec = .passthrough, .width = sz.width, .height = sz.height });
    try cb.presenter.configure(.{ .width = sz.width, .height = sz.height });

    var aus: [8][16 * 1024]u8 = undefined;
    var lens: [8]api.AccessUnit = undefined;
    for (0..8) |i| {
        test_now += 16_667;
        const f = (try hb.capture.acquire(0)).?;
        const ef = (try hb.encoder.encode(&f, .{})).?;
        try testing.expectEqual(i == 0, ef.keyframe);
        try testing.expectEqual(@as(usize, 3), ef.slices.len);
        lens[i] = auOf(ef, &aus[i], @intCast(i));
        hb.capture.release(&f);
    }
    // In order: every frame decodes and its pattern reads back.
    for (0..3) |i| {
        const df = (try cb.decoder.decode(&lens[i])).?;
        _ = try cb.presenter.present(&df, null);
        cb.decoder.release(&df);
        try testing.expectEqual(@as(u32, @intCast(i)), c.presenter.last_stamp.?.frame);
    }
    // Skip frame 3: frame 4 references it and fails, like a real decoder after a gap.
    try testing.expectError(error.CodecFailed, cb.decoder.decode(&lens[4]));
    // A refresh against the acked LTR (frame 0) decodes.
    test_now += 16_667;
    const f = (try hb.capture.acquire(0)).?;
    const ef = (try hb.encoder.encode(&f, .{ .force = .ltr_refresh, .acked_ltr_tokens = &.{1} })).?;
    hb.capture.release(&f);
    try testing.expect(ef.ltr_refresh and !ef.keyframe);
    var rb: [16 * 1024]u8 = undefined;
    const au = auOf(ef, &rb, 8);
    const df = (try cb.decoder.decode(&au)).?;
    cb.decoder.release(&df);
    // Corrupt one filler byte: rejected.
    var bad = lens[5];
    aus[5][header_len + 3] ^= 1;
    bad.data = aus[5][0..lens[5].data.len];
    try testing.expectError(error.CodecFailed, cb.decoder.decode(&bad));
    try testing.expectEqual(@as(u64, 1), c.decoder.stats.corrupt);
    try testing.expectEqual(@as(u64, 1), c.decoder.stats.missing_ref);
}

test "every coded format round trips, and a mismatch fails the decode" {
    const gpa = testing.allocator;
    const clock = api.clockFn(testClock);
    const h = try openHost(gpa, .{ .clock = clock, .width = 160, .height = 90, .hdr_display = api.HdrMetadata.default_hdr10 });
    const hb = h.backend();
    defer hb.deinit();
    const c = try openClient(gpa, .{ .clock = clock, .width = 160, .height = 90 });
    const cb = c.backend();
    defer cb.deinit();
    const sz = try hb.capture.start(.{ .fps = 60, .hdr = true });
    try testing.expectEqual(api.ColorSpace.hdr10, sz.color);
    try cb.presenter.configure(.{ .width = sz.width, .height = sz.height });

    var buf: [64 * 1024]u8 = undefined;
    var id: u32 = 0;
    for ([_]api.format.Chroma{ .yuv420, .yuv444 }) |chroma| for ([_]u8{ 8, 10 }) |depth| for ([_]api.ColorSpace{ .sdr_bt709, .hdr10 }) |color| {
        const fmt: api.VideoFormat = .{ .chroma = chroma, .bit_depth = depth, .color = color, .hdr = if (color == .hdr10) api.HdrMetadata.default_hdr10 else null };
        if (!fmt.valid()) {
            try testing.expectError(error.Unsupported, hb.encoder.configure(.{ .codec = .passthrough, .width = sz.width, .height = sz.height, .bitrate_bps = 1_000_000, .format = fmt }));
            continue;
        }
        // Capture in the stream's dynamic range, as the app does.
        hb.capture.stop();
        _ = try hb.capture.start(.{ .fps = 60, .hdr = color == .hdr10 });
        try hb.encoder.configure(.{ .codec = .passthrough, .width = sz.width, .height = sz.height, .bitrate_bps = 1_000_000, .format = fmt });
        try cb.decoder.configure(.{ .codec = .passthrough, .width = sz.width, .height = sz.height, .format = fmt });
        try cb.presenter.configure(.{ .width = sz.width, .height = sz.height, .format = fmt });
        for (0..2) |i| {
            test_now += 16_667;
            const f = (try hb.capture.acquire(0)).?;
            const ef = (try hb.encoder.encode(&f, .{})).?;
            hb.capture.release(&f);
            // A new format starts a new sequence.
            try testing.expectEqual(i == 0, ef.keyframe);
            const au = auOf(ef, &buf, id);
            id += 1;
            const df = (try cb.decoder.decode(&au)).?;
            try testing.expectEqual(color, df.image.color);
            _ = try cb.presenter.present(&df, null);
            cb.decoder.release(&df);
        }
    };
    try testing.expectEqual(@as(u64, 0), c.presenter.stats.wrong_color);
    try testing.expectEqual(@as(u64, 0), c.presenter.stats.unreadable);
    // The decoder configured for 4:2:0 8-bit SDR rejects the encoder's 4:4:4.
    hb.capture.stop();
    _ = try hb.capture.start(.{ .fps = 60 });
    try hb.encoder.configure(.{ .codec = .passthrough, .width = sz.width, .height = sz.height, .bitrate_bps = 1_000_000, .format = .{ .chroma = .yuv444 } });
    try cb.decoder.configure(.{ .codec = .passthrough, .width = sz.width, .height = sz.height });
    test_now += 16_667;
    const f = (try hb.capture.acquire(0)).?;
    const ef = (try hb.encoder.encode(&f, .{})).?;
    hb.capture.release(&f);
    try testing.expectError(error.CodecFailed, cb.decoder.decode(&auOf(ef, &buf, id)));
    try testing.expectEqual(@as(u64, 1), c.decoder.stats.wrong_format);
    // A narrower decoder refuses formats it does not have.
    c.decoder.formats = .{ .yuv420_8 = true, .yuv444_8 = true };
    try testing.expectError(error.Unsupported, cb.decoder.configure(.{ .codec = .passthrough, .width = sz.width, .height = sz.height, .format = .{ .bit_depth = 10 } }));
    try testing.expectEqual(api.Formats{ .yuv420_8 = true, .yuv444_8 = true }, cb.decoder.caps().coded.passthrough);
}

test "capture keeps cadence and repeats" {
    const gpa = testing.allocator;
    const clock = api.clockFn(testClock);
    const h = try openHost(gpa, .{ .clock = clock, .width = 128, .height = 64 });
    const hb = h.backend();
    defer hb.deinit();
    _ = try hb.capture.start(.{ .fps = 50 });
    const a = (try hb.capture.acquire(0)).?;
    hb.capture.release(&a);
    // Not due yet, and no sleeper: nothing.
    try testing.expectEqual(@as(?api.CapturedFrame, null), try hb.capture.acquire(0));
    const r = (try hb.capture.repeatLast()).?;
    try testing.expect(r.repeat and r.seq == a.seq);
    hb.capture.release(&r);
    test_now += 20_000;
    const b = (try hb.capture.acquire(0)).?;
    try testing.expectEqual(@as(u64, 1), b.seq);
    hb.capture.release(&b);
}

test "displays: list, select, mode change mid-capture" {
    const gpa = testing.allocator;
    const clock = api.clockFn(testClock);
    const h = try openHost(gpa, .{ .clock = clock, .displays = &.{ .{ .width = 320, .height = 180 }, .{ .width = 256, .height = 192 } } });
    const hb = h.backend();
    defer hb.deinit();
    var ds: [4]api.DisplayInfo = undefined;
    try testing.expectEqual(@as(usize, 2), try hb.capture.displays(&ds));
    try testing.expect(ds[0].primary and !ds[1].primary);
    try testing.expectEqualStrings("Synthetic 2", ds[1].name());
    try testing.expectEqual(@as(i32, 320), ds[1].x);
    try testing.expectError(error.Unsupported, hb.capture.start(.{ .display = 2 }));
    const sz = try hb.capture.start(.{ .display = 1 });
    try testing.expectEqual(@as(u32, 256), sz.width);
    const a = (try hb.capture.acquire(0)).?;
    try testing.expectEqual(@as(u32, 192), a.image.height);
    hb.capture.release(&a);
    h.capture.setMode(1, 160, 120);
    test_now += 20_000;
    const b = (try hb.capture.acquire(0)).?;
    try testing.expectEqual(@as(u32, 160), b.image.width);
    try testing.expect(api.pattern.read(b.image.cpu.?.data, 160, 120, 160 * 4) != null);
    hb.capture.release(&b);
    // A scaled capture keeps its size.
    _ = try hb.capture.start(.{ .display = 0, .width = 160, .height = 90 });
    h.capture.setMode(0, 640, 360);
    test_now += 20_000;
    const c = (try hb.capture.acquire(0)).?;
    try testing.expectEqual(@as(u32, 160), c.image.width);
    hb.capture.release(&c);
    try testing.expectEqual(@as(?u32, 2), h.capture.addDisplay(.{ .width = 200, .height = 100 }));
    try testing.expectEqual(@as(usize, 3), try hb.capture.displays(&ds));
}

test "scripted input reaches the injector in order" {
    const clock = api.clockFn(testClock);
    var src: InputSource = .{ .clock = clock, .interval_us = 10 };
    var inj: InputInjector = .{};
    var evs: [4]api.InputEvent = undefined;
    _ = try src.poll(&evs);
    for (0..6) |_| {
        test_now += 10;
        const n = try src.poll(&evs);
        for (evs[0..n]) |e| switch (e.what) {
            .key => |k| try inj.inject(.{ .key = .{ .code = k.code, .down = k.down, .time = e.time_us } }),
            else => {},
        };
    }
    try testing.expectEqual(@as(u64, 6), inj.keys);
    try testing.expectEqual(@as(u64, 0), inj.wrong);
}

test "audio source paces by the clock and the sink plays by it" {
    const clock = api.clockFn(testClock);
    test_now = 1_000_000;
    var src: AudioSource = .{ .clock = clock, .sleeper = null, .sleep_ctx = null };
    _ = try src.start(.{});
    var buf: [960]f32 = undefined;
    try testing.expectEqual(@as(usize, 0), (try src.read(&buf, 0)).frames);
    test_now += 10_000;
    const c = try src.read(&buf, 0);
    try testing.expectEqual(@as(usize, 480), c.frames);
    try testing.expectEqual(@as(Micros, 1_000_000), c.time_us);
    test_now += 5_000_000;
    _ = try src.read(&buf, 0);
    try testing.expect(src.stats.skipped > 0);

    var sink: AudioSink = .{ .clock = clock };
    _ = try sink.start(.{});
    try testing.expectEqual(@as(usize, 480), try sink.write(&buf));
    try testing.expectEqual(@as(usize, 480), sink.queued());
    test_now += 5_000;
    try testing.expectEqual(@as(usize, 240), sink.queued());
    test_now += 20_000;
    try testing.expectEqual(@as(usize, 0), sink.queued());
    try testing.expectEqual(@as(u64, 1), sink.stats.underruns);
    try testing.expectEqual(@as(u64, 720), sink.stats.underrun_frames);
}

test {
    _ = fixture;
}
