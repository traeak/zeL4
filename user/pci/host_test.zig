// SPDX-License-Identifier: BSD-2-Clause
//
// Host tests of pci.zig, on made-up machines and on what QEMU's devices have
// in their registers.

const std = @import("std");
const pci = @import("pci.zig");
const testing = std.testing;
const Address = pci.Address;

/// Functions with registers that behave as a device's: a BAR keeps only the
/// bits of its mask, and a write that a device could take badly is counted.
const Machine = struct {
    devices: []Device,
    /// Writes other than those sizing needs, or to a BAR in use.
    bad_writes: usize = 0,
    /// What the walk looked at.
    reads: usize = 0,
    broken_bus: ?u8 = null,
    /// Interrupts of a bus master's are not to be changed.
    stopping: bool = false,

    pub const Error = error{Broken};

    const Device = struct {
        at: Address,
        regs: [4096]u8 = @splat(0),
        /// Per BAR, the bits that can be set.
        masks: [6]u32 = @splat(0),
        /// Where an MSI capability is that can be written.
        msi: ?u8 = null,
        /// The same for MSI-X.
        msix: ?u8 = null,
        /// Where the PCI Express capability of one that can be reset is.
        express: ?u8 = null,
        /// How often it was, and for how many more reads it does not answer.
        resets: usize = 0,
        away: usize = 0,
        /// For how many it says so.
        busy: usize = 0,

        fn set(d: *Device, comptime T: type, r: u12, v: T) void {
            std.mem.writeInt(T, d.regs[r..][0..@sizeOf(T)], v, .little);
        }
        fn get(d: *const Device, comptime T: type, r: u12) T {
            return std.mem.readInt(T, d.regs[r..][0..@sizeOf(T)], .little);
        }
    };

    fn find(m: *Machine, a: Address) ?*Device {
        for (m.devices) |*d| if (std.meta.eql(d.at, a)) return d;
        return null;
    }

    pub fn read(m: *Machine, comptime T: type, a: Address, r: u12) Error!T {
        m.reads += 1;
        if (m.broken_bus == a.bus) return error.Broken;
        const d = m.find(a) orelse return std.math.maxInt(T);
        if (d.away != 0) {
            d.away -= 1;
            return std.math.maxInt(T);
        }
        if (d.express) |at| if (r == at + 0xa and d.busy != 0) {
            d.busy -= 1;
            return 0x20;
        };
        return d.get(T, r);
    }

    pub fn write(m: *Machine, comptime T: type, a: Address, r: u12, v: T) Error!void {
        const d = m.find(a) orelse return;
        if (T == u16 and r == 4) return d.set(u16, r, v);
        if (d.express) |at| {
            // Decoding, or a bus master: too early, or too late.
            if (d.get(u16, 4) & 4 != 0) m.bad_writes += 1;
            if (r == at + 8 and T == u16 and v & 1 << 15 != 0) {
                d.resets += 1;
                for ([_]u12{ 4, 0xc, at + 8, at + 0x10, at + 0x28 }) |x| d.set(u16, x, 0);
                for (0x10..0x28) |x| d.regs[x] = 0;
                d.set(u32, 0x30, 0);
                d.regs[0x3c] = 0;
                d.away = 3;
                return;
            }
            if (T == u16 and (r == 0xc or r == at + 8 or r == at + 0x10 or r == at + 0x28)) return d.set(u16, r, v);
            if (T == u8 and r == 0x3c or T == u32 and r == 0x30) return d.set(T, r, v);
        }
        if (m.stopping and d.get(u16, 4) & 4 != 0) m.bad_writes += 1;
        if (d.msi) |at| if (at + 2 <= r and r + @sizeOf(T) <= @as(u12, at) + 0x14) {
            const control = d.get(u16, at + 2);
            if (r == at + 2 and T == u16) return d.set(u16, r, (control & ~@as(u16, 0x71)) | (v & 0x71));
            // The rest only while it is off.
            if (r != at + 2 and control & 1 == 0) return d.set(T, r, v);
        };
        if (d.msix) |at| if (r == at + 2 and T == u16)
            return d.set(u16, r, (d.get(u16, r) & 0x3fff) | (v & 0xc000));
        const bars: u12 = if (d.regs[0xe] & 0x7f == 1) 2 else 6;
        if (T != u32 or r < 0x10 or 0x10 + 4 * bars <= r or d.get(u16, 4) & 3 != 0) {
            m.bad_writes += 1;
            return;
        }
        const i = (r - 0x10) / 4;
        d.set(u32, r, (d.get(u32, r) & ~d.masks[i]) | (v & d.masks[i]));
    }
};
const Bus = pci.Bus(Machine);

fn device(bus: u8, dev: u5, func: u3, id: u32, header: u8) Machine.Device {
    var d: Machine.Device = .{ .at = .{ .bus = bus, .dev = dev, .func = func } };
    d.set(u32, 0, id);
    d.set(u32, 8, 0x020000_01);
    d.regs[0xe] = header;
    return d;
}

fn bridge(bus: u8, dev: u5, func: u3, secondary: u8, subordinate: u8, header: u8) Machine.Device {
    var d = device(bus, dev, func, 0x5678_1234, header);
    d.set(u32, 8, 0x060400_00);
    d.regs[0x19] = secondary;
    d.regs[0x1a] = subordinate;
    return d;
}

/// A PCI Express capability of this device/port type.
fn express(d: Machine.Device, kind: u16) Machine.Device {
    var x = d;
    x.set(u16, 6, 0x10);
    x.regs[0x34] = 0x40;
    x.set(u16, 0x40, 0x10);
    x.set(u16, 0x42, kind << 4 | 2);
    return x;
}

fn expectWalk(m: *Machine, want: []const [3]u8) !void {
    var w: Bus.Walk = .init(m);
    for (want) |a| {
        const f = (try w.next()) orelse return error.Ended;
        try testing.expectEqual(Address{ .bus = a[0], .dev = @intCast(a[1]), .func = @intCast(a[2]) }, f.address);
    }
    try testing.expectEqual(@as(?pci.Function, null), try w.next());
    try testing.expectEqual(@as(?pci.Function, null), try w.next());
}

