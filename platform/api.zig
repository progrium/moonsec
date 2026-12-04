//! The platform interface: what every OS backend implements so the host and client apps
//! can run on it (docs/design.md, "Platform backends"). The session spine (app/) drives
//! these objects; it never learns which OS, GPU API or codec library is underneath.
//!
//! Host:   Capture -> Encoder -> (session, PacketPipe) ; AudioSource ; InputInjector
//! Client: (PacketPipe, session) -> Decoder -> Presenter ; AudioSink ; InputSource
//!
//! Each object is a type-erased `{ ptr, vtable }` pair like `PacketPipe`. `bind(T, &impl)`
//! builds one from any type with the right methods, so a backend writes plain methods
//! and never touches a vtable.
//!
//! Rules every backend follows:
//!   - Threads. Each object is used from one thread at a time (the app gives each
//!     pipeline stage its own thread). Calls may block where the doc says so; nothing
//!     else blocks. Objects of one bundle may be called from different threads at once
//!     (capture on the capture thread while the encoder runs on the encode thread).
//!   - Time. Every timestamp a backend returns is microseconds on the bundle's `Clock`,
//!     the same monotonic clock the session uses (QueryPerformanceCounter on Windows,
//!     mach_absolute_time on macOS, CLOCK_MONOTONIC on Linux).
//!   - Memory. A backend owns every buffer it hands out. A returned frame or slice is
//!     valid until the matching `release`, or until the next call on that object where
//!     there is no `release`. Callers own the buffers they pass in.
//!   - Errors. `Error` below; a backend logs details itself. `DeviceLost` means the app
//!     should tear the bundle down and open it again (GPU reset, display mode change).
//!
//! Stable from Phase 2 on: add fields with defaults and new optional methods at the end
//! of a vtable; don't change or reorder what is here.
const std = @import("std");
const core = @import("core");

pub const Micros = i64;

pub const Error = error{
    /// The backend cannot do this (codec, format, resolution, feature).
    Unsupported,
    /// The device went away or was reset; reopen the bundle.
    DeviceLost,
    /// The encoder or decoder rejected this frame. For a decoder, this is the
    /// "decode failed" that freezes the client until a recovery frame (core/recovery).
    CodecFailed,
    /// The backend was stopped or its window closed.
    Closed,
    OutOfMemory,
    /// Anything else; the backend has logged why.
    BackendFailed,
};

/// The bundle's monotonic clock. `now` is cheap and callable from any thread.
pub const Clock = struct {
    ptr: ?*anyopaque = null,
    nowFn: *const fn (ptr: ?*anyopaque) Micros,

    pub fn now(c: Clock) Micros {
        return c.nowFn(c.ptr);
    }
};

// ---------------------------------------------------------------------------
// Images and codecs

pub const Codec = enum(u8) {
    h264 = 1,
    hevc = 2,
    av1 = 3,
    /// The synthetic backend's codec (platform/synthetic): carries the test pattern's
    /// parameters, a checksum and filler sized to the bitrate. For tests and the sim.
    passthrough = 250,
    _,
};

pub const CodecSet = packed struct(u8) {
    h264: bool = false,
    hevc: bool = false,
    av1: bool = false,
    passthrough: bool = false,
    _reserved: u4 = 0,

    pub fn has(s: CodecSet, c: Codec) bool {
        return switch (c) {
            .h264 => s.h264,
            .hevc => s.hevc,
            .av1 => s.av1,
            .passthrough => s.passthrough,
            _ => false,
        };
    }
};

pub const PixelFormat = enum(u8) {
    /// 8-bit B, G, R, A in memory order (DXGI_FORMAT_B8G8R8A8_UNORM, kCVPixelFormatType_32BGRA).
    bgra8 = 1,
    /// 8-bit 4:2:0, Y plane then interleaved UV.
    nv12 = 2,
    /// 10-bit 4:2:0 in 16-bit words.
    p010 = 3,
    /// 8-bit 4:4:4, three full-size planes Y, U, V.
    i444 = 4,
    /// 10-bit 4:4:4, three full-size planes of 16-bit words (value in the low 10 bits).
    i444_16 = 5,
    /// Half-float R, G, B, A, linear, BT.709 primaries scaled so 1.0 = 80 cd/m² (scRGB):
    /// what Desktop Duplication delivers from a display in HDR mode.
    rgba16f = 6,
    /// 10-bit R, G, B and 2-bit A packed in a 32-bit word (DXGI_FORMAT_R10G10B10A2_UNORM),
    /// PQ-encoded BT.2020 when the image is `.hdr10`.
    rgb10a2 = 7,
    _,
};

/// Chroma, bit depth, colour space and HDR metadata, and their negotiation (platform/format.zig).
pub const format = @import("format.zig");
pub const VideoFormat = format.VideoFormat;
pub const Formats = format.Formats;
pub const FormatCaps = format.FormatCaps;
pub const ColorSpace = format.ColorSpace;
pub const HdrMetadata = format.HdrMetadata;
pub const DisplayCaps = format.DisplayCaps;

/// `formats` with every codec in `codecs` that has no bits given its 8-bit 4:2:0 baseline,
/// and codecs not in `codecs` cleared: what an encoder or decoder really offers.
pub fn effectiveFormats(codecs: CodecSet, formats: FormatCaps) FormatCaps {
    var out: FormatCaps = .{};
    for ([_]Codec{ .h264, .hevc, .av1, .passthrough }) |c| {
        if (!codecs.has(c)) continue;
        const f = formats.get(@backingInt(c));
        out.set(@backingInt(c), if (f.bits() == 0) Formats.baseline else f);
    }
    return out;
}

