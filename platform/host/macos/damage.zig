//! ScreenCaptureKit's dirty rectangles (SCStreamFrameInfoDirtyRects) as frame damage in
//! pixels (`api.CapturedFrame.damage`). The host uses `fromSck`, which takes each rect in
//! every space it could be in (Apple doesn't say which). Plain Zig, no SDK, so
//! `zig build test` checks it on any host.
const std = @import("std");
const core = @import("core");

pub const Rect = core.damage.Rect;

/// A CGRect: origin x, y and size w, h, in points (top-left origin, as SCK gives them).
pub const PointRect = struct { x: f64, y: f64, w: f64, h: f64 };

/// SCK's dirty rects as frame damage, whatever space they turn out to be in. Apple does
/// not document it ("the areas of a video frame that contain changes"), and the space
/// `fromPoints` assumed (the display's points) did not hold up: a stream scaled to fit a
/// smaller client (an Apple TV's 1664x1080 of a 1512x982-point Retina display) showed
/// changed cells held as stale by keep-sharp and lossless tiles. So each rect is taken in
/// every space it could be in, and all of them count:
///   - the display's points (`src_w` x `src_h`),
///   - the display's pixels (points times `backing`, its pixels per point; 0 or 1: none),
///   - the frame's own pixels (`width` x `height`).
/// A rect only goes into the spaces it fits (reaching at most a pixel past the edge). One
/// that fits none of them, or a letterboxed frame (the source's aspect differs from the
/// frame's), makes the damage unknown (null). Extra damage only costs sharpness (cells
/// re-sent or not held); missing damage shows stale pictures, so this errs on more.
pub fn fromSck(rects: []const PointRect, src_w: f64, src_h: f64, backing: f64, width: u32, height: u32, out: []Rect) ?[]const Rect {
    if (!(src_w > 0 and src_h > 0) or width == 0 or height == 0 or out.len == 0) return null;
    const fw: f64 = @floatFromInt(width);
    const fh: f64 = @floatFromInt(height);
    const sx = fw / src_w;
    const sy = fh / src_h;
    if (@abs(sx - sy) > 0.01 * @max(sx, sy)) return null;
    // The candidate spaces, as source sizes (each fills the frame); near-equal ones once.
    var spaces: [3][2]f64 = undefined;
    var ns: usize = 0;
    const cands = [_][2]f64{ .{ src_w, src_h }, .{ src_w * backing, src_h * backing }, .{ fw, fh } };
    for (cands) |cand| {
        if (!(cand[0] > 0 and cand[1] > 0) or !std.math.isFinite(cand[0])) continue;
        const dup = for (spaces[0..ns]) |sp| {
            if (@abs(sp[0] - cand[0]) <= 0.005 * cand[0]) break true;
        } else false;
        if (dup) continue;
        spaces[ns] = cand;
        ns += 1;
    }
    var n: usize = 0;
    for (rects) |r| {
        if (!std.math.isFinite(r.x) or !std.math.isFinite(r.y) or !std.math.isFinite(r.w) or !std.math.isFinite(r.h)) return null;
        if (r.w <= 0 or r.h <= 0) continue;
        var fits = false;
        for (spaces[0..ns]) |sp| {
            if (r.x + r.w > sp[0] + 1 or r.y + r.h > sp[1] + 1) continue;
            fits = true;
            const kx = fw / sp[0];
            const ky = fh / sp[1];
            const x0 = std.math.clamp(@floor(r.x * kx), 0, fw);
            const y0 = std.math.clamp(@floor(r.y * ky), 0, fh);
            const x1 = std.math.clamp(@ceil((r.x + r.w) * kx), 0, fw);
            const y1 = std.math.clamp(@ceil((r.y + r.h) * ky), 0, fh);
            if (x1 <= x0 or y1 <= y0) continue;
            const px: Rect = .{
                .x = @intFromFloat(x0),
                .y = @intFromFloat(y0),
                .w = @as(u32, @intFromFloat(x1)) - @as(u32, @intFromFloat(x0)),
                .h = @as(u32, @intFromFloat(y1)) - @as(u32, @intFromFloat(y0)),
            };
            if (n < out.len) {
                out[n] = px;
                n += 1;
            } else out[n - 1] = out[n - 1].unite(px);
        }
        if (!fits) return null;
    }
    return out[0..n];
}

