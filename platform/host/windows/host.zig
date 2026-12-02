//! Windows host backend: Desktop Duplication capture, NVENC (loaded at run time) or the
//! Media Foundation software H.264 encoder, WASAPI loopback audio, SendInput and virtual
//! gamepads on ViGEmBus, behind the platform interface (platform/api.zig).
//!
//! On a GPU-less machine (the windows-2022 CI runner) open with `.driver = .warp` and
//! `.encoder = .mf_software`: capture then has no outputs to duplicate, and the encoder
//! still runs on textures the caller fills.
//!
//! Capture damage (`CapturedFrame.damage`) is Desktop Duplication's move and dirty
//! rectangles (damage.zig); `readRect` copies a rectangle of the frame through a small
//! staging texture for lossless tiles.
const std = @import("std");
const api = @import("platform");
const core = @import("core");
const win = @import("win");
pub const c = @import("host_win_c");
/// Desktop Duplication's rectangles as frame damage (portable, tested by `zig build test`).
pub const damage = @import("damage.zig");

const log = std.log.scoped(.win_host);

pub const EncoderKind = enum {
    /// NVENC when an NVIDIA driver is there, else Media Foundation.
    auto,
    nvenc,
    mf_software,
};

pub const Options = struct {
    driver: win.Driver = .hardware,
    /// DXGI adapter for the device; capture duplicates outputs of this adapter.
    adapter: u32 = 0,
    encoder: EncoderKind = .auto,
    /// Open WASAPI loopback; the bundle's `audio` is null when there is no render device.
    audio: bool = true,
    input: bool = true,
    /// D3D11 debug layer (needs the Graphics Tools optional feature).
    debug: bool = false,
};

pub fn nowUs() api.Micros {
    return @intCast(win.qpcNs() / 1000);
}

pub const clock = api.clockFn(nowUs);

fn hrError(what: []const u8, hr: i32) api.Error {
    const code: u32 = @bitCast(hr);
    const e: api.Error = switch (code) {
        0x8007000E => error.OutOfMemory,
        0x887A0005, 0x887A0007, 0x887A0026 => error.DeviceLost, // device removed / reset / access lost
        0x887A0002, 0x887A0004, 0x80070490, 0x80004001 => error.Unsupported, // unsupported / not found / not implemented
        else => error.BackendFailed,
    };
    // Missing hardware (no output to duplicate, no encoder) is expected on some machines
    // and the caller decides what to do; only real failures are logged as errors.
    if (e == error.Unsupported) log.warn("{s}: {f}", .{ what, win.fmtHr(hr) }) else log.err("{s}: {f}", .{ what, win.fmtHr(hr) });
    return e;
}

/// The device as host_win.h's msw_d3d (a separate translation of the same C type).
pub fn dev(d: win.D3d) *c.msw_d3d {
    return @ptrCast(d.handle);
}

fn ok(hr: i32) bool {
    return hr >= 0;
}

// ---------------------------------------------------------------------------
// Capture

