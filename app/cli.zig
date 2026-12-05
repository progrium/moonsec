//! The everyday `telecons` commands, on the C ABI's layer (app/abi.zig), so the CLI and apps
//! that embed telecons run one code path. Design: the "telecons CLI sketch" doc; usage below
//! (`help_text`). The lab commands (sim, soak, run, peer, pattern, ...) stay in app/main.zig
//! as `telecons dev ...`.
//!
//!   telecons share [--pair] [--display N | --window ID|pick] [options]
//!   telecons connect [HOST | TICKET] [options]
//!   telecons pair [options]                  host side: QR code, ticket and PIN
//!   telecons pair TICKET [--pin P]           client side
//!   telecons devices [rm ID | allow ID PERMS | rename ID NAME]   (ID: a prefix or a name)
//!   telecons displays | windows | status | help
//!
//! Options come from, lowest first: built-in defaults, `config.toml` in the state directory
//! (top level, then the command's section, then `[host.NAME]` for `connect`),
//! `$TELECONS_RELAY`, then the command line. Every option maps onto a field or flag of
//! `telecons_host_config` or `telecons_client_config`.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const abi = @import("abi.zig");
const pairing = @import("pairing.zig");
const pair_cmd = @import("pair_cmd.zig");
const share_ctl = @import("share_ctl.zig");
const clipboard = @import("clipboard");

const c = abi.c;
const pair = core.pair;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

pub const help_text =
    \\usage: telecons <command> [options]
    \\
    \\Everyday commands:
    \\  share                     share this machine's screen with paired devices
    \\  connect [HOST|TICKET]     view and control a paired host (by name or ID prefix)
    \\  pair                      host: open a pairing window (QR code, ticket, PIN)
    \\  pair TICKET [--pin P]     client: pair with a host
    \\  devices                   this device's ID and its paired hosts and clients
    \\  devices rm ID|NAME        forget a paired device (this side only)
    \\  devices allow ID|NAME PERMS  what a paired client may do: view, full, or input,clipboard
    \\  devices rename ID|NAME NEW   rename a paired device in this device's lists
    \\  displays | windows        what `share` can capture here
    \\  status                    version, features, state directory, pairing counts
    \\  dev ...                   lab tools: sim, soak, run, peer, pattern (telecons dev help)
    \\
    \\Options for every command:
    \\  --state-dir DIR           device key, paired devices, config.toml
    \\                            (default: $TELECONS_STATE_DIR, else the per-user config dir)
    \\  --name NAME               this device's name shown to others (default: computer name)
    \\  --relay default|off|URL   n0's public relays (default), direct only, or your own relay
    \\  --relay-ca PEM-FILE       extra CA for a self-hosted relay
    \\  --bind IP:PORT            local address to bind
    \\  --backend system|synthetic  the OS's capture/encode/decode (default), or the test pattern
    \\  -v, -vv                   share/connect: why the stream changes (rate ladder steps, rate cuts,
    \\                            loss policy, reconfigures) and full stats every 2 s; -vv: debug logs
    \\  --json                    share/connect: events and stats as one JSON object per line on stdout,
    \\                            logs as JSON lines on stderr
    \\
    \\Logs: TELECONS_LOG=LEVEL[,SCOPE=LEVEL...] (error, warn, info, debug), like rate=debug or
    \\iroh=debug (the network layer's own logs); -v is TELECONS_LOG=rate=info.
    \\
    \\share:
    \\  --pair                    also open a pairing window while sharing (see pair)
    \\  --display N               display index from `telecons displays` (default: first)
    \\  --window ID|pick          share one window (`telecons windows`), or pick it in the OS's dialog
    \\  --focus                   bring the shared window to the front when a session starts (macOS)
    \\  --codec auto|h264|hevc|av1  preferred codec (default: auto)
    \\  --fps N  --size WxH  --bitrate BPS   start values (default: 60, the display's size, 10 Mbit/s)
    \\  --yuv444  --ten-bit  --no-hdr        format preferences when the client decodes them
    \\  --no-sharp-text           no lossless tiles or keep-sharp metadata for still text
    \\  --no-adapt                fixed bitrate and loss handling instead of adapting to the link
    \\  --game                    latency first: ~30% less bitrate for ~40% less frame delay
    \\  --no-audio  --no-clipboard
    \\  --max-clients N           clients at once (default: 1, where a new device takes over; up to 32)
    \\  --input everyone|owner    with --max-clients above 1: every device's input applies (default),
    \\                            or only one device's at a time (the first to join)
    \\  --stats                   print each session's telemetry every 2 s
    \\  --seconds N               stop after N seconds (default: until Ctrl-C)
    \\
    \\connect:
    \\  --fullscreen  --view-only (send no input)  --no-audio  --no-clipboard  --no-sharp-text
    \\  --codecs h264,hevc,av1    codecs to offer (default: all the decoder has)
    \\  --max-size WxH            largest picture to ask for
    \\  --gamepad pad|mouse       gamepads reach the host as gamepads (default), or drive its mouse:
    \\                            left stick pointer, right stick scroll, A/B/X click; holding
    \\                            Start + Back switches while connected (--no-gamepad-chord: it doesn't)
    \\  --stats                   print the stream's telemetry every 2 s
    \\  --timeout S               connect timeout (default: 30)
    \\  --seconds N               disconnect after N seconds (default: until the window closes or Ctrl-C)
    \\
    \\pair (host):
    \\  --seconds N (default 120)  --pairings N (default 1)  --allow view|full|input,clipboard
    \\  --pin-only | --qr-only  --ticket-file F (QR ticket to F, address ticket to F.addr)  --qr-svg F
    \\  While `share` runs, `pair` opens its window on the share: paired devices connect at once.
    \\  --reset-identity          a new device key first; every client has to pair again
    \\
    \\Example:
    \\  desktop$ telecons pair            # shows a QR code, a ticket and a PIN
    \\  laptop$  telecons pair TELECONS1:...
    \\  desktop$ telecons share
    \\  laptop$  telecons connect desktop
    \\
;

const Backend = enum { system, synthetic };

const Opts = struct {
    // every command
    state_dir: ?[]const u8 = null,
    name: ?[]const u8 = null,
    relay: []const u8 = "default",
    relay_ca: ?[]const u8 = null,
    bind: ?[]const u8 = null,
    backend: Backend = .system,
    // share
    pair: bool = false,
    display: u32 = 0,
    window: u64 = 0,
    focus: bool = false,
    codec: u32 = 0,
    fps: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    bitrate: u64 = 0,
    yuv444: bool = false,
    ten_bit: bool = false,
    hdr: bool = true,
    sharp_text: bool = true,
    adapt: bool = true,
    game: bool = false,
    audio: bool = true,
    clipboard: bool = true,
    max_clients: u32 = 1,
    /// Multi-user hosts: every member's input applies (`everyone`), or only the owner's.
    input_everyone: bool = true,
    stats: bool = false,
    seconds: ?u32 = null,
    // pair
    pairings: u32 = 1,
    allow: ?[]const u8 = null,
    pin_only: bool = false,
    qr_only: bool = false,
    /// `pair --reset-identity` (command line only): a new device key; every client pairs again.
    reset_identity: bool = false,
    ticket_file: ?[]const u8 = null,
    qr_svg: ?[]const u8 = null,
    pin: ?[]const u8 = null,
    // connect
    fullscreen: bool = false,
    view_only: bool = false,
    codecs: u32 = 0,
    max_width: u32 = 0,
    max_height: u32 = 0,
    timeout_s: u32 = 30,
    // logging (share, connect)
    /// -v: why the stream changes (rate ladder, cuts, loss policy) and fuller stats;
    /// -vv: debug logs too.
    verbose: u8 = 0,
    /// One JSON object per line for events and stats on stdout, logs as JSON on stderr.
    json: bool = false,
    // connect: gamepads
    gamepad_mouse: bool = false,
    gamepad_chord: bool = true,
};

/// Options that take no value; `--no-NAME` sets them false, and config.toml says
/// `name = true|false`.
const bool_opts = [_][]const u8{ "pair", "focus", "yuv444", "ten-bit", "hdr", "sharp-text", "adapt", "game", "audio", "clipboard", "stats", "pin-only", "qr-only", "reset-identity", "fullscreen", "view-only", "json", "gamepad-chord" };

fn isBool(key: []const u8) bool {
    for (bool_opts) |b| if (eq(u8, b, key)) return true;
    return false;
}

const Usage = error.Usage;

fn usageError(comptime fmt: []const u8, args: anytype) error{Usage} {
    if (!builtin.is_test) std.debug.print("telecons: " ++ fmt ++ "\n", args);
    return Usage;
}

fn parseSize(v: []const u8) !struct { u32, u32 } {
    const x = std.mem.indexOfScalar(u8, v, 'x') orelse return usageError("sizes are WxH, like 1920x1080 (got {s})", .{v});
    return .{ try std.fmt.parseInt(u32, v[0..x], 10), try std.fmt.parseInt(u32, v[x + 1 ..], 10) };
}

fn codecValue(name: []const u8) ?u32 {
    if (eq(u8, name, "auto")) return 0;
    if (eq(u8, name, "h264") or eq(u8, name, "avc")) return c.TELECONS_CODEC_H264;
    if (eq(u8, name, "hevc") or eq(u8, name, "h265")) return c.TELECONS_CODEC_HEVC;
    if (eq(u8, name, "av1")) return c.TELECONS_CODEC_AV1;
    return null;
}

fn codecName(codec: u32) []const u8 {
    return switch (codec) {
        c.TELECONS_CODEC_H264 => "H.264",
        c.TELECONS_CODEC_HEVC => "HEVC",
        c.TELECONS_CODEC_AV1 => "AV1",
        c.TELECONS_CODEC_PASSTHROUGH => "passthrough",
        else => "unknown codec",
    };
}

fn boolValue(v: []const u8) !bool {
    if (eq(u8, v, "true") or eq(u8, v, "yes") or eq(u8, v, "on")) return true;
    if (eq(u8, v, "false") or eq(u8, v, "no") or eq(u8, v, "off")) return false;
    return usageError("expected true or false, got {s}", .{v});
}

/// Sets one option. `key` has no leading dashes; `-` and `_` are the same.
fn apply(o: *Opts, raw_key: []const u8, value: ?[]const u8) !void {
    var kb: [32]u8 = undefined;
    if (raw_key.len > kb.len) return usageError("unknown option --{s}", .{raw_key});
    const key = kb[0..raw_key.len];
    for (raw_key, key) |ch, *d| d.* = if (ch == '_') '-' else ch;

    if (std.mem.startsWith(u8, key, "no-") and isBool(key[3..])) return setBool(o, key[3..], false);
    if (isBool(key)) return setBool(o, key, if (value) |v| try boolValue(v) else true);
    const v = value orelse return usageError("--{s} needs a value", .{key});
    if (eq(u8, key, "state-dir")) o.state_dir = v else if (eq(u8, key, "name")) o.name = v else if (eq(u8, key, "relay")) o.relay = v else if (eq(u8, key, "relay-ca")) o.relay_ca = v else if (eq(u8, key, "bind")) o.bind = v else if (eq(u8, key, "backend")) {
        o.backend = std.meta.stringToEnum(Backend, v) orelse return usageError("--backend is system or synthetic", .{});
    } else if (eq(u8, key, "display")) o.display = try std.fmt.parseInt(u32, v, 10) else if (eq(u8, key, "window")) {
        o.window = if (eq(u8, v, "pick")) c.TELECONS_WINDOW_PICK else try std.fmt.parseInt(u64, v, 10);
    } else if (eq(u8, key, "codec")) {
        o.codec = codecValue(v) orelse return usageError("--codec is auto, h264, hevc or av1", .{});
    } else if (eq(u8, key, "codecs")) {
        o.codecs = 0;
        var it = std.mem.tokenizeScalar(u8, v, ',');
        while (it.next()) |n| o.codecs |= switch (codecValue(n) orelse 0) {
            c.TELECONS_CODEC_H264 => c.TELECONS_CODECS_H264,
            c.TELECONS_CODEC_HEVC => c.TELECONS_CODECS_HEVC,
            c.TELECONS_CODEC_AV1 => c.TELECONS_CODECS_AV1,
            else => return usageError("--codecs is a list of h264, hevc and av1", .{}),
        };
    } else if (eq(u8, key, "fps")) o.fps = try std.fmt.parseInt(u32, v, 10) else if (eq(u8, key, "size")) {
        o.width, o.height = try parseSize(v);
    } else if (eq(u8, key, "max-size")) {
        o.max_width, o.max_height = try parseSize(v);
    } else if (eq(u8, key, "bitrate")) o.bitrate = try std.fmt.parseInt(u64, v, 10) else if (eq(u8, key, "max-clients")) o.max_clients = try std.fmt.parseInt(u32, v, 10) else if (eq(u8, key, "seconds")) o.seconds = try std.fmt.parseInt(u32, v, 10) else if (eq(u8, key, "pairings")) o.pairings = try std.fmt.parseInt(u32, v, 10) else if (eq(u8, key, "allow")) {
        if (pair.allowlist.Perms.parse(v) == null) return usageError("--allow is view, full, or a list of input and clipboard", .{});
        o.allow = v;
    } else if (eq(u8, key, "verbose")) {
        o.verbose = std.fmt.parseInt(u8, v, 10) catch @intFromBool(try boolValue(v));
    } else if (eq(u8, key, "ticket-file")) o.ticket_file = v else if (eq(u8, key, "qr-svg")) o.qr_svg = v else if (eq(u8, key, "pin")) o.pin = v else if (eq(u8, key, "timeout")) o.timeout_s = try std.fmt.parseInt(u32, v, 10) else if (eq(u8, key, "input")) {
        o.input_everyone = if (eq(u8, v, "everyone")) true else if (eq(u8, v, "owner")) false else return usageError("--input is everyone or owner", .{});
    } else if (eq(u8, key, "gamepad")) {
        o.gamepad_mouse = if (eq(u8, v, "mouse")) true else if (eq(u8, v, "pad")) false else return usageError("--gamepad is pad or mouse", .{});
    } else return usageError("unknown option --{s}", .{key});
}

fn setBool(o: *Opts, key: []const u8, v: bool) void {
    inline for (@typeInfo(Opts).@"struct".field_names, @typeInfo(Opts).@"struct".field_types) |f_name, f_type| {
        if (f_type != bool) continue;
        const name = comptime blk: {
            var n: [f_name.len]u8 = undefined;
            for (f_name, 0..) |ch, i| n[i] = if (ch == '_') '-' else ch;
            const final = n;
            break :blk final;
        };
        if (eq(u8, key, &name)) @field(o, f_name) = v;
    }
}

const Kv = struct { key: []const u8, value: ?[]const u8 };

/// The command line after the command: options (in order, to apply last) and positionals.
const Cli = struct {
    kvs: std.ArrayList(Kv) = .empty,
    pos: std.ArrayList([]const u8) = .empty,
    help: bool = false,

    fn parse(gpa: Allocator, args: []const [:0]const u8) !Cli {
        var r: Cli = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const s: []const u8 = args[i];
            if (eq(u8, s, "-h") or eq(u8, s, "--help")) {
                r.help = true;
            } else if (s.len >= 2 and s[0] == '-' and s[1] == 'v' and std.mem.allEqual(u8, s[1..], 'v')) {
                try r.kvs.append(gpa, .{ .key = "verbose", .value = try gpa.print("{d}", .{s.len - 1}) });
            } else if (eq(u8, s, "--verbose")) {
                try r.kvs.append(gpa, .{ .key = "verbose", .value = "1" });
            } else if (std.mem.startsWith(u8, s, "--") and s.len > 2) {
                var key = s[2..];
                var value: ?[]const u8 = null;
                if (std.mem.indexOfScalar(u8, key, '=')) |e| {
                    value = key[e + 1 ..];
                    key = key[0..e];
                } else if (!isBool(key) and !(std.mem.startsWith(u8, key, "no-") and isBool(key[3..]))) {
                    if (i + 1 >= args.len) return usageError("--{s} needs a value", .{key});
                    i += 1;
                    value = args[i];
                }
                try r.kvs.append(gpa, .{ .key = key, .value = value });
            } else try r.pos.append(gpa, s);
        }
        return r;
    }

    fn stateDir(self: *const Cli) ?[]const u8 {
        var dir: ?[]const u8 = null;
        for (self.kvs.items) |kv| if (eq(u8, kv.key, "state-dir") or eq(u8, kv.key, "state_dir")) {
            dir = kv.value;
        };
        return dir;
    }
};

// --- config.toml --------------------------------------------------------------------------

/// A small subset of TOML: `[section]` / `[host.NAME]` / `[host."NAME"]` headers and
/// `key = value` lines, where a value is a "string", a number or true/false; `#` comments.
const Config = struct {
    const Entry = struct { section: []const u8, key: []const u8, value: []const u8 };
    entries: std.ArrayList(Entry) = .empty,

    fn parse(gpa: Allocator, text: []const u8) !Config {
        var cfg: Config = .{};
        var section: []const u8 = "";
        var it = std.mem.splitScalar(u8, text, '\n');
        var line_no: usize = 0;
        while (it.next()) |raw| {
            line_no += 1;
            const line = std.mem.trim(u8, stripComment(raw), " \t\r");
            if (line.len == 0) continue;
            if (line[0] == '[') {
                if (line[line.len - 1] != ']') return configError(line_no, "a section header ends with ]");
                const inner = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
                section = try unquoteSection(gpa, inner);
                continue;
            }
            const e = std.mem.indexOfScalar(u8, line, '=') orelse return configError(line_no, "expected key = value");
            const key = std.mem.trim(u8, line[0..e], " \t");
            var value = std.mem.trim(u8, line[e + 1 ..], " \t");
            if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0]) value = value[1 .. value.len - 1];
            if (key.len == 0) return configError(line_no, "empty key");
            try cfg.entries.append(gpa, .{ .section = section, .key = key, .value = value });
        }
        return cfg;
    }

    fn stripComment(line: []const u8) []const u8 {
        var quote: u8 = 0;
        for (line, 0..) |ch, i| {
            if (quote != 0) {
                if (ch == quote) quote = 0;
            } else if (ch == '"' or ch == '\'') quote = ch else if (ch == '#') return line[0..i];
        }
        return line;
    }

    fn unquoteSection(gpa: Allocator, inner: []const u8) ![]const u8 {
        // host."My PC" -> host.My PC
        var out: std.ArrayList(u8) = .empty;
        for (inner) |ch| if (ch != '"' and ch != '\'') try out.append(gpa, ch);
        return out.items;
    }

    fn configError(line: usize, comptime what: []const u8) error{Usage} {
        return usageError("config.toml line {d}: " ++ what, .{line});
    }

    fn applySection(cfg: *const Config, o: *Opts, section: []const u8) !void {
        for (cfg.entries.items) |e| if (std.ascii.eqlIgnoreCase(e.section, section)) {
            // Not a setting: it would make a new key on every run.
            if (std.mem.eql(u8, e.key, "reset-identity") or std.mem.eql(u8, e.key, "reset_identity")) return usageError("config.toml: reset-identity only works on the command line", .{});
        };
        for (cfg.entries.items) |e| if (std.ascii.eqlIgnoreCase(e.section, section)) apply(o, e.key, e.value) catch |err| {
            std.debug.print("telecons: in config.toml{s}{s}{s}: {s} = {s}\n", .{ if (section.len > 0) " [" else "", section, if (section.len > 0) "]" else "", e.key, e.value });
            return err;
        };
    }
};

