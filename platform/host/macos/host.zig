//! macOS host backend: ScreenCaptureKit capture and system audio, VideoToolbox encode,
//! CGEvent input, behind the platform interface (platform/api.zig). The Objective-C side
//! is in the .m files next to this one; Zig sees only mh.h.
//!
//!   Capture        SCStream on a display, or on one window (`CaptureConfig.window`, a
//!                  CGWindowID from `listWindows`), newest-frame mailbox. `Image.gpu` is
//!                  the frame's CVPixelBufferRef (IOSurface-backed), NV12 by default.
//!                  captured_us is SCK's display time, never later than arrival. A
//!                  window captured at its own size is followed when it is resized.
//!                  Damage: from the frame's pixels, each 64x64 cell compared with
//!                  a copy of the last frame (mh_cells_diff; SCK's dirty rects missed
//!                  changes); SCK's rects (`fromSck`) only if the frame can't be read,
//!                  and null for a window then. `readRect`
//!                  copies a rectangle of a BGRA frame (NV12: error.Unsupported).
//!   Encoder        VideoToolbox. Default: the low-latency encoder with long-term
//!                  references, RealTime on, ExpectedFrameRate 1000 (S7b). Falls back to
//!                  the regular encoder (no LTR) when the low-latency one is missing.
//!   AudioSource    SCStream system audio, 48 kHz f32, this process excluded.
//!   InputInjector  CGEvent: keys by virtual key code (HID map in keymap.zig), buttons,
//!                  wheel, relative and absolute motion.
//!
//! Permissions: capture and audio need Screen Recording, injection needs Accessibility.
//! Without them capture/audio start fails (logged) and injected events are dropped by the
//! system; `screenCaptureAllowed` and `postEventAllowed` check without prompting.
//!
//! Rate ladder (core/rate/ladder.zig): `Encoder.configure` keeps the VideoToolbox session
//! when only bitrate or frame rate change and makes a new one for a new size (expect a
//! keyframe). Frames of another size than configured are scaled on the way in, so a plain
//! `configure` is enough; `Host.applyRung` also resizes the capture so SCK does the scaling.
const std = @import("std");
const api = @import("platform");
const core = @import("core");
pub const c = @import("mh_c");
pub const keymap = @import("keymap.zig");
/// Changed cells as rects, and SCK's dirty rects as frame pixels (portable, tested by `zig build test`).
pub const damage = @import("damage.zig");

const log = std.log.scoped(.mac_host);

pub fn nowUs() api.Micros {
    return c.mh_now_us();
}

pub const clock = api.clockFn(nowUs);

pub fn screenCaptureAllowed() bool {
    return c.mh_screen_capture_allowed() != 0;
}

pub fn postEventAllowed() bool {
    return c.mh_post_event_allowed() != 0;
}

pub fn inVm() bool {
    return c.mh_is_vm() != 0;
}

pub fn lastError() []const u8 {
    return std.mem.span(c.mh_last_error());
}

/// Maps an mh.h status to the platform error, logging the message.
pub fn check(what: []const u8, rc: c_int) api.Error!void {
    if (rc >= 0) return;
    log.err("{s}: {s}", .{ what, lastError() });
    return switch (rc) {
        c.MH_ERR_PERMISSION, c.MH_ERR_UNSUPPORTED => error.Unsupported,
        c.MH_ERR_CLOSED => error.Closed,
        c.MH_ERR_NOMEM => error.OutOfMemory,
        c.MH_ERR_DEVICE_LOST => error.DeviceLost,
        c.MH_ERR_CODEC => error.CodecFailed,
        else => error.BackendFailed,
    };
}

fn fmtToC(f: api.PixelFormat) api.Error!u32 {
    return switch (f) {
        .bgra8 => c.MH_FMT_BGRA,
        .nv12 => c.MH_FMT_NV12,
        else => error.Unsupported,
    };
}

fn fmtFromC(f: u32) api.PixelFormat {
    return if (f == c.MH_FMT_NV12) .nv12 else if (f == c.MH_FMT_P010) .p010 else .bgra8;
}

// ---------------------------------------------------------------------------
// Capture