pub const Capture = struct {
    d3d: win.D3d,
    dup: ?*c.msw_dup = null,
    cfg: api.CaptureConfig = .{},
    seq: u64 = 0,
    have_last: bool = false,
    last: api.CapturedFrame = undefined,
    width: u32 = 0,
    height: u32 = 0,
    /// The output's rectangle on the virtual desktop, for absolute pointer moves.
    rect: [4]i32 = .{ 0, 0, 0, 0 },
    /// The damage of the last frame (`last.damage` points here).
    damage_buf: [max_damage]api.Rect = undefined,
    /// Capturing an HDR display in HDR: frames are rgb10a2, PQ BT.2020 (capture.c).
    hdr: bool = false,
    /// Told whether frames are HDR, so its caps offer HDR10 and HEVC 10-bit only then.
    encoder: ?*Encoder = null,

    pub const max_damage = 64;

    pub fn start(self: *Capture, cfg: api.CaptureConfig) api.Error!api.Size {
        self.stop();
        self.cfg = cfg;
        var dup: ?*c.msw_dup = null;
        const hr = c.msw_dup_create_hdr(dev(self.d3d), cfg.display, @intFromBool(cfg.hdr), &dup);
        if (!ok(hr)) return hrError("DuplicateOutput", hr);
        self.dup = dup;
        c.msw_dup_size(dup, &self.width, &self.height);
        c.msw_dup_desktop_rect(dup, &self.rect[0], &self.rect[1], &self.rect[2], &self.rect[3]);
        var info: c.msw_hdr_info = undefined;
        self.hdr = c.msw_dup_hdr(dup, &info) != 0;
        if (self.encoder) |e| e.hdr_input = self.hdr;
        if (!self.hdr) return .{ .width = self.width, .height = self.height };
        log.info("capturing in HDR (PQ BT.2020, peak {d} cd/m2)", .{info.max_luminance / 10000});
        return .{
            .width = self.width,
            .height = self.height,
            .color = .hdr10,
            .hdr = if (info.has_metadata != 0) .{
                .primaries = info.primaries,
                .white = info.white,
                .max_luminance = info.max_luminance,
                .min_luminance = info.min_luminance,
                .max_fall = info.max_fall,
            } else null,
        };
    }

    pub fn acquire(self: *Capture, timeout_us: api.Micros) api.Error!?api.CapturedFrame {
        const dup = self.dup orelse return error.Closed;
        const start_us = nowUs();
        const deadline = start_us + @max(timeout_us, 0);
        while (true) {
            const left = deadline - nowUs();
            const ms: u32 = if (left <= 0) 0 else @intCast(@min(@divFloor(left + 999, 1000), std.math.maxInt(u32)));
            var f: c.msw_dup_frame = undefined;
            const hr = c.msw_dup_acquire(dup, ms, &f);
            const code: u32 = @bitCast(hr);
            if (code == 0x887A0027) return null; // DXGI_ERROR_WAIT_TIMEOUT
            if (code == 0x887A0026) {
                // Access lost (mode change, UAC prompt, fullscreen switch): duplicate again.
                log.info("desktop duplication access lost; recreating", .{});
                c.msw_dup_destroy(dup);
                self.dup = null;
                _ = try self.start(self.cfg);
                return null;
            }
            if (!ok(hr)) return hrError("AcquireNextFrame", hr);
            if (f.present_ns == 0) {
                // Only the pointer moved.
                if (nowUs() >= deadline) return null;
                continue;
            }
            self.seq += 1;
            self.last = .{
                .image = if (f.hdr != 0)
                    .{ .width = f.width, .height = f.height, .format = .rgb10a2, .color = .hdr10, .gpu = f.texture }
                else
                    .{ .width = f.width, .height = f.height, .format = .bgra8, .gpu = f.texture },
                .seq = self.seq,
                .capture_start_us = start_us,
                .captured_us = @intCast(f.present_ns / 1000),
                .damage = frameDamage(&f, &self.damage_buf),
            };
            self.have_last = true;
            return self.last;
        }
    }

    pub fn repeatLast(self: *Capture) api.Error!?api.CapturedFrame {
        if (!self.have_last) return null;
        var f = self.last;
        f.repeat = true;
        f.capture_start_us = nowUs();
        f.damage = &.{};
        return f;
    }

    /// Copies `rect` of the frame (our copy of the desktop image) as bgra8 rows, through a
    /// staging texture of about that size (api.Capture.VTable.readRect).
    pub fn readRect(self: *Capture, frame: *const api.CapturedFrame, rect: api.Rect, out: []u8) api.Error!void {
        const dup = self.dup orelse return error.Closed;
        // A frame from before a re-duplication is gone with its texture.
        if (frame.image.gpu == null or frame.image.gpu != c.msw_dup_last_texture(dup)) return error.Closed;
        const row = @as(usize, rect.w) * 4;
        if (out.len < row * rect.h) return error.Unsupported;
        const hr = c.msw_dup_read_rect(dup, rect.x, rect.y, rect.w, rect.h, out.ptr, @intCast(row));
        if (!ok(hr)) return hrError("read rect", hr);
    }

    pub fn release(_: *Capture, _: *const api.CapturedFrame) void {
        // The copy texture stays ours; nothing is held from DXGI between calls.
    }

    pub fn stop(self: *Capture) void {
        if (self.dup) |d| c.msw_dup_destroy(d);
        self.dup = null;
        self.have_last = false;
    }

    /// The outputs of the device's adapter (`CaptureConfig.display` is the output index).
    pub fn displays(self: *Capture, out: []api.DisplayInfo) api.Error!usize {
        return listDisplays(dev(self.d3d), 0, out);
    }
};