/// A picture: on the GPU (`gpu`, a backend-specific handle such as an ID3D11Texture2D*,
/// IOSurfaceRef or VASurfaceID), in memory (`cpu`), or both. Encoders and presenters say
/// which they take in their caps; the app pairs backends that agree.
pub const Image = struct {
    width: u32,
    height: u32,
    format: PixelFormat = .bgra8,
    /// The colour space the pixels are in (decoded YUV: the matrix, primaries and transfer
    /// to convert with; captured RGB: SDR, or HDR10/scRGB from a display in HDR mode).
    color: ColorSpace = .sdr_bt709,
    gpu: ?*anyopaque = null,
    /// Subresource or array slice of `gpu` (Desktop Duplication and D3D11VA use arrays).
    gpu_index: u32 = 0,
    cpu: ?Cpu = null,

    pub const Cpu = struct {
        /// The first plane; for nv12/p010 the UV plane follows at `height * stride`.
        data: []const u8,
        stride: u32,
    };
};

// ---------------------------------------------------------------------------
// Host: capture

/// One display the host can capture (core/display).
pub const DisplayInfo = core.display.DisplayInfo;

pub const CaptureConfig = struct {
    /// Display id from `Capture.displays` (DisplayInfo.id). Backends without `displays`
    /// read it as an index, 0 = primary.
    display: u32 = 0,
    /// Frames per second the app wants; a backend may deliver fewer when nothing changes.
    fps: u32 = 60,
    /// Draw the cursor into the frame. Desktop mode leaves it off and the client draws it.
    cursor: bool = false,
    /// Preferred size, 0 = the display's own. A backend may ignore it.
    width: u32 = 0,
    height: u32 = 0,
    /// Capture in HDR when the display is in an HDR mode (rgba16f or rgb10a2 frames tagged
    /// `.hdr10`); off, or on an SDR display, frames are 8-bit SDR as before.
    hdr: bool = false,
    /// Capture one window instead of `display`: an id from the backend's window list
    /// (`WindowInfo.id`), or `pick_window` for the OS's own picker. 0: the display.
    /// Backends that capture displays only fail `start` with `error.Unsupported`. With
    /// no size hint the frames follow the window's size (a resize is a new frame size,
    /// as a display mode change is); the window's own size at `start` is what it returns.
    window: u64 = 0,
    /// With `window`: bring it to the front (and give it keyboard focus) as capture
    /// starts, so keys reach it. The app asks for it when a session starts, not on the
    /// restarts after (a rate-ladder step must not steal focus back). Backends that
    /// cannot focus another app's window ignore it.
    focus_window: bool = false,

    /// `window`: let the user choose in the OS's picker (the ScreenCast portal's dialog).
    pub const pick_window: u64 = std.math.maxInt(u64);
};

/// One window the host can capture (`CaptureConfig.window`).
pub const WindowInfo = struct {
    id: u64,
    pid: u32 = 0,
    /// Frame in the desktop's coordinates (macOS: points, top-left origin).
    x: i32 = 0,
    y: i32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    on_screen: bool = true,
    app_buf: [64]u8 = @splat(0),
    title_buf: [128]u8 = @splat(0),

    pub fn app(w: *const WindowInfo) []const u8 {
        return std.mem.sliceTo(&w.app_buf, 0);
    }
    pub fn title(w: *const WindowInfo) []const u8 {
        return std.mem.sliceTo(&w.title_buf, 0);
    }
    /// Copies `s`, cut at a UTF-8 boundary to fit with its terminator.
    pub fn setApp(w: *WindowInfo, s: []const u8) void {
        setStr(&w.app_buf, s);
    }
    pub fn setTitle(w: *WindowInfo, s: []const u8) void {
        setStr(&w.title_buf, s);
    }

    fn setStr(buf: []u8, s: []const u8) void {
        var n = @min(s.len, buf.len - 1);
        // Back off continuation bytes so a multi-byte character is not cut in half.
        while (n > 0 and n < s.len and s[n] & 0xC0 == 0x80) n -= 1;
        @memset(buf, 0);
        @memcpy(buf[0..n], s[0..n]);
    }
};

/// A frame's size can differ from what `start` returned: the display's mode changed
/// (resolution, rotation). The app then reconfigures the encoder for the new size and the
/// session sends the client a mid-stream config; the backend keeps capturing.
pub const CapturedFrame = struct {
    image: Image,
    /// Counts frames the backend produced (repeats keep the original's).
    seq: u64,
    /// When the backend started waiting for or grabbing this frame.
    capture_start_us: Micros,
    /// When the frame was ready (Desktop Duplication's LastPresentTime when it has one).
    captured_us: Micros,
    /// Returned by `repeatLast`: the same picture as before.
    repeat: bool = false,
    /// The pointer, when the backend captures it apart from the picture (`cfg.cursor` off
    /// and the OS gives it as metadata, as PipeWire does). Valid until `release`.
    cursor: ?Cursor = null,
    /// What changed since the previous frame this backend returned, in frame pixels; valid
    /// until `release`. null = unknown (the core treats everything as changed); an empty
    /// slice = nothing changed. Moves count as damage at both source and destination.
    /// When the backend coalesces several OS frames into one, this is their union. A
    /// `repeatLast` frame reports an empty slice.
    damage: ?[]const Rect = null,
};

/// A rectangle in frame pixels (core/damage).
pub const Rect = core.damage.Rect;

/// The pointer as capture saw it, for the client to draw over the picture.
pub const Cursor = struct {
    visible: bool,
    /// The hotspot's position in frame pixels (may be outside the frame).
    x: i32,
    y: i32,
    /// The hotspot within the bitmap.
    hot_x: i32 = 0,
    hot_y: i32 = 0,
    /// Changes whenever the bitmap does, so a sender can skip unchanged ones.
    serial: u32 = 0,
    /// bgra8 in memory, straight alpha; null until the backend has seen one.
    bitmap: ?Image = null,
};

