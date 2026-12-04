//! Host side of keep-sharp (spec/sharp-v0.md): `Tracker` folds each captured frame's
//! damage into the sharp space (the stream's top size, whatever rung the ladder is on),
//! stamps each encoded frame with its quality and kind, and writes the per-frame message.
//! `Signature` bridges a capture restart (a rate-ladder step), where the capture API can't
//! say what changed: it compares coarse block means of the last picture before the step
//! with the first after it, in the sharp space.
//!
//! Sans-I/O.
const std = @import("std");
const damage = @import("../damage/root.zig");
const wire = @import("wire.zig");

const Rect = damage.Rect;

pub const Tracker = struct {
    gpa: std.mem.Allocator,
    space: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    cols: u32 = 0,
    cells: u32 = 0,
    /// Damage since the last committed frame (frames captured but not encoded fold in).
    pending: []u8 = &.{},
    pending_all: bool = true,
    pending_bridged: bool = false,
    /// The last `wire.max_frames` committed frames, newest at `head`.
    hist: [wire.max_frames]Entry = undefined,
    hist_bits: []u8 = &.{},
    n_hist: u32 = 0,
    head: u32 = 0,
    stats: Stats = .{},

    const Entry = struct { id: u32, frame: wire.Frame };

    pub const Stats = struct { frames: u64 = 0, all_frames: u64 = 0, bridged: u64 = 0, messages: u64 = 0, too_big: u64 = 0 };

    pub fn init(gpa: std.mem.Allocator, width: u32, height: u32) !Tracker {
        var t: Tracker = .{ .gpa = gpa };
        try t.reset(width, height);
        t.space = 0;
        return t;
    }

    pub fn deinit(t: *Tracker) void {
        t.gpa.free(t.pending);
        t.gpa.free(t.hist_bits);
        t.* = undefined;
    }

    /// A new sharp space at `width` x `height` (a new display, a mode or colour change):
    /// the client drops its copy. A space too big for the wire (beyond 8K) sends nothing.
    pub fn reset(t: *Tracker, width: u32, height: u32) !void {
        const w = @min(width, std.math.maxInt(u16));
        const h = @min(height, std.math.maxInt(u16));
        const n = if (w == 0 or h == 0) 0 else wire.cellsFor(w, h);
        const nb = wire.bytesFor(n);
        const pending = try t.gpa.alloc(u8, nb);
        errdefer t.gpa.free(pending);
        const hb = try t.gpa.alloc(u8, nb * wire.max_frames);
        t.gpa.free(t.pending);
        t.gpa.free(t.hist_bits);
        t.pending = pending;
        t.hist_bits = hb;
        @memset(t.pending, 0);
        t.width = w;
        t.height = h;
        t.cols = if (n == 0) 0 else std.math.divCeil(u32, w, wire.cell_size) catch unreachable;
        t.cells = n;
        t.pending_all = true;
        t.pending_bridged = false;
        t.n_hist = 0;
        t.space +%= 1;
    }

    pub fn usable(t: *const Tracker) bool {
        return t.cells > 0 and t.cells <= wire.max_cells;
    }

    /// A captured frame of `fw` x `fh` pixels (the current rung) changed `dmg` (null:
    /// unknown, every cell). Rects are scaled into the sharp space and rounded outwards.
    pub fn observe(t: *Tracker, fw: u32, fh: u32, dmg: ?[]const Rect) void {
        if (!t.usable()) return;
        const rects = dmg orelse return t.markAll();
        if (fw == 0 or fh == 0) return t.markAll();
        for (rects) |r0| {
            const r = r0.clip(fw, fh);
            if (r.empty()) continue;
            const x0 = @as(u64, r.x) * t.width / fw;
            const y0 = @as(u64, r.y) * t.height / fh;
            const x1 = std.math.divCeil(u64, @as(u64, r.x + r.w) * t.width, fw) catch unreachable;
            const y1 = std.math.divCeil(u64, @as(u64, r.y + r.h) * t.height, fh) catch unreachable;
            t.markRect(@intCast(x0), @intCast(y0), @intCast(@min(x1, t.width)), @intCast(@min(y1, t.height)));
        }
    }

    fn markRect(t: *Tracker, x0: u32, y0: u32, x1: u32, y1: u32) void {
        if (x1 <= x0 or y1 <= y0) return;
        const c0 = x0 / wire.cell_size;
        const c1 = (x1 - 1) / wire.cell_size;
        var cy = y0 / wire.cell_size;
        while (cy <= (y1 - 1) / wire.cell_size) : (cy += 1) {
            var cx = c0;
            while (cx <= c1) : (cx += 1) wire.setBit(t.pending, cy * t.cols + cx);
        }
    }

    pub fn markAll(t: *Tracker) void {
        t.pending_all = true;
    }

    /// Cells a `Signature` comparison found changed across a capture restart (a ladder
    /// step), for the first frame after it: whatever the restarted capture reported for
    /// that frame is meaningless, so call this instead of `observe` for it. Damage of
    /// earlier frames not yet committed stays.
    pub fn bridge(t: *Tracker, changed: []const u8) void {
        if (!t.usable()) return;
        if (changed.len < t.pending.len) return t.markAll();
        for (t.pending, changed[0..t.pending.len]) |*p, c| p.* |= c;
        t.pending_bridged = true;
        t.stats.bridged += 1;
    }

    /// Frame `id` was encoded from what has been observed since the last commit.
    pub fn commit(t: *Tracker, id: u32, q: u8, flags: wire.Flags) void {
        if (!t.usable()) return;
        const nb = t.pending.len;
        t.head = (t.head + 1) % wire.max_frames;
        const bits = t.hist_bits[t.head * nb ..][0..nb];
        @memcpy(bits, t.pending);
        var f = flags;
        f.all = t.pending_all;
        f.bridged = t.pending_bridged and !t.pending_all;
        t.hist[t.head] = .{ .id = id, .frame = .{ .quality = @max(q, 1), .flags = f, .bits = bits } };
        t.n_hist = @min(t.n_hist + 1, wire.max_frames);
        @memset(t.pending, 0);
        t.pending_all = false;
        t.pending_bridged = false;
        t.stats.frames += 1;
        if (f.all) t.stats.all_frames += 1;
    }

    /// The message for frame `id` (the newest committed): it and as many frames before it
    /// as fit, contiguous. Null if `id` is not the newest or nothing fits.
    pub fn message(t: *Tracker, id: u32, out: []u8) ?[]u8 {
        if (!t.usable() or t.n_hist == 0 or t.hist[t.head].id != id) return null;
        var frames: [wire.max_frames]wire.Frame = undefined;
        var n: usize = 0;
        while (n < t.n_hist) : (n += 1) {
            const e = t.hist[(t.head + wire.max_frames - n) % wire.max_frames];
            if (e.id != id -% @as(u32, @intCast(n))) break;
            frames[n] = e.frame;
        }
        while (n > 0) : (n -= 1) {
            const m: wire.Sharp = .{ .space = t.space, .frame_id = id, .width = @intCast(t.width), .height = @intCast(t.height), .frames = frames[0..n] };
            if (m.encode(out)) |b| {
                t.stats.messages += 1;
                return b;
            } else |_| {}
        }
        // Even the newest frame's bitmap is too big: say "all" for it.
        t.stats.too_big += 1;
        frames[0].flags.all = true;
        const m: wire.Sharp = .{ .space = t.space, .frame_id = id, .width = @intCast(t.width), .height = @intCast(t.height), .frames = frames[0..1] };
        return m.encode(out) catch null;
    }
};

