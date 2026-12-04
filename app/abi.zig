//! The public C ABI (include/telecons.h; design and rules in spec/c-abi-v1.md).
//!
//! A thin layer over the apps (apps.zig): a `telecons_session` is a `HostApp` or `ClientApp`
//! with its backend and transport, so the `telecons` tool and the ABI run one code path.
//!
//!   - Loopback sessions run in virtual time on the caller's thread, inside
//!     `telecons_loopback_advance` (the in-process sim, as app/simrun.zig drives it).
//!   - iroh sessions run on their own threads: `HostApp/ClientApp.runThreadedWith`, under the
//!     endpoint's mutex, which every ABI call on that host or client also takes.
//!
//! Events are found by comparing each session's state after every network step (`check`),
//! and queued on the session's host or client for `telecons_*_poll_event`.
const std = @import("std");
const builtin = @import("builtin");
const options = @import("app_options");
const core = @import("core");
const api = @import("platform");
const synthetic = @import("synthetic");
const simnet = @import("simnet");
const pipe_mod = @import("pipe");
const clipboard = @import("clipboard");
const apps = @import("apps.zig");
const simrun = @import("simrun.zig");
const pairing = @import("pairing.zig");
const keystore = @import("keystore.zig");
const pair_cmd = @import("pair_cmd.zig");
const multi_host = @import("multi_host.zig");
const wire = @import("wire.zig");
const clipsync = @import("clipsync.zig");
const HostSession = @import("host_session.zig").HostSession;
const system = @import("system.zig");
const iroh = if (options.iroh) @import("iroh") else struct {};
const iroh_pipe = if (options.iroh) @import("iroh_pipe") else struct {};
pub const c = @import("telecons_h");

const Io = std.Io;
const Micros = i64;
const pair = core.pair;
const ex = pair.exchange;
const gpa = std.heap.smp_allocator;

const Status = c.telecons_status;
const ok: Status = c.TELECONS_OK;

pub const version_string = "1.0.0-draft";

// ---------------------------------------------------------------------------
// Process-wide state: the Io the threads run on, the clock, the last error.

var io_state: Io.Threaded = undefined;
var io_ready: std.atomic.Value(u8) = .init(0);

fn io() Io {
    if (io_ready.load(.acquire) != 2) {
        if (io_ready.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
            io_state = .init(gpa, .{});
            io_ready.store(2, .release);
        } else while (io_ready.load(.acquire) != 2) std.atomic.spinLoopHint();
    }
    return io_state.io();
}

fn wallNow() Micros {
    return Io.Clock.awake.now(io()).toMicroseconds();
}

fn wallSleep(_: ?*anyopaque, us: Micros) void {
    if (us > 0) io().sleep(.fromMicroseconds(us), .awake) catch {};
}

threadlocal var err_buf: [512]u8 = undefined;
threadlocal var err_len: usize = 0;

fn fail(status: Status, comptime fmt: []const u8, args: anytype) Status {
    const s = std.mem.print(&err_buf, fmt, args) catch err_buf[0..];
    err_len = s.len;
    return status;
}

fn invalid(comptime what: []const u8) Status {
    return fail(c.TELECONS_ERR_INVALID, what, .{});
}

/// A string out as the header says: `len` is the full length; it must fit with its NUL.
fn outStr(s: []const u8, buf: ?[*]u8, cap: usize, len: ?*usize) Status {
    if (len) |l| l.* = s.len;
    const b = buf orelse return fail(c.TELECONS_ERR_BUFFER_TOO_SMALL, "no buffer", .{});
    if (cap <= s.len) return fail(c.TELECONS_ERR_BUFFER_TOO_SMALL, "{d} bytes needed", .{s.len + 1});
    @memcpy(b[0..s.len], s);
    b[s.len] = 0;
    return ok;
}

/// A caller's struct, zero-extended from its `struct_size`. Null if it is missing or older
/// than 1.0's layout (`min_size`: fields after it came later and read as zero).
fn readIn(comptime T: type, p: ?*const T) ?T {
    return readInMin(T, p, @sizeOf(T));
}

fn readInMin(comptime T: type, p: ?*const T, min_size: usize) ?T {
    const src = p orelse return null;
    if (src.struct_size < min_size) return null;
    var v: T = std.mem.zeroes(T);
    const n = @min(src.struct_size, @sizeOf(T));
    @memcpy(std.mem.asBytes(&v)[0..n], std.mem.asBytes(src)[0..n]);
    return v;
}

/// Write `v` into the caller's struct, no further than its `struct_size`.
fn writeOut(comptime T: type, dst: *T, v: T) bool {
    const size = dst.struct_size;
    if (size < 8) return false;
    const n = @min(size, @sizeOf(T));
    var tmp = v;
    tmp.struct_size = size;
    @memcpy(std.mem.asBytes(dst)[0..n], std.mem.asBytes(&tmp)[0..n]);
    return true;
}

fn span(p: [*c]const u8) ?[]const u8 {
    if (p == null) return null;
    return std.mem.span(@as([*:0]const u8, @ptrCast(p)));
}

fn fixedStr(dst: []u8, s: []const u8) void {
    const n = @min(s.len, dst.len - 1);
    @memcpy(dst[0..n], s[0..n]);
    dst[n] = 0;
}

// ---------------------------------------------------------------------------
// Version, features, errors

pub export fn telecons_version() u32 {
    return c.TELECONS_ABI_VERSION;
}

pub export fn telecons_version_string() [*:0]const u8 {
    return version_string ++ (if (options.iroh) " (iroh)" else " (no iroh)");
}

pub export fn telecons_features() u32 {
    var f: u32 = c.TELECONS_FEATURE_LOOPBACK;
    if (options.iroh) f |= c.TELECONS_FEATURE_IROH | c.TELECONS_FEATURE_MULTI_USER;
    f |= c.TELECONS_FEATURE_DISPLAYS;
    if (system.windows_supported) f |= c.TELECONS_FEATURE_WINDOWS;
    if (system.available) f |= c.TELECONS_FEATURE_SYSTEM_BACKEND;
    f |= c.TELECONS_FEATURE_APP_BACKEND | c.TELECONS_FEATURE_APP_AUDIO | c.TELECONS_FEATURE_APP_HOST;
    return f;
}

pub export fn telecons_status_string(s: Status) [*:0]const u8 {
    return switch (s) {
        c.TELECONS_OK => "TELECONS_OK",
        c.TELECONS_ERR_INVALID => "TELECONS_ERR_INVALID",
        c.TELECONS_ERR_UNSUPPORTED => "TELECONS_ERR_UNSUPPORTED",
        c.TELECONS_ERR_NO_MEMORY => "TELECONS_ERR_NO_MEMORY",
        c.TELECONS_ERR_STATE => "TELECONS_ERR_STATE",
        c.TELECONS_ERR_BUFFER_TOO_SMALL => "TELECONS_ERR_BUFFER_TOO_SMALL",
        c.TELECONS_ERR_TIMEOUT => "TELECONS_ERR_TIMEOUT",
        c.TELECONS_ERR_TRANSPORT => "TELECONS_ERR_TRANSPORT",
        c.TELECONS_ERR_REFUSED => "TELECONS_ERR_REFUSED",
        c.TELECONS_ERR_BACKEND => "TELECONS_ERR_BACKEND",
        c.TELECONS_ERR_IO => "TELECONS_ERR_IO",
        c.TELECONS_ERR_INTERNAL => "TELECONS_ERR_INTERNAL",
        else => "TELECONS_ERR_UNKNOWN",
    };
}

pub export fn telecons_last_error(buf: ?[*]u8, cap: usize, len: ?*usize) Status {
    // As outStr, but without replacing the error it reports.
    const s = err_buf[0..err_len];
    if (len) |l| l.* = s.len;
    const b = buf orelse return c.TELECONS_ERR_BUFFER_TOO_SMALL;
    if (cap <= s.len) return c.TELECONS_ERR_BUFFER_TOO_SMALL;
    @memcpy(b[0..s.len], s);
    b[s.len] = 0;
    return ok;
}

// ---------------------------------------------------------------------------
// Hosts and clients

const Role = enum { host, client };
const magic: u32 = 0x6d736563; // "msec"

/// A host or a client: its identity, settings, sessions and event queue. `mu` guards all of
/// it and every session's app (the sessions' threads run under it).
const Endpoint = struct {
    magic: u32 = magic,
    role: Role,
    mu: Io.Mutex = .init,
    events: std.Deque(c.telecons_event) = .empty,
    sessions: std.ArrayList(*Session) = .empty,

    identity: keystore.Identity,
    state: ?pairing.State = null,
    /// Paired devices: clients allowed in (host) or hosts paired with (client). Saved to
    /// `state` when there is one.
    allow: pair.Allowlist,
    name: []u8,
    /// The state directory's path (null: none, or the key is in memory only).
    state_path: ?[]u8 = null,
    relay_url: ?[:0]u8 = null,
    relay_ca: ?[:0]u8 = null,
    bind_addr: ?[:0]u8 = null,

    hc: c.telecons_host_config = std.mem.zeroes(c.telecons_host_config),
    cc: c.telecons_client_config = std.mem.zeroes(c.telecons_client_config),
    flags: u32,
    clip_mode: u32,
    relay_mode: u32,

    net: Net = .{},
    /// TELECONS_BACKEND_APP hosts: the app's pictures, encoder and audio.
    app_src: ?*AppSource = null,

    fn lock(e: *Endpoint) void {
        e.mu.lockUncancelable(io());
    }
    fn unlock(e: *Endpoint) void {
        e.mu.unlock(io());
    }

    /// Queue an event (with the lock held); wake the app if the queue was empty.
    fn push(e: *Endpoint, ev: c.telecons_event) void {
        var v = ev;
        v.struct_size = @sizeOf(c.telecons_event);
        if (v.time_us == 0) v.time_us = wallNow();
        const was_empty = e.events.len == 0;
        e.events.pushBack(gpa, v) catch return;
        if (was_empty) {
            const n = if (e.role == .host) e.hc.notify else e.cc.notify;
            const ctx = if (e.role == .host) e.hc.notify_ctx else e.cc.notify_ctx;
            if (n) |f| f(ctx);
        }
    }

    /// Re-reads the list from the state directory (lock held), so changes other processes
    /// made (`telecons pair` without this host, `devices rm`, `devices allow`) apply here,
    /// and `saveAllow` writes them back instead of the list this endpoint started with.
    fn reloadAllow(e: *Endpoint) void {
        const st = if (e.state) |*s| s else return;
        const fresh = st.loadList(if (e.role == .host) .clients else .hosts) catch return;
        e.allow.deinit();
        e.allow = fresh;
    }

    fn saveAllow(e: *Endpoint) void {
        if (e.state) |*st| st.saveList(if (e.role == .host) .clients else .hosts, &e.allow) catch {};
    }

    fn activeSession(e: *const Endpoint) bool {
        return e.activeSessions() > 0;
    }

    fn activeSessions(e: *const Endpoint) u32 {
        var n: u32 = 0;
        for (e.sessions.items) |s| if (!s.ended()) {
            n += 1;
        };
        return n;
    }

    /// A host that takes more than one client at once.
    fn multiUser(e: *const Endpoint) bool {
        return e.role == .host and e.hc.max_clients > 1;
    }

    /// The host can't take another client now.
    fn full(e: *const Endpoint) bool {
        const admitting = if (options.iroh) e.net.admitting else 0;
        return e.activeSessions() + admitting >= @max(e.hc.max_clients, 1);
    }
};

/// iroh state of an endpoint (empty without the shim).
const Net = if (options.iroh) struct {
    ep: ?iroh.Endpoint = null,
    accept: ?Io.Future(void) = null,
    stopping: std.atomic.Value(bool) = .init(false),
    window: ?ex.Window = null,
    /// Changes whenever a window opens or closes, so an exchange that started on one window
    /// never touches the next.
    window_gen: u64 = 0,
    paired_in_window: u32 = 0,
    /// A multi-user host's current stream (max_clients > 1).
    run: ?*MultiRun = null,
    /// Connections being paired or admitted, each on its own task.
    tasks: ?*pair_cmd.ConnTasks = null,
    /// Admitted connections whose session is being set up (they count toward `max_clients`).
    admitting: u32 = 0,
} else struct {};

fn hostOf(h: ?*c.telecons_host) ?*Endpoint {
    const e: *Endpoint = @ptrCast(@alignCast(h orelse return null));
    return if (e.magic == magic and e.role == .host) e else null;
}

fn clientOf(h: ?*c.telecons_client) ?*Endpoint {
    const e: *Endpoint = @ptrCast(@alignCast(h orelse return null));
    return if (e.magic == magic and e.role == .client) e else null;
}

/// The environment variables `pairing.defaultStateDir` reads.
fn envMap() !std.process.Environ.Map {
    var m = std.process.Environ.Map.init(gpa);
    errdefer m.deinit();
    inline for (.{ "TELECONS_STATE_DIR", "APPDATA", "HOME", "XDG_CONFIG_HOME" }) |k| {
        if (std.c.getenv(k)) |v| try m.put(k, std.mem.span(v));
    }
    return m;
}

fn dupZ(s: [*c]const u8) !?[:0]u8 {
    return if (span(s)) |t| try gpa.dupeSentinel(u8, t, 0) else null;
}

fn createEndpoint(role: Role, state_dir: [*c]const u8, name: [*c]const u8, relay_url: [*c]const u8, relay_ca: [*c]const u8, bind_addr: [*c]const u8) !*Endpoint {
    var state: ?pairing.State = null;
    errdefer if (state) |*st| st.close();
    var ident: keystore.Identity = undefined;
    const dir = span(state_dir);
    if (dir != null and dir.?.len == 0) {
        var secret: [32]u8 = undefined;
        io().random(&secret);
        ident = .{ .secret = secret, .id = pair.id.publicFromSecret(&secret) };
    } else {
        var env = try envMap();
        defer env.deinit();
        const owned = if (dir == null) try pairing.defaultStateDir(gpa, &env) else null;
        defer if (owned) |o| gpa.free(o);
        state = pairing.State.open(gpa, io(), owned orelse dir.?) catch return error.StateDir;
        ident = state.?.identity() catch return error.StateDir;
    }
    var allow = if (state) |*st| (st.loadList(if (role == .host) .clients else .hosts) catch return error.StateDir) else pair.Allowlist.init(gpa);
    errdefer allow.deinit();
    var hb: [256]u8 = undefined;
    const nm = span(name) orelse hostName(&hb, if (role == .host) "telecons host" else "telecons client");
    const e = try gpa.create(Endpoint);
    errdefer gpa.destroy(e);
    e.* = .{
        .role = role,
        .identity = ident,
        .state = state,
        .allow = allow,
        .name = try gpa.dupe(u8, nm),
        .flags = 0,
        .clip_mode = 0,
        .relay_mode = 0,
    };
    if (dir) |d| if (d.len > 0) {
        e.state_path = try gpa.dupe(u8, d);
    };
    e.relay_url = try dupZ(relay_url);
    e.relay_ca = try dupZ(relay_ca);
    e.bind_addr = try dupZ(bind_addr);
    return e;
}

fn hostName(buf: *[256]u8, fallback: []const u8) []const u8 {
    if (builtin.target.os.tag == .windows) {
        if (std.c.getenv("COMPUTERNAME")) |n| return std.mem.span(n);
    } else if (builtin.target.os.tag != .wasi) {
        if (std.posix.gethostname(buf[0..std.posix.HOST_NAME_MAX])) |n| return n else |_| {}
    }
    return fallback;
}

fn createError(e: anyerror) Status {
    return switch (e) {
        error.OutOfMemory => fail(c.TELECONS_ERR_NO_MEMORY, "out of memory", .{}),
        error.StateDir, error.NoStateDir => fail(c.TELECONS_ERR_IO, "cannot open the state directory", .{}),
        else => fail(c.TELECONS_ERR_INTERNAL, "{s}", .{@errorName(e)}),
    };
}

fn checkCommon(backend: u32, clip: u32, relay: u32, relay_url: [*c]const u8) Status {
    if (backend == c.TELECONS_BACKEND_SYSTEM and !system.available) return fail(c.TELECONS_ERR_UNSUPPORTED, "this build has no system backend (TELECONS_FEATURE_SYSTEM_BACKEND)", .{});
    if (backend != c.TELECONS_BACKEND_SYNTHETIC and backend != c.TELECONS_BACKEND_SYSTEM and backend != c.TELECONS_BACKEND_APP) return invalid("unknown backend");
    if (clip > c.TELECONS_CLIPBOARD_APP) return invalid("unknown clipboard mode");
    if (relay > c.TELECONS_RELAY_CUSTOM) return invalid("unknown relay mode");
    if (relay == c.TELECONS_RELAY_CUSTOM and relay_url == null) return invalid("TELECONS_RELAY_CUSTOM needs relay_url");
    return ok;
}