/// Screen capture. Used from the capture thread.
pub const Capture = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Start capturing; returns the frame size it will deliver.
        start: *const fn (ptr: *anyopaque, cfg: CaptureConfig) Error!Size,
        /// Wait up to `timeout_us` for a new frame; null when none came (nothing changed).
        /// Blocks. At most one frame is out at a time: `release` it before the next call.
        acquire: *const fn (ptr: *anyopaque, timeout_us: Micros) Error!?CapturedFrame,
        /// The last frame again (`repeat` set), for keeping a static screen streaming.
        /// Null when there is none or the backend kept no copy. Same release rule.
        repeatLast: *const fn (ptr: *anyopaque) Error!?CapturedFrame,
        release: *const fn (ptr: *anyopaque, frame: *const CapturedFrame) void,
        stop: *const fn (ptr: *anyopaque) void,
        /// Optional (Phase 5): the displays this backend can capture, into `out`; returns
        /// how many (at most `out.len`). Cheap enough to call about once a second; the app
        /// compares lists to spot hotplug and mode changes. Callable while capturing, from
        /// the capture thread. Null: one display, the one `start` picks.
        displays: ?*const fn (ptr: *anyopaque, out: []DisplayInfo) Error!usize = null,
        /// Optional (lossless tiles): copy the pixels of `rect` (frame pixels, inside the
        /// frame) of `frame`, a frame this capture returned and has not released yet, into
        /// `out` as bgra8 rows of `rect.w * 4` bytes. For frames on the GPU (`image.cpu`
        /// null): a small staging copy of that rectangle only, never the whole frame.
        /// Called on the capture thread, a few times per frame at most. Null: the app reads
        /// `image.cpu` itself, and frames without it get no tiles.
        readRect: ?*const fn (ptr: *anyopaque, frame: *const CapturedFrame, rect: Rect, out: []u8) Error!void = null,
    };

    pub fn start(c: Capture, cfg: CaptureConfig) Error!Size {
        return c.vtable.start(c.ptr, cfg);
    }
    pub fn acquire(c: Capture, timeout_us: Micros) Error!?CapturedFrame {
        return c.vtable.acquire(c.ptr, timeout_us);
    }
    pub fn repeatLast(c: Capture) Error!?CapturedFrame {
        return c.vtable.repeatLast(c.ptr);
    }
    pub fn release(c: Capture, f: *const CapturedFrame) void {
        c.vtable.release(c.ptr, f);
    }
    pub fn stop(c: Capture) void {
        c.vtable.stop(c.ptr);
    }
    /// The displays (see `VTable.displays`); `error.Unsupported` when the backend has no list.
    pub fn displays(c: Capture, out: []DisplayInfo) Error!usize {
        const f = c.vtable.displays orelse return error.Unsupported;
        return f(c.ptr, out);
    }
    /// The pixels of `rect` of an unreleased frame, bgra8, rows `rect.w * 4` bytes apart
    /// (see `VTable.readRect`); from `image.cpu` when the backend has no `readRect`.
    pub fn readRect(c: Capture, f: *const CapturedFrame, rect: Rect, out: []u8) Error!void {
        if (c.vtable.readRect) |rr| return rr(c.ptr, f, rect, out);
        const cpu = f.image.cpu orelse return error.Unsupported;
        if (f.image.format != .bgra8) return error.Unsupported;
        const row = @as(usize, rect.w) * 4;
        if (out.len < row * rect.h or rect.x + rect.w > f.image.width or rect.y + rect.h > f.image.height) return error.Unsupported;
        var y: usize = 0;
        while (y < rect.h) : (y += 1) {
            const src = cpu.data[(rect.y + y) * cpu.stride + @as(usize, rect.x) * 4 ..][0..row];
            @memcpy(out[y * row ..][0..row], src);
        }
    }
};

pub const Size = struct {
    width: u32,
    height: u32,
    /// From `Capture.start`: the colour mode frames will come in, and the display's HDR
    /// metadata when it is in HDR mode and reports any. A display switching mode
    /// mid-capture surfaces as `error.DeviceLost`.
    color: ColorSpace = .sdr_bt709,
    hdr: ?HdrMetadata = null,
};

// ---------------------------------------------------------------------------
// Host: encode

pub const EncoderCaps = struct {
    codecs: CodecSet,
    /// Long-term references (core/recovery refreshes against acked ones). Without them
    /// every recovery is an IDR.
    ltr: bool = false,
    /// Most slices per frame it can emit.
    max_slices: u8 = 1,
    /// Inputs it takes.
    gpu_input: bool = false,
    cpu_input: bool = false,
    /// Formats it takes (bgra8 at least, as capture delivers it).
    formats: []const PixelFormat = &.{.bgra8},
    /// Coded formats per codec (chroma, bit depth, HDR10). A codec in `codecs` with no bits
    /// here does 8-bit 4:2:0 SDR only (`effectiveFormats`).
    coded: FormatCaps = .{},
    /// Takes `EncodeParams.refine_qp` (idle refinement: a per-frame quality cap that
    /// forces no keyframe). Without it the host never sends refine frames.
    refine: bool = false,
    /// Takes `EncodeParams.qp_map` (regional refine, core/qpmap), for the configured codec.
    qp_map: QpMapCaps = .{},
};

/// What kind of QP map an encoder takes. `block` 0: none, and the host never sends one.
pub const QpMapCaps = struct {
    /// Block edge in pixels: 16 for H.264 macroblocks, the CTB for HEVC (32 on NVENC).
    block: u16 = 0,
    /// The encoder takes rectangles, not a per-block map (VAAPI ROI): at most this many
    /// per frame, where each horizontal run of equal offsets is one. 0: per block.
    max_regions: u16 = 0,
};