/// The picture quality a frame is stamped with (`wire.Frame.quality`), from what the host
/// knows when it sends it: the encoder bitrate per sharp-space pixel and frame, the
/// stream's scale against the sharp space, and the frame kind.
///   bits: 24 per doubling of bits per sharp-space pixel above 0.001 (1080p60 at 6 Mbit/s,
///         0.048, gives 134), capped at 170; a refine frame, the best this rung gets,
///         counts as 200.
///   scale: times stream height / sharp height (a 720p rung of a 1440p space halves it).
///   keyframe or refresh: times 0.6 (a one-frame VBV IDR codes far worse than the P-frames
///         it interrupts).
pub const QualityIn = struct {
    bitrate_bps: u64,
    fps: u32,
    stream_width: u32,
    stream_height: u32,
    width: u32,
    height: u32,
    keyframe: bool = false,
    refresh: bool = false,
    refine: bool = false,
};

pub fn quality(q: QualityIn) u8 {
    if (q.width == 0 or q.height == 0 or q.fps == 0) return 1;
    var bits: f64 = 200;
    if (!q.refine or q.keyframe or q.refresh) {
        const px = @as(f64, @floatFromInt(q.width)) * @as(f64, @floatFromInt(q.height)) * @as(f64, @floatFromInt(q.fps));
        const bpp = @as(f64, @floatFromInt(q.bitrate_bps)) / px;
        bits = if (bpp <= 0.001) 1 else @min(170, 24 * std.math.log2(bpp / 0.001));
    }
    const scale = @min(1.0, @as(f64, @floatFromInt(q.stream_height)) / @as(f64, @floatFromInt(q.height)));
    var v = bits * scale;
    if (q.keyframe or q.refresh) v *= 0.6;
    return @intFromFloat(std.math.clamp(@round(v), 1, 255));
}

