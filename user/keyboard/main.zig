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
//   then, and built with `paged`, a line is to be typed, and a key to be held.
//   Step 4, processes: each controller's driver is one (driver.zig), which does
//   all that was said above but the first and the last, and the keys go to
//   another (client.zig), which has nothing of the controllers. While a key is held
//   its driver is stopped, and another one takes its place. In QEMU the first ones
//   also have the keyboard write where they may not, which an IOMMU stops.
//
// What is left here: finding the controllers, taking them from the firmware and
// resetting them, also after a driver, their interrupts, which registers and which
// memory a driver gets, and the MSI-X table, which none gets.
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
const proc = @import("proc");
const msgs = @import("protocol.zig");
const common = @import("common.zig");
const xhci = @import("xhci");
const options = @import("options");
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;

const Registers = common.Registers;
const usb = xhci.usb;
const print = common.print;
const fail = common.fail;

pub const panic = rt.panic;
/// A driver is started from deep inside, and the IOMMU's list of IDs is on it.
pub const rt_stack_size: usize = 1024 * 1024;

comptime {
    _ = rt;
}

fn expectEq(what: []const u8, got: u64, want: u64) void {
    print("{s}: {d}\n", .{ what, got });
    if (got != want) fail("expected {d}", .{want});
}

var slot_bits: [128]u64 = undefined;
var entries: [64]mem.Objects.Entry = undefined;
/// A controller's registers may be 256 pages, each a piece of its own.
var pieces: [2048]mem.Device.Pieces.Piece = undefined;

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

const driver_image = @embedFile("keyboard_driver_elf");
const client_image = @embedFile("keyboard_client_elf");

const pool_bits = 20;
const pool_pages = 1 << (pool_bits - 12);
const most_controllers = msgs.most_drivers;
var machines: [most_controllers]Machine = undefined;
/// Where children's frames are filled (proc.Spawner), and where a controller's
/// registers are looked at.
const scratch = 0x5000_4000_0000;
const registers_at = 0x5000_5000_0000;
/// The drivers', and the client's, which wait for each other by yielding.
const priority = 100;

/// What everything is made from, and who is told what.
const Host = struct {
    dev: *mem.Device,
    vspace: *mem.VSpace,
    config: *Ecam,
    irqs: *irq.Interrupts,
    iommu: ?*dma.Iommu,
    spawner: proc.Spawner,
    /// This one's, and the one that the drivers send keys to.
    ep: caps.Endpoint,
    keys: caps.Endpoint,
    troubles: Troubles = .{},

    /// The next message, but for those of trouble, which are counted.
    fn hear(h: *Host) caps.Received {
        while (true) {
            const m = h.ep.recv();
            if (m.info.get_label() != msgs.label_trouble) return m;
            h.troubles.add(@fromBackingInt(caps.getMR(0)), caps.getMR(1));
            caps.reply(caps.message(0, 0, 0));
        }
    }

    /// The next message, which must be this one.
    fn expect(h: *Host, badge: Word, label: Word) !void {
        const m = h.hear();
        if (m.badge == badge and m.info.get_label() == label) return;
        other(m);
        return error.WrongMessage;
    }

    fn other(m: caps.Received) void {
        fail("badge {d}, label 0x{x}: 0x{x} 0x{x} 0x{x}", .{ m.badge, m.info.get_label(), caps.getMR(0), caps.getMR(1), caps.getMR(2) });
    }
};

/// Badges on the parent's endpoint: of a driver, which has its number, and its
/// faults; and of the client.
fn badgeOf(number: usize) Word {
    return 2 * number + 1;
}
const badge_client = badgeOf(most_controllers);

const Troubles = struct {
    short: usize = 0,
    restarted: usize = 0,
    too_many: usize = 0,
    gone: usize = 0,
    failed: usize = 0,

    fn add(x: *Troubles, what: msgs.Trouble, code: u64) void {
        switch (what) {
            inline .short, .restarted, .too_many, .gone, .failed => |w| @field(x, @tagName(w)) += 1,
            // In the output, as it may be why no more keys come.
            .broken => fail("a driver can't go on, error {d}", .{code}),
            _ => fail("trouble {d}", .{@backingInt(what)}),
        }
    }
};