pub export fn telecons_host_create(config: ?*const c.telecons_host_config, out: ?*?*c.telecons_host) Status {
    const o = out orelse return invalid("out is NULL");
    o.* = null;
    // 1.0's layout ends at notify_ctx; `window` came after.
    const cfg = readInMin(c.telecons_host_config, config, @offsetOf(c.telecons_host_config, "window")) orelse return invalid("config is NULL or struct_size is too small");
    const st = checkCommon(cfg.backend, cfg.clipboard, cfg.relay_mode, cfg.relay_url);
    if (st != ok) return st;
    if (cfg.backend == c.TELECONS_BACKEND_APP and cfg.on_encode == null) return invalid("TELECONS_BACKEND_APP needs on_encode");
    const app_codecs: u8 = if (cfg.encode_codecs != 0) @truncate(cfg.encode_codecs & 0x0f) else c.TELECONS_CODECS_H264 | c.TELECONS_CODECS_HEVC;
    if (cfg.backend == c.TELECONS_BACKEND_APP and app_codecs == 0) return invalid("encode_codecs names no codec");
    if (cfg.window != 0) {
        if (cfg.backend != c.TELECONS_BACKEND_SYSTEM) return fail(c.TELECONS_ERR_UNSUPPORTED, "only the system backend shares windows", .{});
        if (system.windowSupport(cfg.window)) |why| return fail(c.TELECONS_ERR_UNSUPPORTED, "{s}", .{why});
    }
    if (cfg.max_clients > core.multi.max_members) return invalid("max_clients is more than 32");
    if (cfg.max_clients > 1 and !options.iroh) return fail(c.TELECONS_ERR_UNSUPPORTED, "multi-user hosts need iroh (TELECONS_FEATURE_MULTI_USER)", .{});
    if (cfg.codec != 0 and (cfg.codec > 255 or !api.CodecSet.has(.{ .h264 = true, .hevc = true, .av1 = true, .passthrough = true }, @fromBackingInt(@intCast(@as(u8, @intCast(cfg.codec)))))))
        return invalid("unknown codec");
    if (cfg.flags & c.TELECONS_HOST_REQUIRE_PAIRED != 0 and cfg.flags & c.TELECONS_HOST_INSECURE_NO_PAIRING != 0)
        return invalid("TELECONS_HOST_REQUIRE_PAIRED and TELECONS_HOST_INSECURE_NO_PAIRING contradict each other");
    const e = createEndpoint(.host, cfg.state_dir, cfg.name, cfg.relay_url, cfg.relay_ca_pem, cfg.bind_addr) catch |err| return createError(err);
    e.hc = cfg;
    // Strings are copied; don't keep the caller's pointers.
    e.hc.state_dir = null;
    e.hc.name = null;
    e.hc.relay_url = null;
    e.hc.relay_ca_pem = null;
    e.hc.bind_addr = null;
    e.flags = cfg.flags;
    e.clip_mode = cfg.clipboard;
    e.relay_mode = cfg.relay_mode;
    if (cfg.backend == c.TELECONS_BACKEND_APP) {
        const a = gpa.create(AppSource) catch {
            destroyEndpoint(e);
            return fail(c.TELECONS_ERR_NO_MEMORY, "out of memory", .{});
        };
        a.* = .{
            .encode_cb = cfg.on_encode.?,
            .encode_ctx = cfg.encode_ctx,
            .release_cb = cfg.release_image,
            .codecs = @bitCast(app_codecs),
            .default_size = if (cfg.width != 0 and cfg.height != 0) .{ cfg.width, cfg.height } else .{ 1280, 720 },
        };
        e.app_src = a;
    }
    o.* = @ptrCast(e);
    return ok;
}

pub export fn telecons_host_submit_frame(host: ?*c.telecons_host, image: ?*const c.telecons_app_image) Status {
    const e = hostOf(host) orelse return invalid("not a host");
    const a = e.app_src orelse return fail(c.TELECONS_ERR_STATE, "not a TELECONS_BACKEND_APP host", .{});
    const v = readIn(c.telecons_app_image, image) orelse return invalid("image is NULL or struct_size is too small");
    if (v.width == 0 or v.height == 0 or v.width > 16384 or v.height > 16384) return invalid("the image's size is 0 or over 16384");
    a.submit(v.image, v.width, v.height);
    return ok;
}

pub export fn telecons_host_submit_audio(host: ?*c.telecons_host, pcm: ?[*]const f32, frames: usize) Status {
    const e = hostOf(host) orelse return invalid("not a host");
    const a = e.app_src orelse return fail(c.TELECONS_ERR_STATE, "not a TELECONS_BACKEND_APP host", .{});
    if (frames == 0) return ok;
    const p = pcm orelse return invalid("pcm is NULL");
    if (e.hc.flags & c.TELECONS_HOST_NO_AUDIO != 0) return ok;
    a.submitAudio(p[0 .. frames * 2]);
    return ok;
}

pub export fn telecons_client_create(config: ?*const c.telecons_client_config, out: ?*?*c.telecons_client) Status {
    const o = out orelse return invalid("out is NULL");
    o.* = null;
    // 1.0's layout ends at frame_ctx; `on_video` came after.
    const cfg = readInMin(c.telecons_client_config, config, @offsetOf(c.telecons_client_config, "on_video")) orelse return invalid("config is NULL or struct_size is too small");
    const st = checkCommon(cfg.backend, cfg.clipboard, cfg.relay_mode, cfg.relay_url);
    if (st != ok) return st;
    if (cfg.backend == c.TELECONS_BACKEND_APP and cfg.on_video == null) return invalid("TELECONS_BACKEND_APP needs on_video");
    if (cfg.flags & c.TELECONS_CLIENT_REQUIRE_PAIRED != 0 and cfg.flags & c.TELECONS_CLIENT_INSECURE_NO_PAIRING != 0)
        return invalid("TELECONS_CLIENT_REQUIRE_PAIRED and TELECONS_CLIENT_INSECURE_NO_PAIRING contradict each other");
    const e = createEndpoint(.client, cfg.state_dir, cfg.name, cfg.relay_url, cfg.relay_ca_pem, cfg.bind_addr) catch |err| return createError(err);
    e.cc = cfg;
    e.cc.state_dir = null;
    e.cc.name = null;
    e.cc.relay_url = null;
    e.cc.relay_ca_pem = null;
    e.cc.bind_addr = null;
    e.flags = cfg.flags;
    e.clip_mode = cfg.clipboard;
    e.relay_mode = cfg.relay_mode;
    o.* = @ptrCast(e);
    return ok;
}

fn destroyEndpoint(e: *Endpoint) void {
    // Stop accepting first, so no session starts while the others close.
    if (options.iroh) {
        e.net.stopping.store(true, .release);
        if (e.net.accept) |*f| f.await(io());
        if (e.net.tasks) |t| {
            t.wait();
            gpa.destroy(t);
            e.net.tasks = null;
        }
    }
    // Each session is closed (a bye to the peer) and its threads joined.
    while (true) {
        e.lock();
        const last: ?*Session = if (e.sessions.items.len > 0) e.sessions.items[e.sessions.items.len - 1] else null;
        e.unlock();
        const l = last orelse break;
        if (l.run != null) releaseMember(l) else releaseSession(l);
    }
    if (options.iroh) if (e.net.ep) |ep| ep.deinit();
    e.sessions.deinit(gpa);
    e.events.deinit(gpa);
    e.allow.deinit();
    if (e.app_src) |a| a.deinit();
    if (e.state) |*st| st.close();
    gpa.free(e.name);
    if (e.state_path) |sp| gpa.free(sp);
    inline for (.{ "relay_url", "relay_ca", "bind_addr" }) |f| if (@field(e, f)) |s| gpa.free(s);
    e.magic = 0;
    gpa.destroy(e);
}

pub export fn telecons_host_destroy(h: ?*c.telecons_host) void {
    if (hostOf(h)) |e| destroyEndpoint(e);
}

pub export fn telecons_client_destroy(h: ?*c.telecons_client) void {
    if (clientOf(h)) |e| destroyEndpoint(e);
}

fn idOut(e: *Endpoint, buf: ?[*]u8, cap: usize, len: ?*usize) Status {
    const hex = pair.id.toHex(&e.identity.id);
    return outStr(&hex, buf, cap, len);
}

pub export fn telecons_host_id(h: ?*c.telecons_host, buf: ?[*]u8, cap: usize, len: ?*usize) Status {
    return idOut(hostOf(h) orelse return invalid("not a host"), buf, cap, len);
}

pub export fn telecons_client_id(h: ?*c.telecons_client, buf: ?[*]u8, cap: usize, len: ?*usize) Status {
    return idOut(clientOf(h) orelse return invalid("not a client"), buf, cap, len);
}

fn pollEvent(e: *Endpoint, ev: ?*c.telecons_event, timeout_ms: u32) i32 {
    const out = ev orelse return invalid("event is NULL");
    if (out.struct_size < 8) return invalid("event.struct_size is too small");
    const deadline = wallNow() + @as(Micros, timeout_ms) * 1000;
    while (true) {
        e.lock();
        const got = e.events.popFront();
        e.unlock();
        if (got) |g| {
            _ = writeOut(c.telecons_event, out, g);
            return 1;
        }
        if (wallNow() >= deadline) return 0;
        // macOS: a caller on the main thread is the one that runs AppKit there, so
        // waiting here handles the client window's events and lets its run loop commit.
        system.pumpMain();
        io().sleep(.fromMilliseconds(1), .awake) catch {};
    }
}

pub export fn telecons_host_poll_event(h: ?*c.telecons_host, ev: ?*c.telecons_event, timeout_ms: u32) i32 {
    return pollEvent(hostOf(h) orelse return invalid("not a host"), ev, timeout_ms);
}

pub export fn telecons_client_poll_event(h: ?*c.telecons_client, ev: ?*c.telecons_event, timeout_ms: u32) i32 {
    return pollEvent(clientOf(h) orelse return invalid("not a client"), ev, timeout_ms);
}

pub export fn telecons_host_give_input(h: ?*c.telecons_host, p: ?*c.telecons_session) Status {
    const e = hostOf(h) orelse return invalid("not a host");
    if (!options.iroh) return fail(c.TELECONS_ERR_UNSUPPORTED, "multi-user sessions need iroh (TELECONS_FEATURE_MULTI_USER)", .{});
    e.lock();
    defer e.unlock();
    const r = e.net.run orelse return fail(c.TELECONS_ERR_STATE, "no multi-user session is streaming (max_clients > 1)", .{});
    var to: u16 = core.multi.host_id;
    if (p != null) {
        const s = sessionOf(p) orelse return invalid("not a session");
        if (s.run != r or s.released) return invalid("not a member of this host's current session");
        to = s.app.member.id;
    }
    return switch (r.app.m.hostGive(to)) {
        .ok => ok,
        .wrong_policy => fail(c.TELECONS_ERR_STATE, "the input policy has no owner", .{}),
        else => fail(c.TELECONS_ERR_STATE, "that member may not take input, or has left", .{}),
    };
}

pub export fn telecons_host_displays(h: ?*c.telecons_host, out: ?[*]c.telecons_display_info, cap: usize, count: ?*usize) Status {
    const e = hostOf(h) orelse return invalid("not a host");
    if (count) |n| n.* = 0;
    if (cap > 0 and out == null) return invalid("out is NULL");
    var list: [core.display.DisplayList.max_displays]api.DisplayInfo = undefined;
    const n = hostDisplays(e, &list) catch |err| return switch (err) {
        error.Unsupported => fail(c.TELECONS_ERR_UNSUPPORTED, "no display list until a session streams (this build has no system backend, or on Linux the portal has not picked the monitors yet)", .{}),
        error.OutOfMemory => fail(c.TELECONS_ERR_NO_MEMORY, "out of memory", .{}),
        else => fail(c.TELECONS_ERR_BACKEND, "listing displays failed", .{}),
    };
    if (count) |p| p.* = n;
    for (list[0..@min(n, cap)], 0..) |d, i| {
        var o = std.mem.zeroes(c.telecons_display_info);
        o.index = d.id;
        o.width = d.width;
        o.height = d.height;
        o.refresh_mhz = d.refresh_mhz;
        o.primary = @intFromBool(d.primary);
        fixedStr(&o.name, d.name());
        out.?[i] = o;
    }
    return ok;
}

pub export fn telecons_host_windows(h: ?*c.telecons_host, out: ?[*]c.telecons_window_info, cap: usize, count: ?*usize) Status {
    const e = hostOf(h) orelse return invalid("not a host");
    if (count) |n| n.* = 0;
    if (cap > 0 and out == null) return invalid("out is NULL");
    if (e.hc.backend != c.TELECONS_BACKEND_SYSTEM) return fail(c.TELECONS_ERR_UNSUPPORTED, "the synthetic backend has no windows", .{});
    var list: [max_windows]api.WindowInfo = undefined;
    const n = system.hostWindows(&list) catch |err| return switch (err) {
        error.Unsupported => fail(c.TELECONS_ERR_UNSUPPORTED, "no window list on this OS (Linux: the user picks in the portal's dialog, TELECONS_WINDOW_PICK), or Screen Recording is not allowed (macOS)", .{}),
        error.OutOfMemory => fail(c.TELECONS_ERR_NO_MEMORY, "out of memory", .{}),
        else => fail(c.TELECONS_ERR_BACKEND, "listing windows failed", .{}),
    };
    if (count) |p| p.* = n;
    for (list[0..@min(n, cap)], 0..) |w, i| {
        var o = std.mem.zeroes(c.telecons_window_info);
        o.id = w.id;
        o.pid = w.pid;
        o.x = w.x;
        o.y = w.y;
        o.width = w.width;
        o.height = w.height;
        o.on_screen = @intFromBool(w.on_screen);
        fixedStr(&o.app, w.app());
        fixedStr(&o.title, w.title());
        out.?[i] = o;
    }
    return ok;
}

/// The most windows `telecons_host_windows` reports.
const max_windows = 256;

/// The host's displays: the list a streaming session last got from its capture (it
/// polls about once a second), or with none streaming, the OS's list (system backend;
/// Windows and macOS list without opening a bundle, Linux only once a session's portal
/// dialog has picked the monitors) or a fresh synthetic backend's.
fn hostDisplays(e: *Endpoint, out: []api.DisplayInfo) !usize {
    {
        e.lock();
        defer e.unlock();
        for (e.sessions.items) |s| switch (s.app) {
            .host => |*a| if (!s.ended() and a.s.n_displays > 0) {
                const n = @min(out.len, a.s.n_displays);
                @memcpy(out[0..n], a.s.displays[0..n]);
                return n;
            },
            else => {},
        };
    }
    if (e.hc.backend == c.TELECONS_BACKEND_SYSTEM) return system.hostDisplays(out) catch |err| switch (err) {
        error.Backend => error.BackendFailed,
        else => |x| x,
    };
    const sh = try synthetic.openHost(gpa, .{
        .clock = api.clockFn(wallNow),
        .width = if (e.hc.width != 0) e.hc.width else 640,
        .height = if (e.hc.height != 0) e.hc.height else 360,
        .audio = false,
    });
    var be = sh.backend();
    defer be.deinit();
    return be.capture.displays(out);
}

// ---------------------------------------------------------------------------
// Sessions

const SideClock = struct {
    net: *simnet.Net,
    side: simnet.Side,

    fn now(p: ?*anyopaque) Micros {
        const sc: *SideClock = @ptrCast(@alignCast(p.?));
        return sc.net.localTime(sc.side);
    }

    fn clock(sc: *SideClock) api.Clock {
        return .{ .ptr = sc, .nowFn = now };
    }
};

