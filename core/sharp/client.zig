//! Client side of keep-sharp (spec/sharp-v0.md): `Keeper` decides, per presented frame
//! and per cell of the sharp space, whether the presenter shows the video, shows it and
//! copies it into its sharp copy, or shows the sharp copy instead (`Op`).
//!
//! Per cell it tracks how good the video there is (`vq`: the quality of the frame that
//! last coded it) and how good the sharp copy is (`sq`). A frame that changed the cell
//! sets both (the copy must follow the video). A keyframe or refresh re-codes every cell
//! at its own (lower) quality; a refine frame re-codes every cell better. Where the video
//! is now worse than the copy and the cell has not changed since, the copy shows: after
//! a quality or resolution drop only the changed cells come from the new stream.
//!
//! The copy never shows over a change: if a frame's metadata is missing, every cell
//! counts as changed. If the app could not show a frame (`undo`), the cells it would have
//! copied are marked as having no copy.
//!
//! Sans-I/O.
const std = @import("std");
const proto = @import("../proto/root.zig");
const wire = @import("wire.zig");

pub const Op = enum(u8) {
    /// Show the video.
    video = 0,
    /// Show the video and copy it into the sharp copy (scaled to the sharp space).
    copy = 1,
    /// Show the sharp copy.
    hold = 2,
};

/// What the presenter does for one frame. `ops` has a byte per cell, row-major over the
/// sharp space's 64-pixel grid (`cols` x `rows`, the last column and row cut to the size).
pub const Plan = struct {
    space: u32,
    width: u32,
    height: u32,
    cols: u32,
    rows: u32,
    ops: []const u8,
    /// Cells with `hold`, and with `copy`.
    held: u32,
    copies: u32,
    /// The sharp copy is new (a new space): drop the old one, whatever its size.
    reset: bool,
};

pub const Config = struct {
    /// Frames a cell keeps being copied after it changed or got better, so the copy follows
    /// the encoder settling (regional refine, the frames after a keyframe).
    settle: u8 = 30,
};

pub const Stats = struct {
    messages: u64 = 0,
    malformed: u64 = 0,
    plans: u64 = 0,
    /// Frames presented without metadata (every cell counted as changed).
    missing: u64 = 0,
    /// Plans with at least one cell held, and cells held in all.
    holding: u64 = 0,
    held_cells: u64 = 0,
    resets: u64 = 0,
    undos: u64 = 0,
};

const ring = 64;

const Entry = struct {
    id: u32 = 0,
    ok: bool = false,
    space: u32 = 0,
    width: u16 = 0,
    height: u16 = 0,
    frame: wire.Frame = .{ .quality = 1 },
};

