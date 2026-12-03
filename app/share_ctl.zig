//! Hands `telecons pair` to a running `telecons share` on the same state directory.
//!
//! Both commands bind iroh with the device's key, so while `share` runs, a second endpoint
//! with the same ID (a standalone `pair`) would fight it for the ID's relay slot and
//! discovery records, and the running host would not know about the device it paired.
//! Instead `share` listens on a loopback TCP port and `pair` asks it to open the pairing
//! window on its own endpoint: the device pairs with the live host, which admits it at
//! once and saves it to `paired-clients`.
//!
//! `share` writes `share.ctl` in the state directory (0600 on POSIX, in a directory only
//! the user can write): a header line, the port and a random token. A request has to carry
//! the token, so only someone who can read the state directory can open a window.
//!
//! The protocol is lines of text, one exchange per connection:
//!
//!   pair -> share   pair v0 TOKEN SECONDS PAIRINGS both|pin|qr PERMS|-
//!   share -> pair   ok SECONDS ID QR|- ADDR PIN|- NAME      (or: err MESSAGE)
//!   share -> pair   paired ID NAME | failed ID REASON...    (zero or more)
//!   share -> pair   closed N                                 (the window closed: N paired)
//!
//! The window lasts as long as the connection: if `pair` goes away (Ctrl-C), `share`
//! closes it.
const std = @import("std");
const core = @import("core");
const keystore = @import("keystore.zig");

const Io = std.Io;
const net = Io.net;
const Perms = core.pair.allowlist.Perms;

pub const file_name = "share.ctl";
const header = "telecons share control v0";

pub const Method = enum {
    both,
    pin,
    qr,
};

pub const Request = struct {
    seconds: u32 = 120,
    pairings: u32 = 1,
    method: Method = .both,
    /// What the devices paired in this window may do; null: the host's default.
    perms: ?Perms = null,
};

/// What `share` answers when it opened the window.
pub const Opened = struct {
    seconds: u32,
    /// The host's endpoint ID (64 hex digits).
    id: []const u8,
    qr_ticket: []const u8,
    addr_ticket: []const u8,
    pin: []const u8,
    name: []const u8,
};

pub const Event = union(enum) {
    paired: struct { id: []const u8, name: []const u8 },
    failed: struct { id: []const u8, reason: []const u8 },
    closed: u32,
};

// --- share's side -----------------------------------------------------------------------

/// What the server asks of the running host. `begin` opens the window; `end` closes it
/// (a no-op once it closed by itself).
pub const Host = struct {
    ctx: *anyopaque,
    begin: *const fn (ctx: *anyopaque, req: Request, out: *OpenedBuf) error{Refused}!void,
    end: *const fn (ctx: *anyopaque) void,
};

/// Storage for an `Opened` (the host fills it under the server's lock).
pub const OpenedBuf = struct {
    seconds: u32 = 0,
    id: [64]u8 = undefined,
    id_len: usize = 0,
    qr: [512]u8 = undefined,
    qr_len: usize = 0,
    addr: [512]u8 = undefined,
    addr_len: usize = 0,
    pin: [8]u8 = undefined,
    pin_len: usize = 0,
    name: [128]u8 = undefined,
    name_len: usize = 0,
    /// Why it was refused, when `begin` returns error.Refused.
    err: [160]u8 = undefined,
    err_len: usize = 0,

    pub fn set(buf: []u8, len: *usize, s: []const u8) void {
        const n = @min(s.len, buf.len);
        @memcpy(buf[0..n], s[0..n]);
        len.* = n;
    }

    fn opened(b: *const OpenedBuf) Opened {
        return .{ .seconds = b.seconds, .id = b.id[0..b.id_len], .qr_ticket = b.qr[0..b.qr_len], .addr_ticket = b.addr[0..b.addr_len], .pin = b.pin[0..b.pin_len], .name = b.name[0..b.name_len] };
    }
};

/// Whose pairing window is open on the host.
pub const Owner = enum { none, local, remote };