// --- running ----------------------------------------------------------------------------

const Ctx = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    w: *Io.Writer,
    o: Opts = .{},
    cli: Cli,
    state_dir: []const u8 = "",
    config: Config = .{},

    fn z(ctx: *Ctx, s: ?[]const u8) !?[*:0]const u8 {
        const v = s orelse return null;
        return (try ctx.gpa.dupeSentinel(u8, v, 0)).ptr;
    }

    fn relayMode(ctx: *const Ctx) u32 {
        const r = ctx.o.relay;
        if (eq(u8, r, "default") or eq(u8, r, "n0")) return c.TELECONS_RELAY_DEFAULT;
        if (eq(u8, r, "off") or eq(u8, r, "none") or eq(u8, r, "disabled")) return c.TELECONS_RELAY_DISABLED;
        return c.TELECONS_RELAY_CUSTOM;
    }

    fn relayUrl(ctx: *Ctx) !?[*:0]const u8 {
        return if (ctx.relayMode() == c.TELECONS_RELAY_CUSTOM) ctx.z(ctx.o.relay) else null;
    }

    fn relayCa(ctx: *Ctx) !?[*:0]const u8 {
        const path = ctx.o.relay_ca orelse return null;
        const text = Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, .limited(1 << 20)) catch |e| {
            std.debug.print("telecons: cannot read --relay-ca {s}: {t}\n", .{ path, e });
            return e;
        };
        return (try ctx.gpa.dupeSentinel(u8, text, 0)).ptr;
    }

    fn backend(ctx: *const Ctx) u32 {
        return switch (ctx.o.backend) {
            .system => c.TELECONS_BACKEND_SYSTEM,
            .synthetic => c.TELECONS_BACKEND_SYNTHETIC,
        };
    }

    fn openState(ctx: *Ctx) !pairing.State {
        return pairing.State.open(ctx.gpa, ctx.io, ctx.state_dir) catch |e| {
            std.debug.print("telecons: cannot open the state directory {s}: {t}\n", .{ ctx.state_dir, e });
            if (e == error.InsecurePermissions) std.debug.print("telecons: group or others can write it; run `chmod go-w {s}`\n", .{ctx.state_dir});
            return e;
        };
    }

    fn pairCtx(ctx: *Ctx) pair_cmd.Ctx {
        return .{ .gpa = ctx.gpa, .io = ctx.io, .env = ctx.env, .p = .{ .state_dir = ctx.state_dir } };
    }
};

