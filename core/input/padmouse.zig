//! Gamepad as mouse: a client-side mode that turns a pad into pointer input.
//!
//! In `.passthrough` (the default) pads go to the `Sender` unchanged, so games and apps
//! that read a gamepad on the host see one. In `.mouse` the host's pad stays connected
//! but idle, and the pad drives ordinary mouse and key events instead:
//!
//!     left stick     pointer, with a deadzone, a response curve and a speed ramp
//!                    while held near full deflection
//!     left trigger   precision: slows the pointer and the scroll while pressed
//!     right stick    scroll (vertical and horizontal, smooth: 120 per notch)
//!     A / B / X      left / right / middle button
//!     LB / RB        back / forward buttons
//!     d-pad          arrow keys
//!
//! Hosts need no change: what they get is the same input a mouse and keyboard send.
//!
//! With the stream's size known (`setScreen`), the pointer moves as absolute positions
//! (0..65535 across the stream, like a touch), starting from wherever the client last put
//! it. The client then knows where the host's pointer is (`pointer`) and can draw it, which
//! matters when the video has no cursor in it (macOS hosts capture without one). Without
//! a size it sends relative motion.
//!
//! The app switches with `setMode`; the user can also hold the chord (Start + Back by
//! default) to flip between the two. After any switch, buttons held at that moment are
//! ignored until released, so the chord (or a held A) does not leak into the new mode.
//!
//! Sans-I/O, like the `Sender` it feeds: `pad` on each pad state change, `tick` on
//! every step of the session loop, and `nextTick` for the loop's wake time (stick
//! motion is integrated over time, so a held stick keeps the pointer moving with no
//! new pad events).

const std = @import("std");
const input = @import("root.zig");

const Micros = input.Micros;
const Gamepad = input.Gamepad;
const Button = Gamepad.Button;
const Sender = input.Sender;

pub const Mode = enum(u8) {
    passthrough = 0,
    mouse = 1,
};

pub const Config = struct {
    /// Buttons that, held together for `chord_hold`, toggle the mode. 0: no chord
    /// (the app switches with `setMode` only).
    chord: u32 = Button.start | Button.back,
    chord_hold: Micros = 500_000,
    /// Stick deflection (0..1 of full) below which a stick reads as centred.
    deadzone: f32 = 0.18,
    /// Response curve exponent: higher is finer near the centre.
    curve: f32 = 2.2,
    /// Pointer speed at full deflection, in mouse counts (≈ pixels) per second.
    max_speed: f32 = 1400,
    /// With absolute motion, `max_speed` is in pixels of a picture this wide: the pointer
    /// crosses the same share of the screen per second whatever the stream's resolution
    /// (the rate ladder changes it mid-stream; the host's screen doesn't change).
    ref_width: f32 = 1920,
    /// Held beyond `ramp_from` deflection, speed ramps up to `ramp_max` times over `ramp_time`.
    ramp_from: f32 = 0.92,
    ramp_max: f32 = 2.5,
    ramp_time: Micros = 700_000,
    /// Speed factor (pointer and scroll) while the left trigger is pressed past half.
    precision: f32 = 0.3,
    /// Scroll at full deflection, wheel units per second (120 per notch): 120 notches.
    scroll_speed: f32 = 14400,
    /// Scroll is sent in steps of this many wheel units (a quarter notch), not every tick.
    scroll_step: i32 = 30,
    /// How often a deflected stick is integrated into motion.
    tick: Micros = 8_000,
    /// Longest step integrated at once, so a stalled loop does not fling the pointer.
    max_step: Micros = 50_000,
};

