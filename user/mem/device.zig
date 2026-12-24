// SPDX-License-Identifier: BSD-2-Clause
//
// Which frame of device memory is where (M11 step 1). The kernel hands out
// device memory as untypeds, and an untyped only gives its memory from the
// start up (place.zig). To make a frame at a chosen physical address, the
// untyped it is in is split in halves down to the frame's size; the other
// halves are kept for later requests. So a request can come in any order,
// and each frame is made once. A frame with one owner can be given back: its
// untyped is revoked, which unmaps the frame everywhere and deletes every cap
// of it, and is free again. Halves are not put together again.
//
// A frame is either taken (one owner, who may give it away) or shared (made
// for mappings, any number of them, all with the same attributes: x86 does
// not define what two mappings of different cacheability do).
//
// Generic over a backend, so it has host tests with a simulated kernel.
// Single-threaded.
//
// A Backend is a type with
//     const Error                                the errors of the two below
//     fn split(self, cap, half_bits) Error![2]u64   two untypeds of
//                                         2^half_bits bytes, in address
//                                         order; on an error, none
//     fn frame(self, cap, bits) Error!u64  a frame that fills the untyped
//     fn revoke(self, cap, frame) Error!void  undo that: no cap of the frame
//                                         is left

const std = @import("std");
const cast = @import("sel4_cast").cast;

pub const page_bits = 12;
pub const large_bits = 21;

pub const Error = error{
    /// No device untyped holds the address.
    NoUntyped,
    /// The frame, or a part of it, already has an owner or is shared.
    Taken,
    /// The untyped holding the address is smaller than the frame: the
    /// region is, or it was split for a smaller frame.
    TooSmall,
    /// The address is not a multiple of the frame's size, or that is not
    /// the size of a frame.
    Misaligned,
    /// The frame is mapped already, with other attributes.
    OtherAttributes,
    /// The caller's piece list is full.
    OutOfPieces,
    /// Not a whole frame with one owner.
    NotTaken,
};