test "pci: the walk" {
    var devices = [_]Machine.Device{
        device(0, 0, 0, 0x1111_1234, 0),
        // Not there: function 0 does not say there are others.
        device(0, 0, 1, 0x1111_1234, 0),
        // Three functions with gaps, the last at the end; the bit counts
        // only in function 0.
        device(0, 31, 0, 0x2222_1234, 0x80),
        device(0, 31, 2, 0x2223_1234, 0),
        device(0, 31, 7, 0x2224_1234, 0),
        // No function 0: no device.
        device(0, 4, 1, 0x1111_1234, 0x80),
        // A bridge with a bridge behind it, and one after it.
        bridge(0, 1, 0, 5, 9, 1),
        bridge(5, 31, 0, 7, 7, 1),
        device(7, 3, 0, 0x3333_1234, 0),
        bridge(0, 2, 0, 0xff, 0xff, 1),
        device(255, 31, 0, 0x4444_1234, 0),
        // Behind no bridge.
        device(6, 0, 0, 0x5555_1234, 0),
    };
    var m: Machine = .{ .devices = &devices };
    try expectWalk(&m, &.{ .{ 0, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 2, 0 }, .{ 0, 31, 0 }, .{ 0, 31, 2 }, .{ 0, 31, 7 }, .{ 5, 31, 0 }, .{ 7, 3, 0 }, .{ 255, 31, 0 } });
    try testing.expectEqual(@as(usize, 0), m.bad_writes);
    var w: Bus.Walk = .init(&m);
    const f = (try w.next()).?;
    try testing.expectEqual(pci.Function{ .address = .{ .bus = 0, .dev = 0, .func = 0 }, .requester = .{ .bus = 0, .dev = 0, .func = 0 }, .vendor = 0x1234, .device = 0x1111, .revision = 1, .class = 0x020000, .header_type = 0, .bridge = null }, f);
    try testing.expectEqual(pci.Function.Bridge{ .secondary = 5, .subordinate = 9, .followed = true }, (try w.next()).?.bridge.?);

    // A bus that cannot be read is an error once; the others go on.
    m.broken_bus = 5;
    w = .init(&m);
    var n: usize = 0;
    var errors: usize = 0;
    while (true) {
        const f2 = w.next() catch |e| {
            try testing.expectEqual(error.Broken, e);
            errors += 1;
            continue;
        };
        _ = f2 orelse break;
        n += 1;
    }
    try testing.expectEqual([2]usize{ 7, 1 }, [2]usize{ n, errors });
    // Nor does bus 0 bring it to a stop.
    m.broken_bus = 0;
    w = .init(&m);
    try testing.expectError(error.Broken, w.next());
    try testing.expectEqual(@as(?pci.Function, null), try w.next());
}

test "pci: bridges that lead nowhere or in a circle" {
    var devices = [_]Machine.Device{
        bridge(0, 1, 0, 3, 5, 1),
        // As the firmware leaves one it did not set up.
        bridge(0, 2, 0, 0, 0, 1),
        // The same bus again.
        bridge(0, 3, 0, 3, 5, 1),
        bridge(0, 4, 0, 9, 8, 1),
        // Back to itself, to its parent, and out of its parent's range.
        bridge(3, 0, 0, 3, 3, 1),
        bridge(3, 1, 0, 0, 5, 1),
        bridge(3, 2, 0, 4, 6, 1),
        bridge(3, 3, 0, 6, 6, 1),
        bridge(3, 4, 0, 5, 5, 1),
        bridge(3, 5, 0, 2, 5, 1),
        // A CardBus bridge is not followed.
        bridge(5, 0, 0, 6, 6, 2),
        device(2, 0, 0, 0x1111_1234, 0),
        device(4, 0, 0, 0x1111_1234, 0),
        device(6, 0, 0, 0x1111_1234, 0),
        device(9, 0, 0, 0x1111_1234, 0),
    };
    var m: Machine = .{ .devices = &devices };
    try expectWalk(&m, &.{ .{ 0, 1, 0 }, .{ 0, 2, 0 }, .{ 0, 3, 0 }, .{ 0, 4, 0 }, .{ 3, 0, 0 }, .{ 3, 1, 0 }, .{ 3, 2, 0 }, .{ 3, 3, 0 }, .{ 3, 4, 0 }, .{ 3, 5, 0 }, .{ 5, 0, 0 } });
    var w: Bus.Walk = .init(&m);
    var followed: usize = 0;
    while (try w.next()) |f| {
        if (f.bridge) |b| followed += @intFromBool(b.followed);
    }
    try testing.expectEqual(@as(usize, 2), followed);
}

test "pci: one device on a link" {
    // Behind a root port and a downstream port the device answers as every
    // one; behind an upstream port (a switch's bus) and a PCI bridge they
    // are different ones.
    for ([_]u16{ 4, 6, 5, 7 }, [_]bool{ true, true, false, false }) |kind, link| {
        var devices = [_]Machine.Device{
            express(bridge(0, 1, 0, 1, 1, 1), kind),
            device(1, 0, 0, 0x1111_1234, 0x80),
            device(1, 0, 3, 0x1111_1234, 0),
            device(1, 1, 0, 0x1111_1234, 0),
        };
        var m: Machine = .{ .devices = &devices };
        const want = [_][3]u8{ .{ 0, 1, 0 }, .{ 1, 0, 0 }, .{ 1, 0, 3 }, .{ 1, 1, 0 } };
        try expectWalk(&m, want[0..if (link) 3 else 4]);
    }
}

test "pci: who DMA seems to come from" {
    var devices = [_]Machine.Device{
        device(0, 0, 0, 0x1111_1234, 0),
        // A root port, a PCI bridge behind it, and one more behind that.
        express(bridge(0, 1, 0, 1, 3, 1), 4),
        express(bridge(1, 0, 0, 2, 3, 1), 7),
        device(2, 0, 0, 0x1111_1234, 0),
        device(2, 3, 1, 0x1111_1234, 0),
        bridge(2, 4, 0, 3, 3, 1),
        device(3, 5, 0, 0x1111_1234, 0),
        // A switch.
        express(bridge(0, 2, 0, 4, 6, 1), 4),
        express(bridge(4, 0, 0, 5, 6, 1), 5),
        express(bridge(5, 1, 0, 6, 6, 1), 6),
        device(6, 0, 0, 0x1111_1234, 0),
        // A conventional bridge, with one back to PCI Express behind it.
        bridge(0, 3, 0, 7, 9, 1),
        device(7, 1, 0, 0x1111_1234, 0),
        express(bridge(7, 2, 0, 8, 9, 1), 8),
        express(bridge(8, 0, 0, 9, 9, 1), 5),
        // One from PCI on a root bus.
        express(bridge(0, 4, 0, 10, 10, 1), 8),
        device(10, 0, 0, 0x1111_1234, 0),
    };
    // Function 0 of 2:3 has to be there.
    devices[3].at = .{ .bus = 2, .dev = 3, .func = 0 };
    devices[3].regs[0xe] = 0x80;
    var m: Machine = .{ .devices = &devices };
    var w: Bus.Walk = .init(&m);
    const want = [_][6]u8{
        .{ 0, 0, 0, 0, 0, 0 }, .{ 0, 1, 0, 0, 1, 0 },  .{ 0, 2, 0, 0, 2, 0 }, .{ 0, 3, 0, 0, 3, 0 }, .{ 0, 4, 0, 0, 4, 0 },
        .{ 1, 0, 0, 1, 0, 0 }, .{ 2, 3, 0, 2, 0, 0 },  .{ 2, 3, 1, 2, 0, 0 }, .{ 2, 4, 0, 2, 0, 0 }, .{ 3, 5, 0, 2, 0, 0 },
        .{ 4, 0, 0, 4, 0, 0 }, .{ 5, 1, 0, 5, 1, 0 },  .{ 6, 0, 0, 6, 0, 0 }, .{ 7, 1, 0, 0, 3, 0 }, .{ 7, 2, 0, 0, 3, 0 },
        .{ 8, 0, 0, 0, 3, 0 }, .{ 10, 0, 0, 0, 4, 0 },
    };
    for (want) |a| {
        const f = (try w.next()) orelse return error.Ended;
        try testing.expectEqual(Address{ .bus = a[0], .dev = @intCast(a[1]), .func = @intCast(a[2]) }, f.address);
        try testing.expectEqual(Address{ .bus = a[3], .dev = @intCast(a[4]), .func = @intCast(a[5]) }, f.requester);
    }
    try testing.expectEqual(@as(?pci.Function, null), try w.next());
}