/// What the last lines say, so that one photograph has it.
const Summary = struct {
    controllers: usize = 0,
    started: usize = 0,
    devices: usize = 0,
    keyboards: usize = 0,
    troubles: Troubles = .{},
    done: ?msgs.Done = null,
    replaced: bool = false,
    list: [most_controllers]About = undefined,

    const About = struct {
        function: pci.Function,
        about: ?xhci.About = null,
        firmware: ?xhci.Firmware = null,
        keyboards: [msgs.most_keyboards]msgs.Keyboard = undefined,
        set_up: usize = 0,
        /// Keys that went down on each.
        keys: [msgs.most_keyboards]u64 = @splat(0),
    };
};

fn textOf(f: xhci.Firmware) []const u8 {
    return switch (f) {
        .none => "has no say in it",
        .without => "does not have it",
        .gave_it_up => "had it, and gave it up",
        .kept_it => "was asked, and still has it",
    };
}

/// A controller, and its driver while it has one.
const Machine = struct {
    number: usize,
    f: pci.Function,
    bar: pci.Bar,
    about: xhci.About,
    /// Null: it interrupts by its only message (MSI).
    msix: ?struct { pci.Msix, pci.MsixTable },
    says: *Summary.About,

    pool: dma.Pool,
    space: ?dma.Space,
    /// A page that no driver is given, nor its controller.
    ours: dma.Buffer,

    /// The driver's.
    process: proc.Process,
    buffer: dma.Buffer,
    shared: [pool_pages]Word,
    n: caps.Notification,
    interrupt: irq.Interrupt,
    target: u64,
    has_driver: bool = false,

    pool_map: [pool_pages / 64]u64,
    pool_frames: [pool_pages]Word,
    io_map: [pool_pages / 64]u64,
    io_frames: [pool_pages]Word,
    io_tables: [8]Word,

    fn to(m: *Machine) dma.Device {
        return .{ .space = if (m.space) |*x| x else null, .limits = .{ .address_bits = m.about.address_bits } };
    }

    fn sharedPages(m: *Machine) []Word {
        return m.shared[0 .. (m.about.bytes() + dma.page - 1) / dma.page];
    }

    /// The controller's registers, while no driver has them, but for the pages
    /// with the MSI-X table: who has that says where the interrupts go.
    fn look(m: *const Machine, h: *const Host) !Registers {
        var r: Registers = .{ .data = @as([*]volatile u8, @ptrFromInt(registers_at))[0..@min(m.bar.size, Registers.most)] };
        if (m.msix) |x| for ([_]pci.Msix.Place{ x[0].table, x[0].pending }, [_]u64{ x[0].tableLen(), x[0].pendingLen() }, &r.others) |p, len, *o| {
            if (p.bar == m.bar.index) o.* = .{ p.offset & ~@as(usize, 0xfff), p.offset + len + 0xfff & ~@as(usize, 0xfff) };
        };
        var at: usize = 0;
        while (at < r.data.len) : (at += 4096) {
            if (r.isOthers(at)) continue;
            const frame = try h.dev.pieces.take(m.bar.address + at, 12);
            try h.vspace.map(.from(frame), registers_at + at, t.seL4_AllRights, t.seL4_X86_Uncacheable);
        }
        return r;
    }

    fn lookedAt(m: *const Machine, h: *const Host, r: Registers) !void {
        var at: usize = 0;
        while (at < r.data.len) : (at += 4096) if (!r.isOthers(at)) try h.dev.pieces.giveBack(m.bar.address + at, 4096);
    }

    /// Whether a driver needs something of that page.
    fn needs(m: *const Machine, at: usize) bool {
        for (m.about.parts()) |p| if (p[0] < at + 4096 and at < p[1]) return true;
        return false;
    }

    /// Find out what there is, and take it from the firmware. It is stopped
    /// afterwards, and has no memory.
    fn find(m: *Machine, h: *Host) !void {
        var room: [6]pci.Bar = undefined;
        const bars = try Bus.bars(h.config, m.f, &room);
        m.bar = for (bars) |b| {
            if (b.index == 0) break b;
        } else return error.NoRegisters;
        if (!m.bar.hasOwnPages()) return error.NoRegisters;
        m.msix = null;
        if (try Bus.msix(h.config, m.f, bars)) |x| {
            m.msix = .{ x, .{
                .entries = x.entries,
                .table = @ptrCast(@alignCast(try h.dev.map(placeOf(bars, x.table), x.tableLen(), t.seL4_AllRights, t.seL4_X86_Uncacheable))),
                .pending = @ptrCast(@alignCast(try h.dev.map(placeOf(bars, x.pending), x.pendingLen(), t.seL4_AllRights, t.seL4_X86_Uncacheable))),
            } };
        } else if (try Bus.msi(h.config, m.f) == null) return error.NoInterrupt;
        _ = try Bus.setCommand(h.config, m.f, pci.command.memory, 0);

        const regs = try m.look(h);
        defer m.lookedAt(h, regs) catch |e| fail("registers: error.{s}", .{@errorName(e)});
        m.about = try .read(regs);
        const about = m.about;
        m.says.about = about;
        print("  xHCI {x}.{x}, {d} ports, {d} slots, {d} interrupters, {d} KiB of registers\n", .{ about.version >> 8, about.version >> 4 & 0xf, about.ports, about.slots, about.interrupters, m.bar.size / 1024 });
        print("  contexts of {d} bytes, addresses of {d} bits, pages it wants for itself: {d}\n", .{ @as(u32, if (about.wide_contexts) 64 else 32), about.address_bits, about.scratch });
        var pages: usize = 0;
        for (0..regs.data.len / 4096) |i| pages += @intFromBool(m.needs(i * 4096));
        if (m.msix) |x| {
            print("  it interrupts by MSI-X, entry 0 of {d}; its table is in BAR {d} at 0x{x}\n", .{ x[0].entries, x[0].table.bar, x[0].table.offset });
        } else print("  it interrupts by MSI\n", .{});
        print("  pages of registers that its driver gets: {d} of {d}\n", .{ pages, regs.data.len / 4096 });
        for (0..regs.data.len / 4096) |i| if (m.needs(i * 4096)) {
            _ = try m.grant(i * 4096);
        };
        var it = xhci.lists(regs, about);
        while (try it.next()) |e| {
            print("  list {d} at 0x{x}: {x:0>8}", .{ e.id, e.at, e.word });
            for (1..3) |i| if (e.at + 4 * i + 4 <= regs.len()) print(" {x:0>8}", .{regs.read(e.at + 4 * i)});
            print("\n", .{});
        }

        const firmware = try xhci.takeOver(regs, about);
        m.says.firmware = firmware;
        print("  the firmware: {s}\n", .{textOf(firmware)});
        try xhci.reset(regs, about);
        // The firmware may have left this on. It has nothing to reach yet.
        _ = try Bus.setCommand(h.config, m.f, 0, pci.command.bus_master);
        print("  stopped and reset\n", .{});
    }

    fn placeOf(bars: []const pci.Bar, p: pci.Msix.Place) u64 {
        for (bars) |b| if (b.index == p.bar) return b.address + p.offset;
        unreachable; // Bus.msix has looked
    }

    fn grant(m: *const Machine, at: usize) !u64 {
        return m.bar.grant(at, 4096, if (m.msix) |x| x[0] else null);
    }

    /// The memory for its drivers, one after the other.
    fn prepare(m: *Machine, h: *Host) !void {
        m.space = if (h.iommu) |x| try .init(x, m.f.requester, 0x10_0000, &m.io_map, &m.io_frames, &m.io_tables) else null;
        m.pool = try .init(h.vspace, pool_bits, 0x5000_2000_0000 + (m.number << pool_bits), &m.pool_map, &m.pool_frames);
        m.ours = try m.pool.alloc(dma.page, .{}, .both);
        @memset(m.ours.cpu, 0x5a);
    }

    fn finish(m: *Machine) !void {
        try m.pool.free(m.ours);
        expectEq("  pages still in use", m.pool.range.used, 0);
        if (m.space) |*x| try x.deinit();
        m.pool.deinit();
    }

    /// A driver, and wait until it listens. If this fails there is none.
    fn start(m: *Machine, h: *Host, first: bool) !msgs.Ready {
        const objects = h.vspace.objects;
        m.process = try .create(&h.spawner, .{ .image = driver_image, .endpoint = h.ep, .badge = badgeOf(m.number), .fault_badge = badgeOf(m.number) + 1, .priority = priority });
        const p = &m.process;
        const len = @min(m.bar.size, Registers.most);
        for (0..len / 4096) |i| if (m.needs(i * 4096)) try p.mapDevice(h.dev, try m.grant(i * 4096), 4096, msgs.registers + i * 4096);
        m.buffer = try m.pool.alloc(m.about.bytes(), m.to(), .both);
        try m.pool.share(m.buffer, &p.vspace, msgs.memory, m.sharedPages());
        m.n = .from(try objects.alloc(t.seL4_NotificationObject, 0));
        m.interrupt = try h.irqs.msi(m.f.address, irq.thisCore(), m.n, 1);
        try p.give(&h.spawner, m.n.any(), msgs.slot_interrupt, t.seL4_CanRead, 0);
        // To send keys, and no more: not to be answered either.
        try p.give(&h.spawner, h.keys.any(), msgs.slot_client, t.seL4_CanWrite, m.number + 1);
        if (m.msix) |x| {
            const msix, const table = x;
            try Bus.setMsix(h.config, m.f, msix, .masked);
            table.maskAll();
            table.set(0, m.interrupt.message);
            table.mask(0, false);
            try Bus.setMsix(h.config, m.f, msix, .on);
        } else try Bus.enableMsi(h.config, m.f, (try Bus.msi(h.config, m.f)).?, m.interrupt.message);

        m.has_driver = true;
        return m.run(h, first) catch |e| {
            try m.stop(h);
            return e;
        };
    }

    fn run(m: *Machine, h: *Host, first: bool) !msgs.Ready {
        const badge = badgeOf(m.number);
        try m.process.start();
        try h.expect(badge, msgs.label_start);
        // The controller was reset, and knows no address of anyone's.
        _ = if (m.space) |*x| try x.allow(h.config, m.f) else try Bus.allowAllMemory(h.config, m.f);
        m.target = if (first and !options.paged) m.ours.device else 0;
        common.put(0, @as(msgs.Start, .{
            .address = m.buffer.device,
            .memory_len = m.buffer.cpu.len,
            .registers_len = @min(m.bar.size, Registers.most),
            .ticks = common.ticks,
            .paged = @intFromBool(common.paged),
            .lines = common.lines,
            .quiet = @intFromBool(!first),
            .target = m.target,
        }));
        caps.reply(caps.message(0, common.words(msgs.Start), 0));
        try h.expect(badge, msgs.label_ready);
        const ready = common.get(msgs.Ready, 0);
        common.lines = ready.lines;
        common.failures += ready.failures;
        if (msgs.most_keyboards < ready.set_up) return error.BadMessage;
        m.says.set_up = ready.set_up;
        for (m.says.keyboards[0..ready.set_up], 0..) |*k, i| k.* = common.get(msgs.Keyboard, common.words(msgs.Ready) + i * common.words(msgs.Keyboard));
        caps.reply(caps.message(0, 0, 0));
        return ready;
    }

    /// Stop the driver, wherever it is, and then the controller, and take back
    /// all it had.
    fn stop(m: *Machine, h: *Host) !void {
        const objects = h.vspace.objects;
        if (!m.has_driver) return;
        m.has_driver = false;
        try m.process.stop();
        for (0..@min(m.bar.size, Registers.most) / 4096) |i| if (m.needs(i * 4096)) try h.dev.pieces.giveBack(try m.grant(i * 4096), 4096);
        const regs = try m.look(h);
        // Whatever came of it: from here on it reaches no memory, and interrupts nobody.
        const stopped = xhci.reset(regs, m.about);
        try Bus.stop(h.config, m.f, if (m.msix) |x| .{ x[0], x[1] } else null);
        try m.lookedAt(h, regs);
        try h.irqs.release(m.interrupt);
        try objects.cnode.revoke(m.n.cptr(), 64);
        try objects.free(m.n.cptr());
        // Without an IOMMU it has the addresses until it was reset.
        try stopped;
        try m.pool.unshare(m.sharedPages());
        try m.pool.free(m.buffer);
    }

    /// What the first driver had the keyboard write into our page.
    fn stray(m: *Machine) void {
        if (m.target == 0 or m.says.set_up == 0) return;
        const changed = m.ours.cpu.len - std.mem.count(u8, @volatileCast(m.ours.cpu), "\x5a");
        expectEq("  bytes its first driver had written where it may not", changed, if (m.space == null) usb.About.bytes else 0);
        @memset(m.ours.cpu, 0x5a);
        m.target = 0;
    }

    fn name(m: *const Machine) void {
        const a = m.f.address;
        print("{x:0>2}:{x:0>2}.{d}: ", .{ a.bus, a.dev, a.func });
    }
};

