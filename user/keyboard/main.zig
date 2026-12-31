// SPDX-License-Identifier: BSD-2-Clause
//
// M20: a USB keyboard, on real machines too.
//   Step 1, the controllers (user/xhci): each of the xHCI kind that the machine
//   has is taken over from the firmware, stopped, reset and started, answers
//   commands that do nothing, and says what is in its ports. In the end it is
//   stopped.
//   Step 2, the keyboard: each device in those ports is asked what it is, and
//   the first keyboard is set up. Others are left alone after that, and those
//   of USB 3's speeds from the start.
//
// On the USB stick it takes over the controller that the stick is on: all that
// was on it is in memory by then. Built with `paged`, it waits after each page
// of output, for a photograph; what matters most is said again at the end.
// Marker ZEL4-KEYBOARD-OK, also without a controller.

const std = @import("std");
const sel4 = @import("sel4");
const cast = sel4.cast;
const rt = @import("rt");
const mem = @import("mem");
const acpi = @import("acpi");
const pci = @import("pci");
const dma = @import("dma");
const xhci = @import("xhci");
const options = @import("options");
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;

pub const panic = rt.panic;

comptime {
    _ = rt;
}

var failures: u32 = 0;
const page_lines = 30;
var lines: usize = 0;
/// Ticks of the time stamp counter in a second.
var second: u64 = 0;

fn print(comptime fmt: []const u8, args: anytype) void {
    rt.print(fmt, args);
    if (!options.paged) return;
    lines += comptime std.mem.count(u8, fmt, "\n");
    if (lines < page_lines) return;
    lines = 0;
    rt.print("---- more in 15 seconds ----\n", .{});
    pause(15 * second);
}

fn fail(comptime fmt: []const u8, args: anytype) void {
    print("  FAIL: " ++ fmt ++ "\n", args);
    failures += 1;
}

fn pause(ticks: u64) void {
    const start = rdtsc();
    while (rdtsc() - start < ticks) asm volatile ("pause");
}

var slot_bits: [62]u64 = undefined;
var entries: [64]mem.Objects.Entry = undefined;
var pieces: [1024]mem.Device.Pieces.Piece = undefined;

fn rdtsc() u64 {
    var hi: u32 = undefined;
    const lo = asm volatile ("rdtsc"
        : [lo] "={eax}" (-> u32),
          [hi] "={edx}" (hi),
    );
    return @as(u64, hi) << 32 | lo;
}

fn extra(bi: *const t.seL4_BootInfo, id: Word) ?[]const u8 {
    const base: [*]const u8 = @ptrFromInt(@intFromPtr(bi) + t.seL4_BootInfoFrameSize);
    var at: usize = 0;
    while (at < bi.extraLen) {
        const h: *align(1) const t.seL4_BootInfoHeader = @ptrCast(base + at);
        if (h.id == id) return base[at + @sizeOf(t.seL4_BootInfoHeader) .. at + h.len];
        at += h.len;
    }
    return null;
}

const AcpiMapper = struct {
    dev: *mem.Device,
    pub const Error = mem.Device.Error;
    pub fn map(m: AcpiMapper, paddr: u64, len: u64) mem.Device.Error![]const u8 {
        const p = try m.dev.map(paddr, len, t.seL4_CanRead, t.seL4_X86_WriteBack);
        return @volatileCast(p[0..len]);
    }
};

const PciMapper = struct {
    dev: *mem.Device,
    pub const Error = mem.Device.Error;
    pub fn map(m: PciMapper, paddr: u64, len: u64) mem.Device.Error![*]volatile u8 {
        return m.dev.map(paddr, len, t.seL4_AllRights, t.seL4_X86_Uncacheable);
    }
};
const Ecam = pci.Ecam(PciMapper);
const Bus = pci.Bus(Ecam);