/// A duplicated frame's damage in `buf`, or null when DXGI did not say.
pub fn frameDamage(f: *const c.msw_dup_frame, buf: []api.Rect) ?[]const api.Rect {
    if (f.damage_known == 0) return null;
    const moves: []const damage.MoveRect = if (f.n_moves == 0) &.{} else @as([*]const damage.MoveRect, @ptrCast(f.move_rects))[0..f.n_moves];
    const dirty: []const damage.DirtyRect = if (f.n_dirty == 0) &.{} else @as([*]const damage.DirtyRect, @ptrCast(f.dirty_rects))[0..f.n_dirty];
    return damage.fromDxgi(moves, dirty, f.width, f.height, buf);
}

/// The displays Desktop Duplication can capture: the outputs of the device's adapter
/// attached to the desktop, or with `d` null, those of adapter `adapter` (no device is
/// created, for listing before a host opens). Ids are output indexes; an output on
/// another adapter (the other GPU of a hybrid laptop) is not listed, since this device
/// cannot duplicate it.
pub fn listDisplays(d: ?*c.msw_d3d, adapter: u32, out: []api.DisplayInfo) api.Error!usize {
    var buf: [core.display.DisplayList.max_displays]c.msw_display_info = undefined;
    var total: u32 = 0;
    const hr = c.msw_displays(d, adapter, &buf, buf.len, &total);
    if (!ok(hr)) return hrError("list displays", hr);
    const n = @min(total, buf.len, out.len);
    for (buf[0..n], out[0..n]) |*w, *o| o.* = displayInfo(w);
    return n;
}

pub fn displayInfo(w: *const c.msw_display_info) api.DisplayInfo {
    var d: api.DisplayInfo = .{
        .id = w.index,
        .width = w.width,
        .height = w.height,
        .refresh_mhz = w.refresh_mhz,
        .x = w.x,
        .y = w.y,
        .primary = w.primary != 0,
    };
    d.setName(std.mem.sliceTo(&w.name, 0));
    return d;
}

// ---------------------------------------------------------------------------
// Encoder

pub const max_slices = 8;

