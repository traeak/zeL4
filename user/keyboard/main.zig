// SPDX-License-Identifier: BSD-2-Clause
//
// M20: a USB keyboard, on real machines too.
//   Step 1, the controllers (user/xhci): each of the xHCI kind that the machine
//   has is taken over from the firmware, stopped, reset and started, answers
//   commands that do nothing, and says what is in its ports. In the end it is
//   stopped.
//   Step 2, the keyboards: each device in those ports is asked what it is, and
//   the keyboards are set up. Others are left alone after that, and those
//   of USB 3's speeds from the start.
//   Step 3, the keys: their reports come by interrupt, and are told as keys that go
//   down and up, whichever keyboard they are from: the first one may be a receiver
//   that nobody uses. In QEMU each key is asked for (tools/qemu-check presses them);
//   built with `paged`, a line is to be typed, and a key to be held.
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
const irq = @import("irq");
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
const Keyboards = xhci.Keyboards(Controller);
const usb = xhci.usb;

const pool_bits = 20;
const pool_pages = 1 << (pool_bits - 12);
/// A controller's, as long as it works.
const Memory = struct {
    pool_map: [pool_pages / 64]u64,
    pool_frames: [pool_pages]Word,
    io_map: [pool_pages / 64]u64,
    io_frames: [pool_pages]Word,
    io_tables: [8]Word,
    pool: dma.Pool,
    space: ?dma.Space,
};
const most_controllers = 4;
var memories: [most_controllers]Memory = undefined;
var machines: [most_controllers]Machine = undefined;

fn now() u64 {
    return rdtsc() / (second / 1000);
}

/// A controller's interrupt: by the first entry of its table, or by its only message.
const Alarm = struct {
    n: caps.Notification,
    interrupt: irq.Interrupt,
    table: ?struct { pci.Msix, pci.MsixTable },

    fn init(dev: *mem.Device, config: *Ecam, irqs: *irq.Interrupts, f: pci.Function, bars: []const pci.Bar) !Alarm {
        const n: caps.Notification = .from(try irqs.objects.alloc(t.seL4_NotificationObject, 0));
        const one = try irqs.msi(f.address, irq.thisCore(), n, 1);
        if (try Bus.msix(config, f, bars)) |m| {
            const table: pci.MsixTable = .{
                .entries = m.entries,
                .table = @ptrCast(@alignCast(try dev.map(placeOf(bars, m.table), m.tableLen(), t.seL4_AllRights, t.seL4_X86_Uncacheable))),
                .pending = @ptrCast(@alignCast(try dev.map(placeOf(bars, m.pending), m.pendingLen(), t.seL4_AllRights, t.seL4_X86_Uncacheable))),
            };
            try Bus.setMsix(config, f, m, .masked);
            table.maskAll();
            table.set(0, one.message);
            table.mask(0, false);
            try Bus.setMsix(config, f, m, .on);
            print("  it interrupts by MSI-X, entry 0 of {d}\n", .{m.entries});
            return .{ .n = n, .interrupt = one, .table = .{ m, table } };
        }
        const m = try Bus.msi(config, f) orelse return error.NoInterrupt;
        try Bus.enableMsi(config, f, m, one.message);
        print("  it interrupts by MSI\n", .{});
        return .{ .n = n, .interrupt = one, .table = null };
    }

    fn placeOf(bars: []const pci.Bar, p: pci.Msix.Place) u64 {
        for (bars) |b| if (b.index == p.bar) return b.address + p.offset;
        unreachable; // Bus.msix has looked
    }

    /// The device is reset, and is no bus master afterwards.
    fn stop(a: Alarm, config: *Ecam, irqs: *irq.Interrupts, f: pci.Function) !void {
        try Bus.stop(config, f, if (a.table) |x| .{ x[0], x[1] } else null);
        try irqs.release(a.interrupt);
        try irqs.objects.free(a.n.cptr());
    }
};

/// What the last lines say, so that one photograph has it.
const Summary = struct {
    controllers: usize = 0,
    started: usize = 0,
    devices: usize = 0,
    keyboards: usize = 0,
    typed: ?Typed = null,
    list: [most_controllers]About = undefined,

    const About = struct {
        function: pci.Function,
        about: ?xhci.About = null,
        firmware: ?xhci.Firmware = null,
        keyboards: [xhci.most_keyboards]Keyboard = undefined,
        set_up: usize = 0,
    };
};