/// Mouse buttons and keys a pad drives in mouse mode.
const mouse_map = [_]struct { pad: u32, button: u16 }{
    .{ .pad = Button.a, .button = 1 },
    .{ .pad = Button.b, .button = 2 },
    .{ .pad = Button.x, .button = 3 },
    .{ .pad = Button.left_shoulder, .button = 4 },
    .{ .pad = Button.right_shoulder, .button = 5 },
};
/// USB HID keyboard usages: Up, Down, Left, Right arrows.
const key_map = [_]struct { pad: u32, key: u16 }{
    .{ .pad = Button.dpad_up, .key = 0x52 },
    .{ .pad = Button.dpad_down, .key = 0x51 },
    .{ .pad = Button.dpad_left, .key = 0x50 },
    .{ .pad = Button.dpad_right, .key = 0x4F },
};

const Pad = struct {
    /// The pad's real state (null: not connected).
    state: ?Gamepad = null,
    /// Buttons ignored until released (held across a mode switch).
    suppress: u32 = 0,
    /// When the chord was completed, while it stays held.
    chord_since: ?Micros = null,
    /// The chord already toggled during this hold.
    chord_fired: bool = false,
    /// Since when the left stick has been beyond `ramp_from`.
    ramp_since: ?Micros = null,

    fn buttons(p: Pad) u32 {
        const s = p.state orelse return 0;
        return s.buttons & ~p.suppress;
    }
};

