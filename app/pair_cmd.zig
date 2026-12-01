//! The `telecons` pairing commands, and session admission for `telecons peer iroh`.
//!
//!   telecons id [--state-dir D]
//!   telecons pair host [--state-dir D] [--name N] [--seconds 120] [--pairings 1] [--relay]
//!                     [--pin-only | --qr-only] [--ticket-file F] [--pin-file F] [--qr-svg F]
//!   telecons pair client (--ticket T | --ticket-file F) [--pin P] [--state-dir D] [--name N] [--relay]
//!   Both pair commands also take --relay-url URL [--relay-ca PEM] in place of --relay: that
//!   relay only, no n0 relays or discovery (a self-hosted relay; browsers pair through one).
//!   telecons paired [--state-dir D]
//!   telecons unpair ID-PREFIX [--state-dir D]
//!   telecons allow ID-PREFIX view|full|input,clipboard [--state-dir D]
//!   `pair host --allow PERMS` sets what the devices it pairs may do (default full: input
//!   and clipboard); `allow` changes it for a paired client, from its next connection.
//!   telecons run pair [--seconds N]      pairing and admission end to end over iroh on loopback
//!
//! `pair host` binds iroh with the device's key, opens a pairing window, and shows a QR
//! ticket (scan, or paste with `--ticket`) and a PIN (type it with the address ticket).
//! `--ticket-file F` writes the QR ticket to F and the address ticket to F.addr.
const std = @import("std");
const builtin = @import("builtin");
const options = @import("app_options");
const core = @import("core");
const pairing = @import("pairing.zig");
const keystore = @import("keystore.zig");
const iroh = if (options.iroh) @import("iroh") else struct {};
const iroh_pipe = if (options.iroh) @import("iroh_pipe") else struct {};

const Io = std.Io;
const pair = core.pair;
const ex = pair.exchange;

pub const alpn = "telecons/0";
/// iroh application error code when a host closes a connection it did not admit.
pub const close_not_paired: u32 = 0x5050;

pub const Args = struct {
    state_dir: []const u8 = "",
    name: []const u8 = "",
    ticket: []const u8 = "",
    pin: []const u8 = "",
    pin_file: []const u8 = "",
    qr_svg: []const u8 = "",
    pairings: u8 = 1,
    /// `pair host --allow`: what devices paired in this window may do.
    perms: pair.allowlist.Perms = .full,
    pin_only: bool = false,
    qr_only: bool = false,
};

pub const Ctx = struct {
    gpa: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    p: Args,
    /// Shared with the session commands.
    ticket_file: []const u8 = "",
    relay: bool = false,
    /// A self-hosted relay (custom-only mode) and its CA's PEM file, as `peer iroh` takes them.
    relay_url: ?[:0]const u8 = null,
    relay_ca: ?[:0]const u8 = null,
    seconds: ?u32 = null,
};

fn openState(c: Ctx) !pairing.State {
    const owned = if (c.p.state_dir.len == 0) try pairing.defaultStateDir(c.gpa, c.env) else null;
    defer if (owned) |o| c.gpa.free(o);
    const path = owned orelse c.p.state_dir;
    return pairing.State.open(c.gpa, c.io, path) catch |e| {
        std.debug.print("telecons: cannot open state directory {s}: {t}\n", .{ path, e });
        if (e == error.InsecurePermissions) std.debug.print("telecons: group or others can write it; run `chmod go-w {s}`\n", .{path});
        return e;
    };
}

fn deviceName(c: Ctx, buf: []u8, fallback: []const u8) []const u8 {
    if (c.p.name.len > 0) return c.p.name;
    if (builtin.target.os.tag == .windows) {
        if (c.env.get("COMPUTERNAME")) |n| return n;
    } else if (builtin.target.os.tag != .wasi) {
        if (buf.len >= std.posix.HOST_NAME_MAX) {
            if (std.posix.gethostname(buf[0..std.posix.HOST_NAME_MAX])) |n| return n else |_| {}
        }
    }
    return fallback;
}

pub fn unixNow(io: Io) u64 {
    return @intCast(@max(0, Io.Clock.real.now(io).toSeconds()));
}

var mono_io: Io = undefined;
fn monoNow() i64 {
    return Io.Clock.awake.now(mono_io).toMicroseconds();
}

pub fn cmdId(c: Ctx, w: *Io.Writer) !bool {
    var st = try openState(c);
    defer st.close();
    const ident = try st.identity();
    try w.print("{s}\n", .{&pair.id.toHex(&ident.id)});
    if (ident.created) std.debug.print("telecons: created a new device key\n", .{});
    return true;
}