/// The client gets the keys of all keyboards, until it is through.
fn typing(h: *Host, all: []Machine, sum: *Summary) !void {
    var client: proc.Process = try .create(&h.spawner, .{
        .image = client_image,
        .endpoint = h.ep,
        .badge = badge_client,
        .fault_badge = badge_client + 1,
        .priority = priority,
        .arg = common.ticks << 1 | @intFromBool(!options.paged),
    });
    try client.give(&h.spawner, h.keys.any(), msgs.slot_keys, t.seL4_CanRead, 0);
    try client.start();
    defer client.stop() catch |e| fail("the client: error.{s}", .{@errorName(e)});
    while (true) {
        const m = h.hear();
        if (m.badge != badge_client) {
            Host.other(m);
            if (m.badge == badge_client + 1) return error.ClientFailed;
            // A driver's fault. The others go on, and the client does not wait forever.
            continue;
        }
        switch (m.info.get_label()) {
            msgs.label_held => {
                const which = caps.getMR(0);
                if (all.len <= which or sum.replaced) return error.BadMessage;
                sum.replaced = true;
                try replace(h, &all[which]);
            },
            msgs.label_done => {
                sum.done = common.get(msgs.Done, 0);
                for (all) |*x| for (&x.says.keys, 0..) |*k, i| {
                    k.* = caps.getMR(common.words(msgs.Done) + x.number * msgs.most_keyboards + i);
                };
                return;
            },
            else => {
                Host.other(m);
                return error.WrongMessage;
            },
        }
    }
}