/// One plane of a captured frame, as `mh_frame_lock` gives it: `width` x `height`
/// samples of `bpp` bytes, rows `stride` bytes apart (NV12: Y at 1, CbCr at 2 bytes and
/// half size; P010: 2 and 4; BGRA: one plane at 4).
pub const Plane = struct { data: [*]const u8, stride: usize, width: u32, height: u32, bpp: u32 };

/// The frame's damage from its pixels: a hash per `cell` x `cell` block of every plane,
/// against the last frame hashed. SCK's dirty rects missed changes (a window switch left
/// the old window held on an Apple TV), and what keep-sharp and lossless tiles hold must
/// never be stale, so the host compares pixels instead. Changed cells in a row come out
/// as one rect.
pub const CellHasher = struct {
    gpa: std.mem.Allocator,
    width: u32,
    height: u32,
    cell: u32,
    cols: u32,
    rows: u32,
    hashes: []u64,
    rects: []Rect,
    primed: bool = false,

    pub fn init(gpa: std.mem.Allocator, width: u32, height: u32, cell: u32) !CellHasher {
        const cols = std.math.divCeil(u32, width, cell) catch unreachable;
        const rows = std.math.divCeil(u32, height, cell) catch unreachable;
        const n = @as(usize, cols) * rows;
        const hashes = try gpa.alloc(u64, n);
        errdefer gpa.free(hashes);
        const rects = try gpa.alloc(Rect, n);
        return .{ .gpa = gpa, .width = width, .height = height, .cell = cell, .cols = cols, .rows = rows, .hashes = hashes, .rects = rects };
    }

    pub fn deinit(h: *CellHasher) void {
        h.gpa.free(h.hashes);
        h.gpa.free(h.rects);
        h.* = undefined;
    }

    /// The next frame starts over: every cell changed.
    pub fn reset(h: *CellHasher) void {
        h.primed = false;
    }

    /// The damage of a `width` x `height` frame given as `planes` against the last one.
    /// Valid until the next call.
    pub fn diff(h: *CellHasher, planes: []const Plane) []const Rect {
        var n: usize = 0;
        var cy: u32 = 0;
        while (cy < h.rows) : (cy += 1) {
            var run: ?Rect = null;
            var cx: u32 = 0;
            while (cx < h.cols) : (cx += 1) {
                const x = cx * h.cell;
                const y = cy * h.cell;
                const w = @min(h.cell, h.width - x);
                const bh = @min(h.cell, h.height - y);
                var hs = std.hash.XxHash3.init(0);
                for (planes) |p| {
                    // The cell in the plane's samples (a subsampled plane covers it with
                    // fewer), rounded outwards.
                    const px0: usize = @intCast(@as(u64, x) * p.width / h.width);
                    const px1: usize = @intCast(@min(p.width, std.math.divCeil(u64, @as(u64, x + w) * p.width, h.width) catch unreachable));
                    const py0: usize = @intCast(@as(u64, y) * p.height / h.height);
                    const py1: usize = @intCast(@min(p.height, std.math.divCeil(u64, @as(u64, y + bh) * p.height, h.height) catch unreachable));
                    if (px1 <= px0) continue;
                    var r = py0;
                    while (r < py1) : (r += 1) hs.update(p.data[r * p.stride + px0 * p.bpp ..][0 .. (px1 - px0) * p.bpp]);
                }
                const v = hs.final();
                const i = cy * h.cols + cx;
                const changed = !h.primed or h.hashes[i] != v;
                h.hashes[i] = v;
                if (changed) {
                    if (run) |*rr| rr.w += w else run = .{ .x = x, .y = y, .w = w, .h = bh };
                } else if (run) |rr| {
                    h.rects[n] = rr;
                    n += 1;
                    run = null;
                }
            }
            if (run) |rr| {
                h.rects[n] = rr;
                n += 1;
            }
        }
        h.primed = true;
        return h.rects[0..n];
    }
};

const testing = std.testing;

fn covers(rs: []const Rect, x: u32, y: u32) bool {
    for (rs) |r| if (x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h) return true;
    return false;
}