/// The system clipboard if asked for and there is one (a Linux build needs
/// -Dlinux-clipboard and a display), else none, with a note.
fn clipboardMode(want: bool) u32 {
    if (!want) return c.TELECONS_CLIPBOARD_OFF;
    var sys = clipboard.System.open() orelse {
        std.debug.print("telecons: no system clipboard here; clipboard sync is off\n", .{});
        return c.TELECONS_CLIPBOARD_OFF;
    };
    sys.close();
    return c.TELECONS_CLIPBOARD_SYSTEM;
}

fn libError(what: []const u8, st: c.telecons_status) void {
    var buf: [512]u8 = undefined;
    var len: usize = 0;
    _ = abi.telecons_last_error(&buf, buf.len, &len);
    const msg = buf[0..@min(len, buf.len)];
    std.debug.print("telecons: {s}: {s}{s}{s}\n", .{ what, std.mem.span(abi.telecons_status_string(st)), if (msg.len > 0) ": " else "", msg });
    if (st == c.TELECONS_ERR_UNSUPPORTED and abi.telecons_features() & c.TELECONS_FEATURE_SYSTEM_BACKEND == 0)
        std.debug.print("telecons: this build has no OS backends: rebuild with `zig build install-telecons -Dabi-system=true`, or pass --backend synthetic for the test pattern\n", .{});
}

/// Runs an everyday command. Null: not one of them (the lab commands in app/main.zig).
pub fn run(gpa_in: Allocator, io: Io, env: *const std.process.Environ.Map, argv: []const [:0]const u8) !?u8 {
    const cmd: []const u8 = if (argv.len >= 2) argv[1] else "help";
    const commands = [_][]const u8{ "help", "-h", "--help", "share", "connect", "pair", "devices", "displays", "windows", "status", "version", "--version" };
    var known = false;
    for (commands) |k| known = known or eq(u8, k, cmd);
    if (!known) return null;
    // `pair host` / `pair client` are the lab forms (telecons dev pair ...).
    if (eq(u8, cmd, "pair") and argv.len >= 3 and (eq(u8, argv[2], "host") or eq(u8, argv[2], "client"))) return null;

    var arena: std.heap.ArenaAllocator = .init(gpa_in);
    defer arena.deinit();
    const gpa = arena.allocator();

    var out_buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &out_buf);
    const w = &stdout.interface;
    defer w.flush() catch {};

    if (eq(u8, cmd, "help") or eq(u8, cmd, "-h") or eq(u8, cmd, "--help")) {
        try w.writeAll(help_text);
        return 0;
    }
    if (eq(u8, cmd, "version") or eq(u8, cmd, "--version")) {
        try w.print("telecons {s}\n", .{std.mem.span(abi.telecons_version_string())});
        return 0;
    }

    var ctx: Ctx = .{ .gpa = gpa, .io = io, .env = env, .w = w, .cli = Cli.parse(gpa, argv[2..]) catch return 2 };
    if (ctx.cli.help) {
        try w.writeAll(help_text);
        return 0;
    }
    const ok = runCommand(&ctx, cmd) catch |e| switch (e) {
        error.Usage => return 2,
        else => {
            w.flush() catch {};
            std.debug.print("telecons: {s}: {t}\n", .{ cmd, e });
            return 1;
        },
    };
    return if (ok) 0 else 1;
}

fn runCommand(ctx: *Ctx, cmd: []const u8) !bool {
    // The state directory first: config.toml lives in it.
    ctx.state_dir = ctx.cli.stateDir() orelse try pairing.defaultStateDir(ctx.gpa, ctx.env);
    const cfg_path = try std.fs.path.join(ctx.gpa, &.{ ctx.state_dir, "config.toml" });
    if (Io.Dir.cwd().readFileAlloc(ctx.io, cfg_path, ctx.gpa, .limited(1 << 20))) |text| {
        ctx.config = try Config.parse(ctx.gpa, text);
    } else |e| switch (e) {
        error.FileNotFound => {},
        else => {
            std.debug.print("telecons: cannot read {s}: {t}\n", .{ cfg_path, e });
            return e;
        },
    }

    // connect: which paired host, so its [host.NAME] section applies.
    var target: ?Target = null;
    if (eq(u8, cmd, "connect")) target = try resolveHost(ctx, if (ctx.cli.pos.items.len > 0) ctx.cli.pos.items[0] else null) orelse return false;

    try ctx.config.applySection(&ctx.o, "");
    try ctx.config.applySection(&ctx.o, cmd);
    if (target) |t| if (t.name.len > 0) {
        const sec = try ctx.gpa.print("host.{s}", .{t.name});
        try ctx.config.applySection(&ctx.o, sec);
        const sec_id = try ctx.gpa.print("host.{s}", .{&pair.id.short(&t.id)});
        try ctx.config.applySection(&ctx.o, sec_id);
    };
    if (ctx.env.get("TELECONS_RELAY")) |r| ctx.o.relay = r;
    for (ctx.cli.kvs.items) |kv| try apply(&ctx.o, kv.key, kv.value);
    ctx.o.state_dir = ctx.state_dir;
    logs.setup(ctx.io, ctx.o.verbose, ctx.o.json, ctx.env.get("TELECONS_LOG"));

    if (eq(u8, cmd, "share")) return share(ctx, .share);
    if (eq(u8, cmd, "connect")) return connect(ctx, target.?);
    if (eq(u8, cmd, "pair")) {
        if (ctx.cli.pos.items.len == 0) return share(ctx, .pair_only);
        if (ctx.cli.pos.items.len == 1) return pairClient(ctx, ctx.cli.pos.items[0]);
        return usageError("usage: telecons pair [options] | telecons pair TICKET [--pin P]", .{});
    }
    if (eq(u8, cmd, "devices")) return devices(ctx);
    if (eq(u8, cmd, "displays")) return listCapture(ctx, .displays);
    if (eq(u8, cmd, "windows")) return listCapture(ctx, .windows);
    if (eq(u8, cmd, "status")) return status(ctx);
    unreachable;
}

// --- logs and events ---------------------------------------------------------------------

/// Runtime log levels for `std.log` (app/main.zig routes `std_options.logFn` here): a
/// default and per-scope overrides, from -v / -vv and `TELECONS_LOG` (`debug`, or
/// `info,rate=debug,mac_host=warn`; `iroh=LEVEL` is the shim's, see shim/src/lib.rs).
/// Without -v the `.rate` scope (app/ratelog.zig: why the stream changes) stays quiet.
pub const logs = struct {
    const max_scopes = 16;
    var default_level: std.log.Level = .info;
    var scope_names: [max_scopes][32]u8 = undefined;
    var scope_lens: [max_scopes]usize = @splat(0);
    var scope_levels: [max_scopes]std.log.Level = undefined;
    var n_scopes: usize = 0;
    var json: bool = false;
    var io: ?Io = null;
    var quiet_rate = true;

    pub fn setup(io_: Io, verbose: u8, as_json: bool, env: ?[]const u8) void {
        io = io_;
        json = as_json;
        if (verbose >= 1) quiet_rate = false;
        if (verbose >= 2) default_level = .debug;
        const spec = env orelse return;
        var it = std.mem.tokenizeScalar(u8, spec, ',');
        while (it.next()) |raw| {
            const item = std.mem.trim(u8, raw, " ");
            if (std.mem.indexOfScalar(u8, item, '=')) |e| {
                const lvl = parseLevel(item[e + 1 ..]) orelse continue;
                const name = item[0..e];
                if (n_scopes == max_scopes or name.len > 32) continue;
                @memcpy(scope_names[n_scopes][0..name.len], name);
                scope_lens[n_scopes] = name.len;
                scope_levels[n_scopes] = lvl;
                n_scopes += 1;
            } else if (parseLevel(item)) |lvl| {
                default_level = lvl;
                quiet_rate = false;
            }
        }
    }

    fn parseLevel(t: []const u8) ?std.log.Level {
        if (eq(u8, t, "error") or eq(u8, t, "err")) return .err;
        if (eq(u8, t, "warn") or eq(u8, t, "warning")) return .warn;
        if (eq(u8, t, "info")) return .info;
        if (eq(u8, t, "debug") or eq(u8, t, "trace")) return .debug;
        return null;
    }

    fn levelFor(scope: []const u8) std.log.Level {
        for (0..n_scopes) |i| if (eq(u8, scope_names[i][0..scope_lens[i]], scope)) return scope_levels[i];
        if (quiet_rate and eq(u8, scope, "rate")) return .warn;
        return default_level;
    }

    fn seconds() f64 {
        const i = io orelse return 0;
        return @as(f64, @floatFromInt(Io.Clock.real.now(i).toMilliseconds())) / 1000.0;
    }

    pub fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
        if (@backingInt(level) > @backingInt(levelFor(@tagName(scope)))) return;
        var buf: [4096]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, format, args) catch buf[0..];
        if (json) {
            var line: [4608]u8 = undefined;
            const text = std.fmt.bufPrint(&line, "{{\"t\":{d:.3},\"log\":\"{s}\",\"scope\":\"{s}\",\"msg\":{f}}}", .{ seconds(), level.asText(), @tagName(scope), std.json.fmt(msg, .{}) }) catch return;
            std.debug.print("{s}\n", .{text});
        } else if (scope == .default) {
            std.debug.print("{s}: {s}\n", .{ level.asText(), msg });
        } else std.debug.print("{s}({s}): {s}\n", .{ level.asText(), @tagName(scope), msg });
    }
};

/// An event on stdout: the `human` line, or with --json one object with `fields`.
fn emit(ctx: *Ctx, name: []const u8, fields: anytype, comptime human: []const u8, hargs: anytype) !void {
    const w = ctx.w;
    if (!ctx.o.json) return w.print(human ++ "\n", hargs);
    try w.print("{{\"t\":{d:.3},\"event\":\"{s}\"", .{ logs.seconds(), name });
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |f_name| {
        try w.print(",\"{s}\":{f}", .{ f_name, std.json.fmt(@field(fields, f_name), .{}) });
    }
    try w.writeAll("}\n");
}

// --- stopping on Ctrl-C -------------------------------------------------------------------

var stop_requested: std.atomic.Value(bool) = .init(false);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
}

/// The first Ctrl-C asks the loop to stop (so the host says goodbye to its clients); the
/// second one kills the process as usual.
fn catchInterrupt() void {
    if (builtin.target.os.tag == .windows) return;
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = std.posix.SA.RESETHAND };
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
}

fn nowS(io: Io) i64 {
    return Io.Clock.awake.now(io).toSeconds();
}

// --- share and pair (host) ------------------------------------------------------------------

const HostMode = enum { share, pair_only };