pub const Server = struct {
    io: Io,
    host: Host,
    listener: net.Server,
    token: [32]u8,
    group: Io.Group = .init,
    mutex: Io.Mutex = .init,
    owner: Owner = .none,
    /// The connection of the `pair` that owns the window (owner == .remote).
    active: ?net.Stream = null,
    /// Its request's permissions for the devices it pairs.
    perms: ?Perms = null,
    /// Whether this server wrote `share.ctl` (and so removes it).
    dir: Io.Dir,
    wrote_file: bool = false,

    /// Listens on 127.0.0.1 and writes `share.ctl` to `dir`. Call `start` once the server
    /// sits at its final address. `error.AlreadyRunning`: another `share` answers on this
    /// state directory's control file.
    pub fn init(io: Io, dir: Io.Dir, host: Host) !Server {
        if (try Client.connect(io, dir)) |cl| {
            var k = cl;
            k.close();
            return error.AlreadyRunning;
        }
        const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(io, .{});
        errdefer listener.deinit(io);
        var rnd: [16]u8 = undefined;
        io.random(&rnd);
        return .{ .io = io, .host = host, .listener = listener, .token = std.fmt.bytesToHex(rnd, .lower), .dir = dir };
    }

    pub fn port(s: *const Server) u16 {
        return s.listener.socket.address.getPort();
    }

    /// Writes the control file and starts accepting. `s` must not move from here on.
    pub fn start(s: *Server) !void {
        var buf: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, header ++ "\n{d}\n{s}\n", .{ s.port(), &s.token });
        try keystore.writeFileAtomic(s.io, s.dir, file_name, text, true);
        s.wrote_file = true;
        try s.group.concurrent(s.io, acceptLoop, .{s});
    }

    pub fn deinit(s: *Server) void {
        if (s.wrote_file) removeIfOurs(s.io, s.dir, &s.token);
        s.group.cancel(s.io);
        s.listener.deinit(s.io);
    }

    /// The share's own window (`share --pair`) opens or closes.
    pub fn setLocal(s: *Server, open: bool) bool {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (open) {
            if (s.owner != .none) return false;
            s.owner = .local;
        } else if (s.owner == .local) s.owner = .none;
        return true;
    }

    pub const Current = struct { Owner, ?Perms };

    /// Who owns the window now, and the permissions a remote owner asked for.
    pub fn current(s: *Server) Current {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return .{ s.owner, s.perms };
    }

    /// The host's events for the window, forwarded to the `pair` that opened it. Returns
    /// whether the window is the remote one (the caller then leaves it to `pair`).
    pub fn forward(s: *Server, ev: Event) bool {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (s.owner != .remote) return false;
        if (s.active) |st| writeEvent(s.io, st, ev) catch {};
        if (ev == .closed) {
            s.owner = .none;
            s.active = null;
            s.perms = null;
        }
        return true;
    }

    fn acceptLoop(s: *Server) Io.Cancelable!void {
        while (true) {
            const conn = s.listener.accept(s.io) catch |e| switch (e) {
                error.Canceled => return error.Canceled,
                error.SocketNotListening => return,
                else => continue,
            };
            s.group.concurrent(s.io, serveConn, .{ s, conn }) catch conn.close(s.io);
        }
    }

    fn serveConn(s: *Server, conn: net.Stream) Io.Cancelable!void {
        defer conn.close(s.io);
        var rb: [1024]u8 = undefined;
        var r = conn.reader(s.io, &rb);
        const line = (r.interface.takeDelimiter('\n') catch return) orelse return;
        const req = parseRequest(line, &s.token) catch |e| {
            reply(s.io, conn, "err {s}\n", .{switch (e) {
                error.BadToken => "not allowed (wrong token)",
                error.BadVersion => "this telecons share speaks another version; restart it",
                error.Malformed => "malformed request",
            }});
            return;
        };
        var ob: OpenedBuf = .{};
        {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            if (s.owner != .none) {
                reply(s.io, conn, "err a pairing window is already open on the running share\n", .{});
                return;
            }
            s.host.begin(s.host.ctx, req, &ob) catch {
                reply(s.io, conn, "err {s}\n", .{ob.err[0..ob.err_len]});
                return;
            };
            s.owner = .remote;
            s.active = conn;
            s.perms = req.perms;
            const o = ob.opened();
            reply(s.io, conn, "ok {d} {s} {s} {s} {s} {s}\n", .{ o.seconds, o.id, dash(o.qr_ticket), o.addr_ticket, dash(o.pin), oneLine(&ob.name, o.name) });
        }
        // Until `pair` hangs up: after the window closes (it gets "closed" and leaves), or
        // when it is stopped, which closes the window.
        while (true) {
            _ = r.interface.takeDelimiter('\n') catch break orelse break;
        }
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (s.owner == .remote and s.active != null and s.active.?.socket.handle == conn.socket.handle) {
            s.active = null;
            s.host.end(s.host.ctx); // its PAIR_CLOSED comes back through `forward`
        }
    }
};