/// A controller's registers, as user/xhci wants them.
const Registers = struct {
    data: []volatile u8,

    /// No controller has more, and what is behind that is not looked at.
    const most = 1 << 20;

    pub fn len(r: Registers) usize {
        return r.data.len;
    }
    pub fn read(r: Registers, at: usize) u32 {
        return @as(*volatile u32, @ptrCast(@alignCast(r.data[at..][0..4]))).*;
    }
    pub fn write(r: Registers, at: usize, v: u32) void {
        @as(*volatile u32, @ptrCast(@alignCast(r.data[at..][0..4]))).* = v;
    }
    pub fn read8(r: Registers, at: usize) u8 {
        return r.data[at];
    }
    pub fn write8(r: Registers, at: usize, v: u8) void {
        r.data[at] = v;
    }
    pub fn us(_: Registers, n: u64) void {
        pause(n * (second / 1_000_000));
    }
    pub fn ms(_: Registers, n: u64) void {
        pause(n * (second / 1000));
    }
};
const Controller = xhci.Controller(Registers);
const Device = xhci.Device(Controller);
const usb = xhci.usb;

const pool_bits = 21;
const pool_pages = 1 << (pool_bits - 12);
var pool_map: [pool_pages / 64]u64 = undefined;
var pool_frames: [pool_pages]Word = undefined;
var io_map: [pool_pages / 64]u64 = undefined;
var io_frames: [pool_pages]Word = undefined;
var io_tables: [8]Word = undefined;

/// What the last lines say, so that one photograph has it.
const Summary = struct {
    controllers: usize = 0,
    started: usize = 0,
    devices: usize = 0,
    keyboards: usize = 0,
    list: [4]About = undefined,

    const About = struct {
        function: pci.Function,
        about: ?xhci.About = null,
        firmware: ?xhci.Firmware = null,
        keyboard: ?Keyboard = null,
    };
};

const Keyboard = struct {
    port: u8,
    speed: usb.Speed,
    is: usb.About,
    /// Of endpoint 0.
    packet: u16,
    k: usb.Keyboard,
};

fn textOf(f: xhci.Firmware) []const u8 {
    return switch (f) {
        .none => "has no say in it",
        .without => "does not have it",
        .gave_it_up => "had it, and gave it up",
        .kept_it => "was asked, and still has it",
    };
}

/// All that is done with one controller. It has no memory of ours afterwards.
fn controller(dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, f: pci.Function, iommu: ?*dma.Iommu, sum: *Summary, says: *Summary.About) !void {
    var room: [6]pci.Bar = undefined;
    const bars = try Bus.bars(config, f, &room);
    const bar = for (bars) |b| {
        if (b.index == 0) break b;
    } else return error.NoRegisters;
    if (!bar.hasOwnPages()) return error.NoRegisters;
    _ = try Bus.setCommand(config, f, pci.command.memory, 0);
    const len = @min(bar.size, Registers.most);
    const regs: Registers = .{ .data = (try dev.map(bar.address, len, t.seL4_AllRights, t.seL4_X86_Uncacheable))[0..len] };

    const about: xhci.About = try .read(regs);
    says.about = about;
    print("  xHCI {x}.{x}, {d} ports, {d} slots, {d} interrupters, {d} KiB of registers\n", .{ about.version >> 8, about.version >> 4 & 0xf, about.ports, about.slots, about.interrupters, bar.size / 1024 });
    print("  contexts of {d} bytes, addresses of {d} bits, pages it wants for itself: {d}\n", .{ @as(u32, if (about.wide_contexts) 64 else 32), about.address_bits, about.scratch });
    var it = xhci.lists(regs, about);
    while (try it.next()) |e| {
        print("  list {d} at 0x{x}: {x:0>8}", .{ e.id, e.at, e.word });
        for (1..3) |i| if (e.at + 4 * i + 4 <= regs.len()) print(" {x:0>8}", .{regs.read(e.at + 4 * i)});
        print("\n", .{});
    }

    const firmware = try xhci.takeOver(regs, about);
    says.firmware = firmware;
    print("  the firmware: {s}\n", .{textOf(firmware)});
    try xhci.reset(regs, about);
    // The firmware may have left this on. It has nothing to reach yet.
    _ = try Bus.setCommand(config, f, 0, pci.command.bus_master);
    print("  stopped and reset\n", .{});

    var space: ?dma.Space = if (iommu) |x| try .init(x, f.requester, 0x10_0000, &io_map, &io_frames, &io_tables) else null;
    var pool: dma.Pool = try .init(vspace, pool_bits, 0x5000_2000_0000, &pool_map, &pool_frames);
    const memory = try pool.alloc(about.bytes(), .{ .space = if (space) |*s| s else null, .limits = .{ .address_bits = about.address_bits } }, .both);
    _ = if (space) |*s| try s.allow(config, f) else try Bus.allowAllMemory(config, f);
    const result = use(regs, about, memory, sum, says);
    // Whatever came of it: from here on it reaches no memory.
    const stopped = xhci.reset(regs, about);
    _ = try Bus.setCommand(config, f, 0, pci.command.bus_master);
    try pool.free(memory);
    if (space) |*s| try s.deinit();
    pool.deinit();
    try result;
    try stopped;
    print("  stopped again\n", .{});
}