fn share(ctx: *Ctx, mode: HostMode) !bool {
    const o = &ctx.o;
    if (o.reset_identity and mode != .pair_only) return usageError("--reset-identity goes with `telecons pair`", .{});
    if (mode == .pair_only) {
        if (o.reset_identity) {
            if (!try resetIdentity(ctx)) return false;
        } else if (try pairThroughShare(ctx)) |ok| return ok;
    }
    var flags: u32 = 0;
    if (o.adapt) flags |= c.TELECONS_HOST_RATE_CONTROL | c.TELECONS_HOST_LOSS_POLICY;
    if (o.yuv444) flags |= c.TELECONS_HOST_YUV444;
    if (o.ten_bit) flags |= c.TELECONS_HOST_TEN_BIT;
    if (!o.hdr) flags |= c.TELECONS_HOST_NO_HDR;
    if (!o.audio) flags |= c.TELECONS_HOST_NO_AUDIO;
    if (o.sharp_text) flags |= c.TELECONS_HOST_TILES;
    if (o.focus) flags |= c.TELECONS_HOST_FOCUS_WINDOW;
    if (o.game) flags |= c.TELECONS_HOST_GAME;
    if (o.input_everyone) flags |= c.TELECONS_HOST_INPUT_EVERYONE;
    // pair: no session streams (a paired client that connects is closed again), so the
    // test pattern serves when this build has no OS backends.
    const backend: u32 = if (mode == .pair_only and abi.telecons_features() & c.TELECONS_FEATURE_SYSTEM_BACKEND == 0) c.TELECONS_BACKEND_SYNTHETIC else ctx.backend();
    if (mode == .pair_only) o.clipboard = false;
    var cfg = std.mem.zeroes(c.telecons_host_config);
    cfg.struct_size = @sizeOf(c.telecons_host_config);
    cfg.backend = backend;
    cfg.state_dir = (try ctx.z(ctx.state_dir)).?;
    cfg.name = try ctx.z(o.name);
    cfg.flags = flags;
    cfg.codec = o.codec;
    cfg.fps = o.fps;
    cfg.display = o.display;
    cfg.width = o.width;
    cfg.height = o.height;
    cfg.bitrate_bps = o.bitrate;
    cfg.clipboard = clipboardMode(o.clipboard);
    cfg.max_clients = o.max_clients;
    cfg.relay_mode = ctx.relayMode();
    cfg.relay_url = try ctx.relayUrl();
    cfg.relay_ca_pem = try ctx.relayCa();
    cfg.bind_addr = try ctx.z(o.bind);
    cfg.window = o.window;

    var host: ?*c.telecons_host = null;
    var st = abi.telecons_host_create(&cfg, &host);
    if (st != c.TELECONS_OK) {
        libError("cannot start the host", st);
        return false;
    }
    defer abi.telecons_host_destroy(host); // says goodbye to every client
    st = abi.telecons_host_listen(host);
    if (st != c.TELECONS_OK) {
        libError("cannot listen", st);
        return false;
    }
    var idb: [80]u8 = undefined;
    var len: usize = 0;
    _ = abi.telecons_host_id(host, &idb, idb.len, &len);
    const id = idb[0..@min(len, 64)];
    const w = ctx.w;
    var nb: [256]u8 = undefined;
    const name = o.name orelse deviceName(ctx, &nb);

    var st_dir = try ctx.openState();
    defer st_dir.close();
    var clients = try st_dir.loadList(.clients);
    const n_clients = clients.len();
    clients.deinit();

    // `telecons pair` while this runs opens its window here (app/share_ctl.zig).
    var hctl: HostCtl = .{ .host = host, .name = name, .id = id };
    var ctl_srv: ?share_ctl.Server = null;
    if (mode == .share) {
        if (share_ctl.Server.init(ctx.io, st_dir.dir, hctl.ctlHost())) |srv| {
            ctl_srv = srv;
            ctl_srv.?.start() catch |e| {
                std.debug.print("telecons: `telecons pair` cannot reach this share ({t}); pair before sharing\n", .{e});
                ctl_srv.?.deinit();
                ctl_srv = null;
            };
        } else |e| switch (e) {
            error.AlreadyRunning => std.debug.print("telecons: another `telecons share` is running with this state directory ({s}); both use this device's key, so clients may reach either\n", .{ctx.state_dir}),
            else => std.debug.print("telecons: `telecons pair` cannot reach this share ({t}); pair before sharing\n", .{e}),
        }
    }
    defer if (ctl_srv) |*srv| srv.deinit();
    const ctl: ?*share_ctl.Server = if (ctl_srv) |*srv| srv else null;

    if (mode == .share) {
        var sb: [64]u8 = undefined;
        const what = if (o.window == c.TELECONS_WINDOW_PICK) "the window you pick" else if (o.window != 0) try std.fmt.bufPrint(&sb, "window {d}", .{o.window}) else try std.fmt.bufPrint(&sb, "display {d}", .{o.display});
        try emit(ctx, "sharing", .{ .name = name, .id = id, .source = what, .backend = @tagName(o.backend), .paired_clients = n_clients }, "Sharing {s} ({s}): {s}{s}. {d} paired client(s) may connect: telecons connect {s}", .{ name, id[0..@min(8, id.len)], what, if (o.backend == .synthetic) ", test pattern" else "", n_clients, name });
        if (n_clients == 0 and !o.pair and !o.json) try w.writeAll("No paired clients yet: run `telecons share --pair`, or `telecons pair` before sharing.\n");
        if (o.verbose > 0 and !o.json) try w.writeAll("Logging why the stream changes (-v): rate ladder steps, rate cuts, loss policy, reconfigures.\n");
    }
    var pairing_open = false;
    var paired: usize = 0;
    if (mode == .pair_only or o.pair) {
        if (ctl) |srv| _ = srv.setLocal(true);
        try beginPairing(ctx, host, name, id);
        pairing_open = true;
    }
    try w.flush();

    catchInterrupt();
    const end: ?i64 = if (mode == .share) (if (o.seconds) |s| nowS(ctx.io) + s else null) else null;
    var next_stats = nowS(ctx.io) + 2;
    var sessions: std.ArrayList(*c.telecons_session) = .empty;
    var ev = std.mem.zeroes(c.telecons_event);
    ev.struct_size = @sizeOf(c.telecons_event);
    // The shared window closed: its sessions ended, and no client can stream it again.
    var window_gone = false;
    while (!stop_requested.load(.acquire)) {
        if (end) |e| if (nowS(ctx.io) >= e) break;
        if (mode == .pair_only and !pairing_open) break;
        if (window_gone and sessions.items.len == 0) {
            try emit(ctx, "window_closed", .{}, "The shared window closed; stopping.", .{});
            try w.flush();
            break;
        }
        while (try polled(abi.telecons_host_poll_event(host, &ev, 200))) {
            const peer = std.mem.sliceTo(&ev.peer_name, 0);
            const pid = std.mem.sliceTo(&ev.peer_id, 0);
            const short = pid[0..@min(8, pid.len)];
            switch (ev.type) {
                c.TELECONS_EVENT_SESSION_STARTED => {
                    if (mode == .pair_only) {
                        _ = abi.telecons_session_close(ev.session);
                        continue;
                    }
                    try sessions.append(ctx.gpa, ev.session.?);
                    try emit(ctx, "connected", .{ .peer = peer, .peer_id = pid, .codec = codecName(ev.format.codec), .width = ev.width, .height = ev.height, .bit_depth = ev.format.bit_depth }, "{f} connected: {s} {d}x{d}", .{ Peer{ .name = peer, .short = short }, codecName(ev.format.codec), ev.width, ev.height });
                },
                c.TELECONS_EVENT_SESSION_ENDED => {
                    if (mode == .share) {
                        if (o.stats or o.verbose > 0) try hostStats(ctx, ev.session.?);
                        try emit(ctx, "disconnected", .{ .peer = peer, .peer_id = pid, .reason = endReason(ev.code, ev.end_detail) }, "{f} disconnected ({s})", .{ Peer{ .name = peer, .short = short }, endReason(ev.code, ev.end_detail) });
                    }
                    if (ev.end_detail == c.TELECONS_BYE_SOURCE_CLOSED) window_gone = true;
                    for (sessions.items, 0..) |s, i| if (s == ev.session.?) {
                        _ = sessions.swapRemove(i);
                        break;
                    };
                    abi.telecons_session_release(ev.session);
                },
                c.TELECONS_EVENT_FORMAT_CHANGED => if (mode == .share) try emit(ctx, "format", .{ .codec = codecName(ev.format.codec), .width = ev.width, .height = ev.height, .bit_depth = ev.format.bit_depth }, "stream now {s} {d}x{d}", .{ codecName(ev.format.codec), ev.width, ev.height }),
                c.TELECONS_EVENT_PATH_CHANGED => if (mode == .share) try emit(ctx, "path", .{ .relayed = ev.code != 0 }, "path: {s}", .{if (ev.code != 0) "relayed" else "direct"}),
                c.TELECONS_EVENT_PAIRED => {
                    // A window `telecons pair` opened here: it shows the outcome too.
                    const owner, const remote_perms = if (ctl) |srv| srv.current() else share_ctl.Server.Current{ .none, null };
                    const remote = owner == .remote;
                    if (ctl) |srv| _ = srv.forward(.{ .paired = .{ .id = pid, .name = peer } });
                    if (!remote) paired += 1;
                    try emit(ctx, "paired", .{ .peer = peer, .peer_id = pid }, "paired with {s} ({s}){s}", .{ peer, short, if (remote) " through `telecons pair`" else "" });
                    const allow: ?pair.allowlist.Perms = if (remote) remote_perms else if (o.allow) |a| pair.allowlist.Perms.parse(a).? else null;
                    if (allow) |p| {
                        var bits: u32 = 0;
                        if (p.input) bits |= c.TELECONS_PERM_INPUT;
                        if (p.clipboard) bits |= c.TELECONS_PERM_CLIPBOARD;
                        const pidz = try ctx.gpa.dupeSentinel(u8, pid, 0);
                        const ps = abi.telecons_host_set_permissions(host, pidz.ptr, bits);
                        if (ps != c.TELECONS_OK) libError("cannot set its permissions", ps) else try w.print("  allowed: {f}\n", .{p});
                    }
                },
                c.TELECONS_EVENT_PAIR_FAILED => {
                    const why = switch (ev.code) {
                        c.TELECONS_PAIR_FAIL_BAD_PROOF => "wrong PIN or ticket",
                        c.TELECONS_PAIR_FAIL_EXPIRED => "the window had closed",
                        else => "error",
                    };
                    if (ctl) |srv| _ = srv.forward(.{ .failed = .{ .id = pid, .reason = why } });
                    try emit(ctx, "pair_failed", .{ .peer_id = pid, .reason = why }, "pairing with {s} failed: {s}", .{ short, why });
                },
                c.TELECONS_EVENT_PAIR_CLOSED => {
                    if (ctl) |srv| if (srv.forward(.{ .closed = @intCast(@max(ev.code, 0)) })) {
                        try emit(ctx, "pair_closed", .{ .paired = ev.code }, "pairing window from `telecons pair` closed: {d} device(s) paired", .{ev.code});
                        continue;
                    };
                    pairing_open = false;
                    if (ctl) |srv| _ = srv.setLocal(false);
                    try emit(ctx, "pair_closed", .{ .paired = paired }, "pairing window closed: {d} device(s) paired", .{paired});
                },
                c.TELECONS_EVENT_REFUSED => if (mode == .share) {
                    if (ev.code == 1) {
                        try emit(ctx, "refused", .{ .peer_id = pid, .reason = "busy" }, "refused {s}: the host has as many clients as --max-clients allows", .{short});
                    } else try emit(ctx, "refused", .{ .peer_id = pid, .reason = "not_paired" }, "refused {s}: not paired (pair it with `telecons pair`)", .{short});
                },
                else => {},
            }
        }
        if ((o.stats or o.verbose > 0) and nowS(ctx.io) >= next_stats) {
            for (sessions.items) |s| try hostStats(ctx, s);
            next_stats = nowS(ctx.io) + 2;
        }
        try w.flush();
    }
    for (sessions.items) |s| abi.telecons_session_release(s);
    if (mode == .pair_only) {
        if (paired > 0 and !o.json) try w.writeAll("Paired. Run `telecons share` here to let it connect.\n");
        return paired > 0;
    }
    return true;
}

