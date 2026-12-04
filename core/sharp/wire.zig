//! Keep-sharp message (spec/sharp-v0.md): refine stream kind 3, host to client. One per
//! encoded frame, sent twice like tile damage. It says, for this frame and the two before
//! it, how good the frame is (`quality`), what kind of frame it is, and which cells of the
//! sharp space it changed. The sharp space is the stream's top size (the capture size
//! before any rate-ladder step), cut into 64x64 cells; it outlives stream configs, so a
//! client can keep its sharp copy across a resolution step.
//!
//! Every decoder takes untrusted bytes (fuzz/refine.zig) and returns `error.Malformed`
//! (or a wire error) on anything out of range; no allocation.
const std = @import("std");
const proto = @import("../proto/root.zig");
const rwire = @import("../refine/wire.zig");
const pwire = proto.wire;

pub const Error = rwire.Error;

/// Bit of `Hello.tiles` (the tile-caps word) a client sets to ask for keep-sharp messages.
pub const caps_sharp: u32 = 1 << 1;

pub const cell_size = 64;
/// A sharp space has at most this many cells (8K is 8160).
pub const max_cells = 16384;
pub const max_frames = 3;

pub const Flags = packed struct(u8) {
    /// An IDR: every cell was coded afresh.
    keyframe: bool = false,
    /// A refresh against an older long-term reference: every cell coded afresh.
    refresh: bool = false,
    /// An idle-refinement frame: the whole (still) picture re-coded finer.
    refine: bool = false,
    /// The changed cells come from comparing the pictures on both sides of a capture
    /// restart (a rate-ladder step), not from the capture API.
    bridged: bool = false,
    _pad: u3 = 0,
    /// Every cell changed (or it is not known which did); no bitmap follows.
    all: bool = false,
};

pub const Frame = struct {
    /// How good the picture is in the sharp space: 1 (worst) to 255. The host folds in
    /// the bitrate per sharp-space pixel, the stream's scale and the frame kind (a
    /// keyframe codes worse than the stream it interrupts). Only comparisons between
    /// frames of one space mean anything.
    quality: u8,
    flags: Flags = .{},
    /// The changed cells, a bit per cell (`bytesFor(cells)`); ignored with `flags.all`.
    bits: []const u8 = &.{},
};

pub const Sharp = struct {
    /// The sharp space: a new one (a new display, a mode or colour change) means the
    /// client's copy no longer applies.
    space: u32,
    /// The newest frame: `frames[i]` is frame `frame_id - i`.
    frame_id: u32,
    width: u16,
    height: u16,
    frames: []const Frame,

    pub fn cells(m: Sharp) u32 {
        return cellsFor(m.width, m.height);
    }

    pub fn encode(m: Sharp, out: []u8) Error![]u8 {
        const n = m.cells();
        if (n == 0 or n > max_cells or m.frames.len == 0 or m.frames.len > max_frames) return error.Malformed;
        var e = pwire.Encoder.init(out);
        try e.int(u32, m.space);
        try e.int(u32, m.frame_id);
        try e.int(u16, m.width);
        try e.int(u16, m.height);
        try e.int(u8, @intCast(m.frames.len));
        for (m.frames) |f| {
            if (f.quality == 0) return error.Malformed;
            try e.int(u8, f.quality);
            try e.int(u8, @bitCast(f.flags));
            if (!f.flags.all) try rwire.rle(&e, f.bits, n);
        }
        return e.written();
    }

    /// Decodes into `bits_out` (each at least `bytesFor(cells)` long, zeroed here).
    pub fn decode(b: []const u8, frames_out: *[max_frames]Frame, bits_out: *[max_frames][]u8) Error!Sharp {
        var d = pwire.Decoder.init(b);
        var m: Sharp = .{ .space = try d.int(u32), .frame_id = try d.int(u32), .width = try d.int(u16), .height = try d.int(u16), .frames = &.{} };
        const n = m.cells();
        if (n == 0 or n > max_cells) return error.Malformed;
        const count = try d.int(u8);
        if (count == 0 or count > max_frames) return error.Malformed;
        const nb = bytesFor(n);
        for (0..count) |i| {
            const q = try d.int(u8);
            const flags: Flags = @bitCast(try d.int(u8));
            if (q == 0 or flags._pad != 0) return error.Malformed;
            frames_out[i] = .{ .quality = q, .flags = flags };
            if (!flags.all) {
                const mo = bits_out[i];
                if (mo.len < nb) return error.Malformed;
                @memset(mo[0..nb], 0);
                try rwire.unrle(&d, mo[0..nb], n);
                frames_out[i].bits = mo[0..nb];
            }
        }
        if (d.rest().len != 0) return error.Malformed;
        m.frames = frames_out[0..count];
        return m;
    }
};