pub const Encoder = struct {
    enc: *c.msw_enc,
    kind: EncoderKind,
    caps_: c.msw_enc_caps = undefined,
    cfg: ?api.EncoderConfig = null,
    /// Capture delivers rgb10a2 PQ frames (an HDR display, HDR capture on). Without it
    /// there is no HDR10 and no HEVC 10-bit: NVENC's HEVC takes 10-bit input only, while
    /// AV1 converts 8-bit input to a 10-bit encode itself.
    hdr_input: bool = false,
    slices: [max_slices][]const u8 = undefined,

    pub fn create(d3d: win.D3d, kind: EncoderKind) api.Error!Encoder {
        const kinds: []const EncoderKind = switch (kind) {
            .auto => &.{ .nvenc, .mf_software },
            else => &.{kind},
        };
        var last_hr: i32 = 0;
        for (kinds) |k| {
            var e: ?*c.msw_enc = null;
            const ck: c.msw_enc_kind = if (k == .nvenc) c.MSW_ENC_NVENC else c.MSW_ENC_MF_SOFTWARE;
            last_hr = c.msw_enc_create(dev(d3d), ck, &e);
            if (ok(last_hr)) {
                var self: Encoder = .{ .enc = e.?, .kind = k };
                c.msw_enc_caps_get(e, &self.caps_);
                log.info("encoder: {s}", .{@tagName(k)});
                return self;
            }
            log.info("encoder {s} unavailable: {f}", .{ @tagName(k), win.fmtHr(last_hr) });
        }
        return hrError("no video encoder", last_hr);
    }

    pub fn caps(self: *Encoder) api.EncoderCaps {
        c.msw_enc_caps_get(self.enc, &self.caps_); // the QP map block follows the configured codec
        var coded: api.FormatCaps = .{};
        inline for (.{ .{ "h264", 1 }, .{ "hevc", 2 }, .{ "av1", 3 } }) |e| {
            var f: api.Formats = @bitCast(@as(u8, @truncate(self.caps_.formats[e[1]])));
            if (!self.hdr_input) {
                f.hdr10 = false;
                if (e[1] != 3) {
                    f.yuv420_10 = false;
                    f.yuv444_10 = false;
                }
            }
            @field(coded, e[0]) = f;
        }
        return .{
            .codecs = .{ .h264 = self.caps_.h264 != 0, .hevc = self.caps_.hevc != 0, .av1 = self.caps_.av1 != 0 },
            .coded = coded,
            .ltr = self.caps_.ltr != 0,
            .max_slices = @intCast(@min(self.caps_.max_slices, max_slices)),
            .gpu_input = self.caps_.gpu_input != 0,
            .cpu_input = false,
            .qp_map = .{ .block = @intCast(self.caps_.qp_map_block) },
            .refine = self.caps_.refine != 0,
        };
    }

    pub fn configure(self: *Encoder, cfg: api.EncoderConfig) api.Error!void {
        const codec: u32 = switch (cfg.codec) {
            .h264 => c.MSW_CODEC_H264,
            .hevc => c.MSW_CODEC_HEVC,
            .av1 => c.MSW_CODEC_AV1,
            else => return error.Unsupported,
        };
        const cp = self.caps();
        if (!api.effectiveFormats(cp.codecs, cp.coded).get(@backingInt(cfg.codec)).supports(cfg.format)) return error.Unsupported;
        var hdr: c.msw_hdr_metadata = std.mem.zeroes(c.msw_hdr_metadata);
        if (cfg.format.hdr) |m| hdr = .{
            .primaries = m.primaries,
            .white = m.white,
            .max_luminance = m.max_luminance,
            .min_luminance = m.min_luminance,
            .max_cll = m.max_cll,
            .max_fall = m.max_fall,
        };
        const cc: c.msw_enc_config = .{
            .yuv444 = @intFromBool(cfg.format.chroma == .yuv444),
            .bit_depth = cfg.format.bit_depth,
            .hdr10 = @intFromBool(cfg.format.color == .hdr10),
            .has_hdr_metadata = @intFromBool(cfg.format.hdr != null),
            .hdr = hdr,
            .codec = codec,
            .width = cfg.width,
            .height = cfg.height,
            .fps = cfg.fps,
            .bitrate_bps = cfg.bitrate_bps,
            .slices = @min(@max(cfg.slices, 1), self.caps().max_slices),
            .ltr = @intFromBool(cfg.ltr and self.caps_.ltr_codec[codec] != 0),
        };
        const hr = c.msw_enc_configure(self.enc, &cc);
        if (!ok(hr)) return hrError("encoder configure", hr);
        self.cfg = cfg;
    }

    pub fn encode(self: *Encoder, frame: *const api.CapturedFrame, params: api.EncodeParams) api.Error!?api.EncodedFrame {
        const cfg = self.cfg orelse return error.BackendFailed;
        const tex = frame.image.gpu orelse return error.Unsupported;
        const ten_in = cfg.format.color == .hdr10 or (cfg.codec == .hevc and cfg.format.bit_depth == 10);
        switch (frame.image.format) {
            .bgra8 => if (ten_in) return error.Unsupported,
            .rgb10a2 => if (!ten_in) return error.Unsupported,
            else => return error.Unsupported,
        }
        const start_us = nowUs();
        const p: c.msw_enc_params = .{
            .force = switch (params.force) {
                .none => c.MSW_FORCE_NONE,
                .ltr_refresh => c.MSW_FORCE_LTR_REFRESH,
                .idr => c.MSW_FORCE_IDR,
            },
            .bitrate_bps = params.bitrate_bps,
            .acked_ltr_tokens = if (params.acked_ltr_tokens.len > 0) params.acked_ltr_tokens.ptr else null,
            .acked_ltr_count = @intCast(params.acked_ltr_tokens.len),
            .qp_map = if (params.qp_map) |m| m.offsets.ptr else null,
            .qp_map_cols = if (params.qp_map) |m| m.cols else 0,
            .qp_map_rows = if (params.qp_map) |m| m.rows else 0,
            .refine_qp = if (params.force == .none) params.refine_qp else 0,
            .force_ltr = @intFromBool(params.force_ltr),
        };
        var out: c.msw_enc_output = undefined;
        const hr = c.msw_enc_encode(self.enc, tex, frame.image.gpu_index, @intCast(@max(frame.captured_us, 0)), &p, &out);
        if (!ok(hr)) return switch (hrError("encode", hr)) {
            error.BackendFailed => error.CodecFailed,
            else => |e| e,
        };
        if (out.dropped != 0 or out.len == 0) return null;
        const data = out.data[0..out.len];
        return .{
            // At most the configured count: an encoder may cut more slices than asked
            // (Media Foundation's software encoder cuts one per worker thread).
            .slices = splitSlices(cfg.codec, data, self.slices[0..@min(@max(cfg.slices, 1), max_slices)]),
            .keyframe = out.keyframe != 0,
            .ltr_token = if (out.has_ltr_token != 0) out.ltr_token else null,
            .ltr_refresh = out.ltr_refresh != 0,
            .refine = p.refine_qp != 0 and self.caps_.refine != 0,
            .encode_start_us = start_us,
            .encoded_us = nowUs(),
        };
    }

    pub fn deinit(self: *Encoder) void {
        c.msw_enc_destroy(self.enc);
    }
};