pub const Capture = struct {
    cap: *c.mh_capture,
    format: api.PixelFormat = .nv12,
    queue_depth: u32 = 6,
    cfg: api.CaptureConfig = .{},
    started: bool = false,
    size: api.Size = .{ .width = 0, .height = 0 },
    /// Our own reference to the newest frame, for `repeatLast`.
    last: ?api.CapturedFrame = null,
    /// Restarts after the stream stopped under us.
    restarts: u32 = 0,
    /// The bundle's injector, pointed at each display capture starts on so absolute
    /// moves land on the streamed display (or window).
    input: ?*c.mh_input = null,
    /// A window captured at its own size: when to look at its size next.
    next_window_check_us: api.Micros = 0,
    /// The damage of the frame that is out, when it comes from SCK's dirty rects: each
    /// can land in three spaces (damage.fromSck).
    damage_buf: [3 * c.MH_DIRTY_MAX]api.Rect = undefined,
    /// The damage of each frame from its pixels (mh_cells: a copy of the last frame),
    /// the changed-cell bytes and their rects, sized for `cells_size`.
    cells: ?*c.mh_cells = null,
    changed: []u8 = &.{},
    rects: []api.Rect = &.{},
    cells_size: api.Size = .{ .width = 0, .height = 0 },
    gpa: std.mem.Allocator = std.heap.page_allocator,

    pub fn create(format: api.PixelFormat) api.Error!Capture {
        _ = try fmtToC(format);
        var h: ?*c.mh_capture = null;
        try check("mh_capture_create", c.mh_capture_create(&h));
        return .{ .cap = h.?, .format = format };
    }

    pub fn destroy(self: *Capture) void {
        self.stop();
        if (self.cells) |d| c.mh_cells_destroy(d);
        self.cells = null;
        self.gpa.free(self.changed);
        self.gpa.free(self.rects);
        self.changed = &.{};
        self.rects = &.{};
        c.mh_capture_destroy(self.cap);
    }

    pub fn start(self: *Capture, cfg: api.CaptureConfig) api.Error!api.Size {
        self.stop();
        // Windows by id only: no picker (yet), and CGWindowIDs are 32-bit.
        if (cfg.window > std.math.maxInt(u32)) {
            log.err("window {d}: macOS shares a window by its id from the window list", .{cfg.window});
            return error.Unsupported;
        }
        const cc: c.mh_capture_config = .{
            .display = cfg.display,
            .fps = cfg.fps,
            .width = cfg.width,
            .height = cfg.height,
            .cursor = @intFromBool(cfg.cursor),
            .format = try fmtToC(self.format),
            .queue_depth = self.queue_depth,
            .window = @intCast(cfg.window),
            .hdr = @intFromBool(cfg.hdr),
        };
        var w: u32 = 0;
        var h: u32 = 0;
        check("ScreenCaptureKit start", c.mh_capture_start(self.cap, &cc, &w, &h)) catch |e| {
            if (!screenCaptureAllowed()) log.err("grant Screen Recording to this app (System Settings > Privacy & Security)", .{});
            return e;
        };
        self.cfg = cfg;
        self.started = true;
        self.size = .{ .width = w, .height = h };
        // HDR capture (macOS 15, a display in an EDR mode): P010 frames, PQ BT.2020. The
        // display's mastering metadata isn't available, so the stream carries none.
        if (c.mh_capture_hdr(self.cap) != 0) {
            self.size.color = .hdr10;
            log.info("capturing in HDR (PQ BT.2020)", .{});
        }
        if (self.input) |in| {
            c.mh_input_set_display(in, cfg.display);
            c.mh_input_set_window(in, @intCast(cfg.window));
        }
        if (cfg.window != 0 and cfg.focus_window and c.mh_window_focus(@intCast(cfg.window)) != c.MH_OK)
            log.warn("window {d} not brought to the front: {s}", .{ cfg.window, lastError() });
        self.next_window_check_us = nowUs() + window_check_us;
        return self.size;
    }

    const window_check_us = 250_000;

    /// Sharing a window: `error.Closed` once it is gone (the app ends the session). And
    /// when it is captured at its own size and has been resized, ask SCK for frames of
    /// its new size (the app sees a new frame size and reconfigures the encoder).
    fn followWindow(self: *Capture) api.Error!void {
        if (self.cfg.window == 0) return;
        const now = nowUs();
        if (now < self.next_window_check_us) return;
        self.next_window_check_us = now + window_check_us;
        var w: u32 = 0;
        var h: u32 = 0;
        const rc = c.mh_window_pixels(@intCast(self.cfg.window), &w, &h);
        if (rc == c.MH_ERR_DEVICE_LOST) return self.windowGone();
        if (rc != c.MH_OK) return;
        if (self.cfg.width != 0 or self.cfg.height != 0) return;
        if (w == self.size.width and h == self.size.height) return;
        if (c.mh_capture_update(self.cap, w, h, 0) != c.MH_OK) {
            log.warn("window resized to {d}x{d}; capture kept {d}x{d}: {s}", .{ w, h, self.size.width, self.size.height, lastError() });
            return;
        }
        self.size = .{ .width = w, .height = h };
    }

    /// The shared window is gone: stop capturing and say so once; `acquire` reports
    /// `error.Closed` from here on.
    fn windowGone(self: *Capture) api.Error {
        log.info("window {d} is gone; stopping capture", .{self.cfg.window});
        self.stop();
        return error.Closed;
    }

    /// The active displays (`CaptureConfig.display` is the index in this list, 0 = main).
    pub fn displays(_: *Capture, out: []api.DisplayInfo) api.Error!usize {
        return listDisplays(out);
    }

    pub fn acquire(self: *Capture, timeout_us: api.Micros) api.Error!?api.CapturedFrame {
        if (!self.started) return error.Closed;
        try self.followWindow();
        const start_us = nowUs();
        var f: c.mh_frame = undefined;
        const rc = c.mh_capture_acquire(self.cap, timeout_us, &f);
        if (rc == c.MH_TIMEOUT) return null;
        if (rc == c.MH_ERR_DEVICE_LOST) {
            // A shared window that closed stops the stream too: that is the end, not
            // something a restart fixes.
            if (self.cfg.window != 0 and !windowExists(@intCast(self.cfg.window))) return self.windowGone();
            // The stream stopped (display reconfigured, sleep): start it again once and
            // report no frame; a second failure is the app's to handle.
            log.info("capture stream stopped ({s}); restarting", .{lastError()});
            self.restarts += 1;
            _ = try self.start(self.cfg);
            return null;
        }
        try check("capture acquire", rc);
        const frame: api.CapturedFrame = .{
            .image = .{ .width = f.width, .height = f.height, .format = fmtFromC(f.format), .color = if (f.format == c.MH_FMT_P010) .hdr10 else .sdr_bt709, .gpu = f.pixel_buffer },
            .seq = f.seq,
            .capture_start_us = @min(start_us, f.arrived_us),
            .captured_us = f.captured_us,
            .damage = self.hashDamage(&f) orelse frameDamage(&f, &self.damage_buf),
        };
        self.setLast(frame);
        return frame;
    }

    /// What changed since the last frame acquired, from the pixels: mh_cells_diff
    /// compares each 64x64 cell of every plane with a copy of the last frame (memcmp, so
    /// it costs about two passes over the frame whatever the build mode). Null when the
    /// frame can't be read; the next one is then all changed.
    pub fn hashDamage(self: *Capture, f: *const c.mh_frame) ?[]const api.Rect {
        const cell = core.refine.wire.cell_size;
        if (self.cells == null) self.cells = c.mh_cells_create() orelse return null;
        const cols = std.math.divCeil(u32, f.width, cell) catch return null;
        const rows = std.math.divCeil(u32, f.height, cell) catch return null;
        const n = @as(usize, cols) * rows;
        if (self.cells_size.width != f.width or self.cells_size.height != f.height) {
            self.gpa.free(self.changed);
            self.gpa.free(self.rects);
            self.changed = &.{};
            self.rects = &.{};
            self.cells_size = .{ .width = 0, .height = 0 };
            self.changed = self.gpa.alloc(u8, n) catch return null;
            self.rects = self.gpa.alloc(api.Rect, n) catch return null;
            self.cells_size = .{ .width = f.width, .height = f.height };
        }
        if (c.mh_cells_diff(self.cells.?, f.pixel_buffer, cell, self.changed.ptr, cols, rows) != c.MH_OK) return null;
        return damage.rectsFromCells(self.changed, f.width, f.height, cell, self.rects);
    }

    fn setLast(self: *Capture, f: api.CapturedFrame) void {
        if (self.last) |l| c.mh_cf_release(l.image.gpu);
        _ = c.mh_cf_retain(f.image.gpu);
        self.last = f;
    }

    pub fn repeatLast(self: *Capture) api.Error!?api.CapturedFrame {
        var f = self.last orelse return null;
        _ = c.mh_cf_retain(f.image.gpu);
        f.repeat = true;
        f.capture_start_us = nowUs();
        f.damage = &.{};
        return f;
    }

    /// Copies `rect` of a BGRA frame as bgra8 rows, locking its IOSurface read-only
    /// (api.Capture.VTable.readRect). NV12 frames: error.Unsupported.
    pub fn readRect(_: *Capture, frame: *const api.CapturedFrame, rect: api.Rect, out: []u8) api.Error!void {
        if (frame.image.format != .bgra8) return error.Unsupported;
        const pb = frame.image.gpu orelse return error.Closed;
        const row = @as(usize, rect.w) * 4;
        if (out.len < row * rect.h) return error.Unsupported;
        const rc = c.mh_frame_read_rect(pb, rect.x, rect.y, rect.w, rect.h, out.ptr, @intCast(row));
        if (rc == c.MH_ERR_UNSUPPORTED) return error.Unsupported;
        try check("capture read rect", rc);
    }

    pub fn release(_: *Capture, frame: *const api.CapturedFrame) void {
        c.mh_cf_release(frame.image.gpu);
    }

    pub fn stop(self: *Capture) void {
        if (self.last) |l| c.mh_cf_release(l.image.gpu);
        self.last = null;
        if (self.started) c.mh_capture_stop(self.cap);
        self.started = false;
    }

    /// Resizes the running stream (rate ladder); 0 keeps a value.
    pub fn resize(self: *Capture, width: u32, height: u32, fps: u32) api.Error!void {
        if (!self.started) return error.Closed;
        try check("capture resize", c.mh_capture_update(self.cap, width, height, fps));
        if (width != 0) self.cfg.width = width;
        if (height != 0) self.cfg.height = height;
        if (fps != 0) self.cfg.fps = fps;
        if (width != 0 and height != 0) self.size = .{ .width = width & ~@as(u32, 1), .height = height & ~@as(u32, 1) };
    }

    pub fn stats(self: *Capture) c.mh_capture_stats {
        var s: c.mh_capture_stats = undefined;
        c.mh_capture_get_stats(self.cap, &s);
        return s;
    }
};