pub const Keeper = struct {
    gpa: std.mem.Allocator,
    cfg: Config,
    space: ?u32 = null,
    width: u32 = 0,
    height: u32 = 0,
    cols: u32 = 0,
    rows: u32 = 0,
    cells: u32 = 0,
    vq: []u8 = &.{},
    sq: []u8 = &.{},
    settle: []u8 = &.{},
    ops: []u8 = &.{},
    changed: []u8 = &.{},
    entries: [ring]Entry = @splat(.{}),
    /// `ring` bitmaps of `wire.max_cells` bits.
    bits: []u8,
    last: ?u32 = null,
    stats: Stats = .{},

    pub fn init(gpa: std.mem.Allocator, cfg: Config) !Keeper {
        const bits = try gpa.alloc(u8, ring * wire.bytesFor(wire.max_cells));
        return .{ .gpa = gpa, .cfg = cfg, .bits = bits };
    }

    pub fn deinit(k: *Keeper) void {
        k.freeCells();
        k.gpa.free(k.bits);
        k.* = undefined;
    }

    fn freeCells(k: *Keeper) void {
        for ([_][]u8{ k.vq, k.sq, k.settle, k.ops, k.changed }) |s| k.gpa.free(s);
        k.vq = &.{};
        k.sq = &.{};
        k.settle = &.{};
        k.ops = &.{};
        k.changed = &.{};
    }

    /// A refine-stream `sharp` message.
    pub fn onMessage(k: *Keeper, payload: []const u8) void {
        var fo: [wire.max_frames]wire.Frame = undefined;
        var scratch: [wire.max_frames][wire.bytesFor(wire.max_cells)]u8 = undefined;
        var bo: [wire.max_frames][]u8 = .{ &scratch[0], &scratch[1], &scratch[2] };
        const m = wire.Sharp.decode(payload, &fo, &bo) catch {
            k.stats.malformed += 1;
            return;
        };
        k.stats.messages += 1;
        for (m.frames, 0..) |f, i| {
            const id = m.frame_id -% @as(u32, @intCast(i));
            // Already presented: too late to matter.
            if (k.last) |l| if (!proto.seqBefore(l, id)) continue;
            const slot = id % ring;
            const e = &k.entries[slot];
            if (e.ok and e.id == id and e.space == m.space) continue;
            const nb = wire.bytesFor(m.cells());
            const dst = k.bits[slot * wire.bytesFor(wire.max_cells) ..][0..nb];
            if (!f.flags.all) @memcpy(dst, f.bits[0..nb]);
            e.* = .{ .id = id, .ok = true, .space = m.space, .width = m.width, .height = m.height, .frame = .{ .quality = f.quality, .flags = f.flags, .bits = dst } };
        }
    }

    fn setSpace(k: *Keeper, space: u32, w: u32, h: u32) !void {
        const n = wire.cellsFor(w, h);
        k.freeCells();
        k.space = null;
        k.vq = try k.gpa.alloc(u8, n);
        k.sq = try k.gpa.alloc(u8, n);
        k.settle = try k.gpa.alloc(u8, n);
        k.ops = try k.gpa.alloc(u8, n);
        k.changed = try k.gpa.alloc(u8, n);
        @memset(k.vq, 0);
        @memset(k.sq, 0);
        @memset(k.settle, k.cfg.settle);
        k.space = space;
        k.width = w;
        k.height = h;
        k.cols = std.math.divCeil(u32, w, wire.cell_size) catch unreachable;
        k.rows = std.math.divCeil(u32, h, wire.cell_size) catch unreachable;
        k.cells = n;
        k.stats.resets += 1;
    }

    fn entry(k: *const Keeper, id: u32) ?*const Entry {
        const e = &k.entries[id % ring];
        return if (e.ok and e.id == id) e else null;
    }

    /// The plan for presenting frame `id` (frames are presented in order; skipped ids are
    /// folded in). Null when there is no sharp space yet (no metadata ever came) or it could
    /// not be allocated: show the video. Valid until the next call.
    pub fn plan(k: *Keeper, id: u32) ?Plan {
        var reset = false;
        // Frames since the last plan whose metadata the ring can't hold: unknown.
        var lost_track = false;
        const from: u32 = if (k.last) |l| blk: {
            const gap = id -% l;
            if (gap == 0 or gap > ring) {
                lost_track = gap != 0;
                break :blk id;
            }
            break :blk l +% 1;
        } else id;
        k.last = id;
        // A new space starts at the first frame of it that is presented.
        if (k.entry(id)) |e| if (k.space == null or k.space.? != e.space) {
            k.setSpace(e.space, e.width, e.height) catch {
                k.freeCells();
                k.space = null;
                return null;
            };
            reset = true;
        };
        if (k.space == null) return null;
        @memset(k.changed, 0);
        if (lost_track and !reset) k.unknown();
        var f = from;
        while (true) : (f +%= 1) {
            k.fold(f);
            if (f == id) break;
        }
        var held: u32 = 0;
        var copies: u32 = 0;
        for (0..k.cells) |c| {
            var op: Op = .video;
            if (k.changed[c] != 0 or k.vq[c] > k.sq[c]) {
                op = .copy;
                k.sq[c] = k.vq[c];
                k.settle[c] = k.cfg.settle;
            } else if (k.vq[c] == k.sq[c]) {
                if (k.settle[c] > 0) {
                    op = .copy;
                    k.settle[c] -= 1;
                }
            } else op = .hold;
            k.ops[c] = @backingInt(op);
            switch (op) {
                .hold => held += 1,
                .copy => copies += 1,
                .video => {},
            }
        }
        k.stats.plans += 1;
        if (held > 0) {
            k.stats.holding += 1;
            k.stats.held_cells += held;
        }
        return .{ .space = k.space.?, .width = k.width, .height = k.height, .cols = k.cols, .rows = k.rows, .ops = k.ops, .held = held, .copies = copies, .reset = reset };
    }

    /// Folds frame `f`'s metadata into the per-cell state; missing metadata (or metadata of
    /// another space) changes every cell.
    fn fold(k: *Keeper, f: u32) void {
        const e = k.entry(f) orelse return k.unknown();
        if (e.space != k.space.?) return k.unknown();
        const q = e.frame.quality;
        const fl = e.frame.flags;
        if (fl.keyframe or fl.refresh) {
            @memset(k.vq, q);
        } else if (fl.refine) {
            for (k.vq, k.settle) |*v, *s| {
                if (q > v.*) v.* = q;
                s.* = k.cfg.settle;
            }
        }
        if (fl.all) {
            @memset(k.changed, 1);
            @memset(k.vq, q);
            return;
        }
        for (0..k.cells) |c| if (wire.getBit(e.frame.bits, @intCast(c))) {
            k.changed[c] = 1;
            k.vq[c] = q;
        };
    }

    fn unknown(k: *Keeper) void {
        k.stats.missing += 1;
        @memset(k.changed, 1);
        // The quality is unknown too: lowest, so the copy rebuilds from what comes next.
        @memset(k.vq, 1);
    }

    /// The app could not show the last planned frame (it failed to decode or was skipped):
    /// the cells it was to copy have no copy now.
    pub fn undo(k: *Keeper) void {
        if (k.space == null) return;
        k.stats.undos += 1;
        for (k.ops, k.sq, k.settle) |op, *s, *st| if (op == @backingInt(Op.copy)) {
            s.* = 0;
            st.* = k.cfg.settle;
        };
    }
};