fn dash(s: []const u8) []const u8 {
    return if (s.len == 0) "-" else s;
}

/// The name as one line (it is the rest of the reply line).
fn oneLine(buf: []u8, s: []const u8) []const u8 {
    for (buf[0..s.len], s) |*d, ch| d.* = if (ch == '\n' or ch == '\r') ' ' else ch;
    return buf[0..s.len];
}

fn reply(io: Io, conn: net.Stream, comptime fmt: []const u8, args: anytype) void {
    var wb: [2048]u8 = undefined;
    var w = conn.writer(io, &wb);
    w.interface.print(fmt, args) catch return;
    w.interface.flush() catch {};
}

fn writeEvent(io: Io, conn: net.Stream, ev: Event) !void {
    var nb: [128]u8 = undefined;
    switch (ev) {
        .paired => |p| reply(io, conn, "paired {s} {s}\n", .{ p.id, oneLine(&nb, p.name[0..@min(p.name.len, nb.len)]) }),
        .failed => |f| reply(io, conn, "failed {s} {s}\n", .{ f.id, f.reason }),
        .closed => |n| reply(io, conn, "closed {d}\n", .{n}),
    }
}

fn removeIfOurs(io: Io, dir: Io.Dir, token: *const [32]u8) void {
    var buf: [256]u8 = undefined;
    const text = dir.readFile(io, file_name, &buf) catch return;
    const info = parseFile(text) catch return;
    if (std.mem.eql(u8, &info.token, token)) dir.deleteFile(io, file_name) catch {};
}

pub fn parseRequest(line: []const u8, token: *const [32]u8) error{ BadToken, BadVersion, Malformed }!Request {
    var it = std.mem.tokenizeScalar(u8, std.mem.trimEnd(u8, line, "\r\n"), ' ');
    if (!std.mem.eql(u8, it.next() orelse "", "pair")) return error.Malformed;
    if (!std.mem.eql(u8, it.next() orelse "", "v0")) return error.BadVersion;
    const tok = it.next() orelse return error.Malformed;
    if (tok.len != token.len or !std.crypto.timing_safe.eql([32]u8, tok[0..32].*, token.*)) return error.BadToken;
    var req: Request = .{};
    req.seconds = std.fmt.parseInt(u32, it.next() orelse return error.Malformed, 10) catch return error.Malformed;
    req.pairings = std.fmt.parseInt(u32, it.next() orelse return error.Malformed, 10) catch return error.Malformed;
    req.method = std.meta.stringToEnum(Method, it.next() orelse return error.Malformed) orelse return error.Malformed;
    const p = it.next() orelse return error.Malformed;
    req.perms = if (std.mem.eql(u8, p, "-")) null else Perms.parse(p) orelse return error.Malformed;
    if (it.next() != null) return error.Malformed;
    return req;
}

const FileInfo = struct { port: u16, token: [32]u8 };

fn parseFile(text: []const u8) error{Malformed}!FileInfo {
    var it = std.mem.splitScalar(u8, text, '\n');
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, it.next() orelse "", "\r"), header)) return error.Malformed;
    const p = std.fmt.parseInt(u16, std.mem.trimEnd(u8, it.next() orelse "", "\r"), 10) catch return error.Malformed;
    const t = std.mem.trimEnd(u8, it.next() orelse "", "\r");
    if (t.len != 32) return error.Malformed;
    return .{ .port = p, .token = t[0..32].* };
}

// --- pair's side ------------------------------------------------------------------------