/// An acquired frame's dirty rects as frame pixels in `buf` (null when unknown).
pub fn frameDamage(f: *const c.mh_frame, buf: []api.Rect) ?[]const api.Rect {
    const d = f.dirty orelse return null;
    const n = @min(f.n_dirty, c.MH_DIRTY_MAX);
    var pts: [c.MH_DIRTY_MAX]damage.PointRect = undefined;
    for (d[0..n], pts[0..n]) |r, *p| p.* = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
    return damage.fromSck(pts[0..n], f.src_w, f.src_h, f.src_scale, f.width, f.height, buf);
}

/// The displays ScreenCaptureKit can capture, main display first. Ids are indexes in
/// CGGetActiveDisplayList order (what `CaptureConfig.display` takes); positions are in
/// points on the global display space. Needs no permission and no open bundle.
pub fn listDisplays(out: []api.DisplayInfo) api.Error!usize {
    var buf: [core.display.DisplayList.max_displays]c.mh_display_info = undefined;
    const total = c.mh_displays(&buf, buf.len);
    const n = @min(total, buf.len, out.len);
    for (buf[0..n], out[0..n]) |*m, *o| o.* = displayInfo(m);
    return n;
}

/// The windows ScreenCaptureKit can capture: normal on-screen windows of other apps, in
/// SCK's order. Ids are CGWindowIDs (what `CaptureConfig.window` takes); frames are in
/// points on the global display space. Needs Screen Recording permission.
/// Whether window `id` is still on the window server (minimized and hidden count).
fn windowExists(id: u32) bool {
    var w: u32 = 0;
    var h: u32 = 0;
    return c.mh_window_pixels(id, &w, &h) != c.MH_ERR_DEVICE_LOST;
}