/// Coarse block means of a picture in the sharp space, to tell which cells changed across
/// a capture restart. Each 64x64 cell is cut into 8x8 blocks of 8 sharp-space pixels; a
/// block's value is the mean luma of the picture's pixels it covers, at whatever size the
/// picture was captured. Means survive scaling (a box filter keeps them), so the picture
/// before a ladder step and the first one after can be compared block by block.
pub const Signature = struct {
    gpa: std.mem.Allocator,
    width: u32,
    height: u32,
    bcols: u32,
    brows: u32,
    sum: []u32,
    count: []u32,

    pub const block = 8;
    /// A block whose mean moved by more than this (of 255) changed. Scalers blur across
    /// block edges, which moves means of fine text by a few levels; a changed glyph moves
    /// its block's by far more.
    pub const threshold = 10;

    pub fn init(gpa: std.mem.Allocator, width: u32, height: u32) !Signature {
        const bc = std.math.divCeil(u32, width, block) catch unreachable;
        const br = std.math.divCeil(u32, height, block) catch unreachable;
        const sum = try gpa.alloc(u32, @as(usize, bc) * br);
        errdefer gpa.free(sum);
        const count = try gpa.alloc(u32, @as(usize, bc) * br);
        @memset(sum, 0);
        @memset(count, 0);
        return .{ .gpa = gpa, .width = width, .height = height, .bcols = bc, .brows = br, .sum = sum, .count = count };
    }

    pub fn deinit(s: *Signature) void {
        s.gpa.free(s.sum);
        s.gpa.free(s.count);
        s.* = undefined;
    }

    /// Adds `rows` rows of a bgra8 picture of `fw` x `fh` pixels, starting at row `y`
    /// (call over the whole picture, in any order of strips).
    pub fn addRows(s: *Signature, fw: u32, fh: u32, y: u32, rows: u32, data: []const u8, stride: usize) void {
        var r: u32 = 0;
        while (r < rows and y + r < fh) : (r += 1) {
            const sy = @as(u64, y + r) * s.height / fh;
            const by: u32 = @intCast(@min(sy / block, s.brows - 1));
            const line = data[@as(usize, r) * stride ..];
            var x: u32 = 0;
            while (x < fw) : (x += 1) {
                const sx = @as(u64, x) * s.width / fw;
                const bx: u32 = @intCast(@min(sx / block, s.bcols - 1));
                const p = line[@as(usize, x) * 4 ..][0..4];
                // BT.709 luma from bgra, in integers.
                const luma = (@as(u32, p[2]) * 54 + @as(u32, p[1]) * 183 + @as(u32, p[0]) * 19) >> 8;
                const i = by * s.bcols + bx;
                s.sum[i] += luma;
                s.count[i] += 1;
            }
        }
    }

    fn mean(s: *const Signature, i: usize) ?u32 {
        if (s.count[i] == 0) return null;
        return s.sum[i] / s.count[i];
    }

    /// Sets the bit of every cell (of the sharp space's 64-pixel grid) with a block that
    /// differs between `a` and `b`, or that either did not cover. Both must be of the same
    /// sharp space. `out` is `wire.bytesFor(cells)` long and zeroed here.
    pub fn diff(a: *const Signature, b: *const Signature, out: []u8) void {
        std.debug.assert(a.width == b.width and a.height == b.height);
        const cols = std.math.divCeil(u32, a.width, wire.cell_size) catch unreachable;
        @memset(out, 0);
        const per = wire.cell_size / block;
        for (0..a.brows) |by| for (0..a.bcols) |bx| {
            const i = by * a.bcols + bx;
            const ma = a.mean(i);
            const mb = b.mean(i);
            const changed = if (ma != null and mb != null) @max(ma.?, mb.?) - @min(ma.?, mb.?) > threshold else true;
            if (changed) wire.setBit(out, @intCast((by / per) * cols + bx / per));
        };
    }
};