/// One NAL unit of an Annex B stream: `start` is the offset of its start code.
pub const Nal = struct { start: usize, payload: usize, type: u8 };

pub fn nextNal(data: []const u8, from: usize) ?Nal {
    var i = from;
    while (i + 3 <= data.len) : (i += 1) {
        if (data[i] == 0 and data[i + 1] == 0) {
            if (data[i + 2] == 1) return .{ .start = i, .payload = i + 3, .type = if (i + 3 < data.len) data[i + 3] else 0 };
            if (data[i + 2] == 0 and i + 3 < data.len and data[i + 3] == 1)
                return .{ .start = i, .payload = i + 4, .type = if (i + 4 < data.len) data[i + 4] else 0 };
        }
    }
    return null;
}

fn isVcl(codec: api.Codec, header: u8) bool {
    return switch (codec) {
        .h264 => switch (header & 0x1f) {
            1...5 => true,
            else => false,
        },
        .hevc => (header >> 1) & 0x3f < 32,
        else => false,
    };
}

/// Splits an Annex B access unit into slices: each VCL NAL starts a slice, and non-VCL
/// NALs (SPS, PPS, SEI, AUD) ride with the slice that follows them. Beyond `out.len`
/// slices the rest go in the last one.
pub fn splitSlices(codec: api.Codec, data: []const u8, out: [][]const u8) []const []const u8 {
    // AV1: one temporal unit, one tile; it goes out whole.
    if (codec == .av1 or out.len == 0) {
        if (out.len == 0) return out[0..0];
        out[0] = data;
        return out[0..1];
    }
    var n: usize = 0;
    var begin: usize = 0;
    var seen_vcl = false;
    var it = nextNal(data, 0);
    while (it) |nal| : (it = nextNal(data, nal.payload)) {
        if (!isVcl(codec, nal.type)) continue;
        if (seen_vcl and n + 1 < out.len) {
            // Non-VCL NALs between the previous slice and this one start this slice.
            out[n] = data[begin..nal.start];
            n += 1;
            begin = nal.start;
        }
        seen_vcl = true;
    }
    if (data.len > begin) {
        out[n] = data[begin..];
        n += 1;
    }
    return out[0..n];
}