pub fn cmdPaired(c: Ctx, w: *Io.Writer) !bool {
    var st = try openState(c);
    defer st.close();
    const ident = try st.identity();
    try w.print("this device: {s}\n", .{&pair.id.toHex(&ident.id)});
    inline for (.{ pairing.List.clients, pairing.List.hosts }) |which| {
        var l = try st.loadList(which);
        defer l.deinit();
        try w.print("{s} ({d}):\n", .{ if (which == .clients) "clients allowed to connect" else "hosts paired with", l.len() });
        for (l.entries.items) |e| {
            try w.print("  {s}  {s}", .{ &pair.id.toHex(&e.id), e.name });
            if (which == .clients) try w.print("  [{f}]", .{e.perms});
            try w.writeByte('\n');
        }
    }
    return true;
}

pub fn cmdUnpair(c: Ctx, prefix: []const u8, w: *Io.Writer) !bool {
    var st = try openState(c);
    defer st.close();
    var removed: usize = 0;
    inline for (.{ pairing.List.clients, pairing.List.hosts }) |which| {
        var l = try st.loadList(which);
        defer l.deinit();
        const n = l.removePrefix(prefix);
        if (n > 1) {
            std.debug.print("telecons: {s} matches {d} devices; give more digits\n", .{ prefix, n });
            return false;
        }
        if (n == 1) {
            try st.saveList(which, &l);
            removed += 1;
        }
    }
    try w.print("{s}\n", .{if (removed > 0) "removed" else "no paired device matches"});
    return removed > 0;
}

/// `telecons allow ID-PREFIX PERMS`: what a paired client may do. A running `peer iroh`
/// host applies it from the device's next connection.
pub fn cmdAllow(c: Ctx, prefix: []const u8, perms_text: []const u8, w: *Io.Writer) !bool {
    const p = pair.allowlist.Perms.parse(perms_text) orelse {
        std.debug.print("telecons: permissions are view, full, or a list of input and clipboard (input,clipboard)\n", .{});
        return false;
    };
    var st = try openState(c);
    defer st.close();
    var l = try st.loadList(.clients);
    defer l.deinit();
    switch (l.setPermsPrefix(prefix, p)) {
        0 => {
            try w.print("no paired client matches\n", .{});
            return false;
        },
        1 => {
            try st.saveList(.clients, &l);
            try w.print("allowed: {f}\n", .{p});
            return true;
        },
        else => |n| {
            std.debug.print("telecons: {s} matches {d} devices; give more digits\n", .{ prefix, n });
            return false;
        },
    }
}

// --- over iroh ----------------------------------------------------------------------

pub const IrohStream = struct {
    s: if (options.iroh) iroh.Stream else void,
    timeout_ms: u32 = 10_000,
    /// Shim clock (`iroh.nowUs`) after which every read and write fails at once, and
    /// `close` stops waiting: the whole exchange's budget. 0: none.
    deadline_us: u64 = 0,

    /// Whole-exchange budgets on the host, against peers that connect and stall.
    pub const pair_budget_ms: u32 = 5_000;
    pub const admit_budget_ms: u32 = 3_000;
    /// The longest `close` waits for the peer to finish its side.
    const close_wait_ms: u32 = 1_000;

    /// A stream with a total budget from now.
    pub fn withBudget(s: iroh.Stream, budget_ms: u32) IrohStream {
        return .{ .s = s, .deadline_us = iroh.nowUs() + @as(u64, budget_ms) * 1000 };
    }

    fn wait(self: *const IrohStream, cap_ms: u32) error{Timeout}!u32 {
        if (self.deadline_us == 0) return cap_ms;
        const now = iroh.nowUs();
        if (now >= self.deadline_us) return error.Timeout;
        return @intCast(@max(1, @min(cap_ms, (self.deadline_us - now) / 1000)));
    }

    pub fn stream(self: *IrohStream) pairing.Stream {
        return .{ .ptr = self, .writeFn = write, .readFn = read };
    }
    fn write(ptr: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *IrohStream = @ptrCast(@alignCast(ptr));
        try self.s.writeAll(bytes, try self.wait(self.timeout_ms));
    }
    fn read(ptr: *anyopaque, buf: []u8) anyerror!usize {
        const self: *IrohStream = @ptrCast(@alignCast(ptr));
        return (try self.s.read(buf, try self.wait(self.timeout_ms))).len;
    }

    /// Finish our side and wait (briefly: at most a second, and never past the deadline)
    /// for the peer to finish theirs, so the last message is delivered before the
    /// connection closes.
    pub fn close(self: *IrohStream) void {
        self.s.finish() catch {};
        const until = iroh.nowUs() + close_wait_ms * 1000;
        if (self.deadline_us == 0 or self.deadline_us > until) self.deadline_us = until;
        var junk: [256]u8 = undefined;
        while (true) {
            const ms = self.wait(close_wait_ms) catch break;
            const got = self.s.read(&junk, ms) catch break;
            if (got.len == 0) break;
        }
        self.s.deinit(0);
    }
};