const testing = std.testing;

test "damage at a lower rung lands on the sharp-space cells it covers" {
    var t = try Tracker.init(testing.allocator, 1280, 720); // 20 x 12 cells
    defer t.deinit();
    // The first frame of a space is all.
    t.commit(0, 100, .{ .keyframe = true });
    var buf: [1200]u8 = undefined;
    var fo: [wire.max_frames]wire.Frame = undefined;
    var s: [3][wire.max_cells / 8]u8 = undefined;
    var bo: [3][]u8 = .{ &s[0], &s[1], &s[2] };
    var m = try wire.Sharp.decode(t.message(0, &buf).?, &fo, &bo);
    try testing.expect(m.frames[0].flags.all and m.frames[0].flags.keyframe);
    // At 640x360 a 10x10 rect at (40, 40) is sharp (80..100, 80..100): cell (1, 1).
    t.observe(640, 360, &.{.{ .x = 40, .y = 40, .w = 10, .h = 10 }});
    t.commit(1, 90, .{});
    m = try wire.Sharp.decode(t.message(1, &buf).?, &fo, &bo);
    try testing.expectEqual(@as(usize, 2), m.frames.len);
    try testing.expect(!m.frames[0].flags.all);
    for (0..240) |c| try testing.expectEqual(c == 21, wire.getBit(m.frames[0].bits, @intCast(c)));
    // An uncommitted frame's damage folds into the next; unknown makes it all.
    t.observe(640, 360, &.{.{ .x = 0, .y = 0, .w = 1, .h = 1 }});
    t.observe(640, 360, &.{.{ .x = 639, .y = 359, .w = 1, .h = 1 }});
    t.commit(2, 90, .{});
    m = try wire.Sharp.decode(t.message(2, &buf).?, &fo, &bo);
    try testing.expectEqual(@as(usize, 3), m.frames.len);
    try testing.expect(wire.getBit(m.frames[0].bits, 0) and wire.getBit(m.frames[0].bits, 239));
    t.observe(640, 360, null);
    t.commit(3, 90, .{});
    m = try wire.Sharp.decode(t.message(3, &buf).?, &fo, &bo);
    try testing.expect(m.frames[0].flags.all);
    try testing.expect(t.message(2, &buf) == null);
    // A skipped id breaks the run: only the newest goes.
    t.commit(5, 90, .{});
    m = try wire.Sharp.decode(t.message(5, &buf).?, &fo, &bo);
    try testing.expectEqual(@as(usize, 1), m.frames.len);
    // A new space.
    const sp = t.space;
    try t.reset(1920, 1080);
    try testing.expect(t.space != sp);
}