/// Client input to the host app's event queue (TELECONS_HOST_APP_INPUT), in place of the
/// backend's injector.
const AppInjector = struct {
    /// A single client's session, or (null) the member of `run` whose action it is.
    s: ?*Session = null,
    run: ?*MultiRun = null,
    clock: api.Clock,
    ep: *Endpoint,

    pub fn inject(self: *AppInjector, a: core.input.Action) api.Error!void {
        // A member's input names the member's session; releases after a handoff come
        // from the host's user (no session).
        const target: ?*Session = self.s orelse if (self.run) |r| r.memberById(r.app.injecting_from) else null;
        var in = std.mem.zeroes(c.telecons_input);
        const now = self.clock.now();
        in.time_us = now;
        switch (a) {
            .key => |k| {
                in.kind = c.TELECONS_INPUT_KEY;
                in.code = k.code;
                in.down = @intFromBool(k.down);
                in.time_us = k.time;
            },
            .button => |b| {
                in.kind = c.TELECONS_INPUT_BUTTON;
                in.code = b.code;
                in.down = @intFromBool(b.down);
                in.time_us = b.time;
            },
            .scroll => |sc| {
                in.kind = c.TELECONS_INPUT_SCROLL;
                in.x = sc.dx;
                in.y = sc.dy;
                in.time_us = sc.time;
            },
            .motion => |m| {
                in.kind = c.TELECONS_INPUT_MOVE_REL;
                in.x = m.dx;
                in.y = m.dy;
            },
            .abs => |m| {
                in.kind = c.TELECONS_INPUT_MOVE_ABS;
                in.x = m.x;
                in.y = m.y;
            },
            .pad => |p| {
                in.kind = c.TELECONS_INPUT_GAMEPAD;
                in.code = p.index;
                in.down = @intFromBool(p.connected);
                in.pad_buttons = p.state.buttons;
                in.pad_lx = p.state.lx;
                in.pad_ly = p.state.ly;
                in.pad_rx = p.state.rx;
                in.pad_ry = p.state.ry;
                in.pad_lt = p.state.lt;
                in.pad_rt = p.state.rt;
            },
        }
        var ev = std.mem.zeroes(c.telecons_event);
        ev.type = c.TELECONS_EVENT_INPUT;
        ev.session = @ptrCast(target);
        ev.time_us = now;
        ev.input = in;
        self.ep.push(ev);
    }
};

/// The backend's presenter, then the app's frame callback.
const FramePresenter = struct {
    inner: api.Presenter,
    cb: *const fn (?*anyopaque, [*c]const c.telecons_frame) callconv(.c) void,
    ctx: ?*anyopaque,
    format: c.telecons_video_format = std.mem.zeroes(c.telecons_video_format),

    pub fn configure(self: *FramePresenter, cfg: api.PresenterConfig) api.Error!void {
        self.format.chroma = @backingInt(cfg.format.chroma);
        self.format.bit_depth = cfg.format.bit_depth;
        self.format.color = @backingInt(cfg.format.color);
        return self.inner.configure(cfg);
    }

    pub fn present(self: *FramePresenter, f: *const api.DecodedFrame, o: ?*const api.Overlay) api.Error!api.Presented {
        const r = try self.inner.present(f, o);
        var fr = std.mem.zeroes(c.telecons_frame);
        fr.struct_size = @sizeOf(c.telecons_frame);
        fr.frame_id = f.frame_id;
        fr.width = f.image.width;
        fr.height = f.image.height;
        fr.format = self.format;
        if (f.image.cpu) |cpu| if (f.image.format == .bgra8) {
            fr.pixels = cpu.data.ptr;
            fr.stride = cpu.stride;
        };
        fr.gpu_texture = f.image.gpu;
        fr.presented_us = r.presented_us;
        self.cb(self.ctx, &fr);
        return r;
    }

    pub fn deinit(self: *FramePresenter) void {
        self.inner.deinit();
    }

    /// The same, for an inner presenter with a tile layer: tile updates go to it.
    const Tiled = opaque {
        fn of(t: *Tiled) *FramePresenter {
            return @ptrCast(@alignCast(t));
        }
        pub fn configure(t: *Tiled, cfg: api.PresenterConfig) api.Error!void {
            return of(t).configure(cfg);
        }
        pub fn present(t: *Tiled, f: *const api.DecodedFrame, o: ?*const api.Overlay) api.Error!api.Presented {
            return of(t).present(f, o);
        }
        pub fn tiles(t: *Tiled, u: *const api.TileUpdate) api.Error!void {
            return of(t).inner.tiles(u);
        }
        pub fn deinit(t: *Tiled) void {
            of(t).deinit();
        }
    };
};

const Transport = union(enum) {
    loopback: *Loopback,
    iroh: if (options.iroh) *NetLink else void,
};

/// An iroh session's connection: an `IrohLink` that outlives a dropped connection. The
/// client redials (admission again on each new connection, the link's gate); the host's
/// accept loop admits the client's new connection and hands it to the session's link
/// (`offered`), found by the client's endpoint id.
const NetLink = if (options.iroh) struct {
    link: iroh_pipe.IrohLink = undefined,
    ep: *Endpoint,
    /// The far end's endpoint id: the client on a host, the host on a client.
    peer: pair.Id,
    /// client: the address it dials again.
    addr: ?[:0]u8 = null,

    /// Starts on `conn` (admitted already); owns it from here, also on failure.
    fn create(e: *Endpoint, conn: iroh.Conn, peer: pair.Id, addr: ?[]const u8) !*NetLink {
        const n = gpa.create(NetLink) catch |err| {
            conn.deinit(0);
            return err;
        };
        n.* = .{ .ep = e, .peer = peer };
        if (addr) |a| n.addr = gpa.dupeSentinel(u8, a, 0) catch |err| {
            gpa.destroy(n);
            conn.deinit(0);
            return err;
        };
        const dial = e.role == .client;
        n.link.startWith(io(), e.net.ep.?, .{
            .role = if (dial) .dial else .offered,
            .ticket = n.addr orelse "",
            .alpn = pair_cmd.alpn,
            .gate = if (dial) .{ .ctx = n, .check = clientGate } else null,
            .refuse_code = pair_cmd.close_not_paired,
        }, conn) catch |err| {
            if (n.addr) |a| gpa.free(a);
            gpa.destroy(n);
            return err;
        };
        return n;
    }

    fn destroy(n: *NetLink) void {
        n.link.deinit();
        if (n.addr) |a| gpa.free(a);
        gpa.destroy(n);
    }

    /// client: each new connection goes to the same host and through admission, as
    /// `telecons_client_connect`'s first one did.
    fn clientGate(ctx: *anyopaque, conn: iroh.Conn, _: *u32) iroh_pipe.IrohLink.Verdict {
        const n: *NetLink = @ptrCast(@alignCast(ctx));
        const rid = pair_cmd.remoteId(conn) catch return .retry;
        if (!std.mem.eql(u8, &rid, &n.peer)) return .refuse;
        var s: pair_cmd.IrohStream = .{ .s = conn.openBi(5_000) catch return .retry };
        defer s.close();
        const refused = pairing.requestAdmission(s.stream()) catch return .retry;
        return if (refused == null) .admit else .refuse;
    }
} else struct {};

/// TELECONS_BACKEND_APP: the decoder hands each access unit to the app's `on_video`,
/// which decodes and shows it; the presenter only reports the time.
const AppVideo = struct {
    cb: *const fn (?*anyopaque, [*c]const c.telecons_access_unit) callconv(.c) i32,
    ctx: ?*anyopaque,
    clock: api.Clock,
    width: u32 = 0,
    height: u32 = 0,
    format: c.telecons_video_format = std.mem.zeroes(c.telecons_video_format),

    const Dec = opaque {
        fn of(d: *Dec) *AppVideo {
            return @ptrCast(@alignCast(d));
        }
        pub fn caps(_: *Dec) api.DecoderCaps {
            // What the app can decode is its business: it narrows this with `codecs`.
            return .{ .codecs = .{ .h264 = true, .hevc = true, .av1 = true, .passthrough = true }, .gpu_output = true, .cpu_output = true };
        }
        pub fn configure(d: *Dec, cfg: api.DecoderConfig) api.Error!void {
            const v = of(d);
            v.width = cfg.width;
            v.height = cfg.height;
            v.format = .{
                .codec = codecId(cfg.codec),
                .chroma = @backingInt(cfg.format.chroma),
                .bit_depth = cfg.format.bit_depth,
                .color = @backingInt(cfg.format.color),
            };
        }
        pub fn decode(d: *Dec, au: *const api.AccessUnit) api.Error!?api.DecodedFrame {
            const v = of(d);
            var a = std.mem.zeroes(c.telecons_access_unit);
            a.struct_size = @sizeOf(c.telecons_access_unit);
            a.frame_id = au.frame_id;
            a.codec = codecId(au.codec);
            a.keyframe = @intFromBool(au.keyframe);
            a.data = au.data.ptr;
            a.len = au.data.len;
            a.width = v.width;
            a.height = v.height;
            a.format = v.format;
            a.format.codec = a.codec;
            a.capture_us = au.capture_us;
            a.received_us = au.received_us;
            const r = v.cb(v.ctx, &a);
            if (r < 0) return error.CodecFailed;
            if (r == c.TELECONS_VIDEO_SKIPPED) return null;
            return .{ .frame_id = au.frame_id, .image = .{ .width = v.width, .height = v.height }, .decoded_us = v.clock.now() };
        }
        pub fn release(_: *Dec, _: *const api.DecodedFrame) void {}
        pub fn deinit(_: *Dec) void {}
    };

    const Pres = opaque {
        fn of(p: *Pres) *AppVideo {
            return @ptrCast(@alignCast(p));
        }
        pub fn configure(_: *Pres, _: api.PresenterConfig) api.Error!void {}
        /// The app showed it inside `on_video`.
        pub fn present(p: *Pres, _: *const api.DecodedFrame, _: ?*const api.Overlay) api.Error!api.Presented {
            return .{ .presented_us = of(p).clock.now() };
        }
        pub fn deinit(_: *Pres) void {}
    };

    fn codecId(k: api.Codec) u32 {
        return switch (k) {
            .h264 => c.TELECONS_CODEC_H264,
            .hevc => c.TELECONS_CODEC_HEVC,
            .av1 => c.TELECONS_CODEC_AV1,
            .passthrough => c.TELECONS_CODEC_PASSTHROUGH,
            _ => @backingInt(k),
        };
    }
};

/// TELECONS_BACKEND_APP on a host: the app hands its pictures in (telecons_host_submit_frame)
/// and encodes the one the library picks in `on_encode`; it hands its audio in
/// (telecons_host_submit_audio). One per host, kept across sessions, so a client that joins
/// a still screen starts from the last picture. The capture, encoder and audio source of
/// every session (or multi-user run) are views of it; one runs at a time.
const AppSource = struct {
    mu: Io.Mutex = .init,
    cond: Io.Condition = .init,
    encode_cb: *const fn (?*anyopaque, [*c]const c.telecons_encode_request, [*c]c.telecons_encoded) callconv(.c) i32,
    encode_ctx: ?*anyopaque,
    release_cb: ?*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void,
    codecs: api.CodecSet,
    /// The clock pictures are stamped on: the running session's.
    clock: api.Clock = api.clockFn(wallNow),
    /// The newest picture, not taken yet.
    pending: ?Pic = null,
    /// The picture the capture took last: kept for repeats and for the next session.
    last: ?Pic = null,
    seq: u64 = 0,
    /// The size the stream starts at before the first picture.
    default_size: [2]u32,
    /// `Capture.start`'s size hint (the rate ladder's rung), 0: the pictures' own.
    want: [2]u32 = .{ 0, 0 },
    capturing: bool = false,

    // Encoder state (encode thread only).
    enc: api.EncoderConfig = .{ .codec = .h264, .width = 0, .height = 0, .bitrate_bps = 0 },
    enc_changed: bool = true,
    enc_failed: bool = false,
    slice: [1][]const u8 = undefined,

    // Audio: a ring the app writes and the audio thread reads.
    audio_on: std.atomic.Value(bool) = .init(false),
    ring: [ring_cap * 2]f32 = undefined,
    written: u64 = 0, // frames, under `mu`
    read_at: u64 = 0,

    const ring_cap = 16384; // frames, about 340 ms

    const Pic = struct {
        image: ?*anyopaque,
        width: u32,
        height: u32,
        at: Micros,
        seq: u64,
    };

    fn lock(a: *AppSource) void {
        a.mu.lockUncancelable(io());
    }
    fn unlock(a: *AppSource) void {
        a.mu.unlock(io());
    }

    fn drop(a: *AppSource, p: Pic) void {
        if (a.release_cb) |r| r(a.encode_ctx, p.image);
    }

    fn deinit(a: *AppSource) void {
        if (a.pending) |p| a.drop(p);
        if (a.last) |p| a.drop(p);
        gpa.destroy(a);
    }

    fn submit(a: *AppSource, image: ?*anyopaque, w: u32, h: u32) void {
        a.lock();
        const old = a.pending;
        a.seq += 1;
        a.pending = .{ .image = image, .width = w, .height = h, .at = a.clock.now(), .seq = a.seq };
        a.cond.broadcast(io());
        a.unlock();
        if (old) |p| a.drop(p);
    }

    fn submitAudio(a: *AppSource, pcm: []const f32) void {
        if (!a.audio_on.load(.acquire)) return;
        const frames = pcm.len / 2;
        a.lock();
        defer a.unlock();
        // Only the newest ring_cap frames fit; older ones the reader has not taken go.
        const skip = frames -| ring_cap;
        var i: usize = skip;
        while (i < frames) : (i += 1) {
            const at: usize = @intCast((a.written + i - skip) % ring_cap);
            a.ring[at * 2] = pcm[i * 2];
            a.ring[at * 2 + 1] = pcm[i * 2 + 1];
        }
        a.written += frames - skip;
        if (a.written - a.read_at > ring_cap) a.read_at = a.written - ring_cap;
        a.cond.broadcast(io());
    }

    /// What the picture is sent at: its own size, or the ladder's rung (turned to match a
    /// rotated picture).
    fn sizeOf(a: *const AppSource, p: Pic) [2]u32 {
        if (a.want[0] == 0 or a.want[1] == 0) return .{ p.width, p.height };
        if ((p.width > p.height) != (a.want[0] > a.want[1])) return .{ a.want[1], a.want[0] };
        return a.want;
    }

    fn frameOf(a: *const AppSource, p: Pic, repeat: bool) api.CapturedFrame {
        const sz = a.sizeOf(p);
        return .{
            .image = .{ .width = sz[0], .height = sz[1], .gpu = p.image },
            .seq = p.seq,
            .capture_start_us = p.at,
            .captured_us = p.at,
            .repeat = repeat,
        };
    }

    // ---- Capture (the capture thread) ----

    pub fn start(a: *AppSource, cfg: api.CaptureConfig) api.Error!api.Size {
        if (cfg.window != 0) return error.Unsupported;
        a.lock();
        defer a.unlock();
        a.want = .{ cfg.width, cfg.height };
        a.capturing = true;
        // A new session (or a restart) starts from the last picture.
        if (a.pending == null) if (a.last) |p| {
            a.pending = p;
            a.last = null;
        };
        const p = a.pending orelse a.last;
        const sz = if (p) |q| a.sizeOf(q) else if (a.want[0] != 0 and a.want[1] != 0) a.want else a.default_size;
        return .{ .width = sz[0], .height = sz[1] };
    }

    pub fn acquire(a: *AppSource, timeout_us: Micros) api.Error!?api.CapturedFrame {
        a.lock();
        if (a.pending == null and timeout_us > 0) {
            a.cond.waitTimeout(io(), &a.mu, .{ .duration = .{ .raw = .fromMicroseconds(timeout_us), .clock = .awake } }) catch {};
        }
        const p = a.pending orelse {
            a.unlock();
            return null;
        };
        a.pending = null;
        const old = a.last;
        a.last = p;
        const f = a.frameOf(p, false);
        a.unlock();
        // Nothing is out (the rule: release before the next acquire), so the old one can go.
        if (old) |o| a.drop(o);
        return f;
    }

    pub fn repeatLast(a: *AppSource) api.Error!?api.CapturedFrame {
        a.lock();
        defer a.unlock();
        const p = a.last orelse return null;
        return a.frameOf(p, true);
    }

    pub fn release(_: *AppSource, _: *const api.CapturedFrame) void {}

    pub fn stop(a: *AppSource) void {
        a.lock();
        a.capturing = false;
        a.unlock();
    }

    // ---- Encoder (the encode thread) ----

    pub fn caps(a: *AppSource) api.EncoderCaps {
        return .{ .codecs = a.codecs, .gpu_input = true };
    }

    pub fn configure(a: *AppSource, cfg: api.EncoderConfig) api.Error!void {
        if (!a.codecs.has(cfg.codec)) return error.Unsupported;
        if (cfg.codec != a.enc.codec or cfg.width != a.enc.width or cfg.height != a.enc.height or cfg.fps != a.enc.fps) a.enc_changed = true;
        a.enc = cfg;
    }

    pub fn encode(a: *AppSource, f: *const api.CapturedFrame, p: api.EncodeParams) api.Error!?api.EncodedFrame {
        if (p.bitrate_bps != 0) a.enc.bitrate_bps = p.bitrate_bps;
        const pic = a.pictureSize(f);
        var rq = std.mem.zeroes(c.telecons_encode_request);
        rq.struct_size = @sizeOf(c.telecons_encode_request);
        rq.codec = AppVideo.codecId(a.enc.codec);
        rq.width = a.enc.width;
        rq.height = a.enc.height;
        rq.fps = a.enc.fps;
        rq.bitrate_bps = a.enc.bitrate_bps;
        rq.keyframe = @intFromBool(p.force != .none or a.enc_changed or a.enc_failed);
        rq.reconfigure = @intFromBool(a.enc_changed);
        rq.image = f.image.gpu;
        rq.image_width = pic[0];
        rq.image_height = pic[1];
        rq.capture_us = f.captured_us;
        var out = std.mem.zeroes(c.telecons_encoded);
        const start_us = a.clock.now();
        const r = a.encode_cb(a.encode_ctx, &rq, &out);
        a.enc_changed = false;
        if (r < 0) {
            a.enc_failed = true;
            return error.CodecFailed;
        }
        if (r == c.TELECONS_ENCODE_DROPPED or out.data == null or out.len == 0) return null;
        a.enc_failed = false;
        a.slice[0] = out.data[0..out.len];
        return .{
            .slices = &a.slice,
            .keyframe = out.keyframe != 0,
            .encode_start_us = start_us,
            .encoded_us = a.clock.now(),
        };
    }

    /// The submitted size of the picture behind `f` (`f.image` holds the stream's).
    fn pictureSize(a: *AppSource, f: *const api.CapturedFrame) [2]u32 {
        a.lock();
        defer a.unlock();
        if (a.last) |p| if (p.seq == f.seq) return .{ p.width, p.height };
        return .{ f.image.width, f.image.height };
    }

    // ---- Audio (the audio thread) ----

    fn audioStart(a: *AppSource, _: api.AudioFormat) api.Error!api.AudioFormat {
        a.lock();
        a.read_at = a.written;
        a.unlock();
        a.audio_on.store(true, .release);
        return .{ .rate = api.audio_rate, .channels = 2 };
    }

    fn audioRead(a: *AppSource, out: []f32, timeout_us: Micros) api.Error!api.AudioChunk {
        a.lock();
        defer a.unlock();
        if (a.written == a.read_at and timeout_us > 0) {
            a.cond.waitTimeout(io(), &a.mu, .{ .duration = .{ .raw = .fromMicroseconds(timeout_us), .clock = .awake } }) catch {};
        }
        const avail: usize = @intCast(a.written - a.read_at);
        const n = @min(avail, out.len / 2);
        const now = a.clock.now();
        for (0..n) |i| {
            const at: usize = @intCast((a.read_at + i) % ring_cap);
            out[i * 2] = a.ring[at * 2];
            out[i * 2 + 1] = a.ring[at * 2 + 1];
        }
        a.read_at += n;
        // The newest frame is about now; the first is that much earlier.
        const left: Micros = @intCast(a.written - a.read_at);
        return .{ .frames = n, .time_us = now - @divTrunc((left + @as(Micros, @intCast(n))) * 1_000_000, api.audio_rate) };
    }

    fn audioStop(a: *AppSource) void {
        a.audio_on.store(false, .release);
    }

    const Audio = opaque {
        fn of(x: *Audio) *AppSource {
            return @ptrCast(@alignCast(x));
        }
        pub fn start(x: *Audio, f: api.AudioFormat) api.Error!api.AudioFormat {
            return of(x).audioStart(f);
        }
        pub fn read(x: *Audio, out: []f32, timeout_us: Micros) api.Error!api.AudioChunk {
            return of(x).audioRead(out, timeout_us);
        }
        pub fn stop(x: *Audio) void {
            of(x).audioStop();
        }
    };

    const Enc = opaque {
        fn of(x: *Enc) *AppSource {
            return @ptrCast(@alignCast(x));
        }
        pub fn caps(x: *Enc) api.EncoderCaps {
            return of(x).caps();
        }
        pub fn configure(x: *Enc, cfg: api.EncoderConfig) api.Error!void {
            return of(x).configure(cfg);
        }
        pub fn encode(x: *Enc, f: *const api.CapturedFrame, p: api.EncodeParams) api.Error!?api.EncodedFrame {
            return of(x).encode(f, p);
        }
        pub fn deinit(_: *Enc) void {}
    };

    /// A backend bundle over this source, on `clock`: the session's (or run's) own.
    fn backend(a: *AppSource, clock: api.Clock, audio: bool) api.HostBackend {
        a.lock();
        a.clock = clock;
        a.unlock();
        return .{
            .clock = clock,
            .capture = api.bind(api.Capture, AppSource, a),
            .encoder = api.bind(api.Encoder, Enc, @ptrCast(a)),
            .audio = if (audio) api.bind(api.AudioSource, Audio, @ptrCast(a)) else null,
            .deinit_ptr = a,
            .deinitFn = endBundle,
        };
    }

    /// The app's encoder outlives the bundle: the next one is asked to start over.
    fn endBundle(p: ?*anyopaque) void {
        const a: *AppSource = @ptrCast(@alignCast(p.?));
        a.enc_changed = true;
    }
};

