//! Log lines (std.log scope `.rate`) for why the stream changes: every rate-ladder step
//! with its reason, the controller's state behind the budget and the caps in force; every
//! rate cut the controller makes and its cause; loss-policy mode changes; and every
//! applied reconfigure with where it came from. `telecons share -v` shows them
//! (`TELECONS_LOG=rate=debug` adds the bitrate changes between steps).
const std = @import("std");
const core = @import("core");
const rate = core.rate;
const policy = core.media.policy;

const log = std.log.scoped(.rate);

fn kbps(bps: f64) u64 {
    return @intFromFloat(@max(bps, 0) / 1000);
}

/// A ladder step: `from` and `req.reconfigure`, the reason, the budget, the caps, and the
/// controller (null for a multi-user host, whose budget combines its members').
pub fn ladderStep(from: rate.ladder.Rung, req: rate.ladder.Request, lim: rate.ladder.Limits, tm: ?rate.Telemetry) void {
    const to = req.reconfigure orelse return;
    const why = switch (req.reason) {
        .cap => "a cap came in",
        .down => "too few bits per pixel",
        .up => "bits to spare on the rung above",
        .none => "?",
    };
    log.info("ladder {s}: {d}x{d}@{d} -> {d}x{d}@{d} ({s}: budget {d} kbit/s, {d:.3} bpp vs {s} {d:.3})", .{
        if (req.reason == .up) "up" else "down", from.width, from.height, from.fps, to.width, to.height, to.fps, why, kbps(req.budget_bps), req.bpp, if (req.reason == .up) "up at" else "down below", req.threshold_bpp,
    });
    if (lim.max_bitrate_bps != null or lim.max_height != null or lim.fec_overhead > 0)
        log.info("  caps: {f}, FEC overhead {d:.0}%", .{ Caps{ .max_bitrate_bps = lim.max_bitrate_bps, .max_height = lim.max_height }, lim.fec_overhead * 100 });
    if (tm) |t| controller(t);
}

/// One line of the controller's state: what the budget came from.
pub fn controller(t: rate.Telemetry) void {
    log.info("  controller: target {d} kbit/s, encoder {d}, acked {d}, capacity {d}, floor {d}, gcc {t}/{t} (trend {d:.2}, threshold {d:.2}){s}{s}", .{
        kbps(t.target_bps), kbps(t.encoder_bps), kbps(t.acked_bps orelse 0), kbps(t.capacity_bps orelse 0), kbps(t.floor_bps), t.state, t.usage, t.trend, t.threshold, if (t.loss_capped) ", loss-capped" else "", if (t.competing) ", competing traffic" else "",
    });
}

/// Logs each rate cut the controller makes, by cause, from its telemetry counters: at
/// info when the encoder rate fell 5% or more, at debug for smaller ones (loss trims).
pub const CutWatch = struct {
    overuses: u32 = 0,
    loss_cuts: u32 = 0,
    drains: u32 = 0,
    competing_cuts: u32 = 0,
    queue_skips: u32 = 0,
    prev_bps: f64 = 0,
    logged_bps: f64 = 0,

    pub fn check(w: *CutWatch, t: rate.Telemetry) void {
        const causes = [_]struct { u32, *u32, []const u8 }{
            .{ t.overuses, &w.overuses, "delay rising (overuse)" },
            .{ t.loss_cuts, &w.loss_cuts, "packet loss" },
            .{ t.drains, &w.drains, "standing queue drain" },
            .{ t.competing_cuts, &w.competing_cuts, "competing traffic" },
        };
        for (causes) |c| if (c[0] > c[1].*) {
            c[1].* = c[0];
            if (t.encoder_bps <= 0.95 * w.prev_bps) {
                log.info("rate cut: {s}; encoder {d} -> {d} kbit/s", .{ c[2], kbps(w.prev_bps), kbps(t.encoder_bps) });
                controller(t);
            } else log.debug("rate trim: {s}; encoder {d} -> {d} kbit/s", .{ c[2], kbps(w.prev_bps), kbps(t.encoder_bps) });
        };
        if (t.queue_skips > w.queue_skips) {
            w.queue_skips = t.queue_skips;
            log.info("no cut: delay rose but the RTT didn't, while sending well under the rate", .{});
            controller(t);
        }
        if (w.logged_bps == 0 or @abs(t.encoder_bps - w.logged_bps) > 0.1 * w.logged_bps) {
            log.debug("encoder rate {d} -> {d} kbit/s", .{ kbps(w.logged_bps), kbps(t.encoder_bps) });
            w.logged_bps = t.encoder_bps;
        }
        w.prev_bps = t.encoder_bps;
    }
};

/// Loss-policy decisions: a line when the mode changes.
pub fn decision(old: ?policy.Decision, new: policy.Decision) void {
    if (old) |o| if (o.mode == new.mode) return;
    log.info("loss policy: {t} (loss {d:.1}%, FEC overhead {d:.0}%, NACK {s}, caps: {f})", .{ new.mode, new.loss * 100, new.overhead * 100, if (new.nack) "on" else "off", Caps{ .max_bitrate_bps = new.caps.max_bitrate_bps, .max_height = new.caps.max_height } });
}

const Caps = struct {
    max_bitrate_bps: ?u64,
    max_height: ?u32,
    pub fn format(c: Caps, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (c.max_bitrate_bps == null and c.max_height == null) return w.writeAll("none");
        if (c.max_bitrate_bps) |b| try w.print("max {d} kbit/s", .{b / 1000});
        if (c.max_bitrate_bps != null and c.max_height != null) try w.writeAll(", ");
        if (c.max_height) |h| try w.print("max height {d}", .{h});
    }
};

/// An applied reconfigure: the new size and where it came from.
pub fn reconfigured(from_w: u32, from_h: u32, from_fps: u32, to_w: u32, to_h: u32, to_fps: u32, why: []const u8, rebase: bool) void {
    log.info("reconfigured {d}x{d}@{d} -> {d}x{d}@{d} ({s}){s}", .{ from_w, from_h, from_fps, to_w, to_h, to_fps, why, if (rebase) "; the ladder's top is now this size" else "" });
}

pub fn pathChange(kind: []const u8, relayed: bool, restart_bps: f64) void {
    if (restart_bps > 0) log.info("{s}: now {s}; rate restarts at {d} kbit/s", .{ kind, if (relayed) "relayed" else "direct", kbps(restart_bps) }) else log.info("{s}: now {s}", .{ kind, if (relayed) "relayed" else "direct" });
}