/// Per-block QP offsets for one frame (regional refine), in raster order over the frame
/// cut into `block`-pixel blocks (the right and bottom ones may be partial). Negative is
/// finer. On the H.264/HEVC QP scale; added to what rate control picks, so CBR still
/// holds the frame budget.
pub const QpMap = struct {
    block: u16,
    cols: u16,
    rows: u16,
    /// cols × rows offsets. Valid for the `encode` call only.
    offsets: []const i8,
};

/// Session settings, from the design's "Encoder settings": no B-frames, no lookahead,
/// one-frame VBV, no periodic keyframes, `slices` slices per frame.
pub const EncoderConfig = struct {
    codec: Codec,
    width: u32,
    height: u32,
    fps: u32 = 60,
    bitrate_bps: u64,
    slices: u8 = 1,
    /// Mark long-term references (only when caps.ltr).
    ltr: bool = false,
    /// Chroma, bit depth and colour space to encode in; one of `caps.coded`'s. With HDR10
    /// the encoder writes the colour description (VUI / sequence header) and, when `hdr`
    /// is set, the mastering display and content light level SEI / metadata OBUs on every
    /// keyframe. Input frames come as `CaptureConfig.hdr` asked for; the encoder converts.
    format: VideoFormat = .{},
};

pub const Force = enum(u8) { none, ltr_refresh, idr };

/// Per-frame instructions, from `core.recovery.Host.nextEncode` and the rate controller.
pub const EncodeParams = struct {
    force: Force = .none,
    /// Long-term reference tokens the client acked since the previous frame
    /// (VideoToolbox AcknowledgedLTRTokens). Valid for this call only.
    acked_ltr_tokens: []const u64 = &.{},
    /// New target bitrate, applied from this frame on without a keyframe; 0 = unchanged.
    bitrate_bps: u64 = 0,
    /// Idle refinement (core/still): this frame repeats a still picture, so code it as a
    /// normal P-frame but with its quantiser capped at this QP, on the H.264/HEVC scale
    /// (0-51; encoders for other scales map it, AV1's q index is about 5x). 0 = normal
    /// rate control. Only when `caps.refine`; never forces a keyframe, and ignored on a
    /// frame with `force` set.
    refine_qp: u8 = 0,
    /// Mark this frame a long-term reference (only when `caps.ltr`), so a later loss
    /// refreshes against it: the last refine step of a still picture.
    force_ltr: bool = false,
    /// Regional refine: per-block QP offsets for this frame (only when `caps.qp_map.block`
    /// is set, and at that block size). The host sends none on forced or refine frames.
    /// An encoder that can't apply it ignores it.
    qp_map: ?QpMap = null,
};

pub const EncodedFrame = struct {
    /// The access unit, one slice per entry, in order. Concatenated they are the
    /// bitstream the decoder takes (Annex B for H.264/HEVC). Valid until the next `encode`.
    slices: []const []const u8,
    keyframe: bool,
    /// Set when the encoder marked this frame a long-term reference.
    ltr_token: ?u64 = null,
    /// Set when this frame references only an acked long-term reference (the forced refresh).
    ltr_refresh: bool = false,
    /// A refine frame (`EncodeParams.refine_qp` was applied). Encoders may leave it unset:
    /// the app sets it from the params it passed.
    refine: bool = false,
    /// When the encoder started on it and when it returned it.
    encode_start_us: Micros,
    encoded_us: Micros,
};

/// Video encoder. Used from the encode thread.
pub const Encoder = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        caps: *const fn (ptr: *anyopaque) EncoderCaps,
        configure: *const fn (ptr: *anyopaque, cfg: EncoderConfig) Error!void,
        /// Encode one frame. Blocks until the frame is out. Null when the encoder dropped it
        /// (S7b: low-latency encoders drop rather than overshoot); the app then calls
        /// `core.recovery.Host.onEncodeDropped`.
        encode: *const fn (ptr: *anyopaque, frame: *const CapturedFrame, params: EncodeParams) Error!?EncodedFrame,
        deinit: *const fn (ptr: *anyopaque) void,
    };

    pub fn caps(e: Encoder) EncoderCaps {
        return e.vtable.caps(e.ptr);
    }
    pub fn configure(e: Encoder, cfg: EncoderConfig) Error!void {
        return e.vtable.configure(e.ptr, cfg);
    }
    pub fn encode(e: Encoder, f: *const CapturedFrame, p: EncodeParams) Error!?EncodedFrame {
        return e.vtable.encode(e.ptr, f, p);
    }
    pub fn deinit(e: Encoder) void {
        e.vtable.deinit(e.ptr);
    }
};

// ---------------------------------------------------------------------------
// Audio (both sides): 48 kHz, interleaved f32. The Opus stage converts to and from this.

pub const audio_rate = 48_000;

pub const AudioFormat = struct {
    rate: u32 = audio_rate,
    channels: u8 = 2,
};

pub const AudioChunk = struct {
    /// Frames (samples per channel) written to the caller's buffer.
    frames: usize,
    /// Clock time of the first frame.
    time_us: Micros,
};

/// Host audio capture (WASAPI loopback, ScreenCaptureKit audio, PipeWire). Audio thread.
pub const AudioSource = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        start: *const fn (ptr: *anyopaque, fmt: AudioFormat) Error!AudioFormat,
        /// Fill `out` (interleaved, `out.len / channels` frames at most), waiting up to
        /// `timeout_us` for the first frame. Blocks. frames = 0 on timeout.
        read: *const fn (ptr: *anyopaque, out: []f32, timeout_us: Micros) Error!AudioChunk,
        stop: *const fn (ptr: *anyopaque) void,
    };

    pub fn start(a: AudioSource, f: AudioFormat) Error!AudioFormat {
        return a.vtable.start(a.ptr, f);
    }
    pub fn read(a: AudioSource, out: []f32, timeout_us: Micros) Error!AudioChunk {
        return a.vtable.read(a.ptr, out, timeout_us);
    }
    pub fn stop(a: AudioSource) void {
        a.vtable.stop(a.ptr);
    }
};