pub fn Pieces(comptime Backend: type) type {
    return struct {
        const Self = @This();
        pub const AnyError = Error || Backend.Error;

        pub const Piece = struct {
            /// An untyped if free, else the frame that fills it.
            cap: u64,
            /// Of a frame, the untyped it fills.
            untyped: u64 = 0,
            paddr: u64,
            bits: u6,
            state: enum { free, taken, shared } = .free,
            /// Of a shared frame's mappings.
            attr: u64 = 0,

            fn holds(p: Piece, paddr: u64) bool {
                return p.paddr <= paddr and paddr - p.paddr >> p.bits == 0;
            }
        };

        backend: Backend,
        /// The first n are in use, in no order; no two overlap.
        list: []Piece,
        n: usize = 0,

        /// Add a device untyped that nothing was retyped from.
        pub fn add(self: *Self, cap: u64, paddr: u64, bits: u6) Error!void {
            if (self.list.len <= self.n) return error.OutOfPieces;
            self.list[self.n] = .{ .cap = cap, .paddr = paddr, .bits = bits };
            self.n += 1;
        }

        fn find(self: *Self, paddr: u64) Error!*Piece {
            for (self.list[0..self.n]) |*p| if (p.holds(paddr)) return p;
            return error.NoUntyped;
        }

        /// Make the frame, from a free piece.
        fn carve(self: *Self, paddr: u64, bits: u6) AnyError!*Piece {
            if (bits != page_bits and bits != large_bits) return error.Misaligned;
            if (paddr & ((@as(u64, 1) << bits) - 1) != 0) return error.Misaligned;
            const p = try self.find(paddr);
            if (p.state != .free) return error.Taken;
            if (p.bits < bits) return error.TooSmall;
            // Before splitting anything: room for every other half.
            if (self.list.len - self.n < p.bits - bits) return error.OutOfPieces;
            while (bits < p.bits) {
                const half = p.bits - 1;
                const caps = try self.backend.split(p.cap, half);
                // Counted from the piece: its address may be no multiple of its size.
                const upper: u1 = cast(u1, paddr - p.paddr >> half);
                const other = upper ^ 1;
                self.list[self.n] = .{ .cap = caps[other], .paddr = p.paddr + (@as(u64, other) << half), .bits = half };
                self.n += 1;
                p.* = .{ .cap = caps[upper], .paddr = p.paddr + (@as(u64, upper) << half), .bits = half };
            }
            const made = try self.backend.frame(p.cap, bits);
            p.untyped = p.cap;
            p.cap = made;
            return p;
        }

        /// A frame of 2^bits bytes (12 or 21) at paddr, for one owner.
        pub fn take(self: *Self, paddr: u64, bits: u6) AnyError!u64 {
            const p = try self.carve(paddr, bits);
            p.state = .taken;
            return p.cap;
        }

        /// Take back the frames of these bytes, each of them whole and taken.
        /// Whoever had them has them no more, mapped or not. What the device
        /// has in them stays. If one of them is not taken, nothing is
        /// changed; if the kernel refuses, those before it are free.
        pub fn giveBack(self: *Self, paddr: u64, len: u64) AnyError!void {
            if (len == 0) return error.NotTaken;
            const last = std.math.add(u64, paddr, len - 1) catch return error.NotTaken;
            for ([_]bool{ false, true }) |now| {
                var at = paddr;
                while (true) {
                    const p = try self.find(at);
                    const end = p.paddr + ((@as(u64, 1) << p.bits) - 1);
                    if (now) {
                        try self.backend.revoke(p.untyped, p.cap);
                        p.cap = p.untyped;
                        p.state = .free;
                    } else if (p.state != .taken or p.paddr != at or last < end) return error.NotTaken;
                    if (last <= end) break;
                    at = end + 1;
                }
            }
        }

        /// How many frames have one owner.
        pub fn countTaken(self: *const Self) usize {
            var n: usize = 0;
            for (self.list[0..self.n]) |p| {
                if (p.state == .taken) n += 1;
            }
            return n;
        }

        pub const Shared = struct { cap: u64, paddr: u64, bits: u6, fresh: bool };

        /// The frame to map for the page at paddr, in a mapping that goes up
        /// to `last`: one shared before (not fresh: map a copy of its cap),
        /// or a new one, large if the mapping covers it.
        pub fn share(self: *Self, paddr: u64, last: u64, attr: u64) AnyError!Shared {
            const old = try self.find(paddr);
            if (old.state == .shared) {
                if (old.attr != attr) return error.OtherAttributes;
                return .{ .cap = old.cap, .paddr = old.paddr, .bits = old.bits, .fresh = false };
            }
            const large_mask = (1 << large_bits) - 1;
            const large = large_bits <= old.bits and paddr & large_mask == 0 and large_mask <= last - paddr;
            const p = try self.carve(paddr, if (large) large_bits else page_bits);
            p.state = .shared;
            p.attr = attr;
            return .{ .cap = p.cap, .paddr = p.paddr, .bits = p.bits, .fresh = true };
        }

        /// Whether every page from the one of `first` to the one of `last`
        /// can be shared with these attributes. Changes nothing.
        pub fn check(self: *Self, first: u64, last: u64, attr: u64) Error!void {
            var at = first;
            while (true) {
                const p = try self.find(at);
                switch (p.state) {
                    .taken => return error.Taken,
                    .shared => if (p.attr != attr) return error.OtherAttributes,
                    .free => if (p.bits < page_bits) return error.TooSmall,
                }
                const end = p.paddr + ((@as(u64, 1) << p.bits) - 1);
                if (last <= end) return;
                at = end + 1;
            }
        }
    };
}

// ---- host tests ----

/// A kernel's view: what each cap is, and that an untyped is used once.
const Sim = struct {
    const Error = error{Refused};
    const Obj = struct { paddr: u64, bits: u6, kind: enum { untyped, used, frame } };
    objs: [512]Obj = undefined,
    n: usize = 0,
    /// Fail the call after this many.
    left: usize = 1000,

    fn new(s: *Sim, o: Obj) u64 {
        s.objs[s.n] = o;
        s.n += 1;
        return s.n - 1;
    }
    fn use(s: *Sim, cap: u64) Sim.Error!Obj {
        if (s.left == 0) return error.Refused;
        s.left -= 1;
        const o = s.objs[cap];
        std.debug.assert(o.kind == .untyped);
        s.objs[cap].kind = .used;
        return o;
    }
};
const SimBackend = struct {
    sim: *Sim,
    pub const Error = Sim.Error;
    pub fn split(b: SimBackend, cap: u64, half: u6) Sim.Error![2]u64 {
        const o = try b.sim.use(cap);
        std.debug.assert(half + 1 == o.bits);
        const lower = b.sim.new(.{ .paddr = o.paddr, .bits = half, .kind = .untyped });
        return .{ lower, b.sim.new(.{ .paddr = o.paddr + (@as(u64, 1) << half), .bits = half, .kind = .untyped }) };
    }
    pub fn frame(b: SimBackend, cap: u64, bits: u6) Sim.Error!u64 {
        const o = try b.sim.use(cap);
        std.debug.assert(bits == o.bits);
        return b.sim.new(.{ .paddr = o.paddr, .bits = bits, .kind = .frame });
    }
    pub fn revoke(b: SimBackend, cap: u64, made: u64) Sim.Error!void {
        if (b.sim.left == 0) return error.Refused;
        b.sim.left -= 1;
        const o = &b.sim.objs[cap];
        const f = &b.sim.objs[made];
        std.debug.assert(o.kind == .used and f.kind == .frame and o.paddr == f.paddr and o.bits == f.bits);
        o.kind = .untyped;
        f.kind = .used;
    }
};
const TestPieces = Pieces(SimBackend);