/// TELECONS_CLIENT_APP_AUDIO: the client's audio sink is a ring that the app drains with
/// telecons_session_read_audio from its own audio callback. One writer (the session's
/// network thread, through ClientAudio.render) and one reader (the app's audio thread),
/// so it takes no lock. `queued` leaves out the app's period and a cushion: the library
/// keeps the jitter buffer's low water (10 ms) queued beyond what the next callback takes
/// plus the cushion. The cushion adapts: each underrun (a read that came up short after
/// audio started) adds 5 ms, up to 100 ms, and every 10 s of audio without one takes
/// 1 ms off, down to none. It absorbs the network thread being late to refill.
const AppAudio = struct {
    const cap = 16384; // frames, about 340 ms; a power of two
    const channels = 2;
    const cushion_step = 240;
    const cushion_max = api.audio_rate / 10;
    const calm_frames = api.audio_rate * 10;
    /// A reader that falls this far behind the cushion (it started late, or the app
    /// paused) skips ahead to the newest audio instead of playing stale audio late.
    const max_lag = api.audio_rate / 10;

    ring: [cap * channels]f32 = undefined,
    written: std.atomic.Value(usize) = .init(0), // frames, total
    read: std.atomic.Value(usize) = .init(0),
    period: std.atomic.Value(usize) = .init(0), // the app's last read, in frames
    played: std.atomic.Value(u64) = .init(0), // frames the app read that were audio
    underruns: std.atomic.Value(u64) = .init(0), // reads that came up short after audio started
    cushion: std.atomic.Value(usize) = .init(0), // frames, see above
    calm: usize = 0, // reader only: frames played since the last underrun or shrink

    pub fn start(_: *AppAudio, _: api.AudioFormat) api.Error!api.AudioFormat {
        return .{ .rate = api.audio_rate, .channels = channels };
    }
    pub fn write(a: *AppAudio, pcm: []const f32) api.Error!usize {
        const w = a.written.load(.monotonic);
        const room = cap - (w - a.read.load(.acquire));
        const n = @min(room, pcm.len / channels);
        for (0..n) |i| {
            const at = ((w + i) % cap) * channels;
            @memcpy(a.ring[at..][0..channels], pcm[i * channels ..][0..channels]);
        }
        a.written.store(w + n, .release);
        return n;
    }
    pub fn queued(a: *AppAudio) usize {
        const fill = a.written.load(.acquire) - a.read.load(.acquire);
        return fill -| (a.period.load(.monotonic) + a.cushion.load(.monotonic));
    }
    pub fn stop(_: *AppAudio) void {}

    /// The reader: up to out.len / 2 frames, silence for the rest.
    fn pull(a: *AppAudio, out: []f32) usize {
        const frames = out.len / channels;
        a.period.store(frames, .monotonic);
        const w = a.written.load(.acquire);
        var r = a.read.load(.monotonic);
        var cushion = a.cushion.load(.monotonic);
        if (w - r > frames + cushion + max_lag) r = w - frames - cushion - apps.ClientAudio.low_water;
        const n = @min(frames, w - r);
        if (n < frames and a.played.load(.monotonic) > 0) {
            _ = a.underruns.fetchAdd(1, .monotonic);
            cushion = @min(cushion + cushion_step, cushion_max);
            a.cushion.store(cushion, .monotonic);
            a.calm = 0;
        } else {
            a.calm += n;
            if (a.calm >= calm_frames) {
                a.calm = 0;
                a.cushion.store(cushion -| 48, .monotonic);
            }
        }
        for (0..n) |i| {
            const at = ((r + i) % cap) * channels;
            @memcpy(out[i * channels ..][0..channels], a.ring[at..][0..channels]);
        }
        @memset(out[n * channels ..], 0);
        a.read.store(r + n, .release);
        _ = a.played.fetchAdd(n, .monotonic);
        return n;
    }
};

const Session = struct {
    magic: u32 = magic,
    ep: *Endpoint,
    /// A host's one client (`HostApp`), a client, or one member of a multi-user host
    /// (its peer in `run`, which owns it).
    app: union(enum) { host: apps.HostApp, client: apps.ClientApp, member: *multi_host.Peer },
    run: ?*MultiRun = null,
    /// The app let go of a member's handle; it is freed with its run.
    released: bool = false,
    transport: Transport,
    clock: api.Clock,
    side_clock: SideClock = undefined,
    syn_host: ?*synthetic.Host = null,
    syn_client: ?*synthetic.Client = null,
    injector: AppInjector = undefined,
    presenter: FramePresenter = undefined,
    app_video: AppVideo = undefined,
    /// TELECONS_CLIENT_APP_AUDIO only (null otherwise); read without the session lock.
    app_audio: ?*AppAudio = null,
    clip: clipboard.Memory,
    clip_seen: u64 = 0,
    sys_clip: ?clipboard.System = null,
    /// A member's clipboard sync (a single session's is inside its app).
    clip_sync: ?clipsync.Sync = null,
    runner: ?Io.Future(void) = null,
    /// A multi-user client's view of the host's roster.
    view: core.multi.View = .{},
    /// Host: the client device (iroh sessions) and what it may do. Read on the session's
    /// threads; `telecons_host_set_permissions` changes it under the endpoint's lock.
    peer: ?pair.Id = null,
    perms: pair.allowlist.Perms = .full,

    // What `check` last reported.
    started: bool = false,
    ended_sent: bool = false,
    last_format: c.telecons_video_format = std.mem.zeroes(c.telecons_video_format),
    last_size: [2]u32 = .{ 0, 0 },
    relayed: bool = false,
    /// Who held input when last reported (a member id; `core.multi.host_id`: the host's user).
    last_owner: ?u16 = null,
    /// Client: gamepad mode changes reported (`ClientSession.gamepadModeChanges`).
    pad_changes: u32 = 0,

    /// The host side's session: a single client's or a member's.
    fn hostSession(s: *const Session) ?*HostSession {
        return switch (s.app) {
            .host => |*a| @constCast(&a.s),
            .member => |p| &p.s,
            .client => null,
        };
    }

    fn ended(s: *const Session) bool {
        return switch (s.app) {
            .host => |*a| a.done(),
            .client => |*a| a.done(),
            .member => |p| p.left or p.s.ended(),
        };
    }

    fn close(s: *Session) void {
        const now = s.clock.now();
        switch (s.app) {
            .client => |*a| {
                s.stopDialing();
                a.s.close(now);
            },
            else => s.hostSession().?.close(now),
        }
    }

    /// Client over iroh: the session is closing or over, so its link does not redial.
    fn stopDialing(s: *Session) void {
        if (options.iroh) switch (s.transport) {
            .iroh => |n| if (s.app == .client) n.link.stopDialing(),
            else => {},
        };
    }

    /// Close and send the first bye now, for a session about to be freed.
    fn closeNow(s: *Session) void {
        s.close();
        const now = s.clock.now();
        switch (s.app) {
            .client => |*a| a.s.step(now),
            else => s.hostSession().?.step(now),
        }
    }

    fn state(s: *const Session) i32 {
        return switch (s.app) {
            .client => |*a| switch (a.s.state) {
                .connecting => c.TELECONS_STATE_CONNECTING,
                .streaming => c.TELECONS_STATE_STREAMING,
                .ended => c.TELECONS_STATE_ENDED,
            },
            else => switch (s.hostSession().?.state) {
                .waiting => c.TELECONS_STATE_CONNECTING,
                .streaming => c.TELECONS_STATE_STREAMING,
                .ended => c.TELECONS_STATE_ENDED,
            },
        };
    }

    fn endReason(s: *const Session) i32 {
        return switch (s.app) {
            .client => |*a| switch (a.s.end) {
                .none => c.TELECONS_END_NONE,
                .closed => c.TELECONS_END_CLOSED,
                .host_bye => c.TELECONS_END_PEER_CLOSED,
                .peer_timeout, .connect_timeout => c.TELECONS_END_TIMEOUT,
                .pipe_closed => c.TELECONS_END_TRANSPORT,
                .failed => c.TELECONS_END_FAILED,
            },
            else => switch (s.hostSession().?.end) {
                .none => c.TELECONS_END_NONE,
                .closed => c.TELECONS_END_CLOSED,
                .client_bye => c.TELECONS_END_PEER_CLOSED,
                .peer_timeout => c.TELECONS_END_TIMEOUT,
                .pipe_closed => c.TELECONS_END_TRANSPORT,
                .failed => c.TELECONS_END_FAILED,
            },
        };
    }

    /// Why a side said bye (`telecons_event.end_detail`): the peer's with
    /// `END_PEER_CLOSED`, this side's with `END_CLOSED`; `BYE_DONE` otherwise.
    fn endDetail(s: *const Session) i32 {
        const r: wire.ByeReason = switch (s.app) {
            .client => |*a| if (a.s.end == .host_bye) a.s.bye_reason else .done,
            else => blk: {
                const h = s.hostSession().?;
                break :blk if (h.end == .client_bye or h.end == .closed) h.bye_reason else .done;
            },
        };
        return @backingInt(r);
    }

    /// The stream's format and size (zeros before there is one).
    fn format(s: *const Session) struct { f: c.telecons_video_format, w: u32, h: u32, fps: u32, bitrate: u64 } {
        switch (s.app) {
            .host => |*a| return .{ .f = vf(a.s.codec, a.s.format), .w = a.size.width, .h = a.size.height, .fps = a.opts.fps, .bitrate = a.s.bitrate_bps },
            .member => |p| {
                const r = &s.run.?.app;
                return .{ .f = vf(p.s.codec, p.s.format), .w = r.size.width, .h = r.size.height, .fps = r.opts.fps, .bitrate = p.s.bitrate_bps };
            },
            .client => |*a| {
                const cf = a.s.config orelse return .{ .f = std.mem.zeroes(c.telecons_video_format), .w = 0, .h = 0, .fps = 0, .bitrate = 0 };
                return .{ .f = vf(cf.codec, cf.format), .w = cf.width, .h = cf.height, .fps = cf.fps, .bitrate = cf.bitrate_bps };
            },
        }
    }

    fn pathStats(s: *const Session) pipe_mod.PathStats {
        return switch (s.app) {
            .client => |*a| a.s.path,
            else => s.hostSession().?.path,
        };
    }

    fn tick(s: *Session) void {
        switch (s.app) {
            .host => |*a| a.tick(),
            .client => |*a| a.tick(),
            .member => unreachable, // members run on their run's threads
        }
    }

    fn deinit(s: *Session) void {
        switch (s.app) {
            .host => |*a| {
                const be = a.be;
                a.deinit();
                be.deinit();
            },
            .client => |*a| {
                const be = a.be;
                a.deinit();
                be.deinit();
            },
            // The run freed the peer (`MultiRun.deinit`).
            .member => {},
        }
        if (options.iroh) switch (s.transport) {
            .iroh => |n| n.destroy(),
            else => {},
        };
        s.clip.deinit();
        if (s.sys_clip) |*y| y.close();
        if (s.app_audio) |aa| gpa.destroy(aa);
        s.magic = 0;
        gpa.destroy(s);
    }
};

fn vf(codec: api.Codec, f: api.VideoFormat) c.telecons_video_format {
    return .{ .codec = @backingInt(codec), .chroma = @backingInt(f.chroma), .bit_depth = f.bit_depth, .color = @backingInt(f.color) };
}

fn sessionOf(p: ?*c.telecons_session) ?*Session {
    const s: *Session = @ptrCast(@alignCast(p orelse return null));
    return if (s.magic == magic) s else null;
}