test "pci: BARs and their sizes" {
    var d = device(0, 1, 0, 0x1111_1234, 0);
    d.set(u16, 4, 0x0507);
    d.set(u16, 6, 0xffff); // bits a write of 1 clears
    d.masks = .{ 0xffff_f000, 0, 0xffff_0000, 0xffff_ffff, 0xffff_ffe0, 0 };
    d.set(u32, 0x10, 0xfebf_1000);
    d.set(u32, 0x18, 0x8000_000c);
    d.set(u32, 0x1c, 0x0000_0012);
    d.set(u32, 0x20, 0x0000_c041);
    var devices = [_]Machine.Device{ d, d, d };
    const x = &devices[1];
    x.at.dev = 2;
    // Ports with 16 bits, 4 GiB at 64 bits, and nothing assigned.
    x.masks = .{ 0x0000_ff00, 0, 0, 0xffff_ffff, 0, 0 };
    @memset(x.regs[0x10..0x28], 0);
    x.regs[0x10] = 1;
    x.regs[0x18] = 4;
    x.regs[0x1c] = 1;
    // A bridge has two.
    const y = &devices[2];
    y.at.dev = 3;
    y.regs[0xe] = 1;
    y.masks[1] = 0xffff_0000;
    y.set(u32, 0x14, 0xe000_0000);
    var m: Machine = .{ .devices = &devices };
    const before = devices;
    var out: [6]pci.Bar = undefined;
    var w: Bus.Walk = .init(&m);
    const f = (try w.next()).?;
    const Bar = pci.Bar;
    try testing.expectEqualSlices(Bar, &.{
        .{ .index = 0, .kind = .mem32, .address = 0xfebf_1000, .size = 0x1000 },
        .{ .index = 2, .kind = .mem64, .prefetchable = true, .address = 0x12_8000_0000, .size = 0x1_0000 },
        .{ .index = 4, .kind = .io, .address = 0xc040, .size = 0x20 },
    }, try Bus.bars(&m, f, &out));
    const g = (try w.next()).?;
    try testing.expectEqualSlices(Bar, &.{
        .{ .index = 0, .kind = .io, .address = 0, .size = 0x100 },
        .{ .index = 2, .kind = .mem64, .address = 0x1_0000_0000, .size = 0x1_0000_0000 },
    }, try Bus.bars(&m, g, &out));
    const h = (try w.next()).?;
    try testing.expectEqualSlices(Bar, &.{
        .{ .index = 0, .kind = .mem32, .address = 0xfebf_1000, .size = 0x1000 },
        .{ .index = 1, .kind = .mem32, .address = 0xe000_0000, .size = 0x1_0000 },
    }, try Bus.bars(&m, h, &out));
    // Everything as before, and nothing written but BARs with decoding off.
    try testing.expectEqual(@as(usize, 0), m.bad_writes);
    for (before, devices) |b, a| try testing.expectEqualSlices(u8, &b.regs, &a.regs);

    // A host bridge or an interrupt controller is left alone.
    for ([_]u32{ 0x060000_00, 0x080020_00 }) |class| {
        var k = f;
        k.class = @intCast(class >> 8);
        try testing.expectEqual(@as(usize, 0), (try Bus.bars(&m, k, &out)).len);
    }

    // Refused, and put back all the same: a hole in the mask, a reserved
    // type, a 64-bit BAR at the end.
    for ([_]struct { i: usize, value: u32, mask: u32 }{
        .{ .i = 0, .value = 0, .mask = 0xffef_f000 },
        .{ .i = 0, .value = 6, .mask = 0xffff_f000 },
        .{ .i = 5, .value = 4, .mask = 0xffff_f000 },
        .{ .i = 0, .value = 4, .mask = 0 },
    }) |c| {
        devices[0].masks = @splat(0);
        @memset(devices[0].regs[0x10..0x28], 0);
        devices[0].masks[c.i] = c.mask;
        devices[0].set(u32, @intCast(0x10 + 4 * c.i), c.value);
        const was = devices[0];
        try testing.expectError(error.BadBar, Bus.bars(&m, f, &out));
        try testing.expectEqualSlices(u8, &was.regs, &devices[0].regs);
    }
    try testing.expectEqual(@as(usize, 0), m.bad_writes);
}

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    @setEvalBranchQuota(20000);
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

// Registers of QEMU's pcie-root-port, virtio-net-pci and ich9-ahci, dumped
// with its monitor. What to expect of them is lspci's reading (lspci -F).
const root_port = hex(
    "361b0c000301100000000406000081000010b1fe0000000000010200c0c00000" ++
        "60fe90fe41fd51fd00000000000000000000000054000000000000000b010200" ++
        "0d000000361b0000114000000000000000080000104842012080000000000000" ++
        "04063000000011007b000a00c003000000000000000000002000300000000000" ++
        "1e00000004000000000000000000000000000000000000000000000000000000" ++
        "0000000000000000000000000000000000000000000000000000000000000000" ++
        "0000000000000000000000000000000000000000000000000000000000000000" ++
        "0000000000000000000000000000000000000000000000000000000000000000",
);
const root_port_extended = hex(
    "010082140000000000004002302046000000000000e00000a002000000000000" ++
        "0000000000000000000000000000000000000000000000000000000000000000" ++
        "00000000000000000d0001005f00000000000000000000000000000000000000",
);
const virtio_net = hex(
    "f41a411003011000010000020000000000000000000044fe0000000000000000" ++
        "0c0020fd0000000000000000f41a0011000040fedc000000000000000b010000" ++
        "1000020020800010000000001104000000001100000000000000000000000000" ++
        "0000000000003000000000000000000000000000000000000000000001400300" ++
        "00000000097c1001040000000000000000100000098410030400000000100000" ++
        "001000000994100404000000002000000010000009a414020400000000300000" ++
        "001000000400000009b414050000000000000000000000000000000011c80300" ++
        "0100000001080000000000000000000000000000000000000000000000000000",
);
const ahci = hex(
    "8680222907011000020106010000800000000000000000000000000000000000" ++
        "41d000000030b1fe00000000f41a00110000000080000000000000000a010000" ++
        "0000000000000000000000000000000000000000000000000000000000000000" ++
        "0000000000000000000000000000000000000000000000000000000000000000" ++
        "05a8800000000000000000000000000040000000000000000000000000000000" ++
        "0000000000000000120010004800000000000000000000000000000000000000" ++
        "0000000000000000000000000000000000000000000000000000000000000000" ++
        "0000000000000000000000000000000000000000000000000000000000000000",
);