/// Client audio output. Audio thread.
pub const AudioSink = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        start: *const fn (ptr: *anyopaque, fmt: AudioFormat) Error!AudioFormat,
        /// Queue interleaved samples; returns frames accepted (fewer when the device
        /// buffer is full). Never blocks.
        write: *const fn (ptr: *anyopaque, pcm: []const f32) Error!usize,
        /// Frames queued and not yet played, for the jitter buffer.
        queued: *const fn (ptr: *anyopaque) usize,
        stop: *const fn (ptr: *anyopaque) void,
    };

    pub fn start(a: AudioSink, f: AudioFormat) Error!AudioFormat {
        return a.vtable.start(a.ptr, f);
    }
    pub fn write(a: AudioSink, pcm: []const f32) Error!usize {
        return a.vtable.write(a.ptr, pcm);
    }
    pub fn queued(a: AudioSink) usize {
        return a.vtable.queued(a.ptr);
    }
    pub fn stop(a: AudioSink) void {
        a.vtable.stop(a.ptr);
    }
};

// ---------------------------------------------------------------------------
// Host: input injection

/// Injects what `core.input.Receiver` decoded (SendInput, CGEvent, uinput). Network thread
/// or its own; must not block for long.
pub const InputInjector = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        inject: *const fn (ptr: *anyopaque, action: core.input.Action) Error!void,
    };

    pub fn inject(i: InputInjector, a: core.input.Action) Error!void {
        return i.vtable.inject(i.ptr, a);
    }
};

// ---------------------------------------------------------------------------
// Client: decode

pub const DecoderConfig = struct {
    codec: Codec,
    width: u32,
    height: u32,
    /// What the host's `config` named. The bitstream says the same; a decoder may trust
    /// either, but a stream that disagrees with this is the host's bug.
    format: VideoFormat = .{},
};

pub const DecoderCaps = struct {
    codecs: CodecSet,
    /// Output it produces; the presenter must take it.
    gpu_output: bool = false,
    cpu_output: bool = false,
    /// Coded formats per codec it decodes and its presenter can show (a 4:4:4 picture the
    /// presenter would have to drop chroma from does not count). A codec in `codecs` with
    /// no bits here is 8-bit 4:2:0 SDR only.
    coded: FormatCaps = .{},
    /// Takes `AccessUnit.sharp` (keep-sharp, core/sharp) and shows what it says: the
    /// decoder (an app that decodes and shows the video itself) keeps the sharp copy.
    sharp: bool = false,
};

/// One reassembled frame.
pub const AccessUnit = struct {
    codec: Codec,
    frame_id: u32,
    /// The whole bitstream of the frame (its slices concatenated). Valid for the call.
    data: []const u8,
    keyframe: bool,
    /// Host clock: capture time from the video header (for the overlay, not for pacing).
    capture_us: u64,
    /// Client clock: when the frame's last shard arrived.
    received_us: Micros,
    /// Keep-sharp plan for this frame, when the decoder's caps say `sharp` (null: show the
    /// video). Valid for the call.
    sharp: ?*const SharpPlan = null,
};

/// What to show per cell of the sharp space (core/sharp/client.zig).
pub const SharpPlan = core.sharp.Plan;
pub const SharpOp = core.sharp.client.Op;

pub const DecodedFrame = struct {
    frame_id: u32,
    image: Image,
    decoded_us: Micros,
    /// Keep-sharp: the access unit's plan, for a backend whose presenter follows it
    /// (the decoder passes `AccessUnit.sharp` on). Valid until the frame is released.
    sharp: ?*const SharpPlan = null,
};

/// Video decoder. Used from the decode thread (or the present thread when they are one).
pub const Decoder = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        caps: *const fn (ptr: *anyopaque) DecoderCaps,
        configure: *const fn (ptr: *anyopaque, cfg: DecoderConfig) Error!void,
        /// Decode one access unit. Blocks until done. Null when it produced no picture
        /// (not an error). `error.CodecFailed` marks the frame undecodable.
        /// At most one frame is out at a time: `release` it before the next call.
        decode: *const fn (ptr: *anyopaque, au: *const AccessUnit) Error!?DecodedFrame,
        release: *const fn (ptr: *anyopaque, frame: *const DecodedFrame) void,
        deinit: *const fn (ptr: *anyopaque) void,
    };

    pub fn caps(d: Decoder) DecoderCaps {
        return d.vtable.caps(d.ptr);
    }
    pub fn configure(d: Decoder, cfg: DecoderConfig) Error!void {
        return d.vtable.configure(d.ptr, cfg);
    }
    pub fn decode(d: Decoder, au: *const AccessUnit) Error!?DecodedFrame {
        return d.vtable.decode(d.ptr, au);
    }
    pub fn release(d: Decoder, f: *const DecodedFrame) void {
        d.vtable.release(d.ptr, f);
    }
    pub fn deinit(d: Decoder) void {
        d.vtable.deinit(d.ptr);
    }
};

// ---------------------------------------------------------------------------
// Client: present

pub const PresentMode = enum(u8) {
    /// Present on decode; tearing/VRR allowed.
    lowest_latency,
    /// Pace to vsync.
    smooth,
};