pub fn listWindows(out: []api.WindowInfo) api.Error!usize {
    var buf: [256]c.mh_window_info = undefined;
    var total: u32 = 0;
    try check("window list", c.mh_windows(&buf, buf.len, &total));
    const n = @min(total, buf.len, out.len);
    for (buf[0..n], out[0..n]) |*m, *o| o.* = windowInfo(m);
    return n;
}

pub fn windowInfo(m: *const c.mh_window_info) api.WindowInfo {
    var w: api.WindowInfo = .{
        .id = m.id,
        .pid = m.pid,
        .x = m.x,
        .y = m.y,
        .width = m.width,
        .height = m.height,
        .on_screen = m.on_screen != 0,
    };
    w.setApp(std.mem.sliceTo(&m.app, 0));
    w.setTitle(std.mem.sliceTo(&m.title, 0));
    return w;
}

pub fn displayInfo(m: *const c.mh_display_info) api.DisplayInfo {
    var d: api.DisplayInfo = .{
        .id = m.index,
        .width = m.width,
        .height = m.height,
        .refresh_mhz = m.refresh_mhz,
        .x = m.x,
        .y = m.y,
        .primary = m.primary != 0,
    };
    d.setName(std.mem.sliceTo(&m.name, 0));
    return d;
}

// ---------------------------------------------------------------------------
// Encoder

pub const EncoderMode = enum {
    /// The low-latency encoder with LTR, else the regular one.
    auto,
    low_latency,
    regular,
};