/// "name (id)" when the event names its peer, else "a client".
const Peer = struct {
    name: []const u8,
    short: []const u8,
    pub fn format(p: Peer, w: *Io.Writer) Io.Writer.Error!void {
        if (p.name.len > 0) try w.writeAll(p.name) else try w.writeAll(if (p.short.len > 0) "client" else "a client");
        if (p.short.len > 0) try w.print(" ({s})", .{p.short});
    }
};

fn deviceName(ctx: *Ctx, buf: []u8) []const u8 {
    if (builtin.target.os.tag == .windows) {
        if (ctx.env.get("COMPUTERNAME")) |n| return n;
    } else if (builtin.target.os.tag != .wasi) {
        if (buf.len >= std.posix.HOST_NAME_MAX) {
            if (std.posix.gethostname(buf[0..std.posix.HOST_NAME_MAX])) |n| return n else |_| {}
        }
    }
    return "this computer";
}

/// `telecons pair` while `telecons share` runs here: the share opens the window on its own
/// endpoint, so the device it pairs can connect at once. Null: no share is running.
fn pairThroughShare(ctx: *Ctx) !?bool {
    const o = &ctx.o;
    var st = try ctx.openState();
    defer st.close();
    var cl = (try share_ctl.Client.connect(ctx.io, st.dir)) orelse return null;
    defer cl.close();
    const ident = try st.identity();
    const own_id = pair.id.toHex(&ident.id);
    const pc = try pairConfig(ctx);
    var why: []const u8 = "";
    const op = cl.request(.{
        .seconds = pc.seconds,
        .pairings = pc.pairings,
        .method = if (o.pin_only) .pin else if (o.qr_only) .qr else .both,
        .perms = if (o.allow) |a| pair.allowlist.Perms.parse(a).? else null,
    }, &why) catch |e| switch (e) {
        error.Refused => {
            std.debug.print("telecons: the running `telecons share` did not open a pairing window: {s}\n", .{why});
            return false;
        },
        error.Protocol => {
            std.debug.print("telecons: the running `telecons share` did not answer; restart it, or stop it and run `telecons pair` again\n", .{});
            return false;
        },
    };
    // What answered on the control port has to be this device: its tickets name this
    // device's key, which only the share holding it can serve.
    if (!ownsTickets(&ident.id, op) or !eq(u8, op.id, &own_id)) {
        std.debug.print("telecons: the process at the share control port is not this device's share; not pairing through it\n", .{});
        return false;
    }
    if (!o.json) try ctx.w.writeAll("Pairing through the running `telecons share`: paired devices can connect right away.\n");
    try showPairing(ctx, op.name, op.id, op);
    try ctx.w.flush();
    var paired: u32 = 0;
    while (cl.next()) |ev| {
        switch (ev) {
            .paired => |p| {
                paired += 1;
                try emit(ctx, "paired", .{ .peer = p.name, .peer_id = p.id }, "paired with {s} ({s})", .{ p.name, p.id[0..@min(8, p.id.len)] });
                if (o.allow) |a| if (!o.json) try ctx.w.print("  allowed: {f}\n", .{pair.allowlist.Perms.parse(a).?});
            },
            .failed => |f| try emit(ctx, "pair_failed", .{ .peer_id = f.id, .reason = f.reason }, "pairing with {s} failed: {s}", .{ f.id[0..@min(8, f.id.len)], f.reason }),
            .closed => {
                try emit(ctx, "pair_closed", .{ .paired = paired }, "pairing window closed: {d} device(s) paired", .{paired});
                if (paired > 0 and !o.json) try ctx.w.writeAll("Paired. The running share accepts it now.\n");
                return paired > 0;
            },
        }
        try ctx.w.flush();
    }
    std.debug.print("telecons: the running `telecons share` stopped before the pairing window closed\n", .{});
    return paired > 0;
}

/// Both tickets in a reply name `id`, and the PIN is six digits or absent.
fn ownsTickets(id: *const pair.Id, op: share_ctl.Opened) bool {
    if (op.pin.len != 0 and op.pin.len != pair.pin.len) return false;
    for (op.pin) |ch| if (!std.ascii.isDigit(ch)) return false;
    for ([_][]const u8{ op.qr_ticket, op.addr_ticket }, 0..) |t, i| {
        if (t.len == 0 and i == 0) continue;
        var scratch: [pair.ticket.max_binary]u8 = undefined;
        const tk = pair.Ticket.decode(t, &scratch) catch return false;
        if (!eq(u8, &tk.host_id, id)) return false;
    }
    return true;
}

/// `pair --reset-identity`: a new device key and an empty paired-clients list, so every
/// client has to pair again (its saved host is the old key). Refused while a share runs.
fn resetIdentity(ctx: *Ctx) !bool {
    var st = try ctx.openState();
    defer st.close();
    if (try share_ctl.Client.connect(ctx.io, st.dir)) |cl| {
        var k = cl;
        k.close();
        std.debug.print("telecons: `telecons share` is running with this state directory; stop it before --reset-identity\n", .{});
        return false;
    }
    const old = try st.identity();
    try st.keyStore().remove(@import("keystore.zig").identity_name);
    var empty: pair.Allowlist = .init(ctx.gpa);
    defer empty.deinit();
    try st.saveList(.clients, &empty);
    const new = try st.identity();
    try emit(ctx, "identity_reset", .{ .old_id = &pair.id.toHex(&old.id), .id = &pair.id.toHex(&new.id) }, "New device key: {s} (was {s}). Paired clients were forgotten; pair each again.", .{ &pair.id.short(&new.id), &pair.id.short(&old.id) });
    return true;
}

/// The running share's side of `share_ctl`: opens and closes windows on its host.
const HostCtl = struct {
    host: ?*c.telecons_host,
    name: []const u8,
    id: []const u8,

    fn ctlHost(h: *HostCtl) share_ctl.Host {
        return .{ .ctx = h, .begin = begin, .end = end };
    }

    fn begin(ptr: *anyopaque, req: share_ctl.Request, out: *share_ctl.OpenedBuf) error{Refused}!void {
        const h: *HostCtl = @ptrCast(@alignCast(ptr));
        var pc = std.mem.zeroes(c.telecons_pair_config);
        pc.struct_size = @sizeOf(c.telecons_pair_config);
        pc.seconds = @min(req.seconds, 3600);
        pc.pairings = req.pairings;
        pc.method = switch (req.method) {
            .both => c.TELECONS_PAIR_QR_AND_PIN,
            .pin => c.TELECONS_PAIR_PIN_ONLY,
            .qr => c.TELECONS_PAIR_QR_ONLY,
        };
        var pi = std.mem.zeroes(c.telecons_pair_info);
        pi.struct_size = @sizeOf(c.telecons_pair_info);
        const st = abi.telecons_host_pair_begin(h.host, &pc, &pi);
        if (st != c.TELECONS_OK) {
            var len: usize = 0;
            _ = abi.telecons_last_error(&out.err, out.err.len, &len);
            out.err_len = @min(len, out.err.len);
            if (out.err_len == 0) share_ctl.OpenedBuf.set(&out.err, &out.err_len, std.mem.span(abi.telecons_status_string(st)));
            return error.Refused;
        }
        out.seconds = pi.seconds;
        share_ctl.OpenedBuf.set(&out.id, &out.id_len, h.id);
        share_ctl.OpenedBuf.set(&out.qr, &out.qr_len, std.mem.sliceTo(&pi.qr_ticket, 0));
        share_ctl.OpenedBuf.set(&out.addr, &out.addr_len, std.mem.sliceTo(&pi.addr_ticket, 0));
        share_ctl.OpenedBuf.set(&out.pin, &out.pin_len, std.mem.sliceTo(&pi.pin, 0));
        share_ctl.OpenedBuf.set(&out.name, &out.name_len, h.name);
    }

    fn end(ptr: *anyopaque) void {
        const h: *HostCtl = @ptrCast(@alignCast(ptr));
        _ = abi.telecons_host_pair_end(h.host);
    }
};

fn pairConfig(ctx: *Ctx) !c.telecons_pair_config {
    const o = &ctx.o;
    if (o.pin_only and o.qr_only) return usageError("--pin-only and --qr-only: pick one", .{});
    var pc = std.mem.zeroes(c.telecons_pair_config);
    pc.struct_size = @sizeOf(c.telecons_pair_config);
    pc.seconds = o.seconds orelse 120;
    pc.pairings = o.pairings;
    pc.method = if (o.pin_only) c.TELECONS_PAIR_PIN_ONLY else if (o.qr_only) c.TELECONS_PAIR_QR_ONLY else c.TELECONS_PAIR_QR_AND_PIN;
    return pc;
}

fn beginPairing(ctx: *Ctx, host: ?*c.telecons_host, name: []const u8, id: []const u8) !void {
    const pc = try pairConfig(ctx);
    var pi = std.mem.zeroes(c.telecons_pair_info);
    pi.struct_size = @sizeOf(c.telecons_pair_info);
    const st = abi.telecons_host_pair_begin(host, &pc, &pi);
    if (st != c.TELECONS_OK) {
        libError("cannot open a pairing window", st);
        return error.PairingFailed;
    }
    try showPairing(ctx, name, id, .{
        .seconds = pi.seconds,
        .id = id,
        .qr_ticket = std.mem.sliceTo(&pi.qr_ticket, 0),
        .addr_ticket = std.mem.sliceTo(&pi.addr_ticket, 0),
        .pin = std.mem.sliceTo(&pi.pin, 0),
        .name = name,
    });
}