fn expectCaps(m: *Machine, f: pci.Function, want: []const [2]u8) !void {
    var it = try Bus.capabilities(m, f);
    for (want) |c| try testing.expectEqual(@as(?Bus.Capabilities.Entry, .{ .at = c[0], .id = c[1] }), try it.next());
    try testing.expectEqual(@as(?Bus.Capabilities.Entry, null), try it.next());
}

test "pci: QEMU's devices" {
    var devices = [_]Machine.Device{
        .{ .at = .{ .bus = 0, .dev = 2, .func = 0 } },
        .{ .at = .{ .bus = 1, .dev = 0, .func = 0 } },
        .{ .at = .{ .bus = 0, .dev = 31, .func = 2 } },
        device(0, 31, 0, 0x2918_8086, 0x80),
    };
    devices[0].regs[0..256].* = root_port;
    devices[0].regs[256..][0..root_port_extended.len].* = root_port_extended;
    devices[1].regs[0..256].* = virtio_net;
    devices[2].regs[0..256].* = ahci;
    var m: Machine = .{ .devices = &devices };
    var w: Bus.Walk = .init(&m);
    const rp = (try w.next()).?;
    try testing.expectEqual(@as(u24, 0x060400), rp.class);
    try testing.expectEqual(pci.Function.Bridge{ .secondary = 1, .subordinate = 2, .followed = true }, rp.bridge.?);
    try expectCaps(&m, rp, &.{ .{ 0x54, 0x10 }, .{ 0x48, 0x11 }, .{ 0x40, 0x0d } });
    var ext = Bus.extendedCapabilities(&m, rp);
    const Ext = Bus.ExtendedCapabilities.Entry;
    try testing.expectEqual(@as(?Ext, .{ .at = 0x100, .id = 1, .version = 2 }), try ext.next());
    try testing.expectEqual(@as(?Ext, .{ .at = 0x148, .id = 0xd, .version = 1 }), try ext.next());
    try testing.expectEqual(@as(?Ext, null), try ext.next());

    _ = try w.next();
    const sata = (try w.next()).?;
    try testing.expectEqual([2]u16{ 0x8086, 0x2922 }, [2]u16{ sata.vendor, sata.device });
    try expectCaps(&m, sata, &.{ .{ 0x80, 0x05 }, .{ 0xa8, 0x12 } });
    // lspci: MSI: Enable- Count=1/1 Maskable- 64bit+
    try testing.expectEqual(pci.Msi{ .at = 0x80, .wide = true, .maskable = false }, (try Bus.msi(&m, sata)).?);

    const net = (try w.next()).?;
    try testing.expectEqual([2]u16{ 0x1af4, 0x1041 }, [2]u16{ net.vendor, net.device });
    try expectCaps(&m, net, &.{ .{ 0xdc, 0x11 }, .{ 0xc8, 9 }, .{ 0xb4, 9 }, .{ 0xa4, 9 }, .{ 0x94, 9 }, .{ 0x84, 9 }, .{ 0x7c, 1 }, .{ 0x40, 0x10 } });
    try testing.expectEqual(@as(?u8, 0xdc), try Bus.findCapability(&m, net, pci.cap.msix));
    try testing.expectEqual(@as(?u8, null), try Bus.findCapability(&m, net, pci.cap.msi));
    try testing.expectEqual(@as(?pci.Msi, null), try Bus.msi(&m, net));
    var none = Bus.extendedCapabilities(&m, net);
    try testing.expectEqual(@as(?Ext, null), try none.next());
}

test "pci: the size of a resizable BAR" {
    var devices = [_]Machine.Device{device(0, 0, 0, 0x743f_1002, 0)};
    var m: Machine = .{ .devices = &devices };
    var w: Bus.Walk = .init(&m);
    const f = (try w.next()).?;
    const d = &devices[0];
    try testing.expectEqual(@as(?u64, null), try Bus.resizableSize(&m, f, 0));
    // Another capability, then two BARs: 2, of 2 MiB, and 0, of 4 GiB.
    d.set(u32, 0x100, 0x2001_0001);
    d.set(u32, 0x200, 0x0001_0015);
    d.set(u32, 0x208, 2 << 5 | 1 << 8 | 2);
    d.set(u32, 0x210, 7 << 5 | 12 << 8 | 0);
    try testing.expectEqual(@as(?u64, 4 << 30), try Bus.resizableSize(&m, f, 0));
    try testing.expectEqual(@as(?u64, 2 << 20), try Bus.resizableSize(&m, f, 2));
    try testing.expectEqual(@as(?u64, null), try Bus.resizableSize(&m, f, 1));
    d.set(u32, 0x210, 43 << 8);
    try testing.expectEqual(@as(?u64, 1 << 63), try Bus.resizableSize(&m, f, 0));
    d.set(u32, 0x210, 44 << 8);
    try testing.expectError(error.BadBar, Bus.resizableSize(&m, f, 0));
    for ([_]u32{ 0, 7 }) |n| {
        d.set(u32, 0x208, n << 5);
        try testing.expectError(error.BadBar, Bus.resizableSize(&m, f, 0));
    }
    // One that would go past the end of the registers.
    d.set(u32, 0x100, 0xff41_0001);
    d.set(u32, 0xff4, 0x0001_0015);
    d.set(u32, 0xffc, 1 << 5 | 8 << 8);
    try testing.expectEqual(@as(?u64, 256 << 20), try Bus.resizableSize(&m, f, 0));
    d.set(u32, 0xffc, 2 << 5 | 8 << 8 | 1);
    try testing.expectError(error.BadBar, Bus.resizableSize(&m, f, 0));
    d.set(u32, 0x100, 0xffc1_0001);
    d.set(u32, 0xffc, 0x0001_0015);
    try testing.expectError(error.BadBar, Bus.resizableSize(&m, f, 0));
    try testing.expectEqual(@as(usize, 0), m.bad_writes);
    try testing.expectEqual(@as(u32, 0x743f_1002), d.get(u32, 0));
}