pub const EncoderOptions = struct {
    mode: EncoderMode = .auto,
    /// Fail rather than use a software encoder.
    require_hardware: bool = false,
    /// ExpectedFrameRate on the low-latency path (S7b: 1000).
    expected_fps: u32 = 1000,
};

/// HDR10 static metadata in HEVC's SEI byte layouts: mastering_display_colour_volume
/// (primaries G, B, R then white, x and y in 0.00002; max and min luminance in 0.0001
/// cd/m², big-endian) and content_light_level_info (MaxCLL, MaxFALL).
pub fn seiHdr(m: api.HdrMetadata, mdcv: *[24]u8, cll: *[4]u8) void {
    const order = [3]usize{ 1, 2, 0 };
    for (order, 0..) |k, i| {
        std.mem.writeInt(u16, mdcv[i * 4 ..][0..2], m.primaries[k][0], .big);
        std.mem.writeInt(u16, mdcv[i * 4 + 2 ..][0..2], m.primaries[k][1], .big);
    }
    std.mem.writeInt(u16, mdcv[12..14], m.white[0], .big);
    std.mem.writeInt(u16, mdcv[14..16], m.white[1], .big);
    std.mem.writeInt(u32, mdcv[16..20], m.max_luminance, .big);
    std.mem.writeInt(u32, mdcv[20..24], m.min_luminance, .big);
    std.mem.writeInt(u16, cll[0..2], m.max_cll, .big);
    std.mem.writeInt(u16, cll[2..4], m.max_fall, .big);
}