/// Shows an open pairing window: the QR code and ticket, the PIN, and the files asked for.
fn showPairing(ctx: *Ctx, name: []const u8, id: []const u8, pi: share_ctl.Opened) !void {
    const o = &ctx.o;
    const qr = pi.qr_ticket;
    const addr = pi.addr_ticket;
    const pin = pi.pin;
    const w = ctx.w;
    if (o.json) {
        try emit(ctx, "pairing", .{ .name = name, .id = id, .seconds = pi.seconds, .pairings = o.pairings, .qr_ticket = qr, .addr_ticket = addr, .pin = pin }, "", .{});
    } else try w.print("Pairing {s} ({s}) for {d} s; up to {d} device(s).\n\n", .{ name, id[0..@min(8, id.len)], pi.seconds, o.pairings });
    if (qr.len > 0 and !o.json) {
        var code: pair.qr.Code = undefined;
        try code.encode(qr, .{ .ecc = .low });
        try code.writeText(w, 2);
        try w.print("\nScan the code, or on the other device run:\n  telecons pair {s}\n\n", .{qr});
    }
    if (qr.len > 0) if (o.qr_svg) |path| {
        var code: pair.qr.Code = undefined;
        try code.encode(qr, .{ .ecc = .low });
        var aw: Io.Writer.Allocating = .init(ctx.gpa);
        try code.writeSvg(&aw.writer, 4);
        try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = aw.written() });
    };
    if (pin.len > 0 and !o.json) {
        var p: pair.pin.Pin = undefined;
        @memcpy(&p, pin[0..p.len]);
        try w.print("PIN: {s}\n  telecons pair {s}   (then type the PIN)\n\n", .{ &pair.pin.display(&p), addr });
    }
    if (o.ticket_file) |path| {
        if (qr.len > 0) try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = qr });
        const ap = try ctx.gpa.print("{s}.addr", .{path});
        try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = ap, .data = addr });
    }
}

/// A poll_event result: true when an event was filled.
fn polled(r: i32) !bool {
    if (r < 0) {
        libError("cannot read events", r);
        return error.EventQueue;
    }
    return r == 1;
}

fn endReason(code: i32, detail: i32) []const u8 {
    if (detail == c.TELECONS_BYE_SOURCE_CLOSED) return switch (code) {
        c.TELECONS_END_PEER_CLOSED => "the host's shared window closed",
        else => "the shared window closed",
    };
    if (detail == c.TELECONS_BYE_REPLACED) return switch (code) {
        c.TELECONS_END_PEER_CLOSED => "another device took over the host",
        else => "another device took over",
    };
    return switch (code) {
        c.TELECONS_END_CLOSED => "closed here",
        c.TELECONS_END_PEER_CLOSED => "closed by the other side",
        c.TELECONS_END_TIMEOUT => "timed out",
        c.TELECONS_END_TRANSPORT => "connection lost",
        c.TELECONS_END_FAILED => "failed",
        else => "ended",
    };
}

fn telemetry(s: *c.telecons_session) ?c.telecons_telemetry {
    var t = std.mem.zeroes(c.telecons_telemetry);
    t.struct_size = @sizeOf(c.telecons_telemetry);
    if (abi.telecons_session_telemetry(s, &t) != c.TELECONS_OK) return null;
    return t;
}

fn ms(us: i64) f64 {
    return @as(f64, @floatFromInt(us)) / 1000.0;
}

/// One stage's p50 and p95 in ms (JSON).
const StageJson = struct { p50_ms: f64, p95_ms: f64, count: u32 };

fn stageJson(t: *const c.telecons_telemetry, i: usize) StageJson {
    const sg = t.stages[i];
    return .{ .p50_ms = ms(sg.p50_us), .p95_ms = ms(sg.p95_us), .count = sg.count };
}

fn statsJson(t: *const c.telecons_telemetry) struct {
    width: u32,
    height: u32,
    fps: u32,
    codec: []const u8,
    bitrate_kbps: u64,
    pacing_kbps: u64,
    rtt_ms: f64,
    relayed: bool,
    frames: u64,
    frames_lost: u64,
    keyframes: u64,
    refreshes: u64,
    freezes: u64,
    longest_gap_ms: f64,
    retransmits: u64,
    parity_shards: u64,
    encoder_drops: u64,
    input_events: u64,
    path_changes: u64,
    reconnects: u64,
    capture: StageJson,
    encode: StageJson,
    network: StageJson,
    decode: StageJson,
    present: StageJson,
    total: StageJson,
    input: StageJson,
} {
    return .{
        .width = t.width,
        .height = t.height,
        .fps = t.fps,
        .codec = codecName(t.format.codec),
        .bitrate_kbps = t.bitrate_bps / 1000,
        .pacing_kbps = t.pacing_bps / 1000,
        .rtt_ms = ms(t.rtt_us),
        .relayed = t.flags & c.TELECONS_TELEMETRY_RELAYED != 0,
        .frames = t.frames,
        .frames_lost = t.frames_lost,
        .keyframes = t.keyframes,
        .refreshes = t.refreshes,
        .freezes = t.freezes,
        .longest_gap_ms = ms(t.longest_gap_us),
        .retransmits = t.retransmits,
        .parity_shards = t.parity_shards,
        .encoder_drops = t.encoder_drops,
        .input_events = t.input_events,
        .path_changes = t.path_changes,
        .reconnects = t.reconnects,
        .capture = stageJson(t, c.TELECONS_STAGE_CAPTURE),
        .encode = stageJson(t, c.TELECONS_STAGE_ENCODE),
        .network = stageJson(t, c.TELECONS_STAGE_NETWORK),
        .decode = stageJson(t, c.TELECONS_STAGE_DECODE),
        .present = stageJson(t, c.TELECONS_STAGE_PRESENT),
        .total = stageJson(t, c.TELECONS_STAGE_TOTAL),
        .input = stageJson(t, c.TELECONS_STAGE_INPUT),
    };
}

fn stagesLine(w: *Io.Writer, t: *const c.telecons_telemetry, names: []const struct { []const u8, usize }, p95: bool) !void {
    for (names) |n| {
        const sg = t.stages[n[1]];
        if (sg.count == 0) continue;
        try w.print(", {s} {d:.1}", .{ n[0], ms(sg.p50_us) });
        if (p95) try w.print("/{d:.1}", .{ms(sg.p95_us)});
        try w.writeAll(" ms");
    }
}

/// "; audio: 512 frames sent" (or received and played), or "; audio: off".
fn audioPart(w: *Io.Writer, t: *const c.telecons_telemetry, host: bool) !void {
    if (t.audio == 0) return w.writeAll("; audio: off");
    if (host) try w.print("; audio: {d} frames sent", .{t.audio_frames}) else try w.print("; audio: {d} packets, {d} frames decoded, {d} concealed, {d} late, buffer {d} ms", .{ t.audio_packets, t.audio_frames, t.audio_concealed, t.audio_late, @divTrunc(t.audio_buffer_us, 1000) });
    if (t.audio_errors != 0) try w.print(", {d} errors", .{t.audio_errors});
}

fn hostStats(ctx: *Ctx, s: *c.telecons_session) !void {
    const t = telemetry(s) orelse return;
    const w = ctx.w;
    if (ctx.o.json) return emit(ctx, "stats", statsJson(&t), "", .{});
    const relayed = if (t.flags & c.TELECONS_TELEMETRY_RELAYED != 0) ", relayed" else "";
    if (ctx.o.verbose == 0) {
        try w.print("  sent {d} frames at {d} kbit/s, rtt {d:.1} ms, encode p50 {d:.2} ms{s}", .{ t.frames, t.bitrate_bps / 1000, ms(t.rtt_us), ms(t.stages[c.TELECONS_STAGE_ENCODE].p50_us), relayed });
        try audioPart(w, &t, true);
        return w.writeByte('\n');
    }
    try w.print("  {s} {d}x{d}@{d}: {d} kbit/s (pacing {d}), rtt {d:.1} ms{s}; {d} frames ({d} dropped by the encoder), {d} keyframes, {d} refreshes, {d} retransmits, {d} FEC parity, {d} inputs, {d} path changes, {d} reconnects", .{
        codecName(t.format.codec), t.width, t.height, t.fps, t.bitrate_bps / 1000, t.pacing_bps / 1000, ms(t.rtt_us), relayed, t.frames, t.encoder_drops, t.keyframes, t.refreshes, t.retransmits, t.parity_shards, t.input_events, t.path_changes, t.reconnects,
    });
    try stagesLine(w, &t, &.{ .{ "capture", c.TELECONS_STAGE_CAPTURE }, .{ "encode", c.TELECONS_STAGE_ENCODE }, .{ "input", c.TELECONS_STAGE_INPUT } }, true);
    try audioPart(w, &t, true);
    try w.writeByte('\n');
}

fn clientStats(ctx: *Ctx, s: *c.telecons_session) !void {
    const t = telemetry(s) orelse return;
    const w = ctx.w;
    if (ctx.o.json) return emit(ctx, "stats", statsJson(&t), "", .{});
    const names = [_]struct { []const u8, usize }{ .{ "network", c.TELECONS_STAGE_NETWORK }, .{ "decode", c.TELECONS_STAGE_DECODE }, .{ "present", c.TELECONS_STAGE_PRESENT }, .{ "glass to glass", c.TELECONS_STAGE_TOTAL } };
    if (ctx.o.verbose == 0) {
        try w.print("  {d} frames, {d} lost, {d} freezes, rtt {d:.1} ms", .{ t.frames, t.frames_lost, t.freezes, ms(t.rtt_us) });
        try stagesLine(w, &t, &names, false);
        try audioPart(w, &t, false);
        return w.writeByte('\n');
    }
    try w.print("  {s} {d}x{d}@{d}{s}: {d} frames, {d} lost, {d} freezes (longest gap {d:.0} ms), rtt {d:.1} ms, {d} path changes, {d} reconnects; p50/p95", .{
        codecName(t.format.codec), t.width, t.height, t.fps, if (t.flags & c.TELECONS_TELEMETRY_RELAYED != 0) ", relayed" else "", t.frames, t.frames_lost, t.freezes, ms(t.longest_gap_us), ms(t.rtt_us), t.path_changes, t.reconnects,
    });
    try stagesLine(w, &t, &names, true);
    try audioPart(w, &t, false);
    try w.writeByte('\n');
}

// --- pair (client) ------------------------------------------------------------------------

fn newClient(ctx: *Ctx, flags: u32) !?*c.telecons_client {
    const o = &ctx.o;
    var cfg = std.mem.zeroes(c.telecons_client_config);
    cfg.struct_size = @sizeOf(c.telecons_client_config);
    cfg.backend = ctx.backend();
    cfg.state_dir = (try ctx.z(ctx.state_dir)).?;
    cfg.name = try ctx.z(o.name);
    cfg.flags = flags;
    cfg.codecs = o.codecs;
    cfg.max_width = o.max_width;
    cfg.max_height = o.max_height;
    cfg.clipboard = clipboardMode(o.clipboard);
    cfg.relay_mode = ctx.relayMode();
    cfg.relay_url = try ctx.relayUrl();
    cfg.relay_ca_pem = try ctx.relayCa();
    cfg.bind_addr = try ctx.z(o.bind);
    var client: ?*c.telecons_client = null;
    const st = abi.telecons_client_create(&cfg, &client);
    if (st != c.TELECONS_OK) {
        libError("cannot start the client", st);
        return null;
    }
    return client;
}