/// Runs connections on their own tasks, at most `max` at once, so one peer that connects
/// and stalls holds up neither pairing nor admission for anyone else. Each task calls
/// `done` when it ends.
pub const ConnTasks = struct {
    io: Io,
    max: u32 = 16,
    active: std.atomic.Value(u32) = .init(0),
    group: Io.Group = .init,

    /// Starts `func(args)`; false (nothing started) when `max` are already running.
    pub fn spawn(t: *ConnTasks, func: anytype, args: std.meta.ArgsTuple(@TypeOf(func))) bool {
        if (t.active.fetchAdd(1, .acq_rel) >= t.max) {
            _ = t.active.fetchSub(1, .acq_rel);
            return false;
        }
        t.group.concurrent(t.io, func, args) catch {
            _ = t.active.fetchSub(1, .acq_rel);
            return false;
        };
        return true;
    }

    pub fn done(t: *ConnTasks) void {
        _ = t.active.fetchSub(1, .acq_rel);
    }

    /// Waits for every task.
    pub fn wait(t: *ConnTasks) void {
        t.group.await(t.io) catch {};
    }
};

/// Application error code for a connection closed because the host is serving too many.
pub const close_busy: u32 = 0x5051;

pub fn initIroh() !void {
    iroh.init(null, null) catch |e| switch (e) {
        error.Invalid => {}, // already started
        else => {
            std.debug.print("iroh init: {s}\n", .{iroh.lastError()});
            return e;
        },
    };
}

pub fn bind(c: Ctx, secret: *const [32]u8, accept: bool) !iroh.Endpoint {
    try initIroh();
    const ca_pem: ?[:0]u8 = if (c.relay_ca) |path| blk: {
        const text = Io.Dir.cwd().readFileAlloc(c.io, path, c.gpa, .limited(1 << 20)) catch |e| {
            std.debug.print("telecons: cannot read --relay-ca {s}: {t}\n", .{ path, e });
            return e;
        };
        defer c.gpa.free(text);
        break :blk try c.gpa.dupeSentinel(u8, text, 0);
    } else null;
    defer if (ca_pem) |t| c.gpa.free(t);
    const any_relay = c.relay or c.relay_url != null;
    const ep = iroh.Endpoint.bind(.{
        .secret_key = secret,
        .alpn = if (accept) alpn else "",
        .relay_mode = if (c.relay_url != null) .custom_only else if (c.relay) .default else .disabled,
        .relay_urls = if (c.relay_url) |u| u.ptr else null,
        .relay_ca_pem = if (ca_pem) |t| t.ptr else null,
        .bind_addr = if (any_relay) "0.0.0.0:0" else "127.0.0.1:0",
    }) catch |e| {
        std.debug.print("bind: {s}\n", .{iroh.lastError()});
        return e;
    };
    if (any_relay) ep.online(15_000) catch std.debug.print("telecons: no home relay yet; the ticket may only work on this network\n", .{});
    return ep;
}

pub fn remoteId(conn: iroh.Conn) !pair.Id {
    var b: [128]u8 = undefined;
    return pair.id.parseHex(try conn.remoteId(&b)) orelse error.BadRemoteId;
}

/// Writes a file the host hands to a script (`--ticket-file`, `--pin-file`, `--qr-svg`). The
/// QR ticket, its SVG and the PIN are pairing secrets, so the file is private (0600 on
/// POSIX) and goes through an exclusive, randomly named temporary file in the same
/// directory: another local user can neither read it nor plant a symlink at a guessable
/// temporary name to redirect the write.
fn writeFileAtomic(c: Ctx, path: []const u8, data: []const u8) !void {
    const dir_path = std.fs.path.dirname(path) orelse ".";
    var dir = try Io.Dir.cwd().openDir(c.io, dir_path, .{});
    defer dir.close(c.io);
    try keystore.writeFileAtomic(c.io, dir, std.fs.path.basename(path), data, true);
}