fn testAdd(p: *TestPieces, paddr: u64, bits: u6) !void {
    try p.add(p.backend.sim.new(.{ .paddr = paddr, .bits = bits, .kind = .untyped }), paddr, bits);
}

/// The pieces cover exactly the bytes added, without overlap, and each is
/// what its cap says.
fn testWhole(p: *TestPieces, total: u64) !void {
    var sum: u64 = 0;
    for (p.list[0..p.n], 0..) |x, i| {
        sum += @as(u64, 1) << x.bits;
        const o = p.backend.sim.objs[x.cap];
        try std.testing.expectEqual(o.paddr, x.paddr);
        try std.testing.expectEqual(o.bits, x.bits);
        try std.testing.expectEqual(x.state == .free, o.kind == .untyped);
        for (p.list[0..i]) |y| try std.testing.expect(!x.holds(y.paddr) and !y.holds(x.paddr));
    }
    try std.testing.expectEqual(total, sum);
}

test "device: frames in any order, each at its address, once" {
    const order = [_]u64{ 0xb000_0000, 0x8000_0000, 0xbfff_f000, 0xb000_1000, 0xafff_f000, 0x9234_5000 };
    for (0..order.len) |from| {
        var sim: Sim = .{};
        var list: [128]TestPieces.Piece = undefined;
        var p: TestPieces = .{ .backend = .{ .sim = &sim }, .list = &list };
        try testAdd(&p, 0x8000_0000, 30);
        try testAdd(&p, 0x1ffe_0000, 17);
        for (0..order.len) |k| {
            const at = order[(from + k) % order.len];
            const f = try p.take(at, page_bits);
            try std.testing.expectEqual(Sim.Obj{ .paddr = at, .bits = page_bits, .kind = .frame }, sim.objs[f]);
            try std.testing.expectError(error.Taken, p.take(at, page_bits));
            try testWhole(&p, (1 << 30) + (1 << 17));
        }
        const big = try p.take(0xa000_0000, large_bits);
        try std.testing.expectEqual(@as(u64, 0xa000_0000), sim.objs[big].paddr);
        try std.testing.expectError(error.Taken, p.take(0xa000_1000, page_bits));
        // A large frame where a page was split off, and in a small untyped.
        try std.testing.expectError(error.Taken, p.take(0xb000_0000, large_bits));
        try std.testing.expectError(error.TooSmall, p.take(0x9220_0000, large_bits));
        try testWhole(&p, (1 << 30) + (1 << 17));
    }
}

test "device: an untyped that is not a multiple of its size" {
    // As the kernel gives them from 512 GiB up.
    for ([_]u64{ 0x80_0000_0000, 0xc0_4000_0000, 0x4000_0000_0000, 0x407f_ffff_f000 }) |at| {
        var sim: Sim = .{};
        var list: [64]TestPieces.Piece = undefined;
        var p: TestPieces = .{ .backend = .{ .sim = &sim }, .list = &list };
        try testAdd(&p, 0x80_0000_0000, 46);
        const f = try p.take(at, page_bits);
        try std.testing.expectEqual(Sim.Obj{ .paddr = at, .bits = page_bits, .kind = .frame }, sim.objs[f]);
        try testWhole(&p, 1 << 46);
    }
}

test "device: refusals change nothing" {
    var sim: Sim = .{};
    var list: [20]TestPieces.Piece = undefined;
    var p: TestPieces = .{ .backend = .{ .sim = &sim }, .list = &list };
    try testAdd(&p, 0x8000_0000, 30);
    try testAdd(&p, 0xffff_f800, 10);
    try std.testing.expectError(error.NoUntyped, p.take(0x7fff_f000, page_bits));
    try std.testing.expectError(error.NoUntyped, p.take(0xc000_0000, page_bits));
    try std.testing.expectError(error.Misaligned, p.take(0x8000_0800, page_bits));
    try std.testing.expectError(error.Misaligned, p.take(0x8000_1000, large_bits));
    try std.testing.expectError(error.Misaligned, p.take(0x8000_0000, 13));
    try std.testing.expectError(error.TooSmall, p.check(0xffff_f800, 0xffff_f900, 0));
    // 18 halves are needed and 18 entries are free.
    p.list = list[0..19];
    try std.testing.expectError(error.OutOfPieces, p.take(0x8000_0000, page_bits));
    try std.testing.expectEqual(@as(usize, 2), p.n);
    p.list = &list;
    // The kernel refuses in the middle: what was split stays usable.
    sim.left = 5;
    try std.testing.expectError(error.Refused, p.take(0x8000_0000, page_bits));
    try testWhole(&p, (1 << 30) + (1 << 10));
    sim.left = 1000;
    _ = try p.take(0x8000_0000, page_bits);
    try testWhole(&p, (1 << 30) + (1 << 10));
}