/// Another driver for a controller whose first one has a key that is down. The
/// client waits for its first message meanwhile, and prints nothing.
fn replace(h: *Host, m: *Machine) !void {
    const had = m.says.set_up;
    try m.stop(h);
    m.name();
    print("its driver was stopped\n", .{});
    m.stray();
    const ready = try m.start(h, false);
    expectEq("  another one has started; keyboards it found", ready.set_up, had);
}

/// A driver for a controller, which goes on until it is stopped.
fn controller(m: *Machine, h: *Host, sum: *Summary) !void {
    try m.find(h);
    try m.prepare(h);
    const ready = m.start(h, true) catch |e| {
        m.finish() catch |x| fail("error.{s}", .{@errorName(x)});
        return e;
    };
    sum.started += ready.started;
    sum.devices += ready.devices;
    sum.keyboards += ready.keyboards;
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
    var h: Host = .{
        .dev = &dev,
        .vspace = &vspace,
        .config = &config,
        .irqs = &irqs,
        .iommu = iommu,
        .spawner = .{ .objects = &objects, .vspace = &vspace, .scratch = scratch },
        .ep = .from(try objects.alloc(t.seL4_EndpointObject, 0)),
        .keys = .from(try objects.alloc(t.seL4_EndpointObject, 0)),
    };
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
        const says = &sum.list[sum.controllers - 1];
        says.* = .{ .function = f };
        // The next one may still do.
        const m = &machines[working];
        m.number = working;
        m.f = f;
        m.says = says;
        m.has_driver = false;
        controller(m, &h, &sum) catch |e| {
            fail("error.{s}", .{@errorName(e)});
            continue;
        };
        working += 1;
    }
    const all = machines[0..working];
    // All of them work by now: any keyboard will do.
    var any = false;
    for (all) |*m| any = any or m.says.set_up != 0;
    if (any) {
        // No pause may come while a key is held.
        common.lines = 0;
        typing(&h, all, &sum) catch |e| fail("error.{s}", .{@errorName(e)});
        // What is said from here on has to be in one photograph.
        common.lines = 0;
    }
    for (all) |*m| {
        const had = m.has_driver;
        m.stop(&h) catch |e| {
            // Its memory may still be the controller's.
            fail("error.{s}", .{@errorName(e)});
            continue;
        };
        m.name();
        print("{s}\n", .{if (had) "stopped again" else "it had no driver any more"});
        m.stray();
        m.finish() catch |e| fail("error.{s}", .{@errorName(e)});
    }
    if (sum.controllers != 0) expectEq("registers someone still has", dev.pieces.countTaken(), 0);
    if (iommu) |x| expectEq("requester IDs still taken", x.ids.count(), 0);
    sum.troubles = h.troubles;
    return sum;
}