pub fn cmdPairHost(c: Ctx, w: *Io.Writer) !bool {
    if (c.p.pin_only and c.p.qr_only) return error.Usage;
    mono_io = c.io;
    var st = try openState(c);
    defer st.close();
    const ident = try st.identity();
    var clients = try st.loadList(.clients);
    defer clients.deinit();
    var nb: [256]u8 = undefined;
    const name = deviceName(c, &nb, "telecons host");

    const ep = try bind(c, &ident.secret, true);
    defer ep.deinit();
    var abuf: [4096]u8 = undefined;
    const addr = try ep.ticket(&abuf);

    var rnd: [32]u8 = undefined;
    try c.io.randomSecure(&rnd);
    const pin = while (true) {
        if (pair.pin.fromRandom(rnd[16..32])) |p| break p;
        try c.io.randomSecure(rnd[16..32]);
    };
    const seconds: i64 = c.seconds orelse 120;
    var window: ex.Window = .{
        .secret = if (c.p.pin_only) null else rnd[0..16].*,
        .pin = if (c.p.qr_only) null else pin,
        .deadline_us = monoNow() + seconds * std.time.us_per_s,
        .pairings_left = c.p.pairings,
    };
    const expires = unixNow(c.io) + @as(u64, @intCast(seconds));
    var qbuf: [pair.ticket.max_text]u8 = undefined;
    var tbuf: [pair.ticket.max_text]u8 = undefined;
    const addr_ticket = try (pair.Ticket{ .host_id = ident.id, .addr = addr }).encode(&tbuf);
    const qr_ticket: ?[]u8 = if (window.secret) |s| try (pair.Ticket{ .host_id = ident.id, .secret = s, .expires_unix_s = expires, .addr = addr }).encode(&qbuf) else null;

    try w.print("Pairing {s} ({s}) for {d} s; up to {d} device(s).\n\n", .{ name, &pair.id.short(&ident.id), seconds, c.p.pairings });
    if (qr_ticket) |t| {
        var code: pair.qr.Code = undefined;
        try code.encode(t, .{ .ecc = .low });
        try code.writeText(w, 2);
        try w.print("\nScan the code, or on the other device run:\n  telecons pair client --ticket {s}\n\n", .{t});
        if (c.p.qr_svg.len > 0) {
            var aw: Io.Writer.Allocating = .init(c.gpa);
            defer aw.deinit();
            try code.writeSvg(&aw.writer, 4);
            try writeFileAtomic(c, c.p.qr_svg, aw.written());
        }
    }
    if (window.pin) |p| {
        try w.print("PIN: {s}\n  telecons pair client --ticket {s} --pin {s}\n\n", .{ &pair.pin.display(&p), addr_ticket, &p });
    }
    try w.flush();
    if (c.ticket_file.len > 0) {
        var fb: [512]u8 = undefined;
        try writeFileAtomic(c, try std.mem.print(&fb, "{s}.addr", .{c.ticket_file}), addr_ticket);
        if (qr_ticket) |t| try writeFileAtomic(c, c.ticket_file, t);
    }
    if (c.p.pin_file.len > 0) if (window.pin) |p| try writeFileAtomic(c, c.p.pin_file, &p);

    var srv: PairServer = .{ .c = c, .w = w, .st = &st, .clients = &clients, .window = &window, .host_id = ident.id, .name = name, .tasks = .{ .io = c.io } };
    while (true) {
        srv.mu.lockUncancelable(c.io);
        const open = window.isOpen(monoNow());
        srv.mu.unlock(c.io);
        if (!open) break;
        const conn = ep.accept(200) catch |e| switch (e) {
            error.Timeout => continue,
            error.Closed => break,
            else => {
                std.debug.print("accept: {s}\n", .{iroh.lastError()});
                continue;
            },
        };
        if (!srv.tasks.spawn(PairServer.serve, .{ &srv, conn })) conn.deinit(close_busy);
    }
    srv.tasks.wait();
    try w.print("pairing window closed: {d} device(s) paired\n", .{srv.paired});
    return srv.paired > 0;
}