pub const Encoder = struct {
    enc: *c.mh_enc,
    mode: EncoderMode,
    hardware: bool,
    codecs: api.CodecSet,
    ltr: bool,
    /// HEVC Main10 sessions can be made (10-bit, and HDR10 with an HDR source), and
    /// whether they keep long-term references on this path.
    main10: bool = false,
    main10_ltr: bool = false,
    /// How a refine frame's QP is set (`c.MH_REFINE_*`, probed on the session this
    /// encoder starts with): BaseFrameQP per frame, or a MaxAllowedFrameQP cap for the
    /// frame. Without either, the host sends no idle-refinement frames.
    refine: u32 = c.MH_REFINE_NONE,
    cfg: ?api.EncoderConfig = null,
    slice: [1][]const u8 = undefined,

    fn optsFor(mode: EncoderMode, hw: bool, o: EncoderOptions) c.mh_enc_options {
        return .{
            .mode = if (mode == .regular) c.MH_ENC_REGULAR else c.MH_ENC_LOW_LATENCY,
            .require_hw = @intFromBool(hw),
            .expected_fps = o.expected_fps,
        };
    }

    /// Picks the first encoder that VideoToolbox can make: low-latency then regular, each
    /// on hardware first, then (unless required) in software.
    pub fn create(o: EncoderOptions) api.Error!Encoder {
        // In a VM (the CI runners) the low-latency encoder runs in software and drops
        // most frames, while the regular one is the paravirtualized hardware encoder.
        // UsingHardwareAcceleratedVideoEncoder can't tell them apart: the low-latency
        // encoder reports "no" on real Apple silicon too (S7b), though it runs on AVE.
        const modes: []const EncoderMode = switch (o.mode) {
            .auto => if (inVm()) &.{ .regular, .low_latency } else &.{ .low_latency, .regular },
            else => &.{o.mode},
        };
        const hws: []const bool = if (o.require_hardware) &.{true} else &.{ true, false };
        for (modes) |m| {
            for (hws) |hw| {
                const co = optsFor(m, hw, o);
                var probe: c.mh_enc_info = undefined;
                const h264 = c.mh_enc_probe(&co, c.MH_CODEC_H264, 0, &probe) == c.MH_OK;
                const hevc = c.mh_enc_probe(&co, c.MH_CODEC_HEVC, 0, &probe) == c.MH_OK;
                if (!h264 and !hevc) {
                    log.info("encoder {s}{s}: {s}", .{ @tagName(m), if (hw) " (hardware)" else "", lastError() });
                    continue;
                }
                const ltr = m == .low_latency and c.mh_enc_probe(&co, if (h264) c.MH_CODEC_H264 else c.MH_CODEC_HEVC, 1, &probe) == c.MH_OK;
                // The per-frame QP of the session the host starts with (H.264 when there).
                var rp: c.mh_enc_info = undefined;
                const refine: u32 = if (c.mh_enc_probe(&co, if (h264) c.MH_CODEC_H264 else c.MH_CODEC_HEVC, @intFromBool(ltr), &rp) == c.MH_OK) rp.refine else c.MH_REFINE_NONE;
                var e: ?*c.mh_enc = null;
                try check("mh_enc_create", c.mh_enc_create(&co, &e));
                log.info("encoder: {s} ({s}, {s}), h264 {} hevc {} ltr {} refine {s}", .{
                    @tagName(m),
                    std.mem.sliceTo(&probe.encoder_id, 0),
                    if (probe.hardware != 0) "hardware" else "software",
                    h264,
                    hevc,
                    ltr,
                    refineName(refine),
                });
                const main10 = hevc and c.mh_enc_probe_main10(&co, 0, &probe) == c.MH_OK;
                const main10_ltr = main10 and ltr and c.mh_enc_probe_main10(&co, 1, &probe) == c.MH_OK;
                if (hevc) log.info("encoder: HEVC Main10 {} (ltr {})", .{ main10, main10_ltr });
                return .{ .enc = e.?, .mode = m, .hardware = probe.hardware != 0, .codecs = .{ .h264 = h264, .hevc = hevc }, .ltr = ltr, .main10 = main10, .main10_ltr = main10_ltr, .refine = refine };
            }
        }
        return error.Unsupported;
    }

    pub fn caps(self: *Encoder) api.EncoderCaps {
        var coded: api.FormatCaps = .{};
        if (self.codecs.hevc and self.main10) coded.hevc = .{ .yuv420_8 = true, .yuv420_10 = true, .hdr10 = true };
        return .{
            .codecs = self.codecs,
            .coded = coded,
            .ltr = self.ltr,
            .max_slices = 1,
            .gpu_input = true,
            .formats = &.{ .nv12, .bgra8, .p010 },
            .refine = self.refine != c.MH_REFINE_NONE,
        };
    }

    pub fn refineName(r: u32) []const u8 {
        return switch (r) {
            c.MH_REFINE_BASE_QP => "base-frame-qp",
            c.MH_REFINE_QP_CAP => "max-frame-qp",
            else => "none",
        };
    }

    pub fn configure(self: *Encoder, cfg: api.EncoderConfig) api.Error!void {
        if (!self.codecs.has(cfg.codec)) return error.Unsupported;
        const cp = self.caps();
        if (!api.effectiveFormats(cp.codecs, cp.coded).get(@backingInt(cfg.codec)).supports(cfg.format)) return error.Unsupported;
        const ten = cfg.format.bit_depth == 10;
        var cc: c.mh_enc_config = .{
            .codec = if (cfg.codec == .hevc) c.MH_CODEC_HEVC else c.MH_CODEC_H264,
            .width = cfg.width & ~@as(u32, 1),
            .height = cfg.height & ~@as(u32, 1),
            .fps = cfg.fps,
            .bitrate_bps = cfg.bitrate_bps,
            .ltr = @intFromBool(cfg.ltr and self.ltr and (!ten or self.main10_ltr)),
            .ten_bit = @intFromBool(ten),
            .hdr10 = @intFromBool(cfg.format.color == .hdr10),
        };
        if (cfg.format.color == .hdr10) if (cfg.format.hdr) |m| {
            cc.has_hdr_metadata = 1;
            seiHdr(m, &cc.mdcv, &cc.cll);
        };
        try check("encoder configure", c.mh_enc_configure(self.enc, &cc));
        self.cfg = cfg;
    }

    pub fn encode(self: *Encoder, frame: *const api.CapturedFrame, params: api.EncodeParams) api.Error!?api.EncodedFrame {
        _ = self.cfg orelse return error.BackendFailed;
        const pb = frame.image.gpu orelse return error.Unsupported;
        const start_us = nowUs();
        const p: c.mh_enc_params = .{
            .force = switch (params.force) {
                .none => c.MH_FORCE_NONE,
                .ltr_refresh => c.MH_FORCE_LTR_REFRESH,
                .idr => c.MH_FORCE_IDR,
            },
            .bitrate_bps = params.bitrate_bps,
            .acked_ltr_tokens = if (params.acked_ltr_tokens.len > 0) params.acked_ltr_tokens.ptr else null,
            .acked_ltr_count = @intCast(params.acked_ltr_tokens.len),
            .refine_qp = if (params.force == .none) params.refine_qp else 0,
        };
        var out: c.mh_enc_output = undefined;
        try check("encode", c.mh_enc_encode(self.enc, pb, frame.captured_us, &p, &out));
        if (params.bitrate_bps != 0) self.cfg.?.bitrate_bps = params.bitrate_bps;
        if (out.dropped != 0) return null;
        self.slice[0] = out.data[0..out.len];
        return .{
            .slices = &self.slice,
            .keyframe = out.keyframe != 0,
            .ltr_token = if (out.has_ltr_token != 0) out.ltr_token else null,
            .ltr_refresh = out.ltr_refresh != 0,
            .refine = out.refine != 0,
            .encode_start_us = start_us,
            .encoded_us = nowUs(),
        };
    }

    pub fn info(self: *Encoder) c.mh_enc_info {
        var i: c.mh_enc_info = undefined;
        c.mh_enc_get_info(self.enc, &i);
        return i;
    }

    pub fn deinit(self: *Encoder) void {
        c.mh_enc_destroy(self.enc);
    }
};