pub const PadMouse = struct {
    cfg: Config,
    mode: Mode = .passthrough,
    pads: [input.max_pads]Pad = @splat(.{}),
    /// Mouse buttons (bit n-1 for button n) and arrow keys (bit i: `key_map[i]`) held now.
    buttons_down: u8 = 0,
    keys_down: u8 = 0,
    /// Sub-count motion and sub-step scroll carried to the next tick.
    rem_x: f32 = 0,
    rem_y: f32 = 0,
    rem_sx: f32 = 0,
    rem_sy: f32 = 0,
    /// Last integration time, while a stick is deflected in mouse mode.
    last_tick: ?Micros = null,
    /// Bumped on every mode change (the app's side compares it to report changes).
    changes: u32 = 0,
    /// The stream's size in pixels (0: unknown; motion goes out relative).
    screen_w: u32 = 0,
    screen_h: u32 = 0,
    /// The pointer as an absolute position (0..65535), while moving it that way.
    abs_x: f32 = 32768,
    abs_y: f32 = 32768,
    /// The last absolute position sent, to notice the client moving it meanwhile (a touch).
    sent_abs: ?[2]u16 = null,
    /// When a pad last moved the pointer, clicked or scrolled (null: never).
    last_active: ?Micros = null,

    pub fn init(cfg: Config) PadMouse {
        return .{ .cfg = cfg };
    }

    /// The stream's picture size, which absolute pointer motion is scaled to.
    pub fn setScreen(m: *PadMouse, width: u32, height: u32) void {
        m.screen_w = width;
        m.screen_h = height;
    }

    pub const Pointer = struct {
        /// 0..65535 across the stream.
        x: u16,
        y: u16,
        /// When a pad last moved it or clicked (client time; null: never).
        active: ?Micros,
    };

    /// Where the client last put the host's pointer (pads, touches, any absolute move);
    /// null before any absolute position was sent.
    pub fn pointer(m: *const PadMouse, s: *const Sender) ?Pointer {
        const p = s.abs orelse return null;
        return .{ .x = p.x, .y = p.y, .active = m.last_active };
    }

    /// A pad's new state (null: disconnected), at client time `now`.
    pub fn pad(m: *PadMouse, s: *Sender, index: u8, state: ?Gamepad, now: Micros) void {
        std.debug.assert(index < input.max_pads);
        const p = &m.pads[index];
        p.state = state;
        if (state) |st| p.suppress &= st.buttons else p.suppress = 0;
        m.updateChord(p, now);
        if (m.chordDue(now)) {
            m.toggle(s, now);
            return;
        }
        switch (m.mode) {
            .passthrough => s.pad(index, m.forwarded(index)),
            .mouse => {
                s.pad(index, if (state != null) Gamepad{} else null);
                if (m.last_tick == null and m.anyDeflected()) m.last_tick = now;
                m.applyButtons(s, now);
            },
        }
    }

    /// Switch modes (a no-op when already in `mode`).
    pub fn setMode(m: *PadMouse, s: *Sender, mode: Mode, now: Micros) void {
        if (mode == m.mode) return;
        m.mode = mode;
        m.changes +%= 1;
        // Whatever is held now waits for its release in the new mode.
        for (&m.pads) |*p| {
            if (p.state) |st| p.suppress = st.buttons;
            p.ramp_since = null;
        }
        m.rem_x = 0;
        m.rem_y = 0;
        m.rem_sx = 0;
        m.rem_sy = 0;
        m.last_tick = null;
        m.applyButtons(s, now); // releases what mouse mode held
        for (0..input.max_pads) |i| {
            const idx: u8 = @intCast(i);
            if (m.pads[i].state == null) continue;
            s.pad(idx, if (mode == .mouse) Gamepad{} else m.forwarded(idx));
        }
        if (mode == .mouse and m.anyDeflected()) m.last_tick = now;
    }

    /// Advance to `now`: fire a held chord, move the pointer and scroll for a held stick.
    pub fn tick(m: *PadMouse, s: *Sender, now: Micros) void {
        if (m.chordDue(now)) m.toggle(s, now);
        if (m.mode != .mouse) return;
        const last = m.last_tick orelse return;
        const dt_us = std.math.clamp(now - last, 0, m.cfg.max_step);
        if (dt_us < m.cfg.tick and m.anyDeflected()) return;
        const dt: f32 = @as(f32, @floatFromInt(dt_us)) / 1e6;
        var vx: f32 = 0;
        var vy: f32 = 0;
        var sx: f32 = 0;
        var sy: f32 = 0;
        for (&m.pads) |*p| {
            const st = p.state orelse continue;
            const l = m.stick(st.lx, st.ly);
            if (l.mag >= m.cfg.ramp_from) {
                if (p.ramp_since == null) p.ramp_since = now;
            } else p.ramp_since = null;
            var speed = m.cfg.max_speed * l.out;
            if (p.ramp_since) |t0| {
                const k = @min(1, @as(f32, @floatFromInt(now - t0)) / @as(f32, @floatFromInt(@max(1, m.cfg.ramp_time))));
                speed *= 1 + (m.cfg.ramp_max - 1) * k;
            }
            const slow: f32 = if (st.lt > 32768) m.cfg.precision else 1;
            speed *= slow;
            vx += l.ux * speed;
            vy += l.uy * speed;
            const r = m.stick(st.rx, st.ry);
            sx += r.ux * r.out * m.cfg.scroll_speed * slow;
            sy += r.uy * r.out * m.cfg.scroll_speed * slow;
        }
        // Stick up is positive; screen y grows downwards. Scroll: positive is up / right.
        if (vx != 0 or vy != 0) m.last_active = now;
        if (m.screen_w > 0 and m.screen_h > 0) {
            // Absolute: pick up where the client last put the pointer.
            if (s.abs) |a| {
                const moved_elsewhere = if (m.sent_abs) |sa| sa[0] != a.x or sa[1] != a.y else true;
                if (moved_elsewhere) {
                    m.abs_x = @floatFromInt(a.x);
                    m.abs_y = @floatFromInt(a.y);
                }
            }
            // Only the aspect ratio of the stream matters (it survives resolution changes),
            // so vertical and horizontal speed match on screen.
            const per_px = 65535 / @max(1, m.cfg.ref_width);
            const aspect = @as(f32, @floatFromInt(m.screen_w)) / @as(f32, @floatFromInt(m.screen_h));
            m.abs_x = std.math.clamp(m.abs_x + vx * dt * per_px, 0, 65535);
            m.abs_y = std.math.clamp(m.abs_y - vy * dt * per_px * aspect, 0, 65535);
            const ax: u16 = @intFromFloat(@round(m.abs_x));
            const ay: u16 = @intFromFloat(@round(m.abs_y));
            if (vx != 0 or vy != 0) {
                s.moveAbs(ax, ay);
                m.sent_abs = .{ ax, ay };
            }
        } else {
            m.rem_x += vx * dt;
            m.rem_y -= vy * dt;
            const dx = takeWhole(&m.rem_x, 1);
            const dy = takeWhole(&m.rem_y, 1);
            s.moveRel(dx, dy);
        }
        m.rem_sx += sx * dt;
        m.rem_sy += sy * dt;
        const step = @max(1, m.cfg.scroll_step);
        const wx = takeWhole(&m.rem_sx, step);
        const wy = takeWhole(&m.rem_sy, step);
        if (wx != 0 or wy != 0) {
            s.scroll(wx, wy, now);
            m.last_active = now;
        }

        if (m.anyDeflected()) {
            m.last_tick = now;
        } else {
            m.last_tick = null;
            m.rem_x = 0;
            m.rem_y = 0;
            m.rem_sx = 0;
            m.rem_sy = 0;
        }
    }

    /// When `tick` next has work without new pad events (null: not until one comes).
    pub fn nextTick(m: *const PadMouse, now: Micros) ?Micros {
        var t: ?Micros = null;
        if (m.cfg.chord != 0) for (m.pads) |p| {
            if (p.chord_fired) continue;
            const since = p.chord_since orelse continue;
            t = @min(t orelse std.math.maxInt(Micros), since + m.cfg.chord_hold);
        };
        if (m.mode == .mouse) if (m.last_tick) |last| {
            t = @min(t orelse std.math.maxInt(Micros), last + m.cfg.tick);
        };
        return if (t) |x| @max(x, now) else null;
    }

    // -----------------------------------------------------------------------

    /// The state to pass through for pad `index`: held-over buttons masked.
    fn forwarded(m: *const PadMouse, index: u8) ?Gamepad {
        const p = m.pads[index];
        var st = p.state orelse return null;
        st.buttons &= ~p.suppress;
        return st;
    }

    fn updateChord(m: *const PadMouse, p: *Pad, now: Micros) void {
        const chord = m.cfg.chord;
        const held = if (p.state) |st| st.buttons & chord == chord else false;
        if (chord != 0 and held) {
            if (p.chord_since == null) p.chord_since = now;
        } else {
            p.chord_since = null;
            p.chord_fired = false;
        }
    }

    /// A pad has held the chord long enough and has not fired yet.
    fn chordDue(m: *PadMouse, now: Micros) bool {
        if (m.cfg.chord == 0) return false;
        for (&m.pads) |*p| {
            if (p.chord_fired) continue;
            const since = p.chord_since orelse continue;
            if (now - since >= m.cfg.chord_hold) {
                p.chord_fired = true;
                return true;
            }
        }
        return false;
    }

    fn toggle(m: *PadMouse, s: *Sender, now: Micros) void {
        m.setMode(s, if (m.mode == .mouse) .passthrough else .mouse, now);
    }

    /// Press and release mouse buttons and arrow keys to match the pads (union of all
    /// pads; nothing in passthrough mode).
    fn applyButtons(m: *PadMouse, s: *Sender, now: Micros) void {
        var held: u32 = 0;
        if (m.mode == .mouse) for (m.pads) |p| {
            held |= p.buttons();
        };
        var want_b: u8 = 0;
        for (mouse_map) |e| if (held & e.pad != 0) {
            want_b |= @as(u8, 1) << @intCast(e.button - 1);
        };
        var want_k: u8 = 0;
        for (key_map, 0..) |e, i| if (held & e.pad != 0) {
            want_k |= @as(u8, 1) << @intCast(i);
        };
        for (mouse_map) |e| {
            const bit = @as(u8, 1) << @intCast(e.button - 1);
            if ((want_b ^ m.buttons_down) & bit != 0) s.button(e.button, want_b & bit != 0, now);
        }
        for (key_map, 0..) |e, i| {
            const bit = @as(u8, 1) << @intCast(i);
            if ((want_k ^ m.keys_down) & bit != 0) s.key(e.key, want_k & bit != 0, now);
        }
        if (want_b != m.buttons_down or want_k != m.keys_down) m.last_active = now;
        m.buttons_down = want_b;
        m.keys_down = want_k;
    }

    fn anyDeflected(m: *const PadMouse) bool {
        for (m.pads) |p| {
            const st = p.state orelse continue;
            if (m.stick(st.lx, st.ly).out > 0 or m.stick(st.rx, st.ry).out > 0) return true;
        }
        return false;
    }

    const Stick = struct {
        /// Unit direction (right and up positive), raw magnitude 0..1, curved output 0..1.
        ux: f32 = 0,
        uy: f32 = 0,
        mag: f32 = 0,
        out: f32 = 0,
    };

    /// A radial deadzone, rescaled so motion starts from zero at its edge, then the curve.
    fn stick(m: *const PadMouse, x: i16, y: i16) Stick {
        const fx = @as(f32, @floatFromInt(x)) / 32767;
        const fy = @as(f32, @floatFromInt(y)) / 32767;
        const len = @sqrt(fx * fx + fy * fy);
        // Square pads report corners beyond the unit circle.
        const mag = @min(1, len);
        const dz = std.math.clamp(m.cfg.deadzone, 0, 0.95);
        if (mag <= dz) return .{ .mag = mag };
        const lin = (mag - dz) / (1 - dz);
        return .{ .ux = fx / len, .uy = fy / len, .mag = mag, .out = std.math.pow(f32, lin, m.cfg.curve) };
    }
};