const testing = std.testing;
const host = @import("host.zig");

fn send(k: *Keeper, t: *host.Tracker, id: u32) void {
    var buf: [1200]u8 = undefined;
    k.onMessage(t.message(id, &buf).?);
}

fn count(p: Plan, op: Op) u32 {
    var n: u32 = 0;
    for (p.ops) |o| n += @intFromBool(o == @backingInt(op));
    return n;
}

test "after a keyframe drop only changed cells come from the stream" {
    var t = try host.Tracker.init(testing.allocator, 640, 384); // 10 x 6 cells
    defer t.deinit();
    var k = try Keeper.init(testing.allocator, .{ .settle = 2 });
    defer k.deinit();
    try testing.expect(k.plan(0) == null); // nothing yet: show the video
    // Frame 1: the first keyframe; everything copies.
    t.commit(1, 80, .{ .keyframe = true });
    send(&k, &t, 1);
    var p = k.plan(1).?;
    try testing.expect(p.reset);
    try testing.expectEqual(@as(u32, 60), p.copies);
    // A refine frame: better everywhere, copies.
    t.commit(2, 200, .{ .refine = true });
    send(&k, &t, 2);
    p = k.plan(2).?;
    try testing.expectEqual(@as(u32, 60), p.copies);
    try testing.expect(!p.reset);
    // Settled: nothing to do.
    for (3..6) |i| {
        t.commit(@intCast(i), 140, .{});
        send(&k, &t, @intCast(i));
        p = k.plan(@intCast(i)).?;
    }
    try testing.expectEqual(@as(u32, 60), count(p, .video));
    // A resolution drop: a keyframe at lower quality, cell 0 changed with it.
    t.observe(320, 192, &.{.{ .x = 0, .y = 0, .w = 4, .h = 4 }});
    t.commit(6, 50, .{ .keyframe = true });
    send(&k, &t, 6);
    p = k.plan(6).?;
    try testing.expectEqual(@as(u32, 59), p.held);
    try testing.expectEqual(@as(u8, @backingInt(Op.copy)), p.ops[0]);
    // Cell 5 changes later: it copies, the rest stay held.
    t.observe(320, 192, &.{.{ .x = 160, .y = 0, .w = 4, .h = 4 }});
    t.commit(7, 50, .{});
    send(&k, &t, 7);
    p = k.plan(7).?;
    try testing.expectEqual(@as(u32, 58), p.held);
    try testing.expectEqual(@as(u8, @backingInt(Op.copy)), p.ops[5]);
    // A frame whose metadata is lost (both sends and the next two frames' repeats):
    // every cell counts as changed, nothing held.
    t.commit(8, 50, .{});
    t.commit(9, 50, .{});
    t.commit(10, 50, .{});
    t.commit(11, 50, .{});
    send(&k, &t, 11);
    p = k.plan(11).?;
    try testing.expectEqual(@as(u32, 0), p.held);
    try testing.expect(k.stats.missing > 0);
}

test "a frame the app could not show drops its copies" {
    var t = try host.Tracker.init(testing.allocator, 128, 64); // 2 cells
    defer t.deinit();
    var k = try Keeper.init(testing.allocator, .{ .settle = 0 });
    defer k.deinit();
    t.commit(1, 150, .{ .keyframe = true });
    send(&k, &t, 1);
    _ = k.plan(1).?;
    // Frame 2 changes cell 1 but the app fails to show it.
    t.observe(128, 64, &.{.{ .x = 70, .y = 0, .w = 2, .h = 2 }});
    t.commit(2, 150, .{});
    send(&k, &t, 2);
    var p = k.plan(2).?;
    try testing.expectEqual(@as(u8, @backingInt(Op.copy)), p.ops[1]);
    k.undo();
    // Recovery keyframe at lower quality: cell 0 holds (its copy is good), cell 1 must
    // not (its copy is from before the change) and copies instead.
    t.commit(3, 60, .{ .keyframe = true });
    send(&k, &t, 3);
    p = k.plan(3).?;
    try testing.expectEqual(@as(u8, @backingInt(Op.hold)), p.ops[0]);
    try testing.expectEqual(@as(u8, @backingInt(Op.copy)), p.ops[1]);
}

test "a new space resets the copy, malformed messages are counted" {
    var t = try host.Tracker.init(testing.allocator, 128, 64);
    defer t.deinit();
    var k = try Keeper.init(testing.allocator, .{});
    defer k.deinit();
    t.commit(1, 150, .{ .keyframe = true });
    send(&k, &t, 1);
    try testing.expect(k.plan(1).?.reset);
    try t.reset(256, 128);
    t.commit(2, 150, .{ .keyframe = true });
    send(&k, &t, 2);
    const p = k.plan(2).?;
    try testing.expect(p.reset);
    try testing.expectEqual(@as(u32, 8), p.ops.len);
    k.onMessage(&.{ 1, 2, 3 });
    try testing.expectEqual(@as(u64, 1), k.stats.malformed);
}