fn pairClient(ctx: *Ctx, ticket_text: []const u8) !bool {
    var scratch: [pair.ticket.max_binary]u8 = undefined;
    const t = pair.Ticket.decode(std.mem.trim(u8, ticket_text, " \r\n\t"), &scratch) catch {
        std.debug.print("telecons: that is not a telecons pairing ticket (TELECONS1:...)\n", .{});
        return false;
    };
    var pin_buf: [32]u8 = undefined;
    var pin: ?[]const u8 = ctx.o.pin;
    if (t.secret == null and pin == null) pin = try promptPin(ctx, &pin_buf);
    // Pairing streams nothing: the test pattern backend works in any build.
    ctx.o.backend = .synthetic;
    ctx.o.clipboard = false;
    const client = try newClient(ctx, c.TELECONS_CLIENT_NO_OS_INPUT | c.TELECONS_CLIENT_NO_AUDIO) orelse return false;
    defer abi.telecons_client_destroy(client);
    const tz = try ctx.gpa.dupeSentinel(u8, ticket_text, 0);
    const pz = try ctx.z(pin);
    const st = abi.telecons_client_pair(client, tz.ptr, pz);
    if (st != c.TELECONS_OK) {
        libError("pairing failed", st);
        return false;
    }
    var state = try ctx.openState();
    defer state.close();
    var hosts = try state.loadList(.hosts);
    defer hosts.deinit();
    const name = if (hosts.get(&t.host_id)) |e| e.name else "the host";
    try ctx.w.print("Paired with {s} ({s}). Connect with:\n  telecons connect {s}\n", .{ name, &pair.id.short(&t.host_id), if (hosts.get(&t.host_id)) |e| (if (e.name.len > 0 and std.mem.indexOfScalar(u8, e.name, ' ') == null) e.name else &pair.id.short(&t.host_id)) else &pair.id.short(&t.host_id) });
    return true;
}

fn promptPin(ctx: *Ctx, buf: []u8) ![]const u8 {
    try ctx.w.writeAll("This ticket needs the PIN the host shows: ");
    try ctx.w.flush();
    var in_buf: [128]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(ctx.io, &in_buf);
    const line = stdin.interface.takeDelimiterExclusive('\n') catch return usageError("no PIN given (or pass --pin)", .{});
    var n: usize = 0;
    for (line) |ch| if (ch >= '0' and ch <= '9' and n < buf.len) {
        buf[n] = ch;
        n += 1;
    };
    return buf[0..n];
}

// --- connect --------------------------------------------------------------------------------

const Target = struct {
    id: pair.Id,
    name: []const u8,
    /// A ticket telecons_client_connect takes (the host's saved address, or the one given).
    ticket: []const u8,
};

/// A paired host by name (case-insensitive), ID prefix, or a ticket; the only one when
/// `arg` is null. Prints why and returns null when none or several match.
fn resolveHost(ctx: *Ctx, arg: ?[]const u8) !?Target {
    var state = try ctx.openState();
    defer state.close();
    var hosts = try state.loadList(.hosts);
    defer hosts.deinit();
    const items = hosts.entries.items;

    if (arg) |a| if (std.mem.startsWith(u8, a, "TELECONS")) {
        var scratch: [pair.ticket.max_binary]u8 = undefined;
        const t = pair.Ticket.decode(a, &scratch) catch return usageError("that is not a telecons ticket", .{});
        const name = if (hosts.get(&t.host_id)) |e| try ctx.gpa.dupe(u8, e.name) else "";
        return .{ .id = t.host_id, .name = name, .ticket = a };
    };

    var found: ?*const pair.allowlist.Entry = null;
    if (arg) |a| {
        for (items) |*e| if (std.ascii.eqlIgnoreCase(e.name, a)) {
            if (found != null) {
                std.debug.print("telecons: two paired hosts are named {s}; use an ID prefix (telecons devices)\n", .{a});
                return null;
            }
            found = e;
        };
        if (found == null) {
            const lower = try std.ascii.allocLowerString(ctx.gpa, a);
            var n: usize = 0;
            for (items) |*e| if (std.mem.startsWith(u8, &pair.id.toHex(&e.id), lower)) {
                found = e;
                n += 1;
            };
            if (n > 1) {
                std.debug.print("telecons: {s} matches {d} paired hosts; give more digits\n", .{ a, n });
                return null;
            }
        }
        if (found == null) {
            std.debug.print("telecons: no paired host is named {s} or has an ID starting with it\n", .{a});
            try printHosts(items);
            return null;
        }
    } else {
        if (items.len != 1) {
            if (items.len == 0) std.debug.print("telecons: no paired hosts yet: run `telecons pair` on the host, then `telecons pair TICKET` here\n", .{}) else {
                std.debug.print("telecons: which host? telecons connect NAME\n", .{});
                try printHosts(items);
            }
            return null;
        }
        found = &items[0];
    }
    const e = found.?;
    if (e.addr.len == 0) {
        std.debug.print("telecons: no saved address for {s}; pair with it again\n", .{e.name});
        return null;
    }
    var tb: [pair.ticket.max_text]u8 = undefined;
    const ticket = try (pair.Ticket{ .host_id = e.id, .addr = e.addr }).encode(&tb);
    return .{ .id = e.id, .name = try ctx.gpa.dupe(u8, e.name), .ticket = try ctx.gpa.dupe(u8, ticket) };
}

fn printHosts(items: []const pair.allowlist.Entry) !void {
    for (items) |e| std.debug.print("  {s}  {s}\n", .{ &pair.id.short(&e.id), e.name });
}

fn connect(ctx: *Ctx, t: Target) !bool {
    const o = &ctx.o;
    var flags: u32 = 0;
    if (!o.audio) flags |= c.TELECONS_CLIENT_NO_AUDIO;
    if (o.view_only or o.backend == .synthetic) flags |= c.TELECONS_CLIENT_NO_OS_INPUT;
    if (o.fullscreen) flags |= c.TELECONS_CLIENT_FULLSCREEN;
    if (o.sharp_text) flags |= c.TELECONS_CLIENT_TILES | c.TELECONS_CLIENT_KEEP_SHARP;
    if (!o.gamepad_chord) flags |= c.TELECONS_CLIENT_NO_GAMEPAD_CHORD;
    const client = try newClient(ctx, flags) orelse return false;
    defer abi.telecons_client_destroy(client);
    const w = ctx.w;
    const label = if (t.name.len > 0) t.name else &pair.id.short(&t.id);
    try emit(ctx, "connecting", .{ .host = label, .host_id = &pair.id.toHex(&t.id) }, "Connecting to {s}...", .{label});
    try w.flush();
    var session: ?*c.telecons_session = null;
    const tz = try ctx.gpa.dupeSentinel(u8, t.ticket, 0);
    const st = abi.telecons_client_connect(client, tz.ptr, o.timeout_s * 1000, &session);
    if (st != c.TELECONS_OK) {
        libError("cannot connect", st);
        if (st == c.TELECONS_ERR_REFUSED) std.debug.print("telecons: if the host forgot this device, pair again: `telecons pair` there, `telecons pair TICKET` here\n", .{});
        return false;
    }
    defer abi.telecons_session_release(session);
    if (o.gamepad_mouse) _ = abi.telecons_session_set_gamepad_mode(session, c.TELECONS_GAMEPAD_MOUSE);

    catchInterrupt();
    var ev = std.mem.zeroes(c.telecons_event);
    ev.struct_size = @sizeOf(c.telecons_event);
    var streaming = false;
    var ended: ?i32 = null;
    var end_detail: i32 = c.TELECONS_BYE_DONE;
    var end: ?i64 = null;
    const give_up = nowS(ctx.io) + o.timeout_s;
    var next_stats = nowS(ctx.io) + 2;
    while (ended == null) {
        if (stop_requested.load(.acquire)) break;
        if (end) |e| if (nowS(ctx.io) >= e) break;
        if (!streaming and nowS(ctx.io) >= give_up) {
            std.debug.print("telecons: connected, but no stream within {d} s\n", .{o.timeout_s});
            break;
        }
        while (try polled(abi.telecons_client_poll_event(client, &ev, 100))) switch (ev.type) {
            c.TELECONS_EVENT_SESSION_STARTED => {
                streaming = true;
                if (o.seconds) |s| end = nowS(ctx.io) + s;
                try emit(ctx, "streaming", .{ .host = label, .codec = codecName(ev.format.codec), .width = ev.width, .height = ev.height, .bit_depth = ev.format.bit_depth, .view_only = o.view_only }, "Streaming from {s}: {s} {d}x{d}, {d}-bit{s}", .{ label, codecName(ev.format.codec), ev.width, ev.height, ev.format.bit_depth, if (o.view_only) ", view only" else "" });
            },
            c.TELECONS_EVENT_FORMAT_CHANGED => try emit(ctx, "format", .{ .codec = codecName(ev.format.codec), .width = ev.width, .height = ev.height, .bit_depth = ev.format.bit_depth }, "stream now {s} {d}x{d}", .{ codecName(ev.format.codec), ev.width, ev.height }),
            c.TELECONS_EVENT_PATH_CHANGED => try emit(ctx, "path", .{ .relayed = ev.code != 0 }, "path: {s}", .{if (ev.code != 0) "relayed" else "direct"}),
            c.TELECONS_EVENT_SESSION_ENDED => {
                ended = ev.code;
                end_detail = ev.end_detail;
            },
            c.TELECONS_EVENT_GAMEPAD_MODE => {
                const mouse = ev.code == c.TELECONS_GAMEPAD_MOUSE;
                try emit(ctx, "gamepad", .{ .mode = if (mouse) "mouse" else "pad" }, "gamepad: {s}{s}", .{
                    if (mouse) "drives the mouse" else "passes through as a gamepad",
                    if (o.gamepad_chord) " (hold Start + Back to switch)" else "",
                });
            },
            else => {},
        };
        if ((o.stats or o.verbose > 0) and streaming and nowS(ctx.io) >= next_stats) {
            try clientStats(ctx, session.?);
            next_stats = nowS(ctx.io) + 2;
        }
        try w.flush();
    }
    if (ended) |code| {
        if (o.stats or o.verbose > 0) try clientStats(ctx, session.?);
        try emit(ctx, "ended", .{ .reason = endReason(code, end_detail) }, "Session ended: {s}", .{endReason(code, end_detail)});
        return streaming and (code == c.TELECONS_END_PEER_CLOSED or code == c.TELECONS_END_CLOSED);
    }
    if (o.stats or o.verbose > 0) try clientStats(ctx, session.?);
    _ = abi.telecons_session_close(session);
    try emit(ctx, "disconnected", .{}, "Disconnected.", .{});
    return streaming;
}

// --- devices -----------------------------------------------------------------------------