// ---------------------------------------------------------------------------
// Audio

pub const Audio = struct {
    audio: *c.mh_audio,
    display: u32 = 0,
    channels: u8 = 2,
    started: bool = false,
    started_us: api.Micros = 0,
    /// The one-time check that ScreenCaptureKit is delivering audio (`checkFlow`).
    checked: bool = false,

    pub fn create(display: u32) api.Error!Audio {
        var h: ?*c.mh_audio = null;
        try check("mh_audio_create", c.mh_audio_create(&h));
        return .{ .audio = h.?, .display = display };
    }

    pub fn destroy(self: *Audio) void {
        c.mh_audio_destroy(self.audio);
    }

    pub fn start(self: *Audio, fmt: api.AudioFormat) api.Error!api.AudioFormat {
        if (fmt.rate != api.audio_rate or fmt.channels < 1 or fmt.channels > 2) return error.Unsupported;
        try check("ScreenCaptureKit audio start", c.mh_audio_start(self.audio, self.display, fmt.channels));
        self.channels = fmt.channels;
        self.started = true;
        self.started_us = nowUs();
        self.checked = false;
        log.info("system audio: ScreenCaptureKit capture started ({d} ch, 48 kHz)", .{fmt.channels});
        return fmt;
    }

    pub fn read(self: *Audio, out: []f32, timeout_us: api.Micros) api.Error!api.AudioChunk {
        if (!self.started) return error.Closed;
        var frames: u32 = 0;
        var t: i64 = 0;
        const max: u32 = @intCast(@min(out.len / self.channels, std.math.maxInt(u32)));
        const rc = c.mh_audio_read(self.audio, out.ptr, max, timeout_us, &frames, &t);
        self.checkFlow();
        if (rc == c.MH_TIMEOUT) return .{ .frames = 0, .time_us = nowUs() };
        try check("audio read", rc);
        return .{ .frames = frames, .time_us = t };
    }

    /// Five seconds after start, say once what ScreenCaptureKit has delivered, so a silent
    /// stream (`--stats` shows "audio: 0 frames sent") says why.
    fn checkFlow(self: *Audio) void {
        if (self.checked or nowUs() - self.started_us < 5_000_000) return;
        self.checked = true;
        var st: c.mh_audio_stats_t = undefined;
        c.mh_audio_stats(self.audio, &st);
        if (st.buffers > 0) {
            log.info("system audio: {d} buffers in the first 5 s", .{st.buffers});
        } else if (st.rejected > 0 and st.bad_status != 0) {
            log.err("system audio: {d} buffers whose samples CoreMedia would not give (OSStatus {d})", .{ st.rejected, st.bad_status });
        } else if (st.rejected > 0) {
            log.err("system audio: {d} buffers in a format this can't use (format 0x{x}, flags 0x{x}, {d} bits)", .{ st.rejected, st.bad_format_id, st.bad_flags, st.bad_bits });
        } else {
            log.warn("system audio: no audio from ScreenCaptureKit in 5 s ({d} screen frames, stream {s}); is anything playing on this Mac's output?", .{ st.screen_frames, if (st.stopped != 0) "stopped" else "running" });
        }
    }

    pub fn stop(self: *Audio) void {
        if (self.started) c.mh_audio_stop(self.audio);
        self.started = false;
    }
};

// ---------------------------------------------------------------------------
// Input