fn use(regs: Registers, about: xhci.About, memory: dma.Buffer, sum: *Summary, says: *Summary.About) !void {
    var c: Controller = try .init(regs, about, memory.cpu, memory.device);
    print("  started\n", .{});
    sum.started += 1;
    // Each kind goes round both rings, of the commands and of the events.
    for ([_]usize{ 1, c.commands.room() }) |at_once| {
        var good: usize = 0;
        for (0..600 / at_once) |_| {
            for (0..at_once) |_| try c.add(xhci.nothing);
            c.go();
            for (0..at_once) |_| good += @intFromBool((try c.answer(1000)).code == 1);
        }
        print("  commands that do nothing, {d} at once: {d} of 600 done\n", .{ at_once, good });
        if (good != 600) fail("not all of them", .{});
    }
    try c.settle();
    var devices: usize = 0;
    for (1..@as(usize, about.ports) + 1) |n| {
        const p = try c.port(cast(u8, n));
        if (!p.hasDevice()) continue;
        devices += 1;
        print("  port {d}: a device, {s}{s} ({x:0>8})\n", .{ n, p.speed().text(), if (p.enabled()) ", enabled" else "", p.raw });
    }
    print("  ports with a device: {d}\n", .{devices});
    sum.devices += devices;
    for (1..@as(usize, about.ports) + 1) |n| {
        const p = try c.port(cast(u8, n));
        if (!p.hasDevice()) continue;
        device(&c, cast(u8, n), p, sum, says) catch |e| {
            fail("port {d}: error.{s}, code {d}", .{ n, @errorName(e), c.code });
            // The next one may still do, unless the controller does not.
            if (c.broken) return error.Failed;
        };
    }
}

/// Ask a device what it is, and set it up if it is the first keyboard.
fn device(c: *Controller, n: u8, p: xhci.Port, sum: *Summary, says: *Summary.About) !void {
    // Such a port needs no reset, and is not for keyboards.
    if (@backingInt(usb.Speed.super) <= @backingInt(p.speed())) return print("  port {d}: too fast for a keyboard, left alone\n", .{n});
    // The keyboard's memory is the first, once there is one.
    var d: Device = try .open(c, n, @intFromBool(says.keyboard != null));
    var keep = false;
    defer if (!keep) d.close();
    print("  port {d}: {x:0>4}:{x:0>4}, {s}, class {x:0>2}, endpoint 0 of {d} bytes, {d} bytes of descriptors\n", .{ n, d.about.vendor, d.about.product, d.speed.text(), d.about.class, d.packet, d.descriptors().len });
    var w: usb.Walk = .{ .all = d.descriptors() };
    while (w.next()) |x| if (usb.Interface.parse(x)) |i| print("    interface {d}.{d}: {x:0>2}.{x:0>2}.{x:0>2}\n", .{ i.number, i.alternate, i.class, i.subclass, i.protocol });
    const k = usb.findKeyboard(d.descriptors(), d.speed) orelse return print("    no keyboard, left alone\n", .{});
    sum.keyboards += 1;
    if (says.keyboard != null) return print("    another keyboard, left alone\n", .{});
    _ = try d.setUp(k);
    keep = true;
    says.keyboard = .{ .port = n, .speed = d.speed, .is = d.about, .packet = d.packet, .k = k };
    print("    a keyboard, set up\n", .{});
}