pub const Client = struct {
    io: Io,
    conn: net.Stream,
    token: [32]u8,
    rb: [2048]u8 = undefined,
    reader: net.Stream.Reader = undefined,

    /// Connects to the share running on this state directory; null when none is (no
    /// control file, or nothing answers at its port: a share that did not exit cleanly).
    pub fn connect(io: Io, dir: Io.Dir) !?Client {
        var buf: [256]u8 = undefined;
        const text = dir.readFile(io, file_name, &buf) catch |e| switch (e) {
            error.FileNotFound => return null,
            else => return e,
        };
        const info = parseFile(text) catch return null;
        const addr: net.IpAddress = .{ .ip4 = .loopback(info.port) };
        const conn = addr.connect(io, .{ .mode = .stream }) catch return null;
        return .{ .io = io, .conn = conn, .token = info.token };
    }

    pub fn close(cl: *Client) void {
        cl.conn.close(cl.io);
    }

    pub const RequestError = error{ Refused, Protocol };

    /// Asks for the window. On error.Refused, `why` holds the share's reason.
    pub fn request(cl: *Client, req: Request, why: *[]const u8) RequestError!Opened {
        var pb: [16]u8 = undefined;
        const perms = if (req.perms) |p| std.fmt.bufPrint(&pb, "{f}", .{p}) catch unreachable else "-";
        var wb: [256]u8 = undefined;
        var w = cl.conn.writer(cl.io, &wb);
        w.interface.print("pair v0 {s} {d} {d} {t} {s}\n", .{ &cl.token, req.seconds, req.pairings, req.method, perms }) catch return error.Protocol;
        w.interface.flush() catch return error.Protocol;
        cl.reader = cl.conn.reader(cl.io, &cl.rb);
        const line = (cl.reader.interface.takeDelimiter('\n') catch return error.Protocol) orelse return error.Protocol;
        if (std.mem.startsWith(u8, line, "err ")) {
            why.* = line[4..];
            return error.Refused;
        }
        return parseOpened(line) catch error.Protocol;
    }

    /// The next event; null when the share went away. Slices point into the client's
    /// buffer until the next call.
    pub fn next(cl: *Client) ?Event {
        const line = (cl.reader.interface.takeDelimiter('\n') catch return null) orelse return null;
        return parseEvent(line) catch null;
    }
};

pub fn parseOpened(line: []const u8) error{Malformed}!Opened {
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\r\n"), ' ');
    if (!std.mem.eql(u8, it.next() orelse "", "ok")) return error.Malformed;
    const seconds = std.fmt.parseInt(u32, it.next() orelse return error.Malformed, 10) catch return error.Malformed;
    const id = it.next() orelse return error.Malformed;
    const qr = it.next() orelse return error.Malformed;
    const addr = it.next() orelse return error.Malformed;
    const pin = it.next() orelse return error.Malformed;
    return .{ .seconds = seconds, .id = id, .qr_ticket = undash(qr), .addr_ticket = addr, .pin = undash(pin), .name = it.rest() };
}

fn undash(s: []const u8) []const u8 {
    return if (std.mem.eql(u8, s, "-")) "" else s;
}

pub fn parseEvent(line: []const u8) error{Malformed}!Event {
    const l = std.mem.trimEnd(u8, line, "\r\n");
    var it = std.mem.splitScalar(u8, l, ' ');
    const kind = it.next() orelse return error.Malformed;
    if (std.mem.eql(u8, kind, "closed")) return .{ .closed = std.fmt.parseInt(u32, it.next() orelse return error.Malformed, 10) catch return error.Malformed };
    const id = it.next() orelse return error.Malformed;
    if (std.mem.eql(u8, kind, "paired")) return .{ .paired = .{ .id = id, .name = it.rest() } };
    if (std.mem.eql(u8, kind, "failed")) return .{ .failed = .{ .id = id, .reason = it.rest() } };
    return error.Malformed;
}

// --- tests ------------------------------------------------------------------------------

const testing = std.testing;

test "request and replies round-trip through their text" {
    const tok = "0123456789abcdef0123456789abcdef".*;
    const req = try parseRequest("pair v0 0123456789abcdef0123456789abcdef 60 2 pin input\n", &tok);
    try testing.expectEqual(@as(u32, 60), req.seconds);
    try testing.expectEqual(@as(u32, 2), req.pairings);
    try testing.expectEqual(Method.pin, req.method);
    try testing.expectEqual(Perms{ .input = true, .clipboard = false }, req.perms.?);
    try testing.expectError(error.BadToken, parseRequest("pair v0 0123456789abcdef0123456789abcdee 60 2 pin -", &tok));
    try testing.expectError(error.BadVersion, parseRequest("pair v9 x", &tok));
    try testing.expectError(error.Malformed, parseRequest("pair v0 0123456789abcdef0123456789abcdef 60 2 pin - extra", &tok));

    const o = try parseOpened("ok 120 abcd - TELECONS1:ADDR 123456 My PC");
    try testing.expectEqualStrings("", o.qr_ticket);
    try testing.expectEqualStrings("123456", o.pin);
    try testing.expectEqualStrings("My PC", o.name);

    const e = try parseEvent("paired ffff iPad Pro");
    try testing.expectEqualStrings("iPad Pro", e.paired.name);
    try testing.expectEqual(@as(u32, 3), (try parseEvent("closed 3")).closed);
}