pub const Injector = struct {
    in: *c.mh_input,
    unmapped: u32 = 0,
    failed: u32 = 0,
    /// Option-Tab as Cmd-Tab (keymap.AppSwitch).
    app_switch: keymap.AppSwitch = .{},

    pub fn create(display: u32) api.Error!Injector {
        var h: ?*c.mh_input = null;
        try check("mh_input_create", c.mh_input_create(&h));
        c.mh_input_set_display(h, display);
        return .{ .in = h.? };
    }

    pub fn destroy(self: *Injector) void {
        const o = self.app_switch.release();
        for (o.keys()) |k| self.key(k.code, k.down);
        c.mh_input_destroy(self.in);
    }

    pub fn inject(self: *Injector, action: core.input.Action) api.Error!void {
        const rc: c_int = switch (action) {
            .key => |k| {
                const o = self.app_switch.map(k.code, k.down);
                for (o.keys()) |m| self.key(m.code, m.down);
                return;
            },
            .button => |b| c.mh_input_button(self.in, b.code, @intFromBool(b.down)),
            .scroll => |s| c.mh_input_scroll(self.in, s.dx, s.dy),
            .motion => |m| c.mh_input_move_rel(self.in, m.dx, m.dy),
            .abs => |a| c.mh_input_move_abs(self.in, a.x, a.y),
            // Dropped: a virtual HID pad needs an entitlement Apple must grant (README, Gamepads).
            .pad => c.MH_OK,
        };
        self.note(rc);
    }

    fn key(self: *Injector, code: u16, down: bool) void {
        const kc = keymap.toKeyCode(code) orelse {
            self.unmapped += 1;
            return;
        };
        self.note(c.mh_input_key(self.in, kc, @intFromBool(down)));
    }

    fn note(self: *Injector, rc: c_int) void {
        if (rc < 0) {
            // Not fatal: an unknown key or button, or no Accessibility permission.
            self.failed += 1;
            log.warn("CGEvent: {s}", .{lastError()});
        }
    }
};

// ---------------------------------------------------------------------------
// Bundle

pub const Options = struct {
    /// Display for audio, and for absolute pointer moves until capture starts (they then
    /// follow the captured display); capture takes CaptureConfig.display.
    display: u32 = 0,
    /// What capture delivers. NV12 is VideoToolbox's native input (no conversion).
    pixel_format: api.PixelFormat = .nv12,
    encoder: EncoderOptions = .{},
    audio: bool = true,
    input: bool = true,
};

pub const Host = struct {
    allocator: std.mem.Allocator,
    capture: Capture,
    encoder: Encoder,
    audio: ?Audio = null,
    injector: ?Injector = null,

    fn deinitFn(p: ?*anyopaque) void {
        const self: *Host = @ptrCast(@alignCast(p.?));
        self.capture.destroy();
        if (self.audio) |*a| {
            a.stop();
            a.destroy();
        }
        if (self.injector) |*i| i.destroy();
        self.encoder.deinit();
        self.allocator.destroy(self);
    }

    /// The Host behind a bundle this backend opened.
    pub fn fromBackend(be: api.HostBackend) *Host {
        std.debug.assert(be.deinitFn.? == &Host.deinitFn);
        return @ptrCast(@alignCast(be.deinit_ptr.?));
    }

    /// Applies a rate-ladder step (`HostSession.takeReconfigure`): the capture stream
    /// goes to the new size and rate, and the encoder is reconfigured with the same codec,
    /// bitrate and LTR setting. A size change makes a new session, so the next frame is
    /// a keyframe. Call from the capture/encode thread between frames.
    pub fn applyRung(self: *Host, r: core.rate.ladder.Rung) api.Error!void {
        var cfg = self.encoder.cfg orelse return error.BackendFailed;
        if (self.capture.started) self.capture.resize(r.width, r.height, r.fps) catch |e| {
            // The encoder scales instead.
            log.warn("capture resize to {d}x{d}@{d}: {s}", .{ r.width, r.height, r.fps, @errorName(e) });
        };
        cfg.width = r.width;
        cfg.height = r.height;
        cfg.fps = r.fps;
        try self.encoder.configure(cfg);
    }
};

/// Opens the macOS host bundle. Capture permission is checked when capture starts.
pub fn openHost(allocator: std.mem.Allocator, opts: Options) api.Error!api.HostBackend {
    const self = try allocator.create(Host);
    errdefer allocator.destroy(self);
    var capture = try Capture.create(opts.pixel_format);
    errdefer capture.destroy();
    capture.gpa = allocator;
    var encoder = try Encoder.create(opts.encoder);
    errdefer encoder.deinit();
    self.* = .{ .allocator = allocator, .capture = capture, .encoder = encoder };
    if (opts.audio) self.audio = Audio.create(opts.display) catch null;
    if (opts.input) self.injector = Injector.create(opts.display) catch null;
    if (self.injector) |*i| self.capture.input = i.in;
    if (opts.input and !postEventAllowed()) log.warn("no Accessibility permission: injected input will be dropped", .{});
    return .{
        .clock = clock,
        .capture = api.bind(api.Capture, Capture, &self.capture),
        .encoder = api.bind(api.Encoder, Encoder, &self.encoder),
        .audio = if (self.audio) |*a| api.bind(api.AudioSource, Audio, a) else null,
        .input = if (self.injector) |*i| api.bind(api.InputInjector, Injector, i) else null,
        .deinit_ptr = self,
        .deinitFn = Host.deinitFn,
    };
}

test {
    _ = keymap;
}