/// `pair host`: each connection on its own task (`ConnTasks`), sharing the window under
/// `mu`, each with a total budget (`IrohStream.pair_budget_ms`).
const PairServer = struct {
    c: Ctx,
    w: *Io.Writer,
    st: *pairing.State,
    clients: *pair.Allowlist,
    window: *ex.Window,
    host_id: pair.Id,
    name: []const u8,
    tasks: ConnTasks,
    mu: Io.Mutex = .init,
    paired: usize = 0,

    fn serve(srv: *PairServer, conn: iroh.Conn) void {
        defer srv.tasks.done();
        defer conn.deinit(0);
        srv.serveConn(conn) catch {};
    }

    fn serveConn(srv: *PairServer, conn: iroh.Conn) !void {
        const c = srv.c;
        const peer_id = try remoteId(conn);
        var s: IrohStream = .withBudget(try conn.acceptBi(IrohStream.pair_budget_ms), IrohStream.pair_budget_ms);
        defer s.close();
        var f: ex.Framer = .{};
        var mb: [ex.max_message]u8 = undefined;
        const first = (try readFirst(s.stream(), &f, &mb)) orelse return;
        var nonce: ex.Nonce = undefined;
        try c.io.randomSecure(&nonce);
        var seed: ex.Seed = undefined;
        try c.io.randomSecure(&seed);
        switch (ex.classify(first)) {
            .pair => {
                var h = ex.Host.init(srv.window, srv.host_id, peer_id, nonce, seed, srv.name);
                var g: pairing.Guard.Simple = .{ .io = c.io, .mu = &srv.mu };
                const out = pairing.serveHost(s.stream(), &f, &h, first, &monoNow, g.guard()) catch |e| {
                    std.debug.print("pairing with {s}: stream error {t}\n", .{ &pair.id.short(&peer_id), e });
                    return;
                };
                srv.mu.lockUncancelable(c.io);
                defer srv.mu.unlock(c.io);
                switch (out) {
                    .paired => |p| {
                        try srv.clients.put(.{ .id = p.peer_id, .paired_unix_s = unixNow(c.io), .name = p.name(), .perms = c.p.perms });
                        try srv.st.saveList(.clients, srv.clients);
                        srv.paired += 1;
                        try srv.w.print("paired with {s} ({s}) by {s}\n", .{ p.name(), &pair.id.short(&p.peer_id), if (p.method == .pin) "PIN" else "QR ticket" });
                    },
                    .failed => |why| try srv.w.print("refused {s}: {s} ({d} attempts left)\n", .{ &pair.id.short(&peer_id), pairing.reasonText(why), srv.window.attempts_left }),
                }
                try srv.w.flush();
            },
            .admit => {
                var o: ex.Out = .{};
                s.stream().write(ex.admitReply(&o, false)) catch {};
            },
            .invalid => {},
        }
    }
};

/// Copies the first message out of the framer's scratch so later reads can't clobber it.
pub fn readFirst(s: pairing.Stream, f: *ex.Framer, out: *[ex.max_message]u8) !?[]const u8 {
    var tmp: [ex.max_message]u8 = undefined;
    const m = (try pairing.readMessage(s, f, &tmp)) orelse return null;
    @memcpy(out[0..m.len], m);
    return out[0..m.len];
}

fn loadTicketText(c: Ctx, buf: *std.ArrayList(u8)) ![]const u8 {
    if (c.p.ticket.len > 0) return c.p.ticket;
    if (c.ticket_file.len == 0) return error.Usage;
    const t = Io.Dir.cwd().readFileAlloc(c.io, c.ticket_file, c.gpa, .limited(16384)) catch |e| {
        std.debug.print("telecons: cannot read {s}: {t}\n", .{ c.ticket_file, e });
        return e;
    };
    buf.* = .fromOwnedSlice(t);
    return t;
}

pub fn cmdPairClient(c: Ctx, w: *Io.Writer) !bool {
    var st = try openState(c);
    defer st.close();
    const ident = try st.identity();
    var nb: [256]u8 = undefined;
    const name = deviceName(c, &nb, "telecons client");
    var tb: std.ArrayList(u8) = .empty;
    defer tb.deinit(c.gpa);
    const text = try loadTicketText(c, &tb);
    var scratch: [pair.ticket.max_binary]u8 = undefined;
    const t = pair.Ticket.decode(text, &scratch) catch |e| {
        std.debug.print("telecons: not a telecons pairing ticket ({t})\n", .{e});
        return false;
    };
    if (t.expired(unixNow(c.io))) {
        std.debug.print("telecons: this ticket has expired; start pairing on the host again\n", .{});
        return false;
    }
    const cred: ex.Credential = if (t.secret) |s| .{ .ticket_secret = s } else blk: {
        const pin = pair.pin.parse(c.p.pin) orelse {
            std.debug.print("telecons: this ticket has no secret; give the host's PIN with --pin\n", .{});
            return false;
        };
        break :blk .{ .pin = pin };
    };

    const ep = try bind(c, &ident.secret, false);
    defer ep.deinit();
    const addr_z = try c.gpa.dupeSentinel(u8, t.addr, 0);
    defer c.gpa.free(addr_z);
    const conn = ep.connect(addr_z, alpn, 30_000) catch |e| {
        std.debug.print("connect: {s}\n", .{iroh.lastError()});
        return e;
    };
    defer conn.deinit(0);
    const rid = try remoteId(conn);
    if (!std.mem.eql(u8, &rid, &t.host_id)) {
        std.debug.print("telecons: the host at that address is not the one in the ticket\n", .{});
        return false;
    }
    var s: IrohStream = .{ .s = try conn.openBi(10_000) };
    defer s.close();
    var nonce: ex.Nonce = undefined;
    try c.io.randomSecure(&nonce);
    var seed: ex.Seed = undefined;
    try c.io.randomSecure(&seed);
    var cl = ex.Client.init(t.host_id, ident.id, nonce, seed, cred, name);
    const out = try pairing.runClient(s.stream(), &cl);
    switch (out) {
        .paired => |p| {
            var hosts = try st.loadList(.hosts);
            defer hosts.deinit();
            try hosts.put(.{ .id = t.host_id, .paired_unix_s = unixNow(c.io), .name = p.name(), .addr = t.addr });
            try st.saveList(.hosts, &hosts);
            try w.print("paired with {s} ({s})\n", .{ p.name(), &pair.id.short(&t.host_id) });
            return true;
        },
        .failed => |why| {
            try w.print("pairing failed: {s}", .{pairing.reasonText(why)});
            if (cl.attempts_left) |n| if (why == .bad_proof) try w.print(" ({d} attempts left)", .{n});
            try w.writeByte('\n');
            return false;
        },
    }
}