// ---------------------------------------------------------------------------
// Audio

pub const Audio = struct {
    lb: ?*c.msw_loopback = null,
    channels: u8 = 2,

    pub fn start(self: *Audio, fmt: api.AudioFormat) api.Error!api.AudioFormat {
        if (fmt.rate != api.audio_rate) return error.Unsupported;
        self.stop();
        var lb: ?*c.msw_loopback = null;
        var hr = c.msw_loopback_create(fmt.channels, &lb);
        if (!ok(hr)) return hrError("WASAPI loopback", hr);
        hr = c.msw_loopback_start(lb);
        if (!ok(hr)) {
            c.msw_loopback_destroy(lb);
            return hrError("WASAPI start", hr);
        }
        self.lb = lb;
        self.channels = fmt.channels;
        return fmt;
    }

    pub fn read(self: *Audio, out: []f32, timeout_us: api.Micros) api.Error!api.AudioChunk {
        const lb = self.lb orelse return error.Closed;
        const max: u32 = @intCast(out.len / self.channels);
        const ms: u32 = @intCast(@divFloor(@max(timeout_us, 0) + 999, 1000));
        var frames: u32 = 0;
        var t_ns: u64 = 0;
        const hr = c.msw_loopback_read(lb, out.ptr, max, ms, &frames, &t_ns);
        if (!ok(hr)) return hrError("WASAPI read", hr);
        return .{ .frames = frames, .time_us = if (frames > 0) @intCast(t_ns / 1000) else nowUs() };
    }

    pub fn stop(self: *Audio) void {
        if (self.lb) |lb| {
            c.msw_loopback_stop(lb);
            c.msw_loopback_destroy(lb);
        }
        self.lb = null;
    }
};

// ---------------------------------------------------------------------------
// Input

pub const Injector = struct {
    /// Display rectangle for absolute moves (left, top, width, height); the captured
    /// output's when capture runs, else the primary display.
    capture: ?*const Capture = null,
    pads: Pads = .{},

    pub fn inject(self: *Injector, action: core.input.Action) api.Error!void {
        const hr: i32 = switch (action) {
            .key => |k| c.msw_input_key(k.code, @intFromBool(k.down)),
            .button => |b| c.msw_input_button(b.code, @intFromBool(b.down)),
            .scroll => |s| c.msw_input_scroll(s.dx, s.dy),
            .motion => |m| c.msw_input_move_rel(m.dx, m.dy),
            .abs => |a| blk: {
                var r: [4]i32 = .{ 0, 0, 0, 0 };
                if (self.capture) |cap| {
                    if (cap.dup != null) r = cap.rect;
                }
                if (r[2] <= 0) c.msw_input_primary_rect(&r[0], &r[1], &r[2], &r[3]);
                break :blk c.msw_input_move_abs(a.x, a.y, r[0], r[1], r[2], r[3]);
            },
            .pad => |p| {
                self.pads.apply(p.index, if (p.connected) p.state else null);
                return;
            },
        };
        if (!ok(hr)) {
            // Unmapped keys and UIPI refusals (elevated window focused) are not fatal.
            log.warn("SendInput: {f}", .{win.fmtHr(hr)});
        }
    }
};

/// Client pads as virtual wired pads on the ViGEmBus driver, which the user installs once
/// (https://github.com/nefarius/ViGEmBus/releases). The bus is a kernel driver that can
/// stall (a pad whose driver fails to install leaves requests pending), so all of it runs
/// on its own worker thread (`msw_pads` in vigem.c): `apply` only posts the wanted state
/// and logs what the worker reported, and never waits on the driver. Pads are Xbox 360
/// pads, or DS4 pads where those fail (Windows Server); when neither works, pads are off
/// for the session, with one log line.
pub const Gamepad = core.input.Gamepad;