/// Compare the session with what was last reported and queue events (lock held).
fn check(s: *Session) void {
    const e = s.ep;
    const st = s.state();
    const fmt = s.format();
    var ev = std.mem.zeroes(c.telecons_event);
    ev.session = @ptrCast(s);
    ev.time_us = s.clock.now();
    ev.format = fmt.f;
    ev.width = fmt.w;
    ev.height = fmt.h;
    // A host's iroh session: which client, and its name from pairing.
    if (e.role == .host) if (s.peer) |*id| {
        fixedStr(&ev.peer_id, &pair.id.toHex(id));
        if (e.allow.get(id)) |entry| fixedStr(&ev.peer_name, entry.name);
    };
    if (!s.started and st == c.TELECONS_STATE_STREAMING) {
        s.started = true;
        s.last_format = fmt.f;
        s.last_size = .{ fmt.w, fmt.h };
        ev.type = c.TELECONS_EVENT_SESSION_STARTED;
        e.push(ev);
    } else if (s.started and !s.ended_sent and (!std.meta.eql(s.last_format, fmt.f) or s.last_size[0] != fmt.w or s.last_size[1] != fmt.h)) {
        s.last_format = fmt.f;
        s.last_size = .{ fmt.w, fmt.h };
        ev.type = c.TELECONS_EVENT_FORMAT_CHANGED;
        e.push(ev);
    }
    const relayed = s.pathStats().relayed;
    if (relayed != s.relayed) {
        s.relayed = relayed;
        var pe = ev;
        pe.type = c.TELECONS_EVENT_PATH_CHANGED;
        pe.code = @intFromBool(relayed);
        e.push(pe);
    }
    if (e.clip_mode == c.TELECONS_CLIPBOARD_APP and s.clip.writes != s.clip_seen) {
        s.clip_seen = s.clip.writes;
        var ce = ev;
        ce.type = c.TELECONS_EVENT_CLIPBOARD;
        e.push(ce);
    }
    if (s.app == .client) {
        // A multi-user host's roster: who holds input.
        const ctl = &s.app.client.s.control;
        while (ctl.takeMessage()) |m| {
            defer ctl.gpa.free(m.body);
            if (m.type == core.multi.msg.roster) s.view.onRoster(m.body);
        }
        if (s.view.have and (s.last_owner == null or s.last_owner.? != s.view.owner)) {
            s.last_owner = s.view.owner;
            var oe = ev;
            oe.type = c.TELECONS_EVENT_INPUT_OWNER;
            // This client's session when it holds input, else NULL.
            oe.session = if (s.view.owner == s.view.you) @ptrCast(s) else null;
            oe.code = s.view.owner;
            e.push(oe);
        }
    }
    if (s.app == .client) {
        const cs = &s.app.client.s;
        if (cs.gamepadModeChanges() != s.pad_changes) {
            s.pad_changes = cs.gamepadModeChanges();
            var ge = ev;
            ge.type = c.TELECONS_EVENT_GAMEPAD_MODE;
            ge.code = @backingInt(cs.gamepadMode());
            e.push(ge);
        }
    }
    if (!s.ended_sent and st == c.TELECONS_STATE_ENDED) {
        s.ended_sent = true;
        s.stopDialing();
        var ee = ev;
        ee.type = c.TELECONS_EVENT_SESSION_ENDED;
        ee.code = s.endReason();
        ee.end_detail = s.endDetail();
        e.push(ee);
    }
}

fn hookCheck(p: *anyopaque) void {
    check(@ptrCast(@alignCast(p)));
}

fn pickCodec(caps: api.EncoderCaps, want: u32) ?api.Codec {
    if (want != 0) {
        const cd: api.Codec = @fromBackingInt(@intCast(@as(u8, @truncate(want))));
        return if (caps.codecs.has(cd)) cd else null;
    }
    for ([_]api.Codec{ .hevc, .h264, .av1, .passthrough }) |cd| if (caps.codecs.has(cd)) return cd;
    return null;
}

const SessionError = error{ Unsupported, Backend, OutOfMemory };

/// The clipboard the session syncs: the app's (in memory), the system's, or none.
fn sessionClipboard(s: *Session) SessionError!?clipboard.Clipboard {
    return switch (s.ep.clip_mode) {
        c.TELECONS_CLIPBOARD_APP => s.clip.clipboard(),
        c.TELECONS_CLIPBOARD_SYSTEM => blk: {
            s.sys_clip = clipboard.System.open() orelse return error.Unsupported;
            break :blk s.sys_clip.?.clipboard();
        },
        else => null,
    };
}

/// A host session over `p`. `virtual`: the clock is the loopback's, nothing may block.
fn sessionPerms(ctx: *anyopaque) pair.allowlist.Perms {
    const s: *Session = @ptrCast(@alignCast(ctx));
    return @atomicLoad(pair.allowlist.Perms, &s.perms, .acquire);
}

fn newHostSession(e: *Endpoint, p: pipe_mod.PacketPipe, ctl: ?pipe_mod.ByteStream, transport: Transport, virtual: ?*Loopback, peer: ?pair.Id, perms: pair.allowlist.Perms) SessionError!*Session {
    const s = try gpa.create(Session);
    errdefer gpa.destroy(s);
    s.* = .{ .ep = e, .app = undefined, .transport = transport, .clock = undefined, .clip = .init(gpa), .peer = peer, .perms = perms };
    errdefer s.clip.deinit();
    if (virtual) |lb| {
        s.side_clock = .{ .net = lb.net, .side = .a };
        s.clock = s.side_clock.clock();
    } else s.clock = api.clockFn(wallNow);
    const cfg = e.hc;
    var be: api.HostBackend = undefined;
    if (cfg.backend == c.TELECONS_BACKEND_SYSTEM) {
        // The OS's capture, encoder, audio and input (app/system.zig), on its clock.
        std.debug.assert(virtual == null);
        be = try system.openHost(gpa, .{
            .audio = cfg.flags & c.TELECONS_HOST_NO_AUDIO == 0,
            .state_dir = e.state_path,
        });
        s.clock = be.clock;
    } else if (e.app_src) |a| {
        be = a.backend(s.clock, cfg.flags & c.TELECONS_HOST_NO_AUDIO == 0);
    } else {
        const sh = synthetic.openHost(gpa, .{
            .clock = s.clock,
            .sleeper = if (virtual == null) wallSleep else null,
            .width = if (cfg.width != 0) cfg.width else 640,
            .height = if (cfg.height != 0) cfg.height else 360,
            .audio = cfg.flags & c.TELECONS_HOST_NO_AUDIO == 0,
        }) catch return error.OutOfMemory;
        be = sh.backend();
        s.syn_host = sh;
    }
    errdefer be.deinit();
    if (cfg.flags & c.TELECONS_HOST_APP_INPUT != 0) {
        s.injector = .{ .s = s, .clock = s.clock, .ep = e };
        be.input = api.bind(api.InputInjector, AppInjector, &s.injector);
    }
    const codec = pickCodec(be.encoder.caps(), cfg.codec) orelse return error.Unsupported;
    const clip = try sessionClipboard(s);
    var ho = hostOptions(cfg, codec, ctl, clip);
    ho.perms = .{ .ctx = s, .get = sessionPerms };
    s.app = .{ .host = apps.HostApp.init(gpa, be, ho, p) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unsupported => error.Unsupported,
        else => error.Backend,
    } };
    return s;
}

/// The host config as the apps' options.
fn hostOptions(cfg: c.telecons_host_config, codec: api.Codec, ctl: ?pipe_mod.ByteStream, clip: ?clipboard.Clipboard) apps.HostOptions {
    return .{
        .fps = if (cfg.fps != 0) cfg.fps else 60,
        .bitrate_bps = if (cfg.bitrate_bps != 0) cfg.bitrate_bps else 10_000_000,
        .codec = codec,
        .yuv444 = cfg.flags & c.TELECONS_HOST_YUV444 != 0,
        .ten_bit = cfg.flags & c.TELECONS_HOST_TEN_BIT != 0,
        .hdr = cfg.flags & c.TELECONS_HOST_NO_HDR == 0,
        .display = cfg.display,
        .window = cfg.window,
        .focus_window = cfg.window != 0 and cfg.flags & c.TELECONS_HOST_FOCUS_WINDOW != 0,
        .width = cfg.width,
        .height = cfg.height,
        .audio = cfg.flags & c.TELECONS_HOST_NO_AUDIO == 0,
        .tiles = cfg.flags & c.TELECONS_HOST_TILES != 0,
        .content = if (cfg.flags & c.TELECONS_HOST_GAME != 0) .game else .desktop,
        .session = .{
            .rate_control = cfg.flags & c.TELECONS_HOST_RATE_CONTROL != 0,
            .loss_policy = cfg.flags & c.TELECONS_HOST_LOSS_POLICY != 0,
        },
        .control_stream = ctl,
        .clipboard = clip,
        .clipboard_poll_us = 50_000,
    };
}

fn newClientSession(e: *Endpoint, p: pipe_mod.PacketPipe, ctl: ?pipe_mod.ByteStream, transport: Transport, virtual: ?*Loopback) SessionError!*Session {
    const s = try gpa.create(Session);
    errdefer gpa.destroy(s);
    s.* = .{ .ep = e, .app = undefined, .transport = transport, .clock = undefined, .clip = .init(gpa) };
    errdefer s.clip.deinit();
    if (virtual) |lb| {
        s.side_clock = .{ .net = lb.net, .side = .b };
        s.clock = s.side_clock.clock();
    } else s.clock = api.clockFn(wallNow);
    const cfg = e.cc;
    // An app backend plays no audio itself: ask the host for it only when the app pulls
    // it (TELECONS_CLIENT_APP_AUDIO).
    const app_audio = cfg.backend == c.TELECONS_BACKEND_APP and cfg.flags & c.TELECONS_CLIENT_APP_AUDIO != 0;
    const audio = cfg.flags & c.TELECONS_CLIENT_NO_AUDIO == 0 and (cfg.backend != c.TELECONS_BACKEND_APP or app_audio);
    var be: api.ClientBackend = undefined;
    if (cfg.backend == c.TELECONS_BACKEND_SYSTEM) {
        // The OS's decoder, window, audio and input (app/system.zig), on its clock.
        std.debug.assert(virtual == null);
        be = try system.openClient(gpa, .{
            .title = "telecons",
            .audio = cfg.flags & c.TELECONS_CLIENT_NO_AUDIO == 0,
            .input = cfg.flags & c.TELECONS_CLIENT_NO_OS_INPUT == 0,
        });
        s.clock = be.clock;
    } else {
        const sc = synthetic.openClient(gpa, .{
            .clock = s.clock,
            // No scripted input: the app sends its own with telecons_session_send_input.
            .input_interval_us = 0,
            .audio = audio,
        }) catch return error.OutOfMemory;
        be = sc.backend();
        s.syn_client = sc;
        if (cfg.backend == c.TELECONS_BACKEND_APP) {
            // The synthetic bundle's clock and lifetime, the app's decoder and screen.
            s.app_video = .{ .cb = cfg.on_video.?, .ctx = cfg.video_ctx, .clock = s.clock };
            be.decoder = api.bind(api.Decoder, AppVideo.Dec, @ptrCast(&s.app_video));
            be.presenter = api.bind(api.Presenter, AppVideo.Pres, @ptrCast(&s.app_video));
            if (audio) {
                const aa = gpa.create(AppAudio) catch {
                    be.deinit();
                    return error.OutOfMemory;
                };
                aa.* = .{};
                s.app_audio = aa;
                be.audio = api.bind(api.AudioSink, AppAudio, aa);
            }
        }
    }
    errdefer be.deinit();
    errdefer if (s.app_audio) |aa| gpa.destroy(aa);
    if (cfg.flags & c.TELECONS_CLIENT_NO_OS_INPUT != 0) be.input = null;
    if (cfg.on_frame) |cb| {
        s.presenter = .{ .inner = be.presenter, .cb = cb, .ctx = cfg.frame_ctx };
        be.presenter = if (be.presenter.hasTiles()) api.bind(api.Presenter, FramePresenter.Tiled, @ptrCast(&s.presenter)) else api.bind(api.Presenter, FramePresenter, &s.presenter);
    }
    const clip = try sessionClipboard(s);
    var nonce: [4]u8 = undefined;
    io().random(&nonce);
    s.app = .{
        .client = apps.ClientApp.init(gpa, be, .{
            .windowed = cfg.flags & c.TELECONS_CLIENT_FULLSCREEN == 0,
            .audio = audio,
            .session = .{
                .max_width = cfg.max_width,
                .max_height = cfg.max_height,
                .nonce = std.mem.readInt(u32, &nonce, .little) | 1,
                .tiles = cfg.flags & c.TELECONS_CLIENT_TILES != 0,
                .pad_mouse = if (cfg.flags & c.TELECONS_CLIENT_NO_GAMEPAD_CHORD != 0) .{ .chord = 0 } else .{},
                // Rosters from a multi-user host (spec/multi-user-v0.md).
                .control = .{ .features = core.multi.feature_bit, .known = &core.multi.known },
            },
            .control_stream = ctl,
            .clipboard = clip,
            .clipboard_poll_us = 50_000,
        }, p) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Backend,
        },
    };
    // Offer only the codecs the app allows.
    if (cfg.codecs != 0) {
        const mask: u8 = @truncate(cfg.codecs);
        const have: u8 = @bitCast(s.app.client.s.cfg.codecs);
        s.app.client.s.cfg.codecs = @bitCast(have & mask & 0x0f);
    }
    return s;
}

fn sessionError(err: SessionError) Status {
    return switch (err) {
        error.OutOfMemory => fail(c.TELECONS_ERR_NO_MEMORY, "out of memory", .{}),
        error.Unsupported => fail(c.TELECONS_ERR_UNSUPPORTED, "the backend is not available here, has no such codec, or there is no system clipboard", .{}),
        error.Backend => fail(c.TELECONS_ERR_BACKEND, "the backend failed to start", .{}),
    };
}

/// Run an iroh session on its own threads until it ends.
fn runSession(s: *Session) void {
    const lock: apps.Lock = .{ .mu = &s.ep.mu, .io = io() };
    const hook: apps.Hook = .{ .ctx = s, .f = hookCheck };
    switch (s.app) {
        .host => |*a| a.runThreadedWith(io(), lock, hook) catch {},
        .client => |*a| a.runThreadedWith(io(), lock, hook) catch {},
        .member => unreachable, // on its run's threads (runMulti)
    }
    s.ep.lock();
    check(s);
    s.ep.unlock();
}

fn releaseSession(s: *Session) void {
    const e = s.ep;
    switch (s.transport) {
        .loopback => |lb| {
            lb.lock();
            defer lb.unlock();
            e.lock();
            defer e.unlock();
            if (lb.host == s) lb.host = null;
            if (lb.client == s) lb.client = null;
            if (!s.ended()) s.closeNow();
            removeSession(e, s);
            s.deinit();
        },
        .iroh => {
            e.lock();
            if (!s.ended()) s.close();
            e.unlock();
            if (s.runner) |*r| r.await(io());
            e.lock();
            defer e.unlock();
            removeSession(e, s);
            s.deinit();
        },
    }
}

fn removeSession(e: *Endpoint, s: *Session) void {
    for (e.sessions.items, 0..) |x, i| if (x == s) {
        _ = e.sessions.swapRemove(i);
        break;
    };
    // Events about it would name a freed handle.
    var i: usize = 0;
    while (i < e.events.len) {
        const ev = e.events.at(i);
        if (ev.session == @as(?*c.telecons_session, @ptrCast(s))) {
            removeEventAt(&e.events, i);
        } else i += 1;
    }
}

fn removeEventAt(q: *std.Deque(c.telecons_event), idx: usize) void {
    var tmp: std.Deque(c.telecons_event) = .empty;
    var i: usize = 0;
    while (q.popFront()) |ev| : (i += 1) {
        if (i != idx) tmp.pushBack(gpa, ev) catch {};
    }
    q.deinit(gpa);
    q.* = tmp;
}

/// Not part of the ABI (not in telecons.h): tests drop a session's iroh connection as a
/// network failure would, to exercise reconnecting.
pub export fn telecons__test_drop_connection(p: ?*c.telecons_session) Status {
    const s = sessionOf(p) orelse return invalid("not a session");
    if (!options.iroh) return noIroh();
    s.ep.lock();
    defer s.ep.unlock();
    switch (s.transport) {
        .iroh => |n| n.link.dropForTest(),
        else => return fail(c.TELECONS_ERR_UNSUPPORTED, "not an iroh session", .{}),
    }
    return ok;
}

pub export fn telecons_session_state(p: ?*c.telecons_session) i32 {
    const s = sessionOf(p) orelse return invalid("not a session");
    s.ep.lock();
    defer s.ep.unlock();
    return s.state();
}