// --- session admission ------------------------------------------------------------------

/// `IrohLink` tag of an admitted device's permissions (never 0, so 0 means "none yet").
pub fn permsTag(p: pair.allowlist.Perms) u32 {
    return 0x100 | @as(u32, @as(u8, @bitCast(p)));
}

/// The permissions behind an `IrohLink` tag: none (view only) for 0 or a stray tag.
pub fn tagPerms(tag: u32) pair.allowlist.Perms {
    if (tag & 0x100 == 0) return .view;
    return @bitCast(@as(u8, @truncate(tag)));
}

/// Host side of admission: the device's permissions if `conn` asked for a session and
/// its device is on the allowlist, else null. Bounded by `IrohStream.admit_budget_ms` in all.
fn admitOne(conn: iroh.Conn, clients: *const pair.Allowlist) !?pair.allowlist.Perms {
    const peer_id = try remoteId(conn);
    var s: IrohStream = .withBudget(try conn.acceptBi(IrohStream.admit_budget_ms), IrohStream.admit_budget_ms);
    defer s.close();
    var f: ex.Framer = .{};
    var mb: [ex.max_message]u8 = undefined;
    const first = (try pairing.readMessage(s.stream(), &f, &mb)) orelse return null;
    const perms = if (ex.classify(first) == .admit) clients.perms(&peer_id) else null;
    var o: ex.Out = .{};
    try s.stream().write(ex.admitReply(&o, perms != null));
    if (perms == null) std.debug.print("refused {s}: not on the allowlist\n", .{&pair.id.short(&peer_id)});
    return perms;
}

/// `IrohLink` gates for `peer iroh`: admission on every connection, the first and each
/// reconnect. Host: only clients on the allowlist. Client: only hosts on this device's list,
/// and only if the host admits it.
pub const LinkGate = struct {
    list: *const pair.Allowlist,
    role: enum { host, client },
    /// Host: the state directory, so each admission reads the allowlist afresh and
    /// `telecons unpair` and `telecons allow` apply from a device's next connection. If it
    /// cannot be read, `list` (loaded at start) decides.
    state: ?*pairing.State = null,

    pub fn gate(self: *LinkGate) iroh_pipe.IrohLink.Gate {
        return .{ .ctx = self, .check = check };
    }

    fn check(ctx: *anyopaque, conn: iroh.Conn, tag: *u32) iroh_pipe.IrohLink.Verdict {
        const self: *LinkGate = @ptrCast(@alignCast(ctx));
        switch (self.role) {
            .host => {
                var fresh: ?pair.Allowlist = if (self.state) |st| st.loadList(.clients) catch null else null;
                defer if (fresh) |*l| l.deinit();
                const list = if (fresh) |*l| l else self.list;
                const perms = (admitOne(conn, list) catch null) orelse return .refuse;
                tag.* = permsTag(perms);
                return .admit;
            },
            // A broken stream is worth another dial; a refusal is final.
            .client => return if (requestSession(conn, self.list)) |ok| (if (ok) .admit else .refuse) else |_| .retry,
        }
    }
};

/// Client side: checks that the host is one this device paired with, then asks it for a
/// session. Returns false (with a message) if either fails.
pub fn requestSession(conn: iroh.Conn, hosts: *const pair.Allowlist) !bool {
    const rid = try remoteId(conn);
    if (!hosts.contains(&rid)) {
        std.debug.print("telecons: host {s} is not paired with this device; run `telecons pair client`\n", .{&pair.id.short(&rid)});
        return false;
    }
    var s: IrohStream = .{ .s = try conn.openBi(5_000) };
    defer s.close();
    if (try pairing.requestAdmission(s.stream())) |why| {
        std.debug.print("telecons: host refused the session: {s}\n", .{pairing.reasonText(why)});
        return false;
    }
    return true;
}

pub fn openStateFor(c: Ctx) !pairing.State {
    return openState(c);
}

// --- end to end -------------------------------------------------------------------------

fn spawnSelf(io: Io, argv: []const []const u8) !std.process.Child {
    return std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .inherit, .stderr = .inherit });
}