/// Take whole multiples of `step` out of `rem` (toward zero), as an integer.
fn takeWhole(rem: *f32, step: i32) i32 {
    const st: f32 = @floatFromInt(step);
    const n = @trunc(rem.* / st);
    if (n == 0) return 0;
    rem.* -= n * st;
    return @as(i32, @intFromFloat(n)) * step;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

const Host = struct {
    rx: input.Receiver = input.Receiver.init(),
    mx: i64 = 0,
    my: i64 = 0,
    scroll_x: i64 = 0,
    scroll_y: i64 = 0,
    buttons: u8 = 0,
    keys: [8]u16 = @splat(0),
    n_keys: usize = 0,
    pad: ?Gamepad = null,
    clicks: u32 = 0,
    abs: ?[2]u16 = null,

    fn pump(h: *Host, s: *Sender, now: Micros) !void {
        if (!s.shouldSend(now)) return;
        var buf: [input.maxPacketLen(32)]u8 = undefined;
        const pkt = s.build(now, &buf);
        var out: [input.Receiver.max_actions]input.Action = undefined;
        const n = try h.rx.process(pkt, &out);
        for (out[0..n]) |a| switch (a) {
            .motion => |mo| {
                h.mx += mo.dx;
                h.my += mo.dy;
            },
            .scroll => |sc| {
                h.scroll_x += sc.dx;
                h.scroll_y += sc.dy;
            },
            .button => |b| {
                const bit = @as(u8, 1) << @intCast(b.code - 1);
                if (b.down) {
                    h.buttons |= bit;
                    h.clicks += 1;
                } else h.buttons &= ~bit;
            },
            .key => |k| {
                if (k.down) {
                    h.keys[h.n_keys] = k.code;
                    h.n_keys += 1;
                } else if (std.mem.indexOfScalar(u16, h.keys[0..h.n_keys], k.code)) |i| {
                    h.keys[i] = h.keys[h.n_keys - 1];
                    h.n_keys -= 1;
                }
            },
            .pad => |p| if (p.index == 0) {
                h.pad = if (p.connected) p.state else null;
            },
            .abs => |p| h.abs = .{ p.x, p.y },
        };
        s.onAck(h.rx.nextExpected());
    }
};

/// Run the loop from `t` to `until` the way a session does.
fn run(m: *PadMouse, s: *Sender, h: *Host, t: *Micros, until: Micros) !void {
    while (t.* < until) {
        m.tick(s, t.*);
        try h.pump(s, t.*);
        var next = t.* + 4_000;
        if (m.nextTick(t.*)) |x| next = @min(next, @max(x, t.* + 1));
        t.* = @min(next, until);
    }
    m.tick(s, t.*);
    try h.pump(s, t.*);
}

test "passthrough forwards the pad unchanged" {
    var s = Sender.init(.{});
    var m = PadMouse.init(.{});
    var h: Host = .{};
    m.pad(&s, 0, .{ .buttons = Button.a, .lx = 20000 }, 0);
    try h.pump(&s, 0);
    try testing.expectEqual(Gamepad{ .buttons = Button.a, .lx = 20000 }, h.pad.?);
    try testing.expectEqual(@as(i64, 0), h.mx);
    try testing.expectEqual(@as(u8, 0), h.buttons);
}

test "mouse mode: stick moves the pointer, A clicks, pad goes idle" {
    var s = Sender.init(.{});
    var m = PadMouse.init(.{});
    var h: Host = .{};
    var t: Micros = 0;
    m.pad(&s, 0, .{}, t);
    m.setMode(&s, .mouse, t);
    try run(&m, &s, &h, &t, 10_000);
    try testing.expectEqual(Gamepad{}, h.pad.?);

    // Full right and down for half a second.
    m.pad(&s, 0, .{ .lx = 32767, .ly = -32767 }, t);
    try run(&m, &s, &h, &t, t + 500_000);
    try testing.expect(h.mx > 300 and h.mx < 1000);
    try testing.expect(h.my > 300 and h.my < 1000);
    try testing.expectEqual(Gamepad{}, h.pad.?);

    // Centred: motion stops and no more ticks are due.
    m.pad(&s, 0, .{}, t);
    try run(&m, &s, &h, &t, t + 20_000);
    const x0 = h.mx;
    try run(&m, &s, &h, &t, t + 200_000);
    try testing.expectEqual(x0, h.mx);
    try testing.expectEqual(@as(?Micros, null), m.nextTick(t));

    m.pad(&s, 0, .{ .buttons = Button.a }, t);
    try run(&m, &s, &h, &t, t + 10_000);
    try testing.expectEqual(@as(u8, 1), h.buttons);
    m.pad(&s, 0, .{ .buttons = Button.b }, t);
    try run(&m, &s, &h, &t, t + 10_000);
    try testing.expectEqual(@as(u8, 2), h.buttons);
    m.pad(&s, 0, .{ .buttons = Button.dpad_down }, t);
    try run(&m, &s, &h, &t, t + 10_000);
    try testing.expectEqual(@as(u8, 0), h.buttons);
    try testing.expectEqualSlices(u16, &.{0x51}, h.keys[0..h.n_keys]);
    m.pad(&s, 0, .{}, t);
    try run(&m, &s, &h, &t, t + 10_000);
    try testing.expectEqual(@as(usize, 0), h.n_keys);
}

test "deadzone, precision and scroll" {
    var s = Sender.init(.{});
    var m = PadMouse.init(.{});
    var h: Host = .{};
    var t: Micros = 0;
    m.setMode(&s, .mouse, t);
    // Inside the deadzone: nothing.
    m.pad(&s, 0, .{ .lx = 4000, .ly = 3000 }, t);
    try run(&m, &s, &h, &t, 300_000);
    try testing.expectEqual(@as(i64, 0), h.mx);

    // Half deflection, with and without the left trigger.
    m.pad(&s, 0, .{ .lx = 16384 }, t);
    try run(&m, &s, &h, &t, t + 400_000);
    const fast = h.mx;
    m.pad(&s, 0, .{}, t);
    try run(&m, &s, &h, &t, t + 20_000);
    h.mx = 0;
    m.pad(&s, 0, .{ .lx = 16384, .lt = 65535 }, t);
    try run(&m, &s, &h, &t, t + 400_000);
    try testing.expect(fast > 20);
    try testing.expect(h.mx > 0 and h.mx * 2 < fast);

    // Right stick up: scroll up, in quarter-notch steps (14400 a second at full).
    m.pad(&s, 0, .{ .ry = 32767 }, t);
    try run(&m, &s, &h, &t, t + 500_000);
    try testing.expect(h.scroll_y >= 6000 and h.scroll_y <= 7200);
    try testing.expectEqual(@as(i64, 0), @mod(h.scroll_y, 30));
    // Half deflection scrolls slower; the left trigger slows it too.
    m.pad(&s, 0, .{}, t);
    try run(&m, &s, &h, &t, t + 20_000);
    h.scroll_y = 0;
    m.pad(&s, 0, .{ .ry = 16384 }, t);
    try run(&m, &s, &h, &t, t + 500_000);
    const half = h.scroll_y;
    try testing.expect(half > 0 and half < 6000);
    m.pad(&s, 0, .{}, t);
    try run(&m, &s, &h, &t, t + 20_000);
    h.scroll_y = 0;
    m.pad(&s, 0, .{ .ry = 32767, .lt = 65535 }, t);
    try run(&m, &s, &h, &t, t + 500_000);
    try testing.expect(h.scroll_y >= 1800 and h.scroll_y <= 2160);
}

test "holding the chord toggles, and held buttons do not leak" {
    var s = Sender.init(.{});
    var m = PadMouse.init(.{});
    var h: Host = .{};
    var t: Micros = 0;
    const chord = Button.start | Button.back;
    m.pad(&s, 0, .{ .buttons = chord }, t);
    try run(&m, &s, &h, &t, 300_000);
    try testing.expectEqual(Mode.passthrough, m.mode);
    try testing.expectEqual(chord, h.pad.?.buttons); // the game sees it meanwhile
    try run(&m, &s, &h, &t, 600_000);
    try testing.expectEqual(Mode.mouse, m.mode);
    try testing.expectEqual(@as(u32, 1), m.changes);
    try testing.expectEqual(Gamepad{}, h.pad.?);
    // Still held: no second toggle.
    try run(&m, &s, &h, &t, 2_000_000);
    try testing.expectEqual(Mode.mouse, m.mode);

    // Release, then hold again with A down: back to passthrough, A and the chord masked
    // until released, so the game sees nothing pressed.
    m.pad(&s, 0, .{}, t);
    try run(&m, &s, &h, &t, t + 10_000);
    m.pad(&s, 0, .{ .buttons = Button.a }, t);
    try run(&m, &s, &h, &t, t + 10_000);
    try testing.expectEqual(@as(u8, 1), h.buttons);
    m.pad(&s, 0, .{ .buttons = Button.a | chord }, t);
    try run(&m, &s, &h, &t, t + 600_000);
    try testing.expectEqual(Mode.passthrough, m.mode);
    try testing.expectEqual(@as(u8, 0), h.buttons); // the click was released
    try testing.expectEqual(@as(u32, 0), h.pad.?.buttons);
    m.pad(&s, 0, .{ .buttons = Button.a }, t); // chord released, A still held
    try run(&m, &s, &h, &t, t + 10_000);
    try testing.expectEqual(@as(u32, 0), h.pad.?.buttons);
    m.pad(&s, 0, .{}, t);
    m.pad(&s, 0, .{ .buttons = Button.a }, t); // pressed anew: passes through
    try run(&m, &s, &h, &t, t + 10_000);
    try testing.expectEqual(Button.a, h.pad.?.buttons);
}

test "no chord when disabled; disconnect in mouse mode" {
    var s = Sender.init(.{});
    var m = PadMouse.init(.{ .chord = 0 });
    var h: Host = .{};
    var t: Micros = 0;
    m.pad(&s, 0, .{ .buttons = Button.start | Button.back }, t);
    try run(&m, &s, &h, &t, 2_000_000);
    try testing.expectEqual(Mode.passthrough, m.mode);
    try testing.expectEqual(@as(?Micros, null), m.nextTick(t));

    m.setMode(&s, .mouse, t);
    m.pad(&s, 0, .{}, t);
    m.pad(&s, 0, .{ .buttons = Button.a, .lx = 32767 }, t);
    try run(&m, &s, &h, &t, t + 100_000);
    try testing.expectEqual(@as(u8, 1), h.buttons);
    m.pad(&s, 0, null, t);
    try run(&m, &s, &h, &t, t + 100_000);
    try testing.expectEqual(@as(u8, 0), h.buttons);
    try testing.expectEqual(@as(?Gamepad, null), h.pad);
    const x0 = h.mx;
    try run(&m, &s, &h, &t, t + 100_000);
    try testing.expectEqual(x0, h.mx);
}

test "with the stream size: absolute moves from where the client left the pointer" {
    var s = Sender.init(.{});
    var m = PadMouse.init(.{});
    var h: Host = .{};
    var t: Micros = 0;
    m.setScreen(1000, 500);
    m.setMode(&s, .mouse, t);
    try testing.expectEqual(@as(?PadMouse.Pointer, null), m.pointer(&s));
    s.moveAbs(10000, 20000); // a touch put it here
    try run(&m, &s, &h, &t, 10_000);
    // Full right for 0.2 s: about 300 px of `ref_width` (1920), no relative motion.
    m.pad(&s, 0, .{ .lx = 32767 }, t);
    try run(&m, &s, &h, &t, t + 200_000);
    m.pad(&s, 0, .{}, t);
    try run(&m, &s, &h, &t, t + 20_000);
    const p = m.pointer(&s).?;
    try testing.expect(p.x > 10000 + 7000 and p.x < 10000 + 18000);
    try testing.expectEqual(@as(u16, 20000), p.y);
    try testing.expectEqual(@as(i64, 0), h.mx);
    try testing.expectEqual([2]u16{ p.x, p.y }, h.abs.?);
    try testing.expect(p.active != null);
    // Pinned at the edge.
    m.pad(&s, 0, .{ .lx = 32767, .ly = 32767 }, t);
    try run(&m, &s, &h, &t, t + 3_000_000);
    try testing.expectEqual(@as(u16, 65535), m.pointer(&s).?.x);
    try testing.expectEqual(@as(u16, 0), m.pointer(&s).?.y);
    // A touch elsewhere: the stick continues from there.
    m.pad(&s, 0, .{}, t);
    try run(&m, &s, &h, &t, t + 20_000);
    s.moveAbs(30000, 30000);
    m.pad(&s, 0, .{ .ly = -32767 }, t);
    try run(&m, &s, &h, &t, t + 100_000);
    const q = m.pointer(&s).?;
    try testing.expectEqual(@as(u16, 30000), q.x);
    try testing.expect(q.y > 30000 and q.y < 50000);
}

test "absolute speed does not depend on the stream's resolution" {
    var xs: [2]u16 = undefined;
    for ([_][2]u32{ .{ 1920, 1080 }, .{ 960, 540 } }, 0..) |size, i| {
        var s = Sender.init(.{});
        var m = PadMouse.init(.{});
        var h: Host = .{};
        var t: Micros = 0;
        m.setScreen(size[0], size[1]);
        m.setMode(&s, .mouse, t);
        s.moveAbs(0, 32768);
        m.pad(&s, 0, .{ .lx = 20000, .ly = -20000 }, t);
        try run(&m, &s, &h, &t, 300_000);
        xs[i] = m.pointer(&s).?.x;
        // Diagonal on screen: equal pixels across and down (16:9 picture).
        const p = m.pointer(&s).?;
        const across = @as(f32, @floatFromInt(p.x)) / 65535 * 16;
        const down = @as(f32, @floatFromInt(p.y - 32768)) / 65535 * 9;
        try testing.expectApproxEqRel(across, down, 0.02);
    }
    try testing.expect(xs[0] > 1000);
    try testing.expectEqual(xs[0], xs[1]);
}