const FakeHost = struct {
    begun: u32 = 0,
    ended: u32 = 0,
    last: Request = .{},

    fn host(f: *FakeHost) Host {
        return .{ .ctx = f, .begin = begin, .end = end };
    }
    fn begin(ctx: *anyopaque, req: Request, out: *OpenedBuf) error{Refused}!void {
        const f: *FakeHost = @ptrCast(@alignCast(ctx));
        f.begun += 1;
        f.last = req;
        out.seconds = req.seconds;
        OpenedBuf.set(&out.id, &out.id_len, "abababababababababababababababababababababababababababababababab");
        OpenedBuf.set(&out.qr, &out.qr_len, if (req.method == .pin) "" else "TELECONS1:QR");
        OpenedBuf.set(&out.addr, &out.addr_len, "TELECONS1:ADDR");
        OpenedBuf.set(&out.pin, &out.pin_len, "654321");
        OpenedBuf.set(&out.name, &out.name_len, "the\nhost");
    }
    fn end(ctx: *anyopaque) void {
        const f: *FakeHost = @ptrCast(@alignCast(ctx));
        f.ended += 1;
    }
};

test "pair hands its window to a running share over loopback" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expect(try Client.connect(io, tmp.dir) == null);

    var fake: FakeHost = .{};
    var srv = try Server.init(io, tmp.dir, fake.host());
    try srv.start();
    defer srv.deinit();
    // A second share on the same state directory sees the first.
    try testing.expectError(error.AlreadyRunning, Server.init(io, tmp.dir, fake.host()));

    var cl = (try Client.connect(io, tmp.dir)).?;
    var why: []const u8 = "";
    const o = try cl.request(.{ .seconds = 30, .pairings = 2, .method = .pin, .perms = Perms.view }, &why);
    try testing.expectEqual(@as(u32, 30), o.seconds);
    try testing.expectEqualStrings("", o.qr_ticket);
    try testing.expectEqualStrings("654321", o.pin);
    try testing.expectEqualStrings("the host", o.name);
    try testing.expectEqual(@as(u32, 2), fake.last.pairings);
    try testing.expectEqual(Owner.remote, srv.current()[0]);
    try testing.expectEqual(Perms.view, srv.current()[1].?);
    // The share's own window waits while this one is open.
    try testing.expect(!srv.setLocal(true));

    // A second pair is turned away while the window is open.
    var cl2 = (try Client.connect(io, tmp.dir)).?;
    try testing.expectError(error.Refused, cl2.request(.{}, &why));
    try testing.expect(std.mem.indexOf(u8, why, "already open") != null);
    cl2.close();

    try testing.expect(srv.forward(.{ .paired = .{ .id = "cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd", .name = "iPad" } }));
    try testing.expect(srv.forward(.{ .closed = 1 }));
    const ev = cl.next().?;
    try testing.expectEqualStrings("iPad", ev.paired.name);
    try testing.expectEqual(@as(u32, 1), cl.next().?.closed);
    try testing.expectEqual(Owner.none, srv.current()[0]);
    cl.close();

    // A pair that hangs up mid-window closes it on the host.
    var cl3 = (try Client.connect(io, tmp.dir)).?;
    _ = try cl3.request(.{}, &why);
    cl3.close();
    var tries: u32 = 0;
    while (fake.ended == 0 and tries < 200) : (tries += 1) try io.sleep(.fromMilliseconds(10), .awake);
    try testing.expectEqual(@as(u32, 1), fake.ended);
    // A wrong token is refused.
    var cl4 = (try Client.connect(io, tmp.dir)).?;
    cl4.token[0] ^= 1;
    try testing.expectError(error.Refused, cl4.request(.{}, &why));
    cl4.close();
}

test "a control file nobody answers is ignored" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = header ++ "\n1\n0123456789abcdef0123456789abcdef\n" });
    try testing.expect(try Client.connect(io, tmp.dir) == null);
}