pub const Pads = struct {
    worker: ?*c.msw_pads = null,
    /// The worker thread could not start: pads are dropped.
    failed: bool = false,

    /// A pad snapshot for slot `index`, or null when it disconnected.
    pub fn apply(self: *Pads, index: u8, state: ?core.input.Gamepad) void {
        if (index >= core.input.max_pads) return;
        const w = self.start() orelse return;
        self.drain(w);
        if (state) |g| {
            const r = xusbReport(g);
            c.msw_pads_set(w, index, &r);
        } else c.msw_pads_set(w, index, null);
    }

    /// The pad type plugged in for slot `index` now (`c.MSW_PAD_*`), or null.
    pub fn plugged(self: *const Pads, index: u8) ?c_int {
        const w = self.worker orelse return null;
        const t = c.msw_pads_type(w, index);
        return if (t < 0) null else t;
    }

    fn start(self: *Pads) ?*c.msw_pads {
        if (self.worker) |w| return w;
        if (self.failed) return null;
        var w: ?*c.msw_pads = null;
        const hr = c.msw_pads_create(&w);
        if (!ok(hr)) {
            self.failed = true;
            log.warn("gamepads: worker thread: {f}; pads are dropped", .{win.fmtHr(hr)});
            return null;
        }
        self.worker = w;
        return w;
    }

    /// Logs what the worker did since the last call.
    pub fn drain(self: *Pads, w: *c.msw_pads) void {
        _ = self;
        var ev: c.msw_pads_event = undefined;
        while (c.msw_pads_poll_event(w, &ev) != 0) {
            const n = ev.slot + 1;
            switch (ev.kind) {
                c.MSW_PADS_EV_OPENED => log.info("ViGEmBus opened", .{}),
                c.MSW_PADS_EV_OPEN_FAILED => if (ev.hr == c.MSW_E_VIGEM_NOT_INSTALLED)
                    log.warn("gamepads need the ViGEmBus driver (https://github.com/nefarius/ViGEmBus/releases); pads are dropped until it is installed", .{})
                else
                    log.warn("ViGEmBus: {f}; pads are dropped", .{win.fmtHr(ev.hr)}),
                c.MSW_PADS_EV_CONNECTED => log.info("pad {d} connected (virtual {s} pad)", .{ n, padName(ev.type) }),
                c.MSW_PADS_EV_DISCONNECTED => log.info("pad {d} disconnected", .{n}),
                c.MSW_PADS_EV_REFUSED => log.warn("pad {d}: report refused: {f}; plugging in a new pad", .{ n, win.fmtHr(ev.hr) }),
                c.MSW_PADS_EV_FALLBACK => log.warn("pad {d}: virtual Xbox 360 pad failed to plug in ({f}); trying a DS4 pad", .{ n, win.fmtHr(ev.hr) }),
                c.MSW_PADS_EV_DISABLED => if (ev.hr == c.MSW_E_VIGEM_TIMEOUT)
                    log.err("gamepads disabled for this session: ViGEmBus stopped answering; restart the host after fixing the driver", .{})
                else
                    log.err("gamepads disabled for this session: virtual {s} pad failed to plug in ({f}); check Device Manager for a failed controller install", .{ padName(ev.type), win.fmtHr(ev.hr) }),
                else => {},
            }
        }
    }

    fn padName(t: c_int) []const u8 {
        return switch (t) {
            c.MSW_PAD_XBOX360 => "Xbox 360",
            c.MSW_PAD_DS4 => "DS4",
            else => "ViGEmBus",
        };
    }

    /// Stops the worker, which unplugs every pad.
    pub fn deinit(self: *Pads) void {
        if (self.worker) |w| {
            c.msw_pads_destroy(w);
        }
        self.* = .{};
    }
};