pub export fn telecons_session_close(p: ?*c.telecons_session) Status {
    const s = sessionOf(p) orelse return invalid("not a session");
    s.ep.lock();
    defer s.ep.unlock();
    s.close();
    return ok;
}

pub export fn telecons_session_read_audio(p: ?*c.telecons_session, out: ?[*]f32, frames: usize) usize {
    const s = sessionOf(p) orelse return 0;
    const buf = (out orelse return 0)[0 .. frames * AppAudio.channels];
    const aa = s.app_audio orelse {
        @memset(buf, 0);
        return 0;
    };
    return aa.pull(buf);
}

pub export fn telecons_session_release(p: ?*c.telecons_session) void {
    if (sessionOf(p)) |s| if (s.run != null) releaseMember(s) else releaseSession(s);
}

pub export fn telecons_session_send_input(p: ?*c.telecons_session, in: ?*const c.telecons_input) Status {
    const s = sessionOf(p) orelse return invalid("not a session");
    const i = in orelse return invalid("input is NULL");
    s.ep.lock();
    defer s.ep.unlock();
    const a = switch (s.app) {
        .client => |*a| a,
        .host, .member => return fail(c.TELECONS_ERR_STATE, "input is sent from the client's session", .{}),
    };
    if (a.s.state != .streaming) return fail(c.TELECONS_ERR_STATE, "the session is not streaming", .{});
    const t = if (i.time_us != 0) i.time_us else s.clock.now();
    const what: api.InputEvent.What = switch (i.kind) {
        c.TELECONS_INPUT_KEY => .{ .key = .{ .code = @truncate(i.code), .down = i.down != 0 } },
        c.TELECONS_INPUT_BUTTON => .{ .button = .{ .code = @truncate(i.code), .down = i.down != 0 } },
        c.TELECONS_INPUT_SCROLL => .{ .scroll = .{ .dx = i.x, .dy = i.y } },
        c.TELECONS_INPUT_MOVE_REL => .{ .move_rel = .{ .dx = i.x, .dy = i.y } },
        c.TELECONS_INPUT_MOVE_ABS => .{ .move_abs = .{ .x = @intCast(std.math.clamp(i.x, 0, 65535)), .y = @intCast(std.math.clamp(i.y, 0, 65535)) } },
        c.TELECONS_INPUT_GAMEPAD => blk: {
            if (i.code > 3) return invalid("gamepad index must be 0..3");
            break :blk .{ .pad = .{ .index = @intCast(i.code), .state = if (i.down != 0) .{
                .buttons = i.pad_buttons,
                .lx = i.pad_lx,
                .ly = i.pad_ly,
                .rx = i.pad_rx,
                .ry = i.pad_ry,
                .lt = i.pad_lt,
                .rt = i.pad_rt,
            } else null } };
        },
        else => return invalid("unknown input kind"),
    };
    a.s.onInput(.{ .time_us = t, .what = what });
    return ok;
}

pub export fn telecons_session_request_input(p: ?*c.telecons_session) Status {
    const s = sessionOf(p) orelse return invalid("not a session");
    s.ep.lock();
    defer s.ep.unlock();
    const a = switch (s.app) {
        .client => |*a| a,
        else => return fail(c.TELECONS_ERR_STATE, "input is requested from the client's session", .{}),
    };
    if (!s.view.have) return fail(c.TELECONS_ERR_STATE, "the host is not a multi-user host, or its roster has not come yet", .{});
    a.s.control.send(.{ .type = core.multi.msg.input_request, .body = &core.multi.msg.encodeRequest(true) }, core.multi.feature_bit) catch
        return fail(c.TELECONS_ERR_STATE, "the control channel is not up", .{});
    return ok;
}

pub export fn telecons_session_set_gamepad_mode(p: ?*c.telecons_session, mode: u32) Status {
    const s = sessionOf(p) orelse return invalid("not a session");
    const m: core.input.PadMode = switch (mode) {
        c.TELECONS_GAMEPAD_PASSTHROUGH => .passthrough,
        c.TELECONS_GAMEPAD_MOUSE => .mouse,
        else => return invalid("mode is TELECONS_GAMEPAD_PASSTHROUGH or TELECONS_GAMEPAD_MOUSE"),
    };
    s.ep.lock();
    defer s.ep.unlock();
    const a = switch (s.app) {
        .client => |*a| a,
        else => return fail(c.TELECONS_ERR_STATE, "the gamepad mode is the client's", .{}),
    };
    a.s.setGamepadMode(m, s.clock.now());
    check(s);
    return ok;
}

pub export fn telecons_session_gamepad_mode(p: ?*c.telecons_session) i32 {
    const s = sessionOf(p) orelse return invalid("not a session");
    s.ep.lock();
    defer s.ep.unlock();
    return switch (s.app) {
        .client => |*a| @backingInt(a.s.gamepadMode()),
        else => fail(c.TELECONS_ERR_STATE, "the gamepad mode is the client's", .{}),
    };
}

pub export fn telecons_session_pointer(p: ?*c.telecons_session, x: ?*i32, y: ?*i32, idle_ms: ?*u32) Status {
    const s = sessionOf(p) orelse return invalid("not a session");
    s.ep.lock();
    defer s.ep.unlock();
    const a = switch (s.app) {
        .client => |*a| a,
        else => return fail(c.TELECONS_ERR_STATE, "the pointer is the client's", .{}),
    };
    const ptr = a.s.pointer() orelse return fail(c.TELECONS_ERR_STATE, "no absolute pointer position sent yet", .{});
    if (x) |o| o.* = ptr.x;
    if (y) |o| o.* = ptr.y;
    if (idle_ms) |o| o.* = if (ptr.active) |t| @intCast(std.math.clamp(@divTrunc(s.clock.now() - t, 1000), 0, std.math.maxInt(u32) - 1)) else std.math.maxInt(u32);
    return ok;
}

pub export fn telecons_session_clipboard_set(p: ?*c.telecons_session, text: ?[*]const u8, len: usize) Status {
    const s = sessionOf(p) orelse return invalid("not a session");
    if (text == null and len > 0) return invalid("text is NULL");
    s.ep.lock();
    defer s.ep.unlock();
    if (s.ep.clip_mode != c.TELECONS_CLIPBOARD_APP) return fail(c.TELECONS_ERR_STATE, "the clipboard mode is not TELECONS_CLIPBOARD_APP", .{});
    if (!std.unicode.utf8ValidateSlice(if (len > 0) text.?[0..len] else "")) return invalid("text is not UTF-8");
    s.clip.set(if (len > 0) text.?[0..len] else "") catch return fail(c.TELECONS_ERR_NO_MEMORY, "out of memory", .{});
    // Our own copy is not news for the app.
    s.clip_seen = s.clip.writes;
    return ok;
}

pub export fn telecons_session_clipboard_get(p: ?*c.telecons_session, buf: ?[*]u8, cap: usize, len: ?*usize) Status {
    const s = sessionOf(p) orelse return invalid("not a session");
    s.ep.lock();
    defer s.ep.unlock();
    if (s.ep.clip_mode != c.TELECONS_CLIPBOARD_APP) return fail(c.TELECONS_ERR_STATE, "the clipboard mode is not TELECONS_CLIPBOARD_APP", .{});
    return outStr(s.clip.get() orelse "", buf, cap, len);
}

pub export fn telecons_session_format(p: ?*c.telecons_session, f: ?*c.telecons_video_format, w: ?*u32, h: ?*u32) Status {
    const s = sessionOf(p) orelse return invalid("not a session");
    s.ep.lock();
    defer s.ep.unlock();
    if (!s.started) return fail(c.TELECONS_ERR_STATE, "the session has not started streaming", .{});
    const fmt = s.format();
    if (f) |x| x.* = fmt.f;
    if (w) |x| x.* = fmt.w;
    if (h) |x| x.* = fmt.h;
    return ok;
}

fn stageOut(st: core.telemetry.StageStats) c.telecons_stage_stats {
    return .{ .count = st.count, .reserved = 0, .min_us = st.min, .mean_us = st.mean, .p50_us = st.p50, .p95_us = st.p95, .p99_us = st.p99, .max_us = st.max };
}

pub export fn telecons_session_telemetry(p: ?*c.telecons_session, out: ?*c.telecons_telemetry) Status {
    const s = sessionOf(p) orelse return invalid("not a session");
    const o = out orelse return invalid("out is NULL");
    var t = std.mem.zeroes(c.telecons_telemetry);
    s.ep.lock();
    defer s.ep.unlock();
    t.state = s.state();
    t.end_reason = s.endReason();
    const fmt = s.format();
    t.format = fmt.f;
    t.width = fmt.w;
    t.height = fmt.h;
    t.fps = fmt.fps;
    t.bitrate_bps = fmt.bitrate;
    const path = s.pathStats();
    t.pacing_bps = path.pacing_bps;
    if (path.relayed) t.flags |= c.TELECONS_TELEMETRY_RELAYED;
    if (path.stalled) t.flags |= c.TELECONS_TELEMETRY_STALLED;
    t.stage_count = core.telemetry.Stage.count;
    const now = s.clock.now();
    var snap: core.telemetry.Snapshot = undefined;
    switch (s.app) {
        .host, .member => {
            const hs = s.hostSession().?;
            const st = hs.stats;
            t.rtt_us = path.rtt_us;
            t.frames = st.frames;
            t.keyframes = st.keyframes;
            t.refreshes = st.refreshes;
            t.retransmits = st.retransmits;
            t.parity_shards = st.parity_shards;
            t.input_events = st.inputs_applied;
            t.path_changes = st.path_changes;
            t.reconnects = st.reconnects;
            t.encoder_drops = st.encode_drops;
            if (hs.offset != null) t.flags |= c.TELECONS_TELEMETRY_CLOCK_SYNCED;
            snap = hs.tele.snapshot();
            const ha: ?*apps.HostAudio = switch (s.app) {
                .host => |*a| a.audio,
                .member => if (s.run) |r| r.app.audio else null,
                .client => null,
            };
            if (ha) |au| {
                t.audio = 1;
                t.audio_frames = au.stats.frames;
                t.audio_packets = au.stats.datagrams;
                t.audio_errors = au.stats.errors;
            }
        },
        .client => |*a| {
            const st = a.s.stats;
            const ov = a.s.overlay(now);
            t.rtt_us = ov.rtt_us;
            t.frames = st.frames_presented;
            t.frames_lost = st.frames_lost;
            t.freezes = a.s.freeze.stats.freezes;
            t.longest_gap_us = a.s.freeze.stats.longest_gap_us;
            t.input_events = st.input_events;
            t.path_changes = st.path_changes;
            t.reconnects = st.reconnects;
            if (ov.clock_synced) t.flags |= c.TELECONS_TELEMETRY_CLOCK_SYNCED;
            snap = ov.telemetry;
            if (a.audio) |au| {
                t.audio = 1;
                t.audio_frames = au.stats.rendered;
                t.audio_packets = au.stats.received;
                t.audio_errors = au.stats.errors;
                const rx = au.bufferStats();
                t.audio_concealed = rx.concealed;
                t.audio_late = rx.late;
                t.audio_buffer_us = au.targetUs();
            }
            if (s.app_audio) |aa| {
                t.audio_played = aa.played.load(.monotonic);
                t.audio_underruns = aa.underruns.load(.monotonic);
                t.audio_buffer_us += @intCast(aa.cushion.load(.monotonic) * 1_000_000 / api.audio_rate);
            }
        },
    }
    for (snap.stages, 0..) |st, i| t.stages[i] = stageOut(st);
    if (!writeOut(c.telecons_telemetry, o, t)) return invalid("out.struct_size is too small");
    return ok;
}

// ---------------------------------------------------------------------------
// Loopback

const Loopback = struct {
    magic: u32 = magic,
    mu: Io.Mutex = .init,
    net: *simnet.Net,
    t: Micros = 0,
    host: ?*Session = null,
    client: ?*Session = null,

    fn lock(l: *Loopback) void {
        l.mu.lockUncancelable(io());
    }
    fn unlock(l: *Loopback) void {
        l.mu.unlock(io());
    }
};

fn loopbackOf(p: ?*c.telecons_loopback) ?*Loopback {
    const l: *Loopback = @ptrCast(@alignCast(p orelse return null));
    return if (l.magic == magic) l else null;
}

pub export fn telecons_loopback_create(config: ?*const c.telecons_loopback_config, out: ?*?*c.telecons_loopback) Status {
    const o = out orelse return invalid("out is NULL");
    o.* = null;
    const cfg = readIn(c.telecons_loopback_config, config) orelse return invalid("config is NULL or struct_size is too small");
    const profile: simrun.Profile = switch (cfg.profile) {
        c.TELECONS_PROFILE_CLEAN => .clean,
        c.TELECONS_PROFILE_LAN => .lan,
        c.TELECONS_PROFILE_WAN => .wan,
        else => return invalid("unknown profile"),
    };
    const net = gpa.create(simnet.Net) catch return fail(c.TELECONS_ERR_NO_MEMORY, "out of memory", .{});
    net.init(gpa, .{ .seed = if (cfg.seed != 0) cfg.seed else 1, .a_to_b = profile.link(), .b_to_a = profile.link() }) catch {
        gpa.destroy(net);
        return fail(c.TELECONS_ERR_NO_MEMORY, "out of memory", .{});
    };
    const l = gpa.create(Loopback) catch {
        net.deinit();
        gpa.destroy(net);
        return fail(c.TELECONS_ERR_NO_MEMORY, "out of memory", .{});
    };
    l.* = .{ .net = net };
    o.* = @ptrCast(l);
    return ok;
}

pub export fn telecons_loopback_destroy(p: ?*c.telecons_loopback) void {
    const l = loopbackOf(p) orelse return;
    // Sessions still on it are the caller's bug; free them with their endpoints' locks.
    if (l.host) |s| releaseSession(s);
    if (l.client) |s| releaseSession(s);
    l.net.deinit();
    gpa.destroy(l.net);
    l.magic = 0;
    gpa.destroy(l);
}

pub export fn telecons_loopback_now(p: ?*c.telecons_loopback) i64 {
    const l = loopbackOf(p) orelse return invalid("not a loopback");
    l.lock();
    defer l.unlock();
    return l.t;
}

const loop_step_us: Micros = 250;

pub export fn telecons_loopback_advance(p: ?*c.telecons_loopback, us: i64) Status {
    const l = loopbackOf(p) orelse return invalid("not a loopback");
    if (us < 0) return invalid("us is negative");
    l.lock();
    defer l.unlock();
    const end = l.t + us;
    while (l.t < end) {
        l.t = @min(l.t + loop_step_us, end);
        l.net.runUntil(l.t) catch return fail(c.TELECONS_ERR_INTERNAL, "the simulated network failed", .{});
        for ([_]?*Session{ l.host, l.client }) |maybe| if (maybe) |s| {
            s.ep.lock();
            defer s.ep.unlock();
            if (!s.ended_sent) {
                s.tick();
                check(s);
            }
        };
    }
    return ok;
}

pub export fn telecons_host_listen_loopback(h: ?*c.telecons_host, lp: ?*c.telecons_loopback, out: ?*?*c.telecons_session) Status {
    const e = hostOf(h) orelse return invalid("not a host");
    const l = loopbackOf(lp) orelse return invalid("not a loopback");
    if (out) |o| o.* = null;
    l.lock();
    defer l.unlock();
    e.lock();
    defer e.unlock();
    if (l.host != null) return fail(c.TELECONS_ERR_STATE, "a host is already on this loopback", .{});
    if (e.hc.backend == c.TELECONS_BACKEND_SYSTEM) return fail(c.TELECONS_ERR_UNSUPPORTED, "the loopback runs in virtual time: system backends need iroh", .{});
    if (e.activeSession()) return fail(c.TELECONS_ERR_STATE, "the host already has a session", .{});
    const s = newHostSession(e, l.net.pipeFor(.a), l.net.streamFor(.a), .{ .loopback = l }, l, null, .full) catch |err| return sessionError(err);
    e.sessions.append(gpa, s) catch {
        s.deinit();
        return fail(c.TELECONS_ERR_NO_MEMORY, "out of memory", .{});
    };
    l.host = s;
    if (out) |o| o.* = @ptrCast(s);
    return ok;
}