test "pci: the command register, and BARs with pages of their own" {
    var devices = [_]Machine.Device{device(0, 0, 0, 0x1111_1234, 0)};
    devices[0].set(u32, 4, 0xffff_0405);
    const before = devices[0];
    var m: Machine = .{ .devices = &devices };
    var w: Bus.Walk = .init(&m);
    const f = (try w.next()).?;
    try testing.expectEqual(@as(u16, 0x0403), try Bus.setCommand(&m, f, pci.command.memory, pci.command.bus_master));
    try testing.expectEqual(@as(u32, 0xffff_0403), devices[0].get(u32, 4));
    try testing.expectEqualSlices(u8, before.regs[8..], devices[0].regs[8..]);
    try testing.expectEqual(@as(usize, 0), m.bad_writes);

    const good: pci.Bar = .{ .index = 0, .kind = .mem32, .address = 0xfebf_1000, .size = 0x1000 };
    try testing.expect(good.hasOwnPages());
    var b = good;
    b.kind = .io;
    try testing.expect(!b.hasOwnPages());
    b = good;
    b.address = 0;
    try testing.expect(!b.hasOwnPages());
    b = good;
    b.size = 0x800;
    try testing.expect(!b.hasOwnPages());
    b.size = 0x2000;
    try testing.expect(!b.hasOwnPages());
}

test "pci: a function for someone else as a bus master" {
    var devices = [_]Machine.Device{device(0, 0, 0, 0x1111_1234, 0)};
    devices[0].set(u32, 4, 0xffff_0401);
    var m: Machine = .{ .devices = &devices };
    var w: Bus.Walk = .init(&m);
    const f = (try w.next()).?;
    try testing.expectEqual(@as(u16, 0x0407), try Bus.allowAllMemory(&m, f));
    try testing.expectEqual(@as(u32, 0xffff_0407), devices[0].get(u32, 4));
}