const Keyboard = struct {
    port: u8,
    speed: usb.Speed,
    is: usb.About,
    /// Of endpoint 0.
    packet: u16,
    k: usb.Keyboard,
    reports: usize = 0,
};

/// How the keys came.
const Typed = struct {
    interrupts: usize = 0,
    reports: usize = 0,
    /// Reports that were there without an interrupt.
    unasked: usize = 0,
    short: usize = 0,
    restarts: usize = 0,
    trouble: usize = 0,
    /// Keyboards that were pulled out, and that failed.
    gone: usize = 0,
    failed: usize = 0,
    /// Of the line that was to be typed.
    line: enum { not_asked, nothing, wrong, right } = .not_asked,
    repeated: usize = 0,
    delay_ms: u64 = 0,
    ten_ms: u64 = 0,
};

fn textOf(f: xhci.Firmware) []const u8 {
    return switch (f) {
        .none => "has no say in it",
        .without => "does not have it",
        .gave_it_up => "had it, and gave it up",
        .kept_it => "was asked, and still has it",
    };
}

/// A controller that works, with its keyboards, until `stop`.
const Machine = struct {
    memory: *Memory,
    f: pci.Function,
    regs: Registers,
    about: xhci.About,
    buffer: dma.Buffer,
    alarm: Alarm,
    c: Controller,
    keyboards: Keyboards,
    says: *Summary.About,
    /// There may be events that are not read.
    more: bool = false,
    /// When somebody looked last, without an interrupt too.
    looked: u64 = 0,

    /// It has no memory of ours afterwards.
    fn stop(m: *Machine, config: *Ecam, irqs: *irq.Interrupts) !void {
        // Whatever came of it: from here on it reaches no memory, and interrupts nobody.
        const stopped = xhci.reset(m.regs, m.about);
        try m.alarm.stop(config, irqs, m.f);
        try m.memory.pool.free(m.buffer);
        if (m.memory.space) |*x| try x.deinit();
        m.memory.pool.deinit();
        try stopped;
        const a = m.f.address;
        print("{x:0>2}:{x:0>2}.{d}: stopped again\n", .{ a.bus, a.dev, a.func });
    }
};

/// Have a controller work, and its keyboards set up. If that fails it is stopped again.
fn controller(m: *Machine, memory: *Memory, place: usize, dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, irqs: *irq.Interrupts, f: pci.Function, iommu: ?*dma.Iommu, sum: *Summary, says: *Summary.About) !void {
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

    memory.space = if (iommu) |x| try .init(x, f.requester, 0x10_0000, &memory.io_map, &memory.io_frames, &memory.io_tables) else null;
    memory.pool = try .init(vspace, pool_bits, 0x5000_2000_0000 + (place << pool_bits), &memory.pool_map, &memory.pool_frames);
    const buffer = try memory.pool.alloc(about.bytes(), .{ .space = if (memory.space) |*x| x else null, .limits = .{ .address_bits = about.address_bits } }, .both);
    _ = if (memory.space) |*x| try x.allow(config, f) else try Bus.allowAllMemory(config, f);
    const alarm: Alarm = try .init(dev, config, irqs, f, bars);
    m.* = .{ .memory = memory, .f = f, .regs = regs, .about = about, .buffer = buffer, .alarm = alarm, .c = undefined, .keyboards = undefined, .says = says };
    use(m, sum) catch |e| {
        try m.stop(config, irqs);
        return e;
    };
}