pub export fn telecons_client_connect_loopback(h: ?*c.telecons_client, lp: ?*c.telecons_loopback, out: ?*?*c.telecons_session) Status {
    const e = clientOf(h) orelse return invalid("not a client");
    const l = loopbackOf(lp) orelse return invalid("not a loopback");
    if (out) |o| o.* = null;
    l.lock();
    defer l.unlock();
    e.lock();
    defer e.unlock();
    if (l.client != null) return fail(c.TELECONS_ERR_STATE, "a client is already on this loopback", .{});
    if (e.cc.backend == c.TELECONS_BACKEND_SYSTEM) return fail(c.TELECONS_ERR_UNSUPPORTED, "the loopback runs in virtual time: system backends need iroh", .{});
    if (e.activeSession()) return fail(c.TELECONS_ERR_STATE, "the client already has a session", .{});
    const s = newClientSession(e, l.net.pipeFor(.b), l.net.streamFor(.b), .{ .loopback = l }, l) catch |err| return sessionError(err);
    e.sessions.append(gpa, s) catch {
        s.deinit();
        return fail(c.TELECONS_ERR_NO_MEMORY, "out of memory", .{});
    };
    l.client = s;
    if (out) |o| o.* = @ptrCast(s);
    return ok;
}

// ---------------------------------------------------------------------------
// iroh: listen, connect, pairing

fn noIroh() Status {
    return fail(c.TELECONS_ERR_UNSUPPORTED, "this build has no iroh transport (TELECONS_FEATURE_IROH)", .{});
}

fn irohErr(comptime what: []const u8) Status {
    if (!options.iroh) return noIroh();
    return fail(c.TELECONS_ERR_TRANSPORT, what ++ ": {s}", .{iroh.lastError()});
}

/// Bind the endpoint's iroh endpoint once (lock held).
fn bindIroh(e: *Endpoint) Status {
    if (!options.iroh) return noIroh();
    if (e.net.ep != null) return ok;
    pair_cmd.initIroh() catch return irohErr("iroh init");
    const any_relay = e.relay_mode != c.TELECONS_RELAY_DISABLED;
    const ep = iroh.Endpoint.bind(.{
        .secret_key = &e.identity.secret,
        .alpn = if (e.role == .host) pair_cmd.alpn else "",
        .relay_mode = switch (e.relay_mode) {
            c.TELECONS_RELAY_DEFAULT => .default,
            c.TELECONS_RELAY_CUSTOM => .custom_only,
            else => .disabled,
        },
        .relay_urls = if (e.relay_url) |u| u.ptr else null,
        .relay_ca_pem = if (e.relay_ca) |t| t.ptr else null,
        .bind_addr = if (e.bind_addr) |b| b.ptr else if (any_relay) "0.0.0.0:0" else "127.0.0.1:0",
    }) catch return irohErr("bind");
    if (any_relay) ep.online(15_000) catch {};
    e.net.ep = ep;
    return ok;
}

pub export fn telecons_host_listen(h: ?*c.telecons_host) Status {
    const e = hostOf(h) orelse return invalid("not a host");
    if (!options.iroh) return noIroh();
    e.lock();
    defer e.unlock();
    if (e.net.accept != null) return fail(c.TELECONS_ERR_STATE, "already listening", .{});
    const st = bindIroh(e);
    if (st != ok) return st;
    e.net.accept = io().concurrent(acceptLoop, .{e}) catch return fail(c.TELECONS_ERR_INTERNAL, "cannot start the accept thread", .{});
    return ok;
}

fn addrTicket(e: *Endpoint, buf: []u8) ![]u8 {
    var abuf: [4096]u8 = undefined;
    const addr = try e.net.ep.?.ticket(&abuf);
    return (pair.Ticket{ .host_id = e.identity.id, .addr = addr }).encode(buf);
}

pub export fn telecons_host_ticket(h: ?*c.telecons_host, buf: ?[*]u8, cap: usize, len: ?*usize) Status {
    const e = hostOf(h) orelse return invalid("not a host");
    if (!options.iroh) return noIroh();
    e.lock();
    defer e.unlock();
    if (e.net.ep == null) return fail(c.TELECONS_ERR_STATE, "call telecons_host_listen first", .{});
    var tb: [pair.ticket.max_text]u8 = undefined;
    const t = addrTicket(e, &tb) catch return irohErr("ticket");
    return outStr(t, buf, cap, len);
}

fn peerEvent(ty: u32, id: *const pair.Id, name: []const u8, code: i32) c.telecons_event {
    var ev = std.mem.zeroes(c.telecons_event);
    ev.type = ty;
    ev.code = code;
    fixedStr(&ev.peer_id, &pair.id.toHex(id));
    fixedStr(&ev.peer_name, name);
    return ev;
}

/// The host's accept thread: pairing requests while a window is open, and session
/// admission, each connection on its own task with a total budget (`pair_cmd.ConnTasks`),
/// so one peer that connects and stalls holds up no one else. One session at a time.
fn acceptLoop(e: *Endpoint) void {
    if (!options.iroh) return;
    const tasks = gpa.create(pair_cmd.ConnTasks) catch return;
    tasks.* = .{ .io = io() };
    e.net.tasks = tasks;
    while (!e.net.stopping.load(.acquire)) {
        closeWindowIfDone(e);
        const conn = e.net.ep.?.accept(200) catch |err| switch (err) {
            error.Closed => return,
            else => continue,
        };
        if (!tasks.spawn(connTask, .{ e, conn })) conn.deinit(pair_cmd.close_busy);
    }
}

fn connTask(e: *Endpoint, conn: iroh.Conn) void {
    defer e.net.tasks.?.done();
    handleConn(e, conn) catch {
        conn.deinit(0);
    };
}

fn closeWindowIfDone(e: *Endpoint) void {
    if (!options.iroh) return;
    e.lock();
    defer e.unlock();
    if (e.net.window) |*w| {
        const now = wallNow();
        if (w.isOpen(now)) return;
        // Full only because a pairing awaits its confirm: keep it until that settles.
        if (w.pending > 0 and now < w.deadline_us and w.attempts_left > 0) return;
        var ev = std.mem.zeroes(c.telecons_event);
        ev.type = c.TELECONS_EVENT_PAIR_CLOSED;
        ev.code = @intCast(e.net.paired_in_window);
        e.push(ev);
        e.net.window = null;
        e.net.window_gen +%= 1;
    }
}

/// `pairing.Guard` over the endpoint's lock and the window an exchange started on.
const WindowGuard = struct {
    e: *Endpoint,
    gen: u64,

    fn guard(g: *WindowGuard) pairing.Guard {
        return .{ .ctx = g, .enter = enter, .leave = leave };
    }
    fn enter(ctx: *anyopaque) bool {
        const g: *WindowGuard = @ptrCast(@alignCast(ctx));
        g.e.lock();
        return g.e.net.window != null and g.e.net.window_gen == g.gen;
    }
    fn leave(ctx: *anyopaque) void {
        const g: *WindowGuard = @ptrCast(@alignCast(ctx));
        g.e.unlock();
    }
};

fn handleConn(e: *Endpoint, conn: iroh.Conn) !void {
    const peer_id = try pair_cmd.remoteId(conn);
    const budget = pair_cmd.IrohStream.pair_budget_ms;
    var s: pair_cmd.IrohStream = .withBudget(try conn.acceptBi(budget), budget);
    var f: ex.Framer = .{};
    var mb: [ex.max_message]u8 = undefined;
    const first = (pair_cmd.readFirst(s.stream(), &f, &mb) catch null) orelse {
        s.close();
        return error.Protocol;
    };
    switch (ex.classify(first)) {
        .pair => {
            // Deferred in this order so the stream closes first: `close` waits for the
            // client to finish its side, so the last message gets there and the client
            // sees the end of the stream, not a closed connection.
            defer conn.deinit(0);
            defer s.close();
            var nonce: ex.Nonce = undefined;
            io().random(&nonce);
            var seed: ex.Seed = undefined;
            io().random(&seed);
            // No window open: a closed one, so the client hears "not pairing right now".
            var closed: ex.Window = .{ .deadline_us = 0 };
            e.lock();
            var wg: WindowGuard = .{ .e = e, .gen = e.net.window_gen };
            const window: *ex.Window = if (e.net.window) |*w| w else &closed;
            const shared = e.net.window != null;
            e.unlock();
            var hs = ex.Host.init(window, e.identity.id, peer_id, nonce, seed, e.name);
            const out = pairing.serveHost(s.stream(), &f, &hs, first, &wallNow, if (shared) wg.guard() else null) catch return;
            e.lock();
            defer e.unlock();
            switch (out) {
                .paired => |pd| {
                    e.reloadAllow();
                    e.allow.put(.{ .id = pd.peer_id, .paired_unix_s = pair_cmd.unixNow(io()), .name = pd.name() }) catch {};
                    e.saveAllow();
                    e.net.paired_in_window += 1;
                    e.push(peerEvent(c.TELECONS_EVENT_PAIRED, &pd.peer_id, pd.name(), 0));
                },
                .failed => |why| e.push(peerEvent(c.TELECONS_EVENT_PAIR_FAILED, &peer_id, "", switch (why) {
                    .bad_proof, .locked => c.TELECONS_PAIR_FAIL_BAD_PROOF,
                    .expired, .no_window => c.TELECONS_PAIR_FAIL_EXPIRED,
                    else => c.TELECONS_PAIR_FAIL_OTHER,
                })),
            }
        },
        .admit => {
            e.lock();
            e.reloadAllow();
            const paired = e.allow.contains(&peer_id);
            const need = e.flags & c.TELECONS_HOST_INSECURE_NO_PAIRING == 0;
            // A client of a live session coming back on a new connection (it dropped):
            // it keeps its session, so it does not count against max_clients.
            const back = liveLink(e, &peer_id) != null;
            const busy = !back and e.full();
            const name = if (e.allow.get(&peer_id)) |d| d.name else "";
            var name_buf: [64]u8 = undefined;
            const nm = name_buf[0..@min(name.len, name_buf.len)];
            @memcpy(nm, name[0..nm.len]);
            const allowed = (paired or !need) and !busy;
            if (allowed and !back) e.net.admitting += 1;
            e.unlock();
            var o: ex.Out = .{};
            s.stream().write(ex.admitReply(&o, allowed)) catch {};
            s.close();
            if (!allowed) {
                conn.deinit(pair_cmd.close_not_paired);
                e.lock();
                defer e.unlock();
                e.push(peerEvent(c.TELECONS_EVENT_REFUSED, &peer_id, "", if (busy) 1 else 0));
                return;
            }
            if (back) {
                e.lock();
                defer e.unlock();
                // Its session may have ended meanwhile: then the connection goes unused.
                if (liveLink(e, &peer_id)) |n| n.link.offer(conn) else conn.deinit(0);
                return;
            }
            defer {
                e.lock();
                e.net.admitting -= 1;
                e.unlock();
            }
            // It owns `conn` from here, also when it fails (the backend did not
            // open): the client's session then ends with the connection.
            startIrohSession(e, conn, if (nm.len > 0) nm else "client", peer_id, null) catch {};
        },
        .invalid => {
            s.close();
            return error.Protocol;
        },
    }
}

/// A session over `conn` on its own threads. Owns `conn` from here (also on failure).
/// The link of a session with `peer` that has not ended, if any. Under the endpoint lock.
fn liveLink(e: *Endpoint, peer: *const pair.Id) ?*NetLink {
    for (e.sessions.items) |x| switch (x.transport) {
        .iroh => |n| if (std.mem.eql(u8, &n.peer, peer) and !x.ended()) return n,
        else => {},
    };
    return null;
}

/// `peer` is the far end's endpoint id; `addr` (client) is where it dials again after a drop.
fn startIrohSession(e: *Endpoint, conn: iroh.Conn, peer_name: []const u8, peer: pair.Id, addr: ?[]const u8) !void {
    if (!options.iroh) unreachable;
    const n = try NetLink.create(e, conn, peer, addr);
    e.lock();
    defer e.unlock();
    if (e.role == .host and e.multiUser()) {
        last_started = joinMulti(e, n, peer_name) catch |err| {
            n.destroy();
            return err;
        };
        return;
    }
    const s = (if (e.role == .host)
        newHostSession(e, n.link.packetPipe(), n.link.controlStream(), .{ .iroh = n }, null, peer, e.allow.perms(&peer) orelse .full)
    else
        newClientSession(e, n.link.packetPipe(), n.link.controlStream(), .{ .iroh = n }, null)) catch |err| {
        n.destroy();
        return err;
    };
    e.sessions.append(gpa, s) catch |err| {
        s.deinit();
        return err;
    };
    s.runner = io().concurrent(runSession, .{s}) catch |err| {
        _ = e.sessions.pop();
        s.deinit();
        return err;
    };
    last_started = s;
}

/// The session `startIrohSession` made last (the client's connect returns it).
threadlocal var last_started: ?*Session = null;

// ---------------------------------------------------------------------------
// Multi-user hosts (max_clients > 1): one capture and encode for every member
// (app/multi_host.zig, spec/multi-user-v0.md)

/// A multi-user stream: the backend, the `MultiHostApp` and its threads, and the member
/// sessions. Starts with its first member; when every member has left the threads stop,
/// and the next client starts a new one. Freed once the app released every member.
const MultiRun = struct {
    ep: *Endpoint,
    app: multi_host.MultiHostApp,
    injector: AppInjector = undefined,
    members: std.ArrayList(*Session) = .empty,
    runner: ?Io.Future(void) = null,
    stop: std.atomic.Value(bool) = .init(false),
    /// The threads returned (every member left, or `stop`).
    finished: bool = false,
    /// Who held input when last reported.
    last_owner: ?u16 = null,

    fn memberById(r: *MultiRun, id: u16) ?*Session {
        for (r.members.items) |s| if (s.app.member.id == id and !s.released) return s;
        return null;
    }

    fn deinit(r: *MultiRun) void {
        const be = r.app.be;
        r.app.deinit();
        be.deinit();
        for (r.members.items) |s| s.deinit();
        r.members.deinit(gpa);
        gpa.destroy(r);
    }
};

/// Admit a client into the endpoint's current run, starting one if there is none (lock held).
fn joinMulti(e: *Endpoint, n: *NetLink, name: []const u8) !*Session {
    if (!options.iroh) unreachable;
    var fresh = false;
    const run = if (e.net.run) |r| r else blk: {
        const r = try newRun(e);
        fresh = true;
        break :blk r;
    };
    errdefer if (fresh) run.deinit();
    // Room first, so nothing fails once the peer is in.
    try run.members.ensureUnusedCapacity(gpa, 1);
    try e.sessions.ensureUnusedCapacity(gpa, 1);
    const s = try gpa.create(Session);
    errdefer gpa.destroy(s);
    const perms: pair.allowlist.Perms = e.allow.perms(&n.peer) orelse .full;
    s.* = .{ .ep = e, .app = undefined, .run = run, .transport = .{ .iroh = n }, .clock = run.app.be.clock, .clip = .init(gpa), .peer = n.peer, .perms = perms };
    errdefer s.clip.deinit();
    // The member's clipboard syncs only with the clipboard permission.
    if (perms.clipboard) if (try sessionClipboard(s)) |cb| {
        s.clip_sync = .{ .cb = cb, .interval_us = 50_000 };
    };
    errdefer if (s.sys_clip) |*y| y.close();
    // A member may take control only with the input permission.
    const peer = run.app.m.addPeer(n.link.packetPipe(), n.link.controlStream(), name, perms.input) catch |err| return switch (err) {
        error.Full => error.Busy,
        else => err,
    };
    s.app = .{ .member = peer };
    run.members.appendAssumeCapacity(s);
    e.sessions.appendAssumeCapacity(s);
    if (fresh) {
        run.runner = io().concurrent(runMulti, .{run}) catch |err| {
            _ = e.sessions.pop();
            _ = run.members.pop();
            return err;
        };
        e.net.run = run;
    }
    return s;
}

fn newRun(e: *Endpoint) !*MultiRun {
    const cfg = e.hc;
    var be: api.HostBackend = undefined;
    if (cfg.backend == c.TELECONS_BACKEND_SYSTEM) {
        be = try system.openHost(gpa, .{ .audio = cfg.flags & c.TELECONS_HOST_NO_AUDIO == 0, .state_dir = e.state_path });
    } else if (e.app_src) |a| {
        be = a.backend(api.clockFn(wallNow), cfg.flags & c.TELECONS_HOST_NO_AUDIO == 0);
    } else {
        const sh = synthetic.openHost(gpa, .{
            .clock = api.clockFn(wallNow),
            .sleeper = wallSleep,
            .width = if (cfg.width != 0) cfg.width else 640,
            .height = if (cfg.height != 0) cfg.height else 360,
            .audio = cfg.flags & c.TELECONS_HOST_NO_AUDIO == 0,
        }) catch return error.OutOfMemory;
        be = sh.backend();
    }
    errdefer be.deinit();
    const r = try gpa.create(MultiRun);
    errdefer gpa.destroy(r);
    r.* = .{ .ep = e, .app = undefined };
    if (cfg.flags & c.TELECONS_HOST_APP_INPUT != 0) {
        r.injector = .{ .run = r, .clock = be.clock, .ep = e };
        be.input = api.bind(api.InputInjector, AppInjector, &r.injector);
    }
    const codec = pickCodec(be.encoder.caps(), cfg.codec) orelse return error.Unsupported;
    r.app = multi_host.MultiHostApp.init(gpa, be, hostOptions(cfg, codec, null, null), .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unsupported => error.Unsupported,
        else => error.Backend,
    };
    return r;
}