test "device: frames given back" {
    var sim: Sim = .{};
    var list: [64]TestPieces.Piece = undefined;
    var p: TestPieces = .{ .backend = .{ .sim = &sim }, .list = &list };
    try testAdd(&p, 0x8000_0000, 30);
    // A large frame and two pages behind it.
    _ = try p.take(0x8020_0000, large_bits);
    _ = try p.take(0x8040_0000, page_bits);
    _ = try p.take(0x8040_1000, page_bits);
    _ = try p.share(0x8040_3000, 0x8040_3fff, 3);
    try std.testing.expectEqual(@as(usize, 3), p.countTaken());
    // Not whole, a free page, a shared one, nothing, past the end, and not
    // there: refused, and nothing changed.
    for ([_][2]u64{
        .{ 0x8020_0000, 0x1000 },       .{ 0x8020_1000, 0x1ff000 }, .{ 0x8040_0000, 0xfff },
        .{ 0x8040_0800, 0x1800 },       .{ 0x8040_0000, 0x3000 },   .{ 0x8040_3000, 0x1000 },
        .{ 0x8040_0000, 0 },            .{ 0x8040_1000, 0x1001 },   .{ 0x8020_0000, 0x20_1fff },
        .{ 0x8040_0000, ~@as(u64, 0) },
    }) |r| {
        try std.testing.expectError(error.NotTaken, p.giveBack(r[0], r[1]));
        try std.testing.expectEqual(@as(usize, 3), p.countTaken());
        try testWhole(&p, 1 << 30);
    }
    try std.testing.expectError(error.NoUntyped, p.giveBack(0x7fff_f000, 0x1000));
    // The kernel refuses the second of three.
    const left = sim.left;
    sim.left = 1;
    try std.testing.expectError(error.Refused, p.giveBack(0x8020_0000, 0x20_2000));
    sim.left = left;
    try std.testing.expectEqual(@as(usize, 2), p.countTaken());
    try testWhole(&p, 1 << 30);
    try p.giveBack(0x8040_0000, 0x2000);
    try std.testing.expectEqual(@as(usize, 0), p.countTaken());
    try testWhole(&p, 1 << 30);
    // For the next owner, in either way.
    const n = p.n;
    const f = try p.take(0x8020_0000, large_bits);
    try std.testing.expectEqual(Sim.Obj{ .paddr = 0x8020_0000, .bits = large_bits, .kind = .frame }, sim.objs[f]);
    try std.testing.expect((try p.share(0x8040_0000, 0x8040_0fff, 3)).fresh);
    try std.testing.expectError(error.Taken, p.take(0x8040_0000, page_bits));
    try std.testing.expectEqual(n, p.n);
    try testWhole(&p, 1 << 30);
}

test "device: sharing" {
    var sim: Sim = .{};
    var list: [64]TestPieces.Piece = undefined;
    var p: TestPieces = .{ .backend = .{ .sim = &sim }, .list = &list };
    try testAdd(&p, 0x8000_0000, 30);
    // A whole 2 MiB: a large frame. One byte less: a page.
    const a = try p.share(0x8020_0000, 0x803f_ffff, 3);
    try std.testing.expectEqual(@as(u6, large_bits), a.bits);
    const b = try p.share(0x8040_0000, 0x805f_fffe, 3);
    try std.testing.expectEqual(@as(u6, page_bits), b.bits);
    try std.testing.expect(a.fresh and b.fresh);
    // A page inside the large frame: the frame again.
    const c = try p.share(0x8020_5000, 0x8020_5fff, 3);
    try std.testing.expectEqual(TestPieces.Shared{ .cap = a.cap, .paddr = 0x8020_0000, .bits = large_bits, .fresh = false }, c);
    try std.testing.expectError(error.OtherAttributes, p.share(0x8020_5000, 0x8020_5fff, 0));
    try std.testing.expectError(error.Taken, p.take(0x8040_0000, page_bits));
    // A range is refused for any page of it.
    _ = try p.take(0x8060_0000, page_bits);
    try p.check(0x8020_0000, 0x805f_ffff, 3);
    try std.testing.expectError(error.OtherAttributes, p.check(0x8000_0000, 0x805f_ffff, 0));
    try std.testing.expectError(error.Taken, p.check(0x8020_0000, 0x8060_0000, 3));
    try std.testing.expectError(error.NoUntyped, p.check(0xbfff_ffff, 0xc000_0000, 3));
    try testWhole(&p, 1 << 30);
}
