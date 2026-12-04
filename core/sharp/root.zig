//! Keep-sharp (spec/sharp-v0.md): the client keeps a sharp full-size copy of the picture
//! and, after a quality or resolution drop, takes only the cells that changed from the
//! new stream; the rest keep showing the copy.
//!
//!   wire    the per-frame message (refine stream kind 3)
//!   host    `Tracker` (damage in the sharp space, per-frame quality) and `Signature`
//!           (what changed across a capture restart)
//!   client  `Keeper`: per cell, show the video, copy it, or hold the copy
//!
//! Sans-I/O; builds for wasm32.
const std = @import("std");

pub const wire = @import("wire.zig");
pub const host = @import("host.zig");
pub const client = @import("client.zig");

pub const Tracker = host.Tracker;
pub const Keeper = client.Keeper;
pub const Plan = client.Plan;

test {
    std.testing.refAllDecls(@This());
}