fn use(m: *Machine, sum: *Summary) !void {
    const about = m.about;
    const n = m.alarm.n;
    const c = &m.c;
    c.* = try .init(m.regs, about, m.buffer.cpu, m.buffer.device);
    m.keyboards = .{ .c = c };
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
    for (1..@as(usize, about.ports) + 1) |i| {
        const p = try c.port(cast(u8, i));
        if (!p.hasDevice()) continue;
        devices += 1;
        print("  port {d}: a device, {s}{s} ({x:0>8})\n", .{ i, p.speed().text(), if (p.enabled()) ", enabled" else "", p.raw });
    }
    print("  ports with a device: {d}\n", .{devices});
    var search: xhci.Search(Controller) = .{ .c = c };
    while (try search.next()) |i| device(m, i, sum) catch |e| {
        // The next one may still do, unless the controller does not.
        if (c.broken) {
            fail("port {d}: error.{s}, code {d}", .{ i, @errorName(e), c.code });
            return error.Failed;
        }
        // One of USB 3 may come here first, and leave for the port of its own speed.
        if (e == error.Gone and try search.left(i)) {
            print("  port {d}: what was there has left\n", .{i});
        } else fail("port {d}: error.{s}, code {d}", .{ i, @errorName(e), c.code });
    };
    sum.devices += search.count();

    // From here on by interrupt. The first is for a command.
    _ = n.poll();
    try c.interrupts();
    try c.add(xhci.nothing);
    c.go();
    const came = signalled(n, 1000);
    print("  a command, by interrupt: {s}\n", .{if (came) "done" else "no interrupt came"});
    if (!came) fail("no interrupt", .{});
    try c.heard();
    _ = try c.answer(1000);
}

/// All keyboards of all controllers, and the keys that are to come.
fn listen(all: []Machine, sum: *Summary) !void {
    var any = false;
    for (all) |*m| any = any or m.keyboards.len != 0;
    if (!any) return;
    sum.typed = .{};
    const k = &sum.typed.?;
    var typing: Typing = .{ .all = all, .says = k };
    for (all) |*m| try m.keyboards.listen();
    if (options.paged) try typeLine(&typing) else try pressAll(&typing);
    for (all) |*m| for (m.keyboards.all()) |*x| {
        k.trouble += x.keys.trouble;
    };
    if (k.unasked != 0) fail("{d} reports without an interrupt", .{k.unasked});
    if (k.failed != 0) fail("{d} keyboards failed", .{k.failed});
    if (!options.paged and k.short + k.restarts + k.gone != 0) fail("{d} reports too short, stopped {d} times, {d} keyboards gone", .{ k.short, k.restarts, k.gone });
}

fn signalled(n: caps.Notification, ms: u64) bool {
    const end = now() + ms;
    while (n.poll() == 0) if (end < now()) return false;
    return true;
}

/// The keyboards' reports, as they come, as keys.
const Typing = struct {
    all: []Machine,
    says: *Typed,
    room: [xhci.keys.most_changes]xhci.keys.Change = undefined,
    changes: []const xhci.keys.Change = &.{},

    /// What happens next on the keyboards, or null: nothing within so many milliseconds.
    fn next(p: *Typing, ms: u64, repeats: bool) !?xhci.keys.Change {
        const end = now() + ms;
        while (true) {
            if (p.changes.len != 0) {
                defer p.changes = p.changes[1..];
                return p.changes[0];
            }
            if (try p.any()) continue;
            if (!p.anyHere()) return error.Gone;
            const time = now();
            if (repeats) for (p.all) |*m| if (m.keyboards.repeat(time)) |again| return again;
            if (end < time) return null;
        }
    }

    /// One event of any controller, if there is one: what it says is told
    /// before the next is looked at.
    fn any(p: *Typing) !bool {
        for (p.all) |*m| {
            if (m.alarm.n.poll() != 0) {
                try p.interrupted(m);
            } else if (!m.more and m.looked + 1000 < now()) {
                // An interrupt that is lost is a mistake, but not the end.
                if (try p.look(m)) return true;
            }
            if (!m.more) continue;
            if (try m.c.next()) |e| {
                try p.event(m, e);
                return true;
            }
            m.more = false;
        }
        return false;
    }

    fn interrupted(p: *Typing, m: *Machine) !void {
        p.says.interrupts += 1;
        m.looked = now();
        try m.c.heard();
        m.more = true;
    }

    fn look(p: *Typing, m: *Machine) !bool {
        m.looked = now();
        const e = try m.c.next() orelse return false;
        // It may have come just now.
        if (signalled(m.alarm.n, 10)) try p.interrupted(m) else p.says.unasked += 1;
        m.more = true;
        try p.event(m, e);
        return true;
    }

    fn event(p: *Typing, m: *Machine, e: xhci.Trb) !void {
        const came = try m.keyboards.event(e, now(), &p.room);
        p.changes = came.changes;
        switch (came.what) {
            .report => {
                p.says.reports += 1;
                m.says.keyboards[came.which].reports += 1;
            },
            .short => p.says.short += 1,
            .restarted => p.says.restarts += 1,
            .gone => p.says.gone += 1,
            .failed => p.says.failed += 1,
            .other => {},
        }
    }

    fn anyHere(p: *const Typing) bool {
        for (p.all) |*m| if (m.keyboards.anyHere()) return true;
        return false;
    }

    /// All keys are up, and nothing is left to tell.
    fn idle(p: *const Typing) bool {
        if (p.changes.len != 0) return false;
        for (p.all) |*m| if (m.keyboards.anyDown()) return false;
        return true;
    }
};