test "SCK rects count in points, display pixels and frame pixels" {
    var buf: [12]Rect = undefined;
    // A 1512x982-point, 3024x1964-pixel display streamed at 1664x1080 (an Apple TV's cap).
    // A change at display pixels 400..440, 300..340 is points 200..220, 150..170 and frame
    // pixels 220..242, 165..187. Whichever space SCK meant, that spot is covered.
    const as_px = fromSck(&.{.{ .x = 400, .y = 300, .w = 40, .h = 40 }}, 1512, 982, 2, 1664, 1080, &buf).?;
    try testing.expect(covers(as_px, 230, 175));
    const as_pt = fromSck(&.{.{ .x = 200, .y = 150, .w = 20, .h = 20 }}, 1512, 982, 2, 1664, 1080, &buf).?;
    try testing.expect(covers(as_pt, 230, 175));
    const as_frame = fromSck(&.{.{ .x = 220, .y = 165, .w = 22, .h = 22 }}, 1512, 982, 2, 1664, 1080, &buf).?;
    try testing.expect(covers(as_frame, 230, 175));
    // Three spaces, three rects.
    try testing.expectEqual(@as(usize, 3), as_px.len);
    // Past the points but inside the pixels: only the spaces it fits.
    const wide = fromSck(&.{.{ .x = 2000, .y = 1000, .w = 100, .h = 100 }}, 1512, 982, 2, 1664, 1080, &buf).?;
    try testing.expectEqual(@as(usize, 1), wide.len);
    try testing.expect(covers(wide, 1150, 580));
    // Past every space: unknown.
    try testing.expect(fromSck(&.{.{ .x = 3000, .y = 0, .w = 100, .h = 10 }}, 1512, 982, 2, 1664, 1080, &buf) == null);
    // At the display's own pixel size, pixels and frame are one space.
    try testing.expectEqual(@as(usize, 2), fromSck(&.{.{ .x = 10, .y = 10, .w = 4, .h = 4 }}, 1512, 982, 2, 3024, 1964, &buf).?.len);
    // No backing known: points and frame only. Nothing changed: empty, not unknown.
    try testing.expectEqual(@as(usize, 2), fromSck(&.{.{ .x = 10, .y = 10, .w = 4, .h = 4 }}, 1512, 982, 0, 1664, 1080, &buf).?.len);
    try testing.expectEqual(@as(usize, 0), fromSck(&.{}, 1512, 982, 2, 1664, 1080, &buf).?.len);
    // Letterboxed or no source: unknown.
    try testing.expect(fromSck(&.{}, 1920, 1200, 2, 1280, 720, &buf) == null);
    try testing.expect(fromSck(&.{}, 0, 0, 2, 1280, 720, &buf) == null);
    // Overflow merges into the last rect.
    var small: [2]Rect = undefined;
    const merged = fromSck(&.{ .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .{ .x = 100, .y = 100, .w = 2, .h = 2 } }, 1512, 982, 2, 1664, 1080, &small).?;
    try testing.expectEqual(@as(usize, 2), merged.len);
    try testing.expect(covers(merged, 105, 105));
}

test "hashed damage: NV12 luma and chroma changes, cell by cell" {
    // 200x130 (4 x 3 cells of 64, the last column and row cut), NV12.
    const w = 200;
    const h = 130;
    var y_plane: [w * h]u8 = @splat(16);
    var uv_plane: [w * (h / 2)]u8 = @splat(128); // 100 x 65 CbCr pairs, 200 bytes a row
    var hs = try CellHasher.init(testing.allocator, w, h, 64);
    defer hs.deinit();
    const planes = [_]Plane{
        .{ .data = &y_plane, .stride = w, .width = w, .height = h, .bpp = 1 },
        .{ .data = &uv_plane, .stride = w, .width = w / 2, .height = h / 2, .bpp = 2 },
    };
    // The first frame: everything, one rect per row.
    try testing.expectEqual(@as(usize, 3), hs.diff(&planes).len);
    // The same picture: nothing.
    try testing.expectEqual(@as(usize, 0), hs.diff(&planes).len);
    // One luma sample in cell (1, 1): that cell.
    y_plane[100 * w + 70] = 200;
    try testing.expectEqualSlices(Rect, &.{.{ .x = 64, .y = 64, .w = 64, .h = 64 }}, hs.diff(&planes));
    // A colour-only change at pixel (194, 129) (chroma sample 97, 64): the cut last cell.
    uv_plane[64 * w + 97 * 2] = 90;
    try testing.expectEqualSlices(Rect, &.{.{ .x = 192, .y = 128, .w = 8, .h = 2 }}, hs.diff(&planes));
    // Two neighbours in a row come out as one rect; a reset is everything again.
    y_plane[10] = 1;
    y_plane[70] = 1;
    try testing.expectEqualSlices(Rect, &.{.{ .x = 0, .y = 0, .w = 128, .h = 64 }}, hs.diff(&planes));
    hs.reset();
    try testing.expectEqual(@as(usize, 3), hs.diff(&planes).len);
}