pub const PresenterConfig = struct {
    width: u32,
    height: u32,
    mode: PresentMode = .lowest_latency,
    /// Start in a window (false: fullscreen).
    windowed: bool = true,
    /// The stream's format. With HDR10 on an HDR display the presenter shows PQ as is
    /// (HDR swapchain / colour-managed surface); on an SDR one it tone-maps.
    format: VideoFormat = .{},
};

/// What the latency overlay shows: every stage's rolling stats and the link.
pub const Overlay = struct {
    telemetry: core.telemetry.Snapshot,
    bitrate_bps: u64 = 0,
    pacing_bps: u64 = 0,
    rtt_us: Micros = 0,
    /// Share of video datagrams lost before NACK (0..1).
    loss: f32 = 0,
    relayed: bool = false,
    /// Freezes the freeze detector has counted.
    freezes: u32 = 0,
    /// False until the host/client clock offset is known (cross-clock stages are empty).
    clock_synced: bool = false,
    /// Multi-user sessions: who is here and who holds input (`core.multi.View.presence`);
    /// empty when the session has one client. Valid until the next overlay update.
    presence: []const u8 = "",
};

pub const Presented = struct {
    /// When the frame reached the screen, or the best the API can tell
    /// (after Present/flip returned, or the vsync it was latched for).
    presented_us: Micros,
};

/// Changes to a presenter's tile layer (core/refine/client.zig): `clear_all`, `clear` a
/// rectangle (transparent), `put` opaque pixels at a rectangle.
pub const TileUpdate = core.refine.client.Update;
pub const TileOp = core.refine.client.Op;

/// Window and swapchain. Used from the present thread.
pub const Presenter = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        configure: *const fn (ptr: *anyopaque, cfg: PresenterConfig) Error!void,
        /// Show the frame (and the overlay, when given). Blocks in smooth mode until vsync.
        /// The caller releases `frame` to the decoder afterwards.
        present: *const fn (ptr: *anyopaque, frame: *const DecodedFrame, overlay: ?*const Overlay) Error!Presented,
        deinit: *const fn (ptr: *anyopaque) void,
        /// Optional (lossless tiles): apply `u.ops` to the presenter's tile layer, an RGBA
        /// image of the stream's size (`u.width` x `u.height`), transparent except where a
        /// tile was put. Called on the present thread right before the `present` it
        /// belongs to, whose picture (and every later one until the next update) draws the
        /// video, then the layer alpha-blended over it when `u.visible`, then the overlay.
        /// Never baked into the decoder's frames. `put` pixels are bgra8, opaque, rows
        /// `rect.w * 4` bytes, valid for the call. A presenter that has this method makes
        /// the client advertise tiles; one without it never receives any.
        tiles: ?*const fn (ptr: *anyopaque, u: *const TileUpdate) Error!void = null,
    };

    pub fn configure(p: Presenter, cfg: PresenterConfig) Error!void {
        return p.vtable.configure(p.ptr, cfg);
    }
    pub fn present(p: Presenter, f: *const DecodedFrame, o: ?*const Overlay) Error!Presented {
        return p.vtable.present(p.ptr, f, o);
    }
    pub fn hasTiles(p: Presenter) bool {
        return p.vtable.tiles != null;
    }
    pub fn tiles(p: Presenter, u: *const TileUpdate) Error!void {
        const f = p.vtable.tiles orelse return;
        return f(p.ptr, u);
    }
    pub fn deinit(p: Presenter) void {
        p.vtable.deinit(p.ptr);
    }
};

// ---------------------------------------------------------------------------
// Client: input capture

/// One local input event, in the terms `core.input.Sender` takes.
pub const InputEvent = struct {
    time_us: Micros,
    what: What,

    pub const What = union(enum) {
        /// USB HID keyboard usage.
        key: struct { code: u16, down: bool },
        /// Mouse button, 1-based.
        button: struct { code: u16, down: bool },
        /// 120 per wheel notch.
        scroll: struct { dx: i32, dy: i32 },
        /// Relative motion (raw input, pointer lock).
        move_rel: struct { dx: i32, dy: i32 },
        /// Absolute position, 0..65535 across the streamed display.
        move_abs: struct { x: u16, y: u16 },
        /// Gamepad state; null when it disconnected.
        pad: struct { index: u8, state: ?core.input.Gamepad },
        /// The user closed the window or asked to quit.
        quit,
    };
};

/// Where the picture sits in a client's window, for turning a local pointer position into
/// a `move_abs`. The presenter draws the stream fitted inside the window with its aspect
/// kept (black bars on two sides); a point over the picture maps to 0..65535 across it, so
/// the host's pointer lands where the local one is, whatever the window's size, the
/// stream's resolution or the host's pointer acceleration.
///
/// The presenter writes the picture's size on its thread (`setPicture`), the input source
/// reads it on another (`toAbs`).
pub const Letterbox = struct {
    /// (width << 32) | height of the last picture presented; 0 until one.
    picture: std.atomic.Value(u64) = .init(0),

    pub const Abs = struct { x: u16, y: u16 };

    pub fn setPicture(l: *Letterbox, width: u32, height: u32) void {
        const v = (@as(u64, width) << 32) | height;
        if (l.picture.load(.monotonic) != v) l.picture.store(v, .monotonic);
    }

    /// `x`, `y` in a view of `view_w` x `view_h` (any one unit, origin top left) to the
    /// position on the picture letterboxed in it. Points over the bars or outside the view
    /// clamp to the picture's nearest edge. Before any picture the whole view is the
    /// picture. null for an empty view.
    pub fn toAbs(l: *const Letterbox, x: f64, y: f64, view_w: f64, view_h: f64) ?Abs {
        const p = l.picture.load(.monotonic);
        return mapAbs(x, y, view_w, view_h, @floatFromInt(p >> 32), @floatFromInt(p & 0xFFFF_FFFF));
    }

    /// `toAbs` for a picture of `pic_w` x `pic_h` (0: unknown, the whole view).
    pub fn mapAbs(x: f64, y: f64, view_w: f64, view_h: f64, pic_w: f64, pic_h: f64) ?Abs {
        if (!(view_w > 0 and view_h > 0) or !std.math.isFinite(x) or !std.math.isFinite(y)) return null;
        var rw = view_w;
        var rh = view_h;
        if (pic_w > 0 and pic_h > 0) {
            const scale = @min(view_w / pic_w, view_h / pic_h);
            rw = pic_w * scale;
            rh = pic_h * scale;
        }
        const x0 = (view_w - rw) / 2;
        const y0 = (view_h - rh) / 2;
        return .{ .x = unit((x - x0) / rw), .y = unit((y - y0) / rh) };
    }

    fn unit(f: f64) u16 {
        return @intFromFloat(@round(std.math.clamp(f, 0, 1) * 65535));
    }
};