test "pci: registers without the MSI-X table" {
    const bar: pci.Bar = .{ .index = 2, .kind = .mem64, .address = 0xfd20_0000, .size = 0x8000 };
    // 65 entries, 0x410 bytes, over a page's end; 16 bytes of pending bits
    // that begin a page, and in another case end one.
    const m: pci.Msix = .{ .at = 0xb0, .entries = 65, .table = .{ .bar = 2, .offset = 0x2c00 }, .pending = .{ .bar = 2, .offset = 0x5000 } };
    var ends = m;
    ends.pending.offset = 0x5ff0;
    // The table ends where a page does.
    var fills = m;
    fills.table.offset = 0x2bf0;
    var elsewhere = m;
    elsewhere.table.bar = 1;
    elsewhere.pending.bar = 3;
    var ports = bar;
    ports.kind = .io;
    const Case = struct { b: pci.Bar = bar, offset: u64, len: u64, msix: ?pci.Msix = m, want: pci.GrantError!u64 };
    for ([_]Case{
        .{ .offset = 0, .len = 0x2000, .want = 0xfd20_0000 },
        .{ .offset = 0, .len = 0x3000, .want = error.HoldsMsixTable },
        .{ .offset = 0x1000, .len = 0x1000, .want = 0xfd20_1000 },
        .{ .offset = 0x2000, .len = 0x1000, .want = error.HoldsMsixTable },
        // The last 16 bytes of the table.
        .{ .offset = 0x3000, .len = 0x1000, .want = error.HoldsMsixTable },
        .{ .offset = 0x3000, .len = 0x1000, .msix = fills, .want = 0xfd20_3000 },
        .{ .offset = 0x4000, .len = 0x1000, .want = 0xfd20_4000 },
        .{ .offset = 0x5000, .len = 0x1000, .want = error.HoldsMsixTable },
        .{ .offset = 0x5000, .len = 0x1000, .msix = ends, .want = error.HoldsMsixTable },
        .{ .offset = 0x6000, .len = 0x2000, .want = 0xfd20_6000 },
        .{ .offset = 0x6000, .len = 0x2000, .msix = ends, .want = 0xfd20_6000 },
        // Around it.
        .{ .offset = 0, .len = 0x8000, .want = error.HoldsMsixTable },
        .{ .offset = 0, .len = 0x8000, .msix = null, .want = 0xfd20_0000 },
        .{ .offset = 0, .len = 0x8000, .msix = elsewhere, .want = 0xfd20_0000 },
        .{ .offset = 0, .len = 0, .want = error.NotWholePages },
        .{ .offset = 0, .len = 0x1800, .want = error.NotWholePages },
        .{ .offset = 0x800, .len = 0x1000, .want = error.NotWholePages },
        .{ .offset = 0x7000, .len = 0x2000, .want = error.OutsideBar },
        .{ .offset = 0x8000, .len = 0x1000, .want = error.OutsideBar },
        .{ .offset = 0xffff_ffff_ffff_f000, .len = 0x1000, .want = error.OutsideBar },
        .{ .offset = 0x1000, .len = 0xffff_ffff_ffff_f000, .want = error.OutsideBar },
        .{ .b = ports, .offset = 0, .len = 0x1000, .want = error.NoOwnPages },
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        try testing.expectEqual(c.want, c.b.grant(c.offset, c.len, c.msix));
    }
}

test "pci: MSI" {
    const message: pci.Message = .{ .address = 0xfee0_3000, .data = 0x4031 };
    // Control: 1, 64-bit and maskable; four messages wanted, two in use, on.
    for ([_]struct { control: u16, want: []const u8 }{
        .{ .control = 0x0015, .want = &hex("0030e0fe" ++ "3140ffff" ++ "ffffffff" ++ "ffffffff" ++ "ffffffff") },
        .{ .control = 0x0095, .want = &hex("0030e0fe" ++ "00000000" ++ "3140ffff" ++ "ffffffff" ++ "ffffffff") },
        .{ .control = 0x0115, .want = &hex("0030e0fe" ++ "3140ffff" ++ "feffffff" ++ "ffffffff" ++ "ffffffff") },
        .{ .control = 0x0195, .want = &hex("0030e0fe" ++ "00000000" ++ "3140ffff" ++ "feffffff" ++ "ffffffff") },
    }) |c| {
        var devices = [_]Machine.Device{device(0, 0, 0, 0x1111_1234, 0)};
        const d = &devices[0];
        d.set(u16, 6, 0x10);
        d.regs[0x34] = 0x50;
        @memset(d.regs[0x50..0x68], 0xff);
        d.set(u16, 0x50, 0x0005);
        d.set(u16, 0x52, c.control);
        d.msi = 0x50;
        const before = devices[0];
        var m: Machine = .{ .devices = &devices };
        var w: Bus.Walk = .init(&m);
        const f = (try w.next()).?;
        const msi = (try Bus.msi(&m, f)).?;
        try testing.expectEqual(pci.Msi{ .at = 0x50, .wide = c.control & 0x80 != 0, .maskable = c.control & 0x100 != 0, .messages = 4 }, msi);

        if (!msi.wide) {
            try testing.expectError(error.AddressTooHigh, Bus.enableMsi(&m, f, msi, .{ .address = 0x1_fee0_0000, .data = 1 }));
            try testing.expectEqualSlices(u8, &before.regs, &d.regs);
        }
        try Bus.enableMsi(&m, f, msi, message);
        var want = before;
        want.regs[0x54..0x68].* = c.want[0..0x14].*;
        want.set(u16, 0x52, (c.control & ~@as(u16, 0x70)) | 1);
        try testing.expectEqualSlices(u8, &want.regs, &d.regs);
        // Again while it is on, with another message.
        try Bus.enableMsi(&m, f, msi, .{ .address = 0xfee0_0000, .data = 0x30 });
        try testing.expectEqual(@as(u32, 0xfee0_0000), d.get(u32, 0x54));
        try testing.expectEqual(@as(u16, 0x30), d.get(u16, if (msi.wide) 0x5c else 0x58));
        try testing.expectEqual(@as(u16, 1), d.get(u16, 0x52) & 1);
        try Bus.disableMsi(&m, f, msi);
        try testing.expectEqual(c.control & ~@as(u16, 0x71), d.get(u16, 0x52));
        if (msi.wide) {
            try Bus.enableMsi(&m, f, msi, .{ .address = 0x12_fee0_0000, .data = 1 });
            try testing.expectEqual(@as(u32, 0x12), d.get(u32, 0x58));
        }
        try testing.expectEqual(@as(usize, 0), m.bad_writes);
    }

    // The last places where each form fits.
    for ([_]struct { control: u16, last: u8 }{
        .{ .control = 0, .last = 0xf4 },
        .{ .control = 0x80, .last = 0xf0 },
        .{ .control = 0x100, .last = 0xec },
        .{ .control = 0x180, .last = 0xe8 },
    }) |c| {
        for ([_]u8{ c.last, c.last + 4 }) |at| {
            var devices = [_]Machine.Device{device(0, 0, 0, 0x1111_1234, 0)};
            devices[0].set(u16, 6, 0x10);
            devices[0].regs[0x34] = at;
            devices[0].set(u16, at, 5);
            devices[0].set(u16, at + 2, c.control);
            var m: Machine = .{ .devices = &devices };
            var w: Bus.Walk = .init(&m);
            const f = (try w.next()).?;
            if (at == c.last) {
                try testing.expectEqual(at, (try Bus.msi(&m, f)).?.at);
            } else try testing.expectError(error.BadMsi, Bus.msi(&m, f));
        }
    }
}

test "pci: MSI-X" {
    var devices = [_]Machine.Device{.{ .at = .{ .bus = 0, .dev = 0, .func = 0 } }};
    const d = &devices[0];
    d.regs[0..256].* = virtio_net;
    var m: Machine = .{ .devices = &devices };
    var w: Bus.Walk = .init(&m);
    const f = (try w.next()).?;
    // lspci: MSI-X: Enable+ Count=4 Masked-, table BAR=1 offset 00000000,
    // PBA BAR=1 offset 00000800.
    const bar1: pci.Bar = .{ .index = 1, .kind = .mem32, .address = 0xfe44_0000, .size = 0x1000 };
    const bar4: pci.Bar = .{ .index = 4, .kind = .mem64, .address = 0xfd20_0000, .size = 0x4000 };
    const msix = (try Bus.msix(&m, f, &.{ bar1, bar4 })).?;
    try testing.expectEqual(pci.Msix{ .at = 0xdc, .entries = 4, .table = .{ .bar = 1, .offset = 0 }, .pending = .{ .bar = 1, .offset = 0x800 } }, msix);

    // Only the two bits change.
    d.msix = 0xdc;
    d.set(u16, 0xde, 0x3803);
    const before = devices[0];
    for ([_]pci.Msix.State{ .masked, .on, .off }, [_]u16{ 0xf803, 0xb803, 0x3803 }) |state, control| {
        try Bus.setMsix(&m, f, msix, state);
        try testing.expectEqual(control, d.get(u16, 0xde));
    }
    try testing.expectEqualSlices(u8, &before.regs, &d.regs);
    try testing.expectEqual(@as(usize, 0), m.bad_writes);

    // What the tables may be. 65 entries: 0x410 bytes and 16.
    d.set(u16, 0xde, 64);
    const Case = struct { table: u32, pending: u32, bars: []const pci.Bar, ok: bool };
    var small = bar1;
    small.size = 0x800;
    var none = bar1;
    none.address = 0;
    var ports = bar1;
    ports.kind = .io;
    for ([_]Case{
        .{ .table = 0xbf9, .pending = 1, .bars = &.{ bar4, bar1 }, .ok = false },
        .{ .table = 0xbf1, .pending = 1, .bars = &.{ bar4, bar1 }, .ok = true },
        .{ .table = 0x3bfc, .pending = 0xff1, .bars = &.{ bar4, bar1 }, .ok = false },
        .{ .table = 0x3bf4, .pending = 0xff1, .bars = &.{ bar4, bar1 }, .ok = true },
        .{ .table = 1, .pending = 0xff9, .bars = &.{bar1}, .ok = false },
        .{ .table = 0xffff_fff9, .pending = 1, .bars = &.{bar1}, .ok = false },
        .{ .table = 1, .pending = 0xffff_fff9, .bars = &.{bar1}, .ok = false },
        .{ .table = 1, .pending = 0x7f1, .bars = &.{small}, .ok = true },
        .{ .table = 1, .pending = 0x801, .bars = &.{small}, .ok = false },
        .{ .table = 2, .pending = 1, .bars = &.{ bar1, bar4 }, .ok = false },
        .{ .table = 1, .pending = 7, .bars = &.{ bar1, bar4 }, .ok = false },
        .{ .table = 1, .pending = 0x801, .bars = &.{none}, .ok = false },
        .{ .table = 1, .pending = 0x801, .bars = &.{ports}, .ok = false },
        .{ .table = 1, .pending = 0x801, .bars = &.{}, .ok = false },
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        d.set(u32, 0xe0, c.table);
        d.set(u32, 0xe4, c.pending);
        if (c.ok) {
            const x = (try Bus.msix(&m, f, c.bars)).?;
            try testing.expectEqual(@as(u16, 65), x.entries);
            try testing.expectEqual(pci.Msix.Place{ .bar = @intCast(c.table & 7), .offset = c.table & ~@as(u32, 7) }, x.table);
            try testing.expectEqual(pci.Msix.Place{ .bar = @intCast(c.pending & 7), .offset = c.pending & ~@as(u32, 7) }, x.pending);
        } else try testing.expectError(error.BadMsix, Bus.msix(&m, f, c.bars));
    }

    // The capability's last place, and one behind it.
    d.regs[0x34] = 0xf4;
    @memset(d.regs[0xf4..0x100], 0);
    d.set(u16, 0xf4, 0x11);
    d.set(u32, 0xf8, 1);
    d.set(u32, 0xfc, 0x801);
    try testing.expectEqual(@as(u16, 1), (try Bus.msix(&m, f, &.{bar1})).?.entries);
    d.regs[0x34] = 0xf8;
    d.set(u16, 0xf8, 0x11);
    // What is behind it would do.
    d.set(u32, 0x100, 0x801);
    try testing.expectError(error.BadMsix, Bus.msix(&m, f, &.{bar1}));
    d.regs[0x34] = 0;
    try testing.expectEqual(@as(?pci.Msix, null), try Bus.msix(&m, f, &.{bar1}));
}

test "pci: a function that is stopped" {
    var devices = [_]Machine.Device{device(0, 0, 0, 0x1111_1234, 0)};
    const d = &devices[0];
    d.set(u16, 4, 0x0107);
    d.set(u16, 6, 0x10);
    d.regs[0x34] = 0x50;
    d.set(u32, 0x50, 0x0001_7005); // MSI, on, then MSI-X at 0x70, on
    d.set(u32, 0x70, 0x8004_0011);
    d.msi = 0x50;
    d.msix = 0x70;
    var words: [4 * 5]u32 = @splat(0);
    var bits = [_]u32{ 1 << 3, 0 };
    const table: pci.MsixTable = .{ .entries = 5, .table = &words, .pending = &bits };
    var m: Machine = .{ .devices = &devices };
    var w: Bus.Walk = .init(&m);
    const f = (try w.next()).?;
    const msix: pci.Msix = .{ .at = 0x70, .entries = 5, .table = .{ .bar = 0, .offset = 0 }, .pending = .{ .bar = 0, .offset = 0x800 } };
    // Memory and ports stay, and MSI-X that is not known of.
    m.stopping = true;
    try Bus.stop(&m, f, null);
    try testing.expectEqual(@as(u16, 0x0503), d.get(u16, 4));
    try testing.expectEqual(@as(u16, 0), d.get(u16, 0x52));
    try testing.expectEqual(@as(u16, 0x8004), d.get(u16, 0x72));
    d.set(u16, 4, 0x0107);
    try Bus.stop(&m, f, .{ msix, table });
    try testing.expectEqual(@as(u16, 0x0004), d.get(u16, 0x72));
    for (0..5) |i| try testing.expectEqual(@as(u32, 1), words[4 * i + 3]);
    // One with neither.
    d.regs[0x34] = 0;
    d.set(u16, 4, 0x0006);
    try Bus.stop(&m, f, null);
    try testing.expectEqual(@as(u16, 0x0402), d.get(u16, 4));
    // Not a bus master, whatever its capabilities are like.
    d.set(u16, 4, 0x0006);
    d.regs[0x34] = 0x10;
    try testing.expectError(error.BadPointer, Bus.stop(&m, f, null));
    try testing.expectEqual(@as(u16, 0x0402), d.get(u16, 4));
    try testing.expectEqual(@as(usize, 0), m.bad_writes);
}

test "pci: a function that is reset" {
    const Clock = struct {
        now: usize = 0,
        pub fn ms(c: *@This(), n: usize) void {
            c.now += n;
        }
    };
    for ([_]u16{ 1, 2 }) |version| {
        var devices = [_]Machine.Device{express(device(0, 3, 0, 0x1111_1234, 0), 0)};
        const d = &devices[0];
        d.set(u16, 0x42, version);
        d.set(u32, 0x44, 1 << 28);
        d.set(u16, 0x4, 0x0107);
        d.set(u32, 0xc, 0x0000_4010);
        d.masks = .{ 0xffff_0000, 0, 0xffff_f000, 0xffff_ffff, 0, 0xffff_ffe0 };
        for ([_]u32{ 0xfe00_0000, 0, 0x1000_0000, 0x12, 0, 0xd040 }, 0..) |v, i| d.set(u32, @intCast(0x10 + 4 * i), v);
        d.set(u32, 0x30, 0xfd00_0001);
        d.set(u32, 0x3c, 0x0000_010b);
        d.set(u16, 0x48, 0x2810);
        d.set(u16, 0x50, 0x0043);
        d.set(u16, 0x68, 0x0009);
        const before = d.regs;
        d.express = 0x40;
        d.busy = 4;
        var m: Machine = .{ .devices = &devices };
        var w: Bus.Walk = .init(&m);
        const f = (try w.next()).?;
        var clock: Clock = .{};
        try testing.expectEqual(true, try Bus.reset(&m, f, &clock));
        try testing.expectEqual(@as(usize, 1), d.resets);
        try testing.expectEqual(@as(usize, 4 + 100 + 3), clock.now);
        // As it was, but for the bus master and the pin. Version 1 has no
        // second control register, so what is there is not ours.
        var want: Machine.Device = .{ .at = d.at, .regs = before };
        want.set(u16, 4, 0x0503);
        if (version == 1) want.set(u16, 0x68, 0);
        try testing.expectEqualSlices(u8, &want.regs, &d.regs);
        try testing.expectEqual(@as(usize, 0), m.bad_writes);

        // One whose reads are never answered is reset all the same.
        d.busy = 1000;
        clock.now = 0;
        try testing.expectEqual(true, try Bus.reset(&m, f, &clock));
        try testing.expectEqual(@as(usize, 100 + 100 + 3), clock.now);
        // One that does not come back is no bus master at least.
        d.busy = 0;
        d.set(u16, 4, 7);
        d.express = null;
        d.set(u32, 0, 0x1111_ffff);
        try testing.expectError(error.NotBack, Bus.reset(&m, f, &clock));
        try testing.expectEqual(@as(u16, 0x0403), d.get(u16, 4));
        // Those that can't be, and are left as they are.
        d.set(u16, 4, 7);
        d.set(u32, 0x44, 0);
        try testing.expectEqual(false, try Bus.reset(&m, f, &clock));
        d.set(u32, 0x44, 1 << 28);
        var g = f;
        g.header_type = 1;
        try testing.expectEqual(false, try Bus.reset(&m, g, &clock));
        d.regs[0x40] = 0x09;
        try testing.expectEqual(false, try Bus.reset(&m, f, &clock));
        // A capability that runs into the extended ones.
        d.regs[0x34] = 0xf0;
        d.set(u16, 0xf0, 0x10);
        d.set(u16, 0xf2, version);
        try testing.expectError(error.BadExpress, Bus.reset(&m, f, &clock));
        try testing.expectEqual(@as(u16, 7), d.get(u16, 4));
    }
}

test "pci: an MSI-X table" {
    var words: [4 * 40]u32 = @splat(0xabcd_0000);
    var bits = [_]u32{ 1 << 31, 1 << 7 };
    const t: pci.MsixTable = .{ .entries = 40, .table = &words, .pending = &bits };
    var want = words;
    t.maskAll();
    for (0..40) |i| want[4 * i + 3] |= 1;
    try testing.expectEqualSlices(u32, &want, &words);
    t.mask(39, false);
    want[159] = 0xabcd_0000;
    try testing.expectEqualSlices(u32, &want, &words);
    // It was not masked, and is afterwards.
    t.set(39, .{ .address = 0x12_fee0_3000, .data = 0x31 });
    want[156..160].* = .{ 0xfee0_3000, 0x12, 0x31, 0xabcd_0001 };
    try testing.expectEqualSlices(u32, &want, &words);
    for (0..40) |i| try testing.expectEqual(i == 31 or i == 39, t.isPending(@intCast(i)));
}

test "pci: broken capability lists" {
    var devices = [_]Machine.Device{device(0, 0, 0, 0x1111_1234, 0)};
    const d = &devices[0];
    var m: Machine = .{ .devices = &devices };
    var w: Bus.Walk = .init(&m);
    const f = (try w.next()).?;
    // The pointer counts only with the status bit.
    d.regs[0x34] = 0x43;
    d.set(u16, 0x40, 0x5201);
    d.set(u16, 0x50, 0x4005);
    try expectCaps(&m, f, &.{});
    // Two entries in a circle. Two low bits are not part of a pointer.
    d.set(u16, 6, 0x10);
    var it = try Bus.capabilities(&m, f);
    for (0..48) |i| try testing.expectEqual(@as(u8, if (i % 2 == 0) 0x40 else 0x50), (try it.next()).?.at);
    try testing.expectError(error.Endless, it.next());
    try testing.expectEqual(@as(?Bus.Capabilities.Entry, null), try it.next());
    try testing.expectError(error.Endless, Bus.findCapability(&m, f, 0x10));
    // Into the header.
    d.set(u16, 0x50, 0x3c05);
    it = try Bus.capabilities(&m, f);
    _ = try it.next();
    _ = try it.next();
    try testing.expectError(error.BadPointer, it.next());
    try testing.expectEqual(@as(?Bus.Capabilities.Entry, null), try it.next());

    d.set(u32, 0x100, 0x1001_0001);
    var ext = Bus.extendedCapabilities(&m, f);
    for (0..480) |_| _ = (try ext.next()).?;
    try testing.expectError(error.Endless, ext.next());
    d.set(u32, 0x100, 0x0ff1_0001);
    ext = Bus.extendedCapabilities(&m, f);
    _ = try ext.next();
    try testing.expectError(error.BadPointer, ext.next());
}

/// Memory for the registers of the buses first to last.
const Window = struct {
    memory: []u8,
    base: u64,
    maps: *std.ArrayList([2]u64),
    pub const Error = error{NoMemory};
    pub fn map(w: Window, paddr: u64, len: u64) Window.Error![*]volatile u8 {
        w.maps.appendBounded(.{ paddr, len }) catch return error.NoMemory;
        if (paddr < w.base or w.memory.len < paddr - w.base + len) return error.NoMemory;
        return w.memory.ptr + (paddr - w.base);
    }
};

test "pci: registers in memory" {
    // Buses 3 to 6: half a pair at each end.
    const memory = try testing.allocator.alloc(u8, 4 << 20);
    defer testing.allocator.free(memory);
    @memset(memory, 0);
    var room: [8][2]u64 = undefined;
    var maps: std.ArrayList([2]u64) = .initBuffer(&room);
    const base = 0xe000_0000;
    var e: pci.Ecam(Window) = .{
        .mapper = .{ .memory = memory, .base = base + (3 << 20), .maps = &maps },
        .base = base,
        .first_bus = 3,
        .last_bus = 6,
    };
    try testing.expectError(error.NoSuchBus, e.read(u32, .{ .bus = 2, .dev = 0, .func = 0 }, 0));
    try testing.expectError(error.NoSuchBus, e.read(u32, .{ .bus = 7, .dev = 0, .func = 0 }, 0));
    for (3..7) |bus| {
        const a: Address = .{ .bus = @intCast(bus), .dev = 17, .func = 5 };
        const at = (bus - 3 << 20) + (17 << 15) + (5 << 12) + 0xabc;
        std.mem.writeInt(u32, memory[at..][0..4], 0x1234_5670 + @as(u32, @intCast(bus)), .little);
        try testing.expectEqual(0x1234_5670 + @as(u32, @intCast(bus)), try e.read(u32, a, 0xabc));
        try testing.expectEqual(@as(u16, 0x1234), try e.read(u16, a, 0xabe));
        try testing.expectEqual(@as(u8, 0x56), try e.read(u8, a, 0xabd));
        try e.write(u8, a, 0xabf, 0xa1);
        try e.write(u16, a, 0xabc, 0xb2b3);
        try testing.expectEqual(@as(u32, 0xa134_b2b3), std.mem.readInt(u32, memory[at..][0..4], .little));
        try e.write(u32, a, 0xabc, 0);
        try testing.expect(std.mem.allEqual(u8, memory, 0));
    }
    try testing.expectEqualSlices([2]u64, &.{
        .{ base + (3 << 20), 1 << 20 },
        .{ base + (4 << 20), 2 << 20 },
        .{ base + (6 << 20), 1 << 20 },
    }, maps.items);
}

test "pci: no registers make it panic" {
    var prng: std.Random.DefaultPrng = .init(12);
    const rand = prng.random();
    for (0..3000) |_| {
        var devices: [12]Machine.Device = undefined;
        for (&devices) |*d| {
            d.* = .{ .at = .{ .bus = rand.uintLessThan(u8, 4), .dev = rand.uintLessThan(u5, 3), .func = rand.uintLessThan(u3, 3) } };
            rand.bytes(d.regs[0..512]);
            for (&d.masks) |*x| x.* = if (rand.boolean()) rand.int(u32) else ~@as(u32, 0) << rand.int(u5);
            if (rand.boolean()) d.regs[0xe] = rand.uintLessThan(u8, 2) | 0x80;
            d.regs[0x19] = rand.uintLessThan(u8, 5);
            d.regs[0x1a] = rand.uintLessThan(u8, 5);
        }
        var m: Machine = .{ .devices = &devices };
        var w: Bus.Walk = .init(&m);
        var n: usize = 0;
        while (try w.next()) |f| {
            n += 1;
            var out: [6]pci.Bar = undefined;
            _ = Bus.bars(&m, f, &out) catch {};
            var it = try Bus.capabilities(&m, f);
            while (it.next() catch null) |_| {}
            var ext = Bus.extendedCapabilities(&m, f);
            while (ext.next() catch null) |_| {}
            _ = Bus.msi(&m, f) catch {};
            _ = Bus.msix(&m, f, Bus.bars(&m, f, &out) catch &.{}) catch {};
        }
        try testing.expect(n <= devices.len);
        try testing.expectEqual(@as(usize, 0), m.bad_writes);
    }
}