/// What the client says of it all.
fn judge(sum: *const Summary) void {
    const d = sum.done orelse return;
    if (d.bad + d.odd != 0) fail("{d} messages that were none, {d} keys that were down already, or not", .{ d.bad, d.odd });
    const q = sum.troubles;
    if (q.failed != 0) fail("{d} keyboards failed", .{q.failed});
    if (!options.paged and q.short + q.restarted + q.gone != 0) fail("{d} reports too short, stopped {d} times, {d} keyboards gone", .{ q.short, q.restarted, q.gone });
    // On a real machine there may be nobody to type.
    if (d.line == @backingInt(msgs.Line.nothing)) {
        if (!options.paged) fail("no line was typed", .{});
        return;
    }
    if (d.line != @backingInt(msgs.Line.right)) fail("the line was not typed", .{});
    if (!sum.replaced) fail("no key was held", .{});
    if (sum.replaced and d.released == 0) fail("no key was down when its driver was stopped", .{});
}

pub fn main(bi: *const t.seL4_BootInfo) void {
    const mhz: u64 = if (extra(bi, t.SEL4_BOOTINFO_HEADER_X86_TSC_FREQ)) |b| std.mem.readInt(u32, b[0..4], .little) else 3000;
    common.ticks = mhz * 1000;
    common.paged = options.paged;
    print("ZEL4-KEYBOARD-BEGIN\n", .{});
    const sum: Summary = run(bi) catch |e| sum: {
        fail("error.{s}", .{@errorName(e)});
        break :sum .{};
    };
    judge(&sum);
    for (sum.list[0..@min(sum.controllers, sum.list.len)]) |*x| {
        const a = x.function.address;
        print("{x:0>2}:{x:0>2}.{d}, {x:0>4}:{x:0>4}: ", .{ a.bus, a.dev, a.func, x.function.vendor, x.function.device });
        if (x.about) |y| print("contexts of {d} bytes, {d} pages for itself", .{ @as(u32, if (y.wide_contexts) 64 else 32), y.scratch });
        if (x.firmware) |y| print(", the firmware {s}", .{textOf(y)});
        print("\n", .{});
        for (x.keyboards[0..x.set_up], x.keys[0..x.set_up]) |y, keys| {
            const speed: usb.Speed = @fromBackingInt(@as(u4, @truncate(y.speed)));
            print("  keyboard {x:0>4}:{x:0>4} in port {d}, {s}, endpoint 0 of {d} bytes: {d} keys\n", .{ y.vendor, y.product, y.port, speed.text(), y.first_packet, keys });
            print("  configuration {d}, interface {d}, endpoint {x:0>2} of {d} bytes, interval {d}\n", .{ y.configuration, y.interface, y.endpoint, y.packet, y.interval });
        }
    }
    const q = sum.troubles;
    // How often a keyboard says that is the host's business.
    if (options.paged) print("reports too short: {d}; too many keys: {d}; stopped: {d} times; keyboards gone: {d}, failed: {d}\n", .{ q.short, q.too_many, q.restarted, q.gone, q.failed });
    if (sum.done) |d| {
        print("the line: {s}; held: told again {d} times", .{ switch (@as(msgs.Line, @fromBackingInt(d.line))) {
            .nothing => "NOTHING WAS TYPED",
            .wrong => "wrong",
            .right => "right",
            _ => "?",
        }, d.repeated });
        if (options.paged) print(", first after {d} ms, ten in {d} ms", .{ d.delay_ms, d.ten_ms });
        print("\nits driver replaced: {s}; keys let go then: {d}; lines after that: {d}, with {d} characters\n", .{ if (sum.replaced) "yes" else "no", d.released, d.lines, d.characters });
    }
    print("USB controllers: {d}, started: {d}, ports with a device: {d}, keyboards: {d}\n", .{ sum.controllers, sum.started, sum.devices, sum.keyboards });
    print("ZEL4-KEYBOARD-END failures={d}\n", .{common.failures});
    if (common.failures == 0) print("ZEL4-KEYBOARD-OK\n", .{});
}