/// Local keyboard, mouse and gamepads (Raw Input, NSEvent, evdev/SDL). Polled from the
/// input or network thread; never blocks.
pub const InputSource = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Copy pending events into `out`, oldest first; returns how many.
        poll: *const fn (ptr: *anyopaque, out: []InputEvent) Error!usize,
    };

    pub fn poll(i: InputSource, out: []InputEvent) Error!usize {
        return i.vtable.poll(i.ptr, out);
    }
};

// ---------------------------------------------------------------------------
// Bundles: what a backend's `open` function returns.

pub const HostBackend = struct {
    clock: Clock,
    capture: Capture,
    encoder: Encoder,
    audio: ?AudioSource = null,
    input: ?InputInjector = null,
    /// Frees everything the bundle owns. Called once, after every object is stopped.
    deinit_ptr: ?*anyopaque = null,
    deinitFn: ?*const fn (ptr: ?*anyopaque) void = null,

    pub fn deinit(b: HostBackend) void {
        if (b.deinitFn) |f| f(b.deinit_ptr);
    }
};

pub const ClientBackend = struct {
    clock: Clock,
    decoder: Decoder,
    presenter: Presenter,
    audio: ?AudioSink = null,
    input: ?InputSource = null,
    /// The display the window opens on: whether it is in an HDR mode now. Sent in `hello`.
    display: DisplayCaps = .{},
    deinit_ptr: ?*anyopaque = null,
    deinitFn: ?*const fn (ptr: ?*anyopaque) void = null,

    pub fn deinit(b: ClientBackend) void {
        if (b.deinitFn) |f| f(b.deinit_ptr);
    }
};

// ---------------------------------------------------------------------------
// bind: a vtable from a concrete type's methods.

/// `bind(Capture, MyCapture, &my_capture)` returns a `Capture` whose calls go to
/// `MyCapture.start(self: *MyCapture, ...)` and so on. Every vtable field must have a
/// method of the same name taking `*T` first; a missing one is a compile error.
pub fn bind(comptime Iface: type, comptime T: type, impl: *T) Iface {
    const V = Iface.VTable;
    const Gen = struct {
        const vtable: V = blk: {
            var v: V = undefined;
            for (@typeInfo(V).@"struct".field_names, @typeInfo(V).@"struct".field_types) |f_name, f_type| {
                // Optional methods (`?*const fn`, added after Phase 2): null when T lacks one.
                if (@typeInfo(f_type) == .optional) {
                    @field(v, f_name) = if (@hasDecl(T, f_name)) thunk(@typeInfo(f_type).optional.child, f_name) else null;
                } else @field(v, f_name) = thunk(f_type, f_name);
            }
            break :blk v;
        };

        fn thunk(comptime Fp: type, comptime name: []const u8) Fp {
            const F = @typeInfo(@typeInfo(Fp).pointer.child).@"fn";
            const R = F.return_type.?;
            const P = F.param_types;
            if (!@hasDecl(T, name)) @compileError(@typeName(T) ++ " has no method " ++ name ++ " for " ++ @typeName(Iface));
            const m = @field(T, name);
            return switch (P.len) {
                1 => &struct {
                    fn f(p: *anyopaque) R {
                        return m(cast(p));
                    }
                }.f,
                2 => &struct {
                    fn f(p: *anyopaque, a: P[1].?) R {
                        return m(cast(p), a);
                    }
                }.f,
                3 => &struct {
                    fn f(p: *anyopaque, a: P[1].?, b: P[2].?) R {
                        return m(cast(p), a, b);
                    }
                }.f,
                4 => &struct {
                    fn f(p: *anyopaque, a: P[1].?, b: P[2].?, c: P[3].?) R {
                        return m(cast(p), a, b, c);
                    }
                }.f,
                else => @compileError("bind: unsupported arity"),
            };
        }

        fn cast(p: *anyopaque) *T {
            return @ptrCast(@alignCast(p));
        }
    };
    return .{ .ptr = impl, .vtable = &Gen.vtable };
}