test "quality: bitrate, scale and frame kind" {
    const base: QualityIn = .{ .bitrate_bps = 6_000_000, .fps = 60, .stream_width = 1920, .stream_height = 1080, .width = 1920, .height = 1080 };
    const full = quality(base);
    try testing.expect(full > 120 and full < 150);
    var half = base;
    half.bitrate_bps = 3_000_000;
    try testing.expectEqual(full - 24, quality(half));
    var low = half;
    low.stream_width = 1280;
    low.stream_height = 720;
    try testing.expect(quality(low) < quality(half));
    var key = base;
    key.keyframe = true;
    try testing.expect(quality(key) < full);
    var refine = base;
    refine.refine = true;
    try testing.expectEqual(@as(u8, 200), quality(refine));
    // A refined 720p rung is still worse than a good 1080p stream.
    refine.stream_height = 720;
    try testing.expect(quality(refine) < full);
    try testing.expectEqual(@as(u8, 1), quality(.{ .bitrate_bps = 0, .fps = 60, .stream_width = 8, .stream_height = 8, .width = 8, .height = 8 }));
}

test "signature: a downscaled copy of the same picture matches, a changed glyph does not" {
    const W = 256;
    const H = 128;
    var big: [W * H * 4]u8 = undefined;
    // Text-like: dark strokes on white, a pattern that varies per 8x8 block.
    for (0..H) |y| for (0..W) |x| {
        const ink = ((x * 7 + y * 3) % 11 < 3) and ((x / 8 + y / 8) % 3 != 0);
        const v: u8 = if (ink) 20 else 235;
        @memset(big[(y * W + x) * 4 ..][0..3], v);
        big[(y * W + x) * 4 + 3] = 255;
    };
    // A 2:1 box downscale, as a ladder step would capture.
    var small: [W / 2 * H / 2 * 4]u8 = undefined;
    for (0..H / 2) |y| for (0..W / 2) |x| for (0..4) |ch| {
        var s: u32 = 0;
        for (0..2) |dy| for (0..2) |dx| {
            s += big[((y * 2 + dy) * W + x * 2 + dx) * 4 + ch];
        };
        small[(y * (W / 2) + x) * 4 + ch] = @intCast(s / 4);
    };
    var a = try Signature.init(testing.allocator, W, H);
    defer a.deinit();
    a.addRows(W, H, 0, H, &big, W * 4);
    var b = try Signature.init(testing.allocator, W, H);
    defer b.deinit();
    // In two strips.
    b.addRows(W / 2, H / 2, 0, 10, &small, W / 2 * 4);
    b.addRows(W / 2, H / 2, 10, H / 2 - 10, small[10 * (W / 2) * 4 ..], W / 2 * 4);
    var out: [wire.bytesFor(8)]u8 = undefined; // 4 x 2 cells
    a.diff(&b, &out);
    try testing.expectEqual(@as(u8, 0), out[0]);
    // A "glyph" of 6x8 dark pixels appears in cell (2, 1) of the small picture.
    for (0..8) |y| for (0..6) |x| {
        @memset(small[((40 + y) * (W / 2) + 70 + x) * 4 ..][0..3], 20);
    };
    var c = try Signature.init(testing.allocator, W, H);
    defer c.deinit();
    c.addRows(W / 2, H / 2, 0, H / 2, &small, W / 2 * 4);
    a.diff(&c, &out);
    for (0..8) |i| try testing.expectEqual(i == 6, wire.getBit(&out, @intCast(i)));
}