fn run(bi: *const t.seL4_BootInfo) !Summary {
    var slots: mem.Slots = .init(0x1000, &slot_bits);
    var n: usize = 0;
    var objects: mem.Objects = .{ .cnode = .from(t.seL4_CapInitThreadCNode), .slots = &slots, .untypeds = &.{} };
    var vspace: mem.VSpace = .{ .root = .from(t.seL4_CapInitThreadVSpace), .objects = &objects };
    var dev: mem.Device = .{
        .vspace = &vspace,
        .pieces = .{ .backend = .{ .objects = &objects }, .list = &pieces },
        .next = 0x6000_0000_0000,
        .end = 0x6001_0000_0000,
    };
    for (bi.untypedList[0 .. bi.untyped.end - bi.untyped.start], 0..) |u, i| {
        const cap = bi.untyped.start + i;
        const bits = cast(u6, u.sizeBits);
        if (u.isDevice != 0) {
            try dev.pieces.add(cap, u.paddr, bits);
        } else if (0x1000000 <= u.paddr and n < entries.len) {
            entries[n] = .{ .cap = .from(cap), .ut = .{ .paddr = u.paddr, .size_bits = bits } };
            n += 1;
        }
    }
    objects.untypeds = entries[0..n];

    const rsdp = extra(bi, t.SEL4_BOOTINFO_HEADER_X86_ACPI_RSDP) orelse return error.NoRsdp;
    const tables: acpi.Tables(AcpiMapper) = try .init(.{ .dev = &dev }, rsdp);
    const mcfg: acpi.Mcfg = try .parse(try tables.find("MCFG") orelse return error.NoMcfg);
    const window = for (0..mcfg.count()) |i| {
        const e = try mcfg.get(i);
        if (e.segment == 0 and e.first_bus == 0) break e;
    } else return error.NoSegment0;
    var config: Ecam = .{ .mapper = .{ .dev = &dev }, .base = window.base, .first_bus = window.first_bus, .last_bus = window.last_bus };
    var iommus: ?dma.Iommu = .init(&objects, bi);
    const iommu = if (iommus) |*x| x else null;

    var sum: Summary = .{};
    var walk: Bus.Walk = .init(&config);
    while (try walk.next()) |f| {
        if (f.class != xhci.class) continue;
        var one: Summary.About = .{ .function = f };
        const says = if (sum.controllers < sum.list.len) &sum.list[sum.controllers] else &one;
        says.* = one;
        sum.controllers += 1;
        print("controller {x:0>2}:{x:0>2}.{d}, {x:0>4}:{x:0>4}, {s} an IOMMU\n", .{ f.address.bus, f.address.dev, f.address.func, f.vendor, f.device, if (iommu == null) "without" else "behind" });
        // The next one may still do.
        controller(&dev, &vspace, &config, f, iommu, &sum, says) catch |e| fail("error.{s}", .{@errorName(e)});
    }
    return sum;
}

pub fn main(bi: *const t.seL4_BootInfo) void {
    const mhz: u64 = if (extra(bi, t.SEL4_BOOTINFO_HEADER_X86_TSC_FREQ)) |b| std.mem.readInt(u32, b[0..4], .little) else 3000;
    second = mhz * 1_000_000;
    print("ZEL4-KEYBOARD-BEGIN\n", .{});
    const sum: Summary = run(bi) catch |e| sum: {
        fail("error.{s}", .{@errorName(e)});
        break :sum .{};
    };
    for (sum.list[0..@min(sum.controllers, sum.list.len)]) |x| {
        const a = x.function.address;
        print("{x:0>2}:{x:0>2}.{d}, {x:0>4}:{x:0>4}: ", .{ a.bus, a.dev, a.func, x.function.vendor, x.function.device });
        if (x.about) |y| print("contexts of {d} bytes, {d} pages for itself", .{ @as(u32, if (y.wide_contexts) 64 else 32), y.scratch });
        if (x.firmware) |y| print(", the firmware {s}", .{textOf(y)});
        print("\n", .{});
        const y = x.keyboard orelse continue;
        print("  keyboard {x:0>4}:{x:0>4} in port {d}, {s}, endpoint 0 of {d} bytes\n", .{ y.is.vendor, y.is.product, y.port, y.speed.text(), y.packet });
        print("  configuration {d}, interface {d}, endpoint {x:0>2} of {d} bytes, interval {d}: every {d} us\n", .{ y.k.configuration, y.k.interface, y.k.endpoint, y.k.packet, y.k.interval, @as(u32, 125) << y.k.period(y.speed) });
    }
    print("USB controllers: {d}, started: {d}, ports with a device: {d}, keyboards: {d}\n", .{ sum.controllers, sum.started, sum.devices, sum.keyboards });
    print("ZEL4-KEYBOARD-END failures={d}\n", .{failures});
    if (failures == 0) print("ZEL4-KEYBOARD-OK\n", .{});
}