/// Ask for keys, and say what came of each, until it is escape with ctrl. No repetition:
/// how long a key is held here is the host's business.
fn pressAll(p: *Typing) !void {
    var asked: usize = 0;
    var last = false;
    while (!last) : (asked += 1) {
        print("key?\n", .{});
        while (true) {
            const c = try p.next(60_000, false) orelse return fail("no key", .{});
            print(" {s}{x:0>2}", .{ if (c.what == .down) "+" else "-", c.key });
            if (c.char()) |x| if (x < ' ') print("({d})", .{x}) else print("'{c}'", .{x});
            if (c.key == 0x29 and c.modifiers.ctrl()) last = true;
            if (p.idle()) break;
        }
        print("\n", .{});
    }
    print("  {d} times keys, by interrupt\n", .{asked});
}

/// What is to be typed; tools/qemu-check has it too.
const wanted = "Hello, zeL4: 6*7=42!";

/// Have a line typed, and a key held.
fn typeLine(p: *Typing) !void {
    lines = 0;
    // Not `print`: no pause may come between these.
    rt.print("\nPlease type this line, and then Enter. Backspace works, and there are three tries:\n\n  {s}\n\n> ", .{wanted});
    var text: [100]u8 = undefined;
    for (0..3) |_| {
        var n: usize = 0;
        while (true) {
            const c = try p.next(120_000, true) orelse {
                if (p.says.line == .not_asked) p.says.line = .nothing;
                return rt.print("\nnothing for two minutes\n", .{});
            };
            const x = c.char() orelse continue;
            if (x == '\n') break;
            if (x == 8) {
                n -|= 1;
                rt.print("\n> {s}", .{text[0..n]});
            } else if (' ' <= x and n < text.len) {
                text[n] = x;
                n += 1;
                rt.print("{c}", .{x});
            }
        }
        const right = std.mem.eql(u8, text[0..n], wanted);
        p.says.line = if (right) .right else .wrong;
        rt.print("\n{s}\n", .{if (right) "That is right." else "That is something else."});
        if (right) break;
        rt.print("> ", .{});
    } else fail("the line was not typed", .{});

    rt.print("\nNow hold any letter, until it says to let go:\n", .{});
    var down: u64 = 0;
    while (true) {
        const c = try p.next(120_000, true) orelse return rt.print("nothing for two minutes\n", .{});
        if (c.what == .down) {
            down = now();
            p.says.repeated = 0;
        }
        const x = c.char() orelse continue;
        if (' ' <= x) rt.print("{c}", .{x});
        if (c.what != .again) continue;
        p.says.repeated += 1;
        if (p.says.repeated == 1) p.says.delay_ms = now() - down;
        if (p.says.repeated < 11) continue;
        p.says.ten_ms = now() - down - p.says.delay_ms;
        break;
    }
    rt.print("\nlet go\n", .{});
    while (!p.idle()) _ = try p.next(10_000, false) orelse return fail("it was not let go", .{});
}