/// A pad snapshot as an XInput report. `core.input.Gamepad` already uses XInput's
/// button bits and stick convention; triggers go from 16 to 8 bits.
pub fn xusbReport(g: Gamepad) c.msw_xusb_report {
    return .{
        .buttons = @truncate(g.buttons),
        .left_trigger = @intCast(g.lt >> 8),
        .right_trigger = @intCast(g.rt >> 8),
        .lx = g.lx,
        .ly = g.ly,
        .rx = g.rx,
        .ry = g.ry,
    };
}

// ---------------------------------------------------------------------------
// Bundle

pub const Host = struct {
    allocator: std.mem.Allocator,
    com: win.ComThread,
    d3d: win.D3d,
    capture: Capture,
    encoder: Encoder,
    audio: Audio = .{},
    injector: Injector = .{},

    fn deinitFn(p: ?*anyopaque) void {
        const self: *Host = @ptrCast(@alignCast(p.?));
        self.capture.stop();
        self.audio.stop();
        self.injector.pads.deinit();
        self.encoder.deinit();
        self.d3d.destroy();
        self.com.deinit();
        self.allocator.destroy(self);
    }
};

/// Opens the Windows host bundle. COM is initialized (multithreaded) on the calling
/// thread and stays initialized until `deinit`; the pipeline threads join that apartment
/// implicitly.
pub fn openHost(allocator: std.mem.Allocator, opts: Options) (api.Error || win.Error)!api.HostBackend {
    const self = try allocator.create(Host);
    errdefer allocator.destroy(self);
    const com = try win.ComThread.init();
    errdefer com.deinit();
    const d3d = win.D3d.create(.{ .driver = opts.driver, .adapter_index = opts.adapter, .debug = opts.debug }) catch |e| {
        log.err("D3D11 device: {f}", .{win.fmtHr(win.last_hr)});
        return e;
    };
    errdefer d3d.destroy();
    const info = d3d.info();
    log.info("D3D11 on {s} (feature level 0x{X})", .{ win.adapterName(&info), info.feature_level });
    self.* = .{
        .allocator = allocator,
        .com = com,
        .d3d = d3d,
        .capture = .{ .d3d = d3d },
        .encoder = try Encoder.create(d3d, opts.encoder),
    };
    self.injector.capture = &self.capture;
    self.capture.encoder = &self.encoder;
    var audio: ?api.AudioSource = null;
    if (opts.audio) {
        // Probe for a render device now so a machine without one gets a null `audio`.
        var lb: ?*c.msw_loopback = null;
        const hr = c.msw_loopback_create(2, &lb);
        if (ok(hr)) {
            c.msw_loopback_destroy(lb);
            audio = api.bind(api.AudioSource, Audio, &self.audio);
        } else {
            log.info("no loopback audio: {f}", .{win.fmtHr(hr)});
        }
    }
    return .{
        .clock = clock,
        .capture = api.bind(api.Capture, Capture, &self.capture),
        .encoder = api.bind(api.Encoder, Encoder, &self.encoder),
        .audio = audio,
        .input = if (opts.input) api.bind(api.InputInjector, Injector, &self.injector) else null,
        .deinit_ptr = self,
        .deinitFn = Host.deinitFn,
    };
}

test "splitSlices groups parameter sets with the first slice" {
    const au = [_]u8{ 0, 0, 0, 1, 0x67, 0xAA, 0, 0, 0, 1, 0x68, 0xBB, 0, 0, 1, 0x65, 1, 2, 0, 0, 1, 0x65, 3, 4, 0, 0, 1, 0x06, 9, 0, 0, 1, 0x65, 5 };
    var buf: [8][]const u8 = undefined;
    const s = splitSlices(.h264, &au, &buf);
    try std.testing.expectEqual(@as(usize, 3), s.len);
    try std.testing.expectEqual(@as(u8, 0x67), s[0][4]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 1, 0x65, 3, 4 }, s[1]);
    try std.testing.expectEqual(@as(u8, 0x06), s[2][3]);
    var total: usize = 0;
    for (s) |x| total += x.len;
    try std.testing.expectEqual(au.len, total);
    var one: [1][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, au.len), splitSlices(.h264, &au, &one)[0].len);
}