/// A run's threads: network here, capture+encode on their own, until every member left.
fn runMulti(r: *MultiRun) void {
    const e = r.ep;
    const lock: apps.Lock = .{ .mu = &e.mu, .io = io() };
    r.app.runThreadedWith(io(), lock, .{ .ctx = r, .f = multiHook }, &r.stop) catch {};
    e.lock();
    defer e.unlock();
    multiHook(r);
    r.finished = true;
    if (options.iroh) if (e.net.run == r) {
        e.net.run = null;
    };
}

/// After every network step (lock held): members' clipboards, events, the input owner.
fn multiHook(p: *anyopaque) void {
    const r: *MultiRun = @ptrCast(@alignCast(p));
    const now = r.app.be.clock.now();
    for (r.members.items) |s| {
        const peer = s.app.member;
        if (s.clip_sync) |*y| if (!peer.left) y.pump(gpa, &peer.s.control, now);
        if (!s.released) check(s);
    }
    const owner = r.app.m.roster.owner;
    if (r.last_owner == null or r.last_owner.? != owner) {
        r.last_owner = owner;
        var ev = std.mem.zeroes(c.telecons_event);
        ev.type = c.TELECONS_EVENT_INPUT_OWNER;
        ev.session = @ptrCast(r.memberById(owner));
        ev.code = owner;
        ev.time_us = now;
        // Only changes after the first member's arrival are news.
        if (r.members.items.len > 0 and r.app.m.stats.joins > 0) r.ep.push(ev);
    }
}

fn releaseMember(s: *Session) void {
    const e = s.ep;
    const r = s.run.?;
    e.lock();
    if (!s.ended()) s.closeNow();
    s.released = true;
    removeSession(e, s);
    var all = true;
    for (r.members.items) |m| if (!m.released) {
        all = false;
    };
    e.unlock();
    if (!all) return;
    // The last handle: stop the threads (if they still run) and free the run.
    r.stop.store(true, .release);
    if (r.runner) |*f| f.await(io());
    e.lock();
    if (options.iroh) if (e.net.run == r) {
        e.net.run = null;
    };
    e.unlock();
    r.deinit();
}

pub export fn telecons_host_pair_begin(h: ?*c.telecons_host, config: ?*const c.telecons_pair_config, info: ?*c.telecons_pair_info) Status {
    const e = hostOf(h) orelse return invalid("not a host");
    if (!options.iroh) return noIroh();
    const cfg = readIn(c.telecons_pair_config, config) orelse return invalid("config is NULL or struct_size is too small");
    const out = info orelse return invalid("info is NULL");
    if (out.struct_size < @sizeOf(c.telecons_pair_info)) return invalid("info.struct_size is too small");
    if (cfg.method > c.TELECONS_PAIR_PIN_ONLY) return invalid("unknown pairing method");
    e.lock();
    defer e.unlock();
    if (e.net.ep == null or e.net.accept == null) return fail(c.TELECONS_ERR_STATE, "call telecons_host_listen first", .{});
    var rnd: [32]u8 = undefined;
    io().random(&rnd);
    const pin = while (true) {
        if (pair.pin.fromRandom(rnd[16..32])) |p| break p;
        io().random(rnd[16..32]);
    };
    const seconds: u32 = if (cfg.seconds != 0) cfg.seconds else 120;
    const window: ex.Window = .{
        .secret = if (cfg.method == c.TELECONS_PAIR_PIN_ONLY) null else rnd[0..16].*,
        .pin = if (cfg.method == c.TELECONS_PAIR_QR_ONLY) null else pin,
        .deadline_us = wallNow() + @as(Micros, seconds) * std.time.us_per_s,
        .pairings_left = @intCast(@min(@max(cfg.pairings, 1), 255)),
    };
    var abuf: [4096]u8 = undefined;
    const addr = e.net.ep.?.ticket(&abuf) catch return irohErr("ticket");
    var r = std.mem.zeroes(c.telecons_pair_info);
    r.seconds = seconds;
    var tb: [pair.ticket.max_text]u8 = undefined;
    const at = (pair.Ticket{ .host_id = e.identity.id, .addr = addr }).encode(&tb) catch return fail(c.TELECONS_ERR_INTERNAL, "ticket too long", .{});
    if (at.len >= r.addr_ticket.len) return fail(c.TELECONS_ERR_INTERNAL, "ticket too long", .{});
    fixedStr(&r.addr_ticket, at);
    if (window.secret) |sec| {
        const expires = pair_cmd.unixNow(io()) + seconds;
        const qt = (pair.Ticket{ .host_id = e.identity.id, .secret = sec, .expires_unix_s = expires, .addr = addr }).encode(&tb) catch return fail(c.TELECONS_ERR_INTERNAL, "ticket too long", .{});
        if (qt.len >= r.qr_ticket.len) return fail(c.TELECONS_ERR_INTERNAL, "ticket too long", .{});
        fixedStr(&r.qr_ticket, qt);
    }
    if (window.pin) |p| fixedStr(&r.pin, &p);
    e.net.window = window;
    e.net.window_gen +%= 1;
    e.net.paired_in_window = 0;
    _ = writeOut(c.telecons_pair_info, out, r);
    return ok;
}

pub export fn telecons_host_set_permissions(h: ?*c.telecons_host, peer_id: ?[*:0]const u8, perms: u32) Status {
    const e = hostOf(h) orelse return invalid("not a host");
    const text = peer_id orelse return invalid("peer_id is NULL");
    const id = pair.id.parseHex(std.mem.span(text)) orelse return invalid("peer_id is not a 64 hex digit endpoint ID");
    if (perms & ~@as(u32, c.TELECONS_PERM_ALL) != 0) return invalid("unknown permission bits");
    const p: pair.allowlist.Perms = .{ .input = perms & c.TELECONS_PERM_INPUT != 0, .clipboard = perms & c.TELECONS_PERM_CLIPBOARD != 0 };
    e.lock();
    defer e.unlock();
    e.reloadAllow();
    for (e.allow.entries.items) |*entry| {
        if (!std.mem.eql(u8, &entry.id, &id)) continue;
        entry.perms = p;
        e.saveAllow();
        // Its live session follows: input at once, the clipboard from the next channel
        // (a multi-user member: whether it may take control, at once).
        for (e.sessions.items) |s| if (s.peer) |sp| if (std.mem.eql(u8, &sp, &id)) {
            @atomicStore(pair.allowlist.Perms, &s.perms, p, .release);
            switch (s.app) {
                .member => |m| if (s.run) |r| if (r.app.m.roster.find(m.id)) |mem| {
                    mem.may_control = p.input;
                    if (!p.input) r.app.m.roster.request(m.id, false);
                },
                else => {},
            }
        };
        return ok;
    }
    return fail(c.TELECONS_ERR_REFUSED, "{s} is not paired with this host", .{&pair.id.short(&id)});
}

pub export fn telecons_host_pair_end(h: ?*c.telecons_host) Status {
    const e = hostOf(h) orelse return invalid("not a host");
    if (!options.iroh) return noIroh();
    e.lock();
    defer e.unlock();
    if (e.net.window == null) return ok;
    e.net.window = null;
    e.net.window_gen +%= 1;
    var ev = std.mem.zeroes(c.telecons_event);
    ev.type = c.TELECONS_EVENT_PAIR_CLOSED;
    ev.code = @intCast(e.net.paired_in_window);
    e.push(ev);
    return ok;
}

/// Decode a ticket: a telecons ticket ("TELECONS1:...") gives the host's ID and iroh address,
/// anything else is taken as a bare iroh address.
const Target = struct { host_id: ?pair.Id, addr: [:0]u8, secret: ?[pair.ticket.secret_len]u8, expired: bool };

fn decodeTicket(text: []const u8) !Target {
    const t = std.mem.trim(u8, text, " \r\n\t");
    if (std.mem.startsWith(u8, t, "TELECONS")) {
        var scratch: [pair.ticket.max_binary]u8 = undefined;
        const tk = try pair.Ticket.decode(t, &scratch);
        return .{ .host_id = tk.host_id, .addr = try gpa.dupeSentinel(u8, tk.addr, 0), .secret = tk.secret, .expired = tk.expired(pair_cmd.unixNow(io())) };
    }
    return .{ .host_id = null, .addr = try gpa.dupeSentinel(u8, t, 0), .secret = null, .expired = false };
}

pub export fn telecons_client_connect(h: ?*c.telecons_client, ticket: ?[*:0]const u8, timeout_ms: u32, out: ?*?*c.telecons_session) Status {
    const e = clientOf(h) orelse return invalid("not a client");
    if (out) |o| o.* = null;
    const text = span(ticket) orelse return invalid("ticket is NULL");
    if (!options.iroh) return noIroh();
    {
        e.lock();
        defer e.unlock();
        if (e.activeSession()) return fail(c.TELECONS_ERR_STATE, "the client already has a session", .{});
        const st = bindIroh(e);
        if (st != ok) return st;
    }
    const tg = decodeTicket(text) catch return invalid("not a telecons or iroh ticket");
    defer gpa.free(tg.addr);
    const conn = e.net.ep.?.connect(tg.addr, pair_cmd.alpn, if (timeout_ms != 0) timeout_ms else 30_000) catch |err| return switch (err) {
        error.Timeout => fail(c.TELECONS_ERR_TIMEOUT, "connect: {s}", .{iroh.lastError()}),
        else => irohErr("connect"),
    };
    const rid = pair_cmd.remoteId(conn) catch {
        conn.deinit(0);
        return irohErr("remote id");
    };
    if (tg.host_id) |want| if (!std.mem.eql(u8, &want, &rid)) {
        conn.deinit(0);
        return fail(c.TELECONS_ERR_REFUSED, "the host at that address is not the one in the ticket", .{});
    };
    {
        e.lock();
        e.reloadAllow();
        const paired = e.allow.contains(&rid);
        e.unlock();
        if (e.flags & c.TELECONS_CLIENT_INSECURE_NO_PAIRING == 0 and !paired) {
            conn.deinit(0);
            return fail(c.TELECONS_ERR_REFUSED, "host {s} is not paired with this device", .{&pair.id.short(&rid)});
        }
    }
    // Admission (spec/pairing-v0.md): the host says whether this client may have a session.
    var s: pair_cmd.IrohStream = .{ .s = conn.openBi(5_000) catch {
        conn.deinit(0);
        return irohErr("open stream");
    } };
    const refused = pairing.requestAdmission(s.stream()) catch {
        s.close();
        conn.deinit(0);
        return irohErr("admission");
    };
    s.close();
    if (refused) |why| {
        conn.deinit(0);
        return fail(c.TELECONS_ERR_REFUSED, "the host refused the session: {s}", .{pairing.reasonText(why)});
    }
    // A ticket for a paired host that carries a new address (the host restarted on
    // another port or network): save it, so the paired-host list's ticket reaches it next
    // time. The host's ID was checked against the ticket above.
    if (tg.host_id != null) rememberAddress(e, &rid, tg.addr);
    last_started = null;
    startIrohSession(e, conn, "", rid, tg.addr) catch |err| return sessionError(switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unsupported => error.Unsupported,
        else => error.Backend,
    });
    if (out) |o| o.* = @ptrCast(last_started);
    return ok;
}

pub export fn telecons_client_pair(h: ?*c.telecons_client, ticket: ?[*:0]const u8, pin_text: ?[*:0]const u8) Status {
    const e = clientOf(h) orelse return invalid("not a client");
    const text = span(ticket) orelse return invalid("ticket is NULL");
    if (!options.iroh) return noIroh();
    const tg = decodeTicket(text) catch return invalid("not a telecons pairing ticket");
    defer gpa.free(tg.addr);
    const host_id = tg.host_id orelse return invalid("not a telecons pairing ticket");
    if (tg.expired) return fail(c.TELECONS_ERR_REFUSED, "the ticket has expired; start pairing on the host again", .{});
    const cred: ex.Credential = if (tg.secret) |sec| .{ .ticket_secret = sec } else blk: {
        const p = pair.pin.parse(span(pin_text) orelse "") orelse return invalid("this ticket has no secret: give the host's PIN");
        break :blk .{ .pin = p };
    };
    {
        e.lock();
        defer e.unlock();
        const st = bindIroh(e);
        if (st != ok) return st;
    }
    const conn = e.net.ep.?.connect(tg.addr, pair_cmd.alpn, 30_000) catch |err| return switch (err) {
        error.Timeout => fail(c.TELECONS_ERR_TIMEOUT, "connect: {s}", .{iroh.lastError()}),
        else => irohErr("connect"),
    };
    defer conn.deinit(0);
    const rid = pair_cmd.remoteId(conn) catch return irohErr("remote id");
    if (!std.mem.eql(u8, &rid, &host_id)) return fail(c.TELECONS_ERR_REFUSED, "the host at that address is not the one in the ticket", .{});
    var s: pair_cmd.IrohStream = .{ .s = conn.openBi(10_000) catch return irohErr("open stream") };
    defer s.close();
    var nonce: ex.Nonce = undefined;
    io().random(&nonce);
    var seed: ex.Seed = undefined;
    io().random(&seed);
    var cl = ex.Client.init(host_id, e.identity.id, nonce, seed, cred, e.name);
    const result = pairing.runClient(s.stream(), &cl) catch return irohErr("pairing");
    switch (result) {
        .paired => |pd| {
            e.lock();
            defer e.unlock();
            e.reloadAllow();
            e.allow.put(.{ .id = host_id, .paired_unix_s = pair_cmd.unixNow(io()), .name = pd.name(), .addr = tg.addr }) catch return fail(c.TELECONS_ERR_NO_MEMORY, "out of memory", .{});
            e.saveAllow();
            return ok;
        },
        .failed => |why| return fail(c.TELECONS_ERR_REFUSED, "pairing failed: {s}", .{pairing.reasonText(why)}),
    }
}

fn rememberAddress(e: *Endpoint, id: *const pair.Id, addr: []const u8) void {
    e.lock();
    defer e.unlock();
    e.reloadAllow();
    const old = e.allow.get(id) orelse return;
    if (std.mem.eql(u8, old.addr, addr)) return;
    e.allow.put(.{ .id = old.id, .paired_unix_s = old.paired_unix_s, .name = old.name, .addr = addr, .perms = old.perms }) catch return;
    e.saveAllow();
}

pub export fn telecons_client_paired_hosts(h: ?*c.telecons_client, out: ?[*]c.telecons_paired_host, cap: usize, count: ?*usize) Status {
    const e = clientOf(h) orelse return invalid("not a client");
    if (count) |n| n.* = 0;
    if (cap > 0 and out == null) return invalid("out is NULL");
    e.lock();
    defer e.unlock();
    const items = e.allow.entries.items;
    if (count) |n| n.* = items.len;
    for (items[0..@min(items.len, cap)], 0..) |entry, i| {
        var o = std.mem.zeroes(c.telecons_paired_host);
        o.paired_unix_s = entry.paired_unix_s;
        fixedStr(&o.id, &pair.id.toHex(&entry.id));
        fixedStr(&o.name, entry.name);
        if (entry.addr.len > 0) {
            var tb: [pair.ticket.max_text]u8 = undefined;
            if ((pair.Ticket{ .host_id = entry.id, .addr = entry.addr }).encode(&tb)) |t| fixedStr(&o.ticket, t) else |_| {}
        }
        out.?[i] = o;
    }
    return ok;
}

pub export fn telecons_client_forget_host(h: ?*c.telecons_client, host_id: ?[*:0]const u8) Status {
    const e = clientOf(h) orelse return invalid("not a client");
    const text = host_id orelse return invalid("host_id is NULL");
    const id = pair.id.parseHex(std.mem.span(text)) orelse return invalid("host_id is not a 64 hex digit endpoint ID");
    e.lock();
    defer e.unlock();
    e.reloadAllow();
    if (!e.allow.remove(&id)) return fail(c.TELECONS_ERR_REFUSED, "{s} is not paired with this device", .{&pair.id.short(&id)});
    e.saveAllow();
    return ok;
}

test {
    _ = std.testing.refAllDecls(@This());
}
