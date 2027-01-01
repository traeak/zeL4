// SPDX-License-Identifier: BSD-2-Clause
//
// The keyboards of one xHCI controller (M20), all of them: on a real machine
// the first one found may be a receiver for a wireless one that nobody uses. And
// the search for them: a device of USB 3 may come in a port for the slower
// speeds, leave it when that is reset, and turn up in the one for its own.

const std = @import("std");
const keys = @import("keys.zig");
const device = @import("device.zig");
const xhci = @import("xhci.zig");

const Error = xhci.Error;
const Change = keys.Change;

/// The ports with a device, one after the other, until no more turn up.
pub fn Search(comptime Controller: type) type {
    return struct {
        const Self = @This();

        c: *Controller,
        /// Those whose device was told.
        told: std.StaticBitSet(256) = .empty,
        at: usize = 0,
        /// There was one since the first port was looked at.
        found: bool = false,
        rounds: usize = 0,

        /// So many times all ports are looked at.
        pub const most_rounds = 6;

        /// The next port with a device that was not told yet. When there is none
        /// left, the others get time to turn up.
        pub fn next(s: *Self) Error!?u8 {
            while (true) {
                while (s.at < s.c.about.ports) {
                    s.at += 1;
                    const n: u8 = @intCast(s.at);
                    if (s.told.isSet(n) or !(try s.c.port(n)).hasDevice()) continue;
                    s.told.set(n);
                    s.found = true;
                    return n;
                }
                if (!s.found) return null;
                s.rounds += 1;
                if (s.rounds == most_rounds) return error.Unsteady;
                s.found = false;
                s.at = 0;
                try s.c.settle();
            }
        }

        /// That device was gone when it was asked. Whether the port is empty now:
        /// then nothing is wrong, and what comes there is another one.
        pub fn left(s: *Self, n: u8) Error!bool {
            if ((try s.c.port(n)).hasDevice()) return false;
            s.told.unset(n);
            return true;
        }

        /// The ports whose device has stayed.
        pub fn count(s: *const Self) usize {
            return s.told.count();
        }
    };
}

/// What came of an event.
pub const Came = struct {
    what: enum { report, short, restarted, gone, failed, other },
    /// Which keyboard's, unless it is another's.
    which: usize = 0,
    /// Of its keys.
    changes: []const Change = &.{},
};

pub fn Keyboards(comptime Controller: type) type {
    return struct {
        const Self = @This();
        const Device = device.Device(Controller);

        c: *Controller,
        list: [xhci.most_keyboards]One = undefined,
        len: usize = 0,

        pub const One = struct {
            d: Device,
            keys: keys.Keys = .{},
            /// It is listened to: it is there, and works.
            here: bool = true,
        };

        pub fn isFull(s: *const Self) bool {
            return s.len == s.list.len;
        }

        /// One that is set up, in the area of that number (`len`).
        pub fn add(s: *Self, d: Device) void {
            s.list[s.len] = .{ .d = d };
            s.len += 1;
        }

        pub fn all(s: *Self) []One {
            return s.list[0..s.len];
        }

        /// From now on no device may be asked for anything else.
        pub fn listen(s: *Self) Error!void {
            for (s.all()) |*k| try k.d.listen();
        }

        /// What this event (Controller.next) says. A keyboard that is gone, or
        /// fails for good, lets go of its keys, and the others go on.
        pub fn event(s: *Self, e: xhci.Trb, now_ms: u64, room: *[keys.most_changes]Change) Error!Came {
            for (s.all(), 0..) |*k, i| {
                if (!k.here) continue;
                const came = k.d.arrived(e) catch |why| switch (why) {
                    error.Gone => return s.drop(i, .gone, room),
                    error.TransferFailed, error.Stalled, error.Refused, error.NoAnswer => {
                        if (s.c.broken) return why;
                        return s.drop(i, .failed, room);
                    },
                    else => return why,
                } orelse continue;
                return switch (came) {
                    .report => |r| .{ .what = .report, .which = i, .changes = k.keys.feed(r, now_ms, room) },
                    .short => .{ .what = .short, .which = i },
                    .restarted => .{ .what = .restarted, .which = i },
                };
            }
            for (s.all(), 0..) |*k, i| {
                if (k.here and !(try s.c.port(k.d.port)).hasDevice()) return s.drop(i, .gone, room);
            }
            return .{ .what = .other };
        }

        fn drop(s: *Self, i: usize, what: @FieldType(Came, "what"), room: *[keys.most_changes]Change) Came {
            s.list[i].here = false;
            s.c.ignore(s.list[i].d.slot);
            return .{ .what = what, .which = i, .changes = s.list[i].keys.release(room) };
        }

        /// A key that is held, once it is time to tell it again.
        pub fn repeat(s: *Self, now_ms: u64) ?Change {
            for (s.all()) |*k| if (k.keys.repeat(now_ms)) |again| return again;
            return null;
        }

        /// When the first of them is to be told again, or null: none is held.
        pub fn repeatAt(s: *const Self) ?u64 {
            var first: ?u64 = null;
            for (s.list[0..s.len]) |*k| if (k.keys.repeatAt()) |at| if (first == null or at < first.?) {
                first = at;
            };
            return first;
        }

        pub fn anyDown(s: *const Self) bool {
            for (s.list[0..s.len]) |*k| if (k.keys.anyDown()) return true;
            return false;
        }

        pub fn anyHere(s: *const Self) bool {
            for (s.list[0..s.len]) |*k| if (k.here) return true;
            return false;
        }
    };
}