/// Ask a device what it is, and set it up if it is a keyboard.
fn device(m: *Machine, n: u8, sum: *Summary) !void {
    const p = try m.c.port(n);
    // Such a port needs no reset, and is not for keyboards.
    if (@backingInt(usb.Speed.super) <= @backingInt(p.speed())) return print("  port {d}: too fast for a keyboard, left alone\n", .{n});
    // Behind the memory of those that are kept.
    var d: Device = try .open(&m.c, n, m.keyboards.len);
    var keep = false;
    defer if (!keep) d.close();
    print("  port {d}: {x:0>4}:{x:0>4}, {s}, class {x:0>2}, endpoint 0 of {d} bytes, {d} bytes of descriptors\n", .{ n, d.about.vendor, d.about.product, d.speed.text(), d.about.class, d.packet, d.descriptors().len });
    var w: usb.Walk = .{ .all = d.descriptors() };
    while (w.next()) |x| if (usb.Interface.parse(x)) |i| print("    interface {d}.{d}: {x:0>2}.{x:0>2}.{x:0>2}\n", .{ i.number, i.alternate, i.class, i.subclass, i.protocol });
    const k = usb.findKeyboard(d.descriptors(), d.speed) orelse return print("    no keyboard, left alone\n", .{});
    sum.keyboards += 1;
    if (m.keyboards.isFull()) return print("    one keyboard more than there is room for, left alone\n", .{});
    try d.setUp(k);
    keep = true;
    m.says.keyboards[m.keyboards.len] = .{ .port = n, .speed = d.speed, .is = d.about, .packet = d.packet, .k = k };
    m.keyboards.add(d);
    m.says.set_up = m.keyboards.len;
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

    var irqs: irq.Interrupts = .{ .objects = &objects };
    var sum: Summary = .{};
    var working: usize = 0;
    var walk: Bus.Walk = .init(&config);
    while (try walk.next()) |f| {
        if (f.class != xhci.class) continue;
        sum.controllers += 1;
        print("controller {x:0>2}:{x:0>2}.{d}, {x:0>4}:{x:0>4}, {s} an IOMMU\n", .{ f.address.bus, f.address.dev, f.address.func, f.vendor, f.device, if (iommu == null) "without" else "behind" });
        if (most_controllers < sum.controllers) {
            fail("one more than there is room for, left alone", .{});
            continue;
        }
        const i = sum.controllers - 1;
        sum.list[i] = .{ .function = f };
        // The next one may still do.
        controller(&machines[working], &memories[i], i, &dev, &vspace, &config, &irqs, f, iommu, &sum, &sum.list[i]) catch |e| {
            fail("error.{s}", .{@errorName(e)});
            continue;
        };
        working += 1;
    }
    // All of them work by now: any keyboard will do.
    listen(machines[0..working], &sum) catch |e| fail("error.{s}", .{@errorName(e)});
    for (machines[0..working]) |*m| m.stop(&config, &irqs) catch |e| fail("error.{s}", .{@errorName(e)});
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
        for (x.keyboards[0..x.set_up]) |y| {
            print("  keyboard {x:0>4}:{x:0>4} in port {d}, {s}, endpoint 0 of {d} bytes", .{ y.is.vendor, y.is.product, y.port, y.speed.text(), y.packet });
            // How many QEMU's has is the host's business.
            if (options.paged) print(", {d} reports", .{y.reports});
            print("\n", .{});
            print("  configuration {d}, interface {d}, endpoint {x:0>2} of {d} bytes, interval {d}: every {d} us\n", .{ y.k.configuration, y.k.interface, y.k.endpoint, y.k.packet, y.k.interval, @as(u32, 125) << y.k.period(y.speed) });
        }
    }
    if (options.paged) if (sum.typed) |k| {
        print("reports: {d}, by {d} interrupts; without one: {d}; too short: {d}; too many keys: {d}; stopped: {d} times; keyboards gone: {d}\n", .{ k.reports, k.interrupts, k.unasked, k.short, k.trouble, k.restarts, k.gone });
        print("the line: {s}; held: told again {d} times, first after {d} ms, ten in {d} ms\n", .{ switch (k.line) {
            .not_asked => "not asked for",
            .nothing => "NOTHING WAS TYPED",
            .wrong => "wrong",
            .right => "right",
        }, k.repeated, k.delay_ms, k.ten_ms });
    };
    print("USB controllers: {d}, started: {d}, ports with a device: {d}, keyboards: {d}\n", .{ sum.controllers, sum.started, sum.devices, sum.keyboards });
    print("ZEL4-KEYBOARD-END failures={d}\n", .{failures});
    if (failures == 0) print("ZEL4-KEYBOARD-OK\n", .{});
}