fn runSelf(io: Io, argv: []const []const u8) !bool {
    var ch = try spawnSelf(io, argv);
    return switch (try ch.wait(io)) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn waitFile(c: Ctx, path: []const u8, buf: []u8) ![]u8 {
    for (0..1200) |_| {
        if (Io.Dir.cwd().readFile(c.io, path, buf)) |d| {
            if (d.len > 0) return d;
        } else |_| {}
        c.io.sleep(.fromMilliseconds(25), .awake) catch {};
    }
    return error.Timeout;
}

/// Peers that connect to a host and stall, for `run pair`.
const Stallers = struct {
    ep: ?iroh.Endpoint = null,
    conns: [3]iroh.Conn = undefined,
    streams: [3]?iroh.Stream = @splat(null),
    n: usize = 0,

    /// `ticket_file` holds a telecons address ticket or a bare iroh ticket.
    fn start(st: *Stallers, c: Ctx, ticket_file: []const u8) !void {
        var buf: [8192]u8 = undefined;
        const text = std.mem.trim(u8, try Io.Dir.cwd().readFile(c.io, ticket_file, &buf), " \r\n");
        var scratch: [pair.ticket.max_binary]u8 = undefined;
        const addr = if (pair.Ticket.decode(text, &scratch)) |t| t.addr else |_| text;
        const addr_z = try c.gpa.dupeSentinel(u8, addr, 0);
        defer c.gpa.free(addr_z);
        var key: [32]u8 = undefined;
        c.io.random(&key);
        st.ep = try bind(c, &key, false);
        for (0..3) |i| {
            st.conns[i] = try st.ep.?.connect(addr_z, alpn, 10_000);
            st.n += 1;
            if (i == 0) {
                const s = try st.conns[i].openBi(5_000);
                st.streams[i] = s;
                try s.writeAll(&.{ 40, 0, @backingInt(ex.Kind.hello) }, 5_000); // a third of a hello
            }
        }
    }

    fn deinit(st: *Stallers) void {
        for (st.streams) |s| if (s) |x| x.deinit(0);
        for (st.conns[0..st.n]) |cn| cn.deinit(0);
        if (st.ep) |e| e.deinit();
    }
};

/// `telecons run pair`: pairs two clients with a host (QR ticket; wrong then right PIN),
/// then runs a session from a paired client after the host has refused an unpaired one.
pub fn runPairE2E(c: Ctx, self_exe: []const u8) !bool {
    std.debug.print("== pairing and admission over iroh, loopback, relays off ==\n", .{});
    mono_io = c.io;
    var bb: [128]u8 = undefined;
    const base = try std.mem.print(&bb, ".telecons-pair-{d}", .{Io.Clock.awake.now(c.io).toNanoseconds()});
    try Io.Dir.cwd().createDirPath(c.io, base);
    defer Io.Dir.cwd().deleteTree(c.io, base) catch {};
    var pbuf: [8][256]u8 = undefined;
    const host_dir = try std.mem.print(&pbuf[0], "{s}/host", .{base});
    const c1 = try std.mem.print(&pbuf[1], "{s}/qr-client", .{base});
    const c2 = try std.mem.print(&pbuf[2], "{s}/pin-client", .{base});
    const c3 = try std.mem.print(&pbuf[3], "{s}/stranger", .{base});
    const tfile = try std.mem.print(&pbuf[4], "{s}/ticket", .{base});
    const tfile_addr = try std.mem.print(&pbuf[5], "{s}/ticket.addr", .{base});
    const pin_file = try std.mem.print(&pbuf[6], "{s}/pin", .{base});
    const sess_ticket = try std.mem.print(&pbuf[7], "{s}/session-ticket", .{base});

    var ok = true;
    var host = try spawnSelf(c.io, &.{ self_exe, "pair", "host", "--state-dir", host_dir, "--name", "desk", "--ticket-file", tfile, "--pin-file", pin_file, "--pairings", "2", "--seconds", "60" });
    var host_waited = false;
    defer if (!host_waited) {
        host.kill(c.io);
    };
    var pin_buf: [16]u8 = undefined;
    const pin = try waitFile(c, pin_file, &pin_buf);
    var junk: [8192]u8 = undefined;
    _ = try waitFile(c, tfile, &junk);
    var wrong: [6]u8 = pin[0..6].*;
    wrong[5] = '0' + (wrong[5] - '0' + 1) % 10;

    const step = struct {
        fn f(name: []const u8, want: bool, got: bool, all: *bool) void {
            std.debug.print("  {s}: {s}\n", .{ name, if (got == want) "ok" else "FAIL" });
            if (got != want) all.* = false;
        }
    }.f;
    // Three peers that connect and stall (one opens a stream and sends half a message, the
    // others nothing) must not hold up a real client.
    var stallers: Stallers = .{};
    defer stallers.deinit();
    stallers.start(c, tfile_addr) catch |e| std.debug.print("  stallers: {t}\n", .{e});
    const t0 = monoNow();
    step("pair by QR ticket", true, try runSelf(c.io, &.{ self_exe, "pair", "client", "--state-dir", c1, "--name", "qr-laptop", "--ticket-file", tfile }), &ok);
    step("...while three peers stall (under 4 s)", true, stallers.n == 3 and monoNow() - t0 < 4 * std.time.us_per_s, &ok);
    step("wrong PIN is refused", false, try runSelf(c.io, &.{ self_exe, "pair", "client", "--state-dir", c2, "--name", "pin-laptop", "--ticket-file", tfile_addr, "--pin", &wrong }), &ok);
    step("pair by PIN", true, try runSelf(c.io, &.{ self_exe, "pair", "client", "--state-dir", c2, "--name", "pin-laptop", "--ticket-file", tfile_addr, "--pin", pin[0..6] }), &ok);
    const host_ok = switch (try host.wait(c.io)) {
        .exited => |code| code == 0,
        else => false,
    };
    host_waited = true;
    step("host closes its window after two pairings", true, host_ok, &ok);

    // The host's allowlist has both clients; each client lists the host.
    {
        var st = try pairing.State.open(c.gpa, c.io, host_dir);
        defer st.close();
        var l = try st.loadList(.clients);
        defer l.deinit();
        step("host allowlist has both clients", true, l.len() == 2, &ok);
    }
    // The stranger has a device key and believes it is paired (copies the QR client's
    // host list) but the host never paired it.
    {
        var st = try pairing.State.open(c.gpa, c.io, c3);
        defer st.close();
        _ = try st.identity();
        var st1 = try pairing.State.open(c.gpa, c.io, c1);
        defer st1.close();
        var hosts = try st1.loadList(.hosts);
        defer hosts.deinit();
        try st.saveList(.hosts, &hosts);
    }

    const secs = c.seconds orelse 3;
    var sb: [16]u8 = undefined;
    const secs_s = try std.mem.print(&sb, "{d}", .{secs});
    var sess_host = try spawnSelf(c.io, &.{ self_exe, "peer", "iroh", "host", "--state-dir", host_dir, "--ticket-file", sess_ticket, "--seconds", secs_s });
    var sess_waited = false;
    defer if (!sess_waited) {
        sess_host.kill(c.io);
    };
    _ = try waitFile(c, sess_ticket, &junk);
    step("unpaired client is refused a session", false, try runSelf(c.io, &.{ self_exe, "peer", "iroh", "client", "--state-dir", c3, "--ticket-file", sess_ticket, "--seconds", secs_s }), &ok);
    var stallers2: Stallers = .{};
    defer stallers2.deinit();
    stallers2.start(c, sess_ticket) catch |e| std.debug.print("  stallers: {t}\n", .{e});
    step("paired client streams", true, try runSelf(c.io, &.{ self_exe, "peer", "iroh", "client", "--state-dir", c1, "--ticket-file", sess_ticket, "--seconds", secs_s }), &ok);
    const sess_ok = switch (try sess_host.wait(c.io)) {
        .exited => |code| code == 0,
        else => false,
    };
    sess_waited = true;
    step("host streamed to the paired client", true, sess_ok, &ok);

    // View-only: the host stops applying the device's input and syncing its clipboard.
    {
        var st = try pairing.State.open(c.gpa, c.io, c1);
        defer st.close();
        const id = try st.identity();
        const hex = pair.id.toHex(&id.id);
        step("allow the QR client view only", true, try runSelf(c.io, &.{ self_exe, "allow", hex[0..8], "view", "--state-dir", host_dir }), &ok);
    }
    Io.Dir.cwd().deleteFile(c.io, sess_ticket) catch {};
    var view_host = try spawnSelf(c.io, &.{ self_exe, "peer", "iroh", "host", "--state-dir", host_dir, "--ticket-file", sess_ticket, "--seconds", secs_s });
    var view_waited = false;
    defer if (!view_waited) {
        view_host.kill(c.io);
    };
    _ = try waitFile(c, sess_ticket, &junk);
    step("view-only client streams, no clipboard", true, try runSelf(c.io, &.{ self_exe, "peer", "iroh", "client", "--state-dir", c1, "--ticket-file", sess_ticket, "--seconds", secs_s, "--expect-view-only" }), &ok);
    const view_ok = switch (try view_host.wait(c.io)) {
        .exited => |code| code == 0,
        else => false,
    };
    view_waited = true;
    step("host applied none of its input or clipboard", true, view_ok, &ok);
    std.debug.print("pairing over iroh: {s}\n\n", .{if (ok) "pass" else "FAIL"});
    return ok;
}