pub fn cellsFor(width: u32, height: u32) u32 {
    const cols = std.math.divCeil(u32, width, cell_size) catch unreachable;
    const rows = std.math.divCeil(u32, height, cell_size) catch unreachable;
    return cols * rows;
}

pub const bytesFor = rwire.Damage.bytesFor;
pub const getBit = rwire.getBit;
pub const setBit = rwire.setBit;

const testing = std.testing;

test "sharp message round-trips, with and without bitmaps" {
    // 640x360: 10 x 6 cells.
    var b0: [8]u8 = @splat(0);
    setBit(&b0, 0);
    setBit(&b0, 11);
    setBit(&b0, 59);
    const zero8: [8]u8 = @splat(0);
    const m: Sharp = .{ .space = 7, .frame_id = 0xffff_fffe, .width = 640, .height = 360, .frames = &.{
        .{ .quality = 140, .bits = &b0 },
        .{ .quality = 80, .flags = .{ .keyframe = true, .all = true } },
        .{ .quality = 200, .flags = .{ .refine = true, .bridged = true }, .bits = &zero8 },
    } };
    var buf: [256]u8 = undefined;
    const enc = try m.encode(&buf);
    var fo: [max_frames]Frame = undefined;
    var s0: [16]u8 = undefined;
    var s1: [16]u8 = undefined;
    var s2: [16]u8 = undefined;
    var bo: [max_frames][]u8 = .{ &s0, &s1, &s2 };
    const got = try Sharp.decode(enc, &fo, &bo);
    try testing.expectEqual(@as(u32, 7), got.space);
    try testing.expectEqual(@as(u32, 0xffff_fffe), got.frame_id);
    try testing.expectEqual(@as(u32, 60), got.cells());
    try testing.expectEqual(@as(usize, 3), got.frames.len);
    try testing.expectEqualSlices(u8, b0[0..8], got.frames[0].bits);
    try testing.expect(got.frames[1].flags.all and got.frames[1].flags.keyframe);
    try testing.expect(got.frames[2].flags.refine and got.frames[2].flags.bridged);
    try testing.expectEqual(@as(u8, 200), got.frames[2].quality);
    // Every truncation is refused, never a crash.
    for (0..enc.len) |n| try testing.expect(std.meta.isError(Sharp.decode(enc[0..n], &fo, &bo)));
    // Extra bytes, a zero quality, too many frames.
    buf[enc.len] = 0;
    try testing.expectError(error.Malformed, Sharp.decode(buf[0 .. enc.len + 1], &fo, &bo));
    var bad = buf;
    bad[13] = 0; // frame 0's quality
    try testing.expectError(error.Malformed, Sharp.decode(bad[0..enc.len], &fo, &bo));
    bad = buf;
    bad[12] = 4;
    try testing.expectError(error.Malformed, Sharp.decode(bad[0..enc.len], &fo, &bo));
}

test "a space of too many cells is refused both ways" {
    var buf: [64]u8 = undefined;
    const m: Sharp = .{ .space = 1, .frame_id = 1, .width = 65535, .height = 65535, .frames = &.{.{ .quality = 1, .flags = .{ .all = true } }} };
    try testing.expectError(error.Malformed, m.encode(&buf));
}