fn devices(ctx: *Ctx) !bool {
    const pos = ctx.cli.pos.items;
    const w = ctx.w;
    if (pos.len == 0) return listDevices(ctx);
    const sub = pos[0];
    if (eq(u8, sub, "rm") or eq(u8, sub, "remove") or eq(u8, sub, "unpair")) {
        if (pos.len != 2) return usageError("usage: telecons devices rm ID-PREFIX", .{});
        return pair_cmd.cmdUnpair(ctx.pairCtx(), try idForName(ctx, pos[1]), w);
    }
    if (eq(u8, sub, "allow")) {
        if (pos.len != 3) return usageError("usage: telecons devices allow ID-PREFIX view|full|input,clipboard", .{});
        return pair_cmd.cmdAllow(ctx.pairCtx(), try idForName(ctx, pos[1]), pos[2], w);
    }
    if (eq(u8, sub, "rename")) {
        if (pos.len != 3) return usageError("usage: telecons devices rename ID-PREFIX NAME", .{});
        return renameDevice(ctx, pos[1], pos[2]);
    }
    return usageError("devices: rm, allow or rename (or nothing, to list)", .{});
}

/// The full hex ID of the one paired device named `arg` (case-insensitive), else `arg`
/// itself, as an ID prefix.
fn idForName(ctx: *Ctx, arg: []const u8) ![]const u8 {
    var state = try ctx.openState();
    defer state.close();
    var found: ?[]const u8 = null;
    inline for (.{ pairing.List.hosts, pairing.List.clients }) |which| {
        var l = try state.loadList(which);
        defer l.deinit();
        for (l.entries.items) |e| if (std.ascii.eqlIgnoreCase(e.name, arg)) {
            if (found != null) return usageError("two paired devices are named {s}; use an ID prefix (telecons devices)", .{arg});
            found = try ctx.gpa.dupe(u8, &pair.id.toHex(&e.id));
        };
    }
    return found orelse arg;
}

fn listDevices(ctx: *Ctx) !bool {
    var state = try ctx.openState();
    defer state.close();
    const ident = try state.identity();
    const w = ctx.w;
    var nb: [256]u8 = undefined;
    try w.print("This device: {s} ({s})\n  {s}\n", .{ ctx.o.name orelse deviceName(ctx, &nb), &pair.id.short(&ident.id), &pair.id.toHex(&ident.id) });
    inline for (.{ pairing.List.hosts, pairing.List.clients }) |which| {
        var l = try state.loadList(which);
        defer l.deinit();
        try w.print("\n{s} ({d}):\n", .{ if (which == .hosts) "Hosts this device connects to" else "Clients allowed to connect here", l.len() });
        if (l.len() == 0) try w.writeAll(if (which == .hosts) "  none: `telecons pair TICKET` to add one\n" else "  none: `telecons pair` to add one\n");
        for (l.entries.items) |e| {
            try w.print("  {s}  {s}", .{ &pair.id.short(&e.id), e.name });
            if (which == .clients) try w.print("  [{f}]", .{e.perms});
            if (e.paired_unix_s > 0) try w.print("  paired {f}", .{Date{ .unix_s = e.paired_unix_s }});
            try w.writeByte('\n');
        }
    }
    return true;
}

const Date = struct {
    unix_s: u64,
    pub fn format(d: Date, w: *Io.Writer) Io.Writer.Error!void {
        const es: std.time.epoch.EpochSeconds = .{ .secs = d.unix_s };
        const day = es.getEpochDay().calculateYearDay();
        const md = day.calculateMonthDay();
        try w.print("{d}-{d:0>2}-{d:0>2}", .{ day.year, md.month.numeric(), md.day_index + 1 });
    }
};

fn renameDevice(ctx: *Ctx, prefix: []const u8, name: []const u8) !bool {
    var state = try ctx.openState();
    defer state.close();
    const lower = try std.ascii.allocLowerString(ctx.gpa, prefix);
    var renamed: usize = 0;
    inline for (.{ pairing.List.hosts, pairing.List.clients }) |which| {
        var l = try state.loadList(which);
        defer l.deinit();
        var hit: ?pair.allowlist.Entry = null;
        var n: usize = 0;
        for (l.entries.items) |e| if (std.mem.startsWith(u8, &pair.id.toHex(&e.id), lower) or std.ascii.eqlIgnoreCase(e.name, prefix)) {
            hit = e;
            n += 1;
        };
        if (n > 1) {
            std.debug.print("telecons: {s} matches {d} devices; give more digits\n", .{ prefix, n });
            return false;
        }
        if (hit) |e| {
            var sb: [pair.allowlist.max_name]u8 = undefined;
            var copy = e;
            copy.name = pair.allowlist.sanitizeName(name, &sb);
            try l.put(copy);
            try state.saveList(which, &l);
            renamed += 1;
        }
    }
    try ctx.w.print("{s}\n", .{if (renamed > 0) "renamed" else "no paired device matches"});
    return renamed > 0;
}

// --- displays, windows, status ------------------------------------------------------------

const Listing = enum { displays, windows };

fn listCapture(ctx: *Ctx, what: Listing) !bool {
    var cfg = std.mem.zeroes(c.telecons_host_config);
    cfg.struct_size = @sizeOf(c.telecons_host_config);
    cfg.backend = ctx.backend();
    cfg.state_dir = (try ctx.z(ctx.state_dir)).?;
    var host: ?*c.telecons_host = null;
    var st = abi.telecons_host_create(&cfg, &host);
    if (st != c.TELECONS_OK) {
        libError("cannot open the capture backend", st);
        return false;
    }
    defer abi.telecons_host_destroy(host);
    const w = ctx.w;
    var n: usize = 0;
    switch (what) {
        .displays => {
            var d: [16]c.telecons_display_info = undefined;
            st = abi.telecons_host_displays(host, &d, d.len, &n);
            if (st != c.TELECONS_OK) {
                libError("cannot list displays", st);
                return false;
            }
            for (d[0..@min(n, d.len)]) |x| {
                try w.print("{d}  {d}x{d}", .{ x.index, x.width, x.height });
                if (x.refresh_mhz > 0) try w.print(" @ {d:.2} Hz", .{@as(f64, @floatFromInt(x.refresh_mhz)) / 1000.0});
                if (x.primary != 0) try w.writeAll("  primary");
                if (x.hdr != 0) try w.writeAll("  HDR");
                const nm = std.mem.sliceTo(&x.name, 0);
                if (nm.len > 0) try w.print("  {s}", .{nm});
                try w.writeByte('\n');
            }
            if (n == 0) try w.writeAll("no displays listed\n");
        },
        .windows => {
            const ws = try ctx.gpa.alloc(c.telecons_window_info, 256);
            st = abi.telecons_host_windows(host, ws.ptr, ws.len, &n);
            if (st != c.TELECONS_OK) {
                libError("cannot list windows", st);
                if (st == c.TELECONS_ERR_UNSUPPORTED) std.debug.print("telecons: where windows can't be listed, `telecons share --window pick` asks in the OS's dialog\n", .{});
                return false;
            }
            for (ws[0..@min(n, ws.len)]) |x| {
                try w.print("{d}  {s}  {s}  {d}x{d}{s}\n", .{ x.id, std.mem.sliceTo(&x.app, 0), std.mem.sliceTo(&x.title, 0), x.width, x.height, if (x.on_screen == 0) "  (hidden)" else "" });
            }
            if (n == 0) try w.writeAll("no windows listed\n");
        },
    }
    return true;
}

fn status(ctx: *Ctx) !bool {
    const w = ctx.w;
    const f = abi.telecons_features();
    try w.print("telecons {s}\n", .{std.mem.span(abi.telecons_version_string())});
    try w.writeAll("features:");
    const names = [_]struct { u32, []const u8 }{
        .{ c.TELECONS_FEATURE_IROH, "iroh" },
        .{ c.TELECONS_FEATURE_SYSTEM_BACKEND, "os-backends" },
        .{ c.TELECONS_FEATURE_MULTI_USER, "multi-user" },
        .{ c.TELECONS_FEATURE_DISPLAYS, "displays" },
        .{ c.TELECONS_FEATURE_WINDOWS, "windows" },
    };
    for (names) |n| if (f & n[0] != 0) try w.print(" {s}", .{n[1]});
    try w.writeByte('\n');
    if (f & c.TELECONS_FEATURE_SYSTEM_BACKEND == 0) try w.writeAll("  no OS backends in this build: share and connect need --backend synthetic (rebuild with -Dabi-system=true)\n");
    try w.print("state directory: {s}\n", .{ctx.state_dir});
    const cfg_path = try std.fs.path.join(ctx.gpa, &.{ ctx.state_dir, "config.toml" });
    try w.print("config: {s} ({d} settings)\n", .{ cfg_path, ctx.config.entries.items.len });
    try w.print("relay: {s}\n", .{ctx.o.relay});
    var state = try ctx.openState();
    defer state.close();
    const ident = try state.identity();
    try w.print("device: {s}\n", .{&pair.id.toHex(&ident.id)});
    var hosts = try state.loadList(.hosts);
    defer hosts.deinit();
    var clients = try state.loadList(.clients);
    defer clients.deinit();
    try w.print("paired: {d} host(s), {d} client(s)\n", .{ hosts.len(), clients.len() });
    return true;
}

test "config.toml subset" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try Config.parse(arena.allocator(),
        \\# defaults
        \\relay = "https://relay.example.net" # own relay
        \\
        \\[share]
        \\codec = "hevc"
        \\max_clients = 2
        \\sharp-text = false
        \\
        \\[connect]
        \\fullscreen = true
        \\
        \\[host."My Desktop"]
        \\max_size = "2560x1440"
    );
    var o: Opts = .{};
    try cfg.applySection(&o, "");
    try std.testing.expectEqualStrings("https://relay.example.net", o.relay);
    try cfg.applySection(&o, "share");
    try std.testing.expectEqual(@as(u32, c.TELECONS_CODEC_HEVC), o.codec);
    try std.testing.expectEqual(@as(u32, 2), o.max_clients);
    try std.testing.expect(!o.sharp_text);
    try cfg.applySection(&o, "connect");
    try std.testing.expect(o.fullscreen);
    try cfg.applySection(&o, "host.my desktop");
    try std.testing.expectEqual(@as(u32, 2560), o.max_width);
}

test "options: flags, negations and values" {
    var o: Opts = .{};
    try apply(&o, "no-audio", null);
    try apply(&o, "view-only", null);
    try apply(&o, "window", "pick");
    try apply(&o, "size", "1920x1080");
    try apply(&o, "codecs", "h264,av1");
    try std.testing.expect(!o.audio and o.view_only);
    try std.testing.expectEqual(@as(u64, c.TELECONS_WINDOW_PICK), o.window);
    try std.testing.expectEqual(@as(u32, 1080), o.height);
    try std.testing.expectEqual(@as(u32, c.TELECONS_CODECS_H264 | c.TELECONS_CODECS_AV1), o.codecs);
    try std.testing.expectError(error.Usage, apply(&o, "bogus", "1"));
    try apply(&o, "gamepad", "mouse");
    try apply(&o, "no-gamepad-chord", null);
    try std.testing.expect(o.gamepad_mouse and !o.gamepad_chord);
    try std.testing.expectError(error.Usage, apply(&o, "gamepad", "joystick"));
    try std.testing.expect(o.input_everyone);
    try apply(&o, "input", "owner");
    try std.testing.expect(!o.input_everyone);
    try std.testing.expectError(error.Usage, apply(&o, "input", "nobody"));
}