/// A `Clock` from a plain function.
pub fn clockFn(comptime f: fn () Micros) Clock {
    return .{ .nowFn = &struct {
        fn now(_: ?*anyopaque) Micros {
            return f();
        }
    }.now };
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

test "bind builds vtables from methods" {
    const Fake = struct {
        started: bool = false,
        released: u32 = 0,
        pixels: [16]u8 = @splat(7),

        pub fn start(s: *@This(), cfg: CaptureConfig) Error!Size {
            s.started = cfg.fps == 30;
            return .{ .width = 2, .height = 2 };
        }
        pub fn acquire(s: *@This(), timeout_us: Micros) Error!?CapturedFrame {
            if (timeout_us == 0) return null;
            return .{ .image = .{ .width = 2, .height = 2, .cpu = .{ .data = &s.pixels, .stride = 8 } }, .seq = 1, .capture_start_us = 1, .captured_us = 2 };
        }
        pub fn repeatLast(_: *@This()) Error!?CapturedFrame {
            return error.Unsupported;
        }
        pub fn release(s: *@This(), _: *const CapturedFrame) void {
            s.released += 1;
        }
        pub fn stop(s: *@This()) void {
            s.started = false;
        }
    };
    var f: Fake = .{};
    const c = bind(Capture, Fake, &f);
    const sz = try c.start(.{ .fps = 30 });
    try testing.expect(f.started);
    try testing.expectEqual(@as(u32, 2), sz.width);
    try testing.expectEqual(@as(?CapturedFrame, null), try c.acquire(0));
    const fr = (try c.acquire(1000)).?;
    try testing.expectEqual(@as(u8, 7), fr.image.cpu.?.data[3]);
    c.release(&fr);
    try testing.expectEqual(@as(u32, 1), f.released);
    try testing.expectError(error.Unsupported, c.repeatLast());
    c.stop();
    try testing.expect(!f.started);
    // No `displays` method: the optional slot is null and the wrapper says Unsupported.
    var ds: [2]DisplayInfo = undefined;
    try testing.expectError(error.Unsupported, c.displays(&ds));
}

test "effective formats" {
    const f = effectiveFormats(.{ .h264 = true, .hevc = true }, .{ .hevc = Formats.all, .av1 = Formats.all });
    try testing.expectEqual(Formats.baseline, f.h264);
    try testing.expectEqual(Formats.all, f.hevc);
    try testing.expectEqual(Formats{}, f.av1);
}

test "codec sets" {
    const s: CodecSet = .{ .h264 = true, .passthrough = true };
    try testing.expect(s.has(.h264) and s.has(.passthrough) and !s.has(.hevc));
    try testing.expect(!s.has(@fromBackingInt(@intCast(99))));
}

test "bind fills optional methods a type has" {
    const Fake = struct {
        pub fn start(_: *@This(), _: CaptureConfig) Error!Size {
            return .{ .width = 2, .height = 2 };
        }
        pub fn acquire(_: *@This(), _: Micros) Error!?CapturedFrame {
            return null;
        }
        pub fn repeatLast(_: *@This()) Error!?CapturedFrame {
            return null;
        }
        pub fn release(_: *@This(), _: *const CapturedFrame) void {}
        pub fn stop(_: *@This()) void {}
        pub fn displays(_: *@This(), out: []DisplayInfo) Error!usize {
            out[0] = .{ .id = 5, .width = 640, .height = 480 };
            return 1;
        }
    };
    var f: Fake = .{};
    const c = bind(Capture, Fake, &f);
    var ds: [2]DisplayInfo = undefined;
    try testing.expectEqual(@as(usize, 1), try c.displays(&ds));
    try testing.expectEqual(@as(u32, 5), ds[0].id);
}

/// The measurement test pattern (barcode timestamp, digits, flash square).
pub const pattern = @import("pattern.zig");

test {
    _ = pattern;
    _ = format;
}

test "window info strings are cut at a character boundary" {
    var w: WindowInfo = .{ .id = 7 };
    w.setApp("Finder");
    try std.testing.expectEqualStrings("Finder", w.app());
    // 62 ASCII bytes then a 3-byte character: 65 bytes do not fit in 63, and the cut
    // must not leave the character's first byte behind.
    const long = @as([62]u8, @splat('a')) ++ "\u{20AC}";
    w.setApp(long);
    try std.testing.expectEqualStrings(&@as([62]u8, @splat('a')), w.app());
    w.setTitle("");
    try std.testing.expectEqualStrings("", w.title());
}

test "letterbox: local pointer positions to the picture" {
    const t = std.testing;
    var l: Letterbox = .{};
    // No picture yet: the whole view.
    try t.expectEqual(Letterbox.Abs{ .x = 0, .y = 0 }, l.toAbs(0, 0, 800, 600).?);
    try t.expectEqual(Letterbox.Abs{ .x = 65535, .y = 65535 }, l.toAbs(800, 600, 800, 600).?);
    // A 16:9 picture in a 4:3 view: bars above and below (75 points each at 800x600).
    l.setPicture(1920, 1080);
    try t.expectEqual(Letterbox.Abs{ .x = 32768, .y = 32768 }, l.toAbs(400, 300, 800, 600).?);
    try t.expectEqual(Letterbox.Abs{ .x = 0, .y = 0 }, l.toAbs(0, 75, 800, 600).?);
    try t.expectEqual(Letterbox.Abs{ .x = 65535, .y = 65535 }, l.toAbs(800, 525, 800, 600).?);
    // Over a bar, or dragged outside the view: the nearest edge.
    try t.expectEqual(Letterbox.Abs{ .x = 32768, .y = 0 }, l.toAbs(400, 10, 800, 600).?);
    try t.expectEqual(Letterbox.Abs{ .x = 65535, .y = 65535 }, l.toAbs(5000, 5000, 800, 600).?);
    try t.expectEqual(Letterbox.Abs{ .x = 0, .y = 0 }, l.toAbs(-30, -30, 800, 600).?);
    // A 4:3 picture in a wide view: bars left and right. A quarter of the way in.
    l.setPicture(1024, 768);
    try t.expectEqual(Letterbox.Abs{ .x = 16384, .y = 16384 }, l.toAbs(720 + 120, 90, 1920, 360).?);
    // Units don't matter: points or pixels give the same position.
    try t.expectEqual(l.toAbs(840, 90, 1920, 360).?, l.toAbs(1680, 180, 3840, 720).?);
    try t.expect(l.toAbs(1, 1, 0, 0) == null);
    try t.expect(l.toAbs(std.math.nan(f64), 1, 10, 10) == null);
}
