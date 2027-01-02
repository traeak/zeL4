// SPDX-License-Identifier: BSD-2-Clause
//
// A USB controller as the one sees it who gives it to drivers (M20 step 4; M21
// step 2, for user/keyboard and user/init): finding out what there is, taking it
// from the firmware, handing it to a driver process, and taking all back, whatever
// the driver is doing. Of keys nothing is known here.

const std = @import("std");
const sel4 = @import("sel4");
const pci = @import("pci");
const dma = @import("dma");
const irq = @import("irq");
const proc = @import("proc");
const host = @import("host");
const xhci = @import("xhci");
pub const msgs = @import("protocol.zig");
pub const common = @import("common.zig");
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;

const Registers = common.Registers;
const print = common.print;
const fail = common.fail;
const Bus = host.Bus;

const pool_bits = 20;
const pool_pages = 1 << (pool_bits - 12);
/// Where a controller's registers are looked at.
const registers_at = 0x5000_5000_0000;

pub fn textOf(f: xhci.Firmware) []const u8 {
    return switch (f) {
        .none => "has no say in it",
        .without => "does not have it",
        .gave_it_up => "had it, and gave it up",
        .kept_it => "was asked, and still has it",
    };
}

/// What a driver gets, but for the controller.
pub const Driver = struct {
    image: []const u8,
    /// Its parent's.
    endpoint: caps.Endpoint,
    badge: Word,
    fault_badge: Word,
    priority: Word,
    arg: Word = 0,
    /// Bytes beyond its image (proc.Config.room).
    room: usize = 64 * 4096,
    /// What it waits on, which its parent signals too; or null, for one of its own.
    n: ?caps.Notification = null,
    /// What else it gets, such as where its keys go.
    gives: []const Give,
};

pub const Give = struct { slot: Word, cap: caps.CPtr, rights: t.seL4_CapRights_t, badge: Word };

/// What a driver is told when it starts, but for what the controller knows.
pub const Told = struct {
    ticks: u64,
    paged: bool = false,
    lines: u64 = 0,
    quiet: bool = false,
    target: u64 = 0,
};

pub const Found = struct {
    ready: msgs.Ready,
    keyboards: [msgs.most_keyboards]msgs.Keyboard = undefined,
};

/// A controller, and its driver while it has one.
pub const Controller = struct {
    /// Among those that work.
    number: usize,
    f: pci.Function,
    bar: pci.Bar,
    about: xhci.About,
    /// Whether `about` is known, and who had it: null until find knows.
    known: bool,
    firmware: ?xhci.Firmware,
    /// Null: it interrupts by its only message (MSI).
    msix: ?struct { pci.Msix, pci.MsixTable },

    pool: dma.Pool,
    space: ?dma.Space,

    /// The driver's.
    process: proc.Process,
    buffer: dma.Buffer,
    shared: [pool_pages]Word,
    n: caps.Notification,
    n_is_its_own: bool,
    interrupt: irq.Interrupt,
    has_driver: bool = false,

    pool_map: [pool_pages / 64]u64,
    pool_frames: [pool_pages]Word,
    io_map: [pool_pages / 64]u64,
    io_frames: [pool_pages]Word,
    io_tables: [8]Word,

    fn to(m: *Controller) dma.Device {
        return .{ .space = if (m.space) |*x| x else null, .limits = .{ .address_bits = m.about.address_bits } };
    }

    fn sharedPages(m: *Controller) []Word {
        return m.shared[0 .. (m.about.bytes() + dma.page - 1) / dma.page];
    }

    /// The controller's registers, while no driver has them, but for the pages
    /// with the MSI-X table: who has that says where the interrupts go.
    fn look(m: *const Controller, h: *host.Machine) !Registers {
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

    fn lookedAt(m: *const Controller, h: *host.Machine, r: Registers) !void {
        var at: usize = 0;
        while (at < r.data.len) : (at += 4096) if (!r.isOthers(at)) try h.dev.pieces.giveBack(m.bar.address + at, 4096);
    }

    /// Whether a driver needs something of that page.
    fn needs(m: *const Controller, at: usize) bool {
        for (m.about.parts()) |p| if (p[0] < at + 4096 and at < p[1]) return true;
        return false;
    }

    /// Find out what there is, and take it from the firmware. It is stopped
    /// afterwards, and has no memory.
    pub fn find(m: *Controller, h: *host.Machine) !void {
        m.known = false;
        m.firmware = null;
        var room: [6]pci.Bar = undefined;
        const bars = try Bus.bars(&h.config, m.f, &room);
        m.bar = for (bars) |b| {
            if (b.index == 0) break b;
        } else return error.NoRegisters;
        if (!m.bar.hasOwnPages()) return error.NoRegisters;
        m.msix = null;
        if (try Bus.msix(&h.config, m.f, bars)) |x| {
            m.msix = .{ x, try host.mapTable(&h.dev, bars, x) };
        } else if (try Bus.msi(&h.config, m.f) == null) return error.NoInterrupt;
        _ = try Bus.setCommand(&h.config, m.f, pci.command.memory, 0);

        const regs = try m.look(h);
        defer m.lookedAt(h, regs) catch |e| fail("registers: error.{s}", .{@errorName(e)});
        m.about = try .read(regs);
        m.known = true;
        const about = m.about;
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
        m.firmware = firmware;
        print("  the firmware: {s}\n", .{textOf(firmware)});
        try xhci.reset(regs, about);
        // The firmware may have left this on. It has nothing to reach yet.
        _ = try Bus.setCommand(&h.config, m.f, 0, pci.command.bus_master);
        print("  stopped and reset\n", .{});
    }

    fn grant(m: *const Controller, at: usize) !u64 {
        return m.bar.grant(at, 4096, if (m.msix) |x| x[0] else null);
    }

    /// The memory for its drivers, one after the other.
    pub fn prepare(m: *Controller, h: *host.Machine) !void {
        m.space = if (h.iommu()) |x| try .init(x, m.f.requester, 0x10_0000, &m.io_map, &m.io_frames, &m.io_tables) else null;
        m.pool = try .init(&h.vspace, pool_bits, 0x5000_2000_0000 + (m.number << pool_bits), &m.pool_map, &m.pool_frames);
    }

    /// Give that back. The controller was stopped.
    pub fn finish(m: *Controller) !void {
        if (m.space) |*x| try x.deinit();
        m.pool.deinit();
    }

    /// Make a driver. It does not run yet, and the controller reaches no memory.
    pub fn start(m: *Controller, h: *host.Machine, d: Driver) !void {
        var spawner = h.spawner();
        m.process = try .create(&spawner, .{ .image = d.image, .endpoint = d.endpoint, .badge = d.badge, .fault_badge = d.fault_badge, .priority = d.priority, .arg = d.arg, .room = d.room });
        const p = &m.process;
        for (0..@min(m.bar.size, Registers.most) / 4096) |i| if (m.needs(i * 4096)) try p.mapDevice(&h.dev, try m.grant(i * 4096), 4096, msgs.registers + i * 4096);
        m.buffer = try m.pool.alloc(m.about.bytes(), m.to(), .both);
        try m.pool.share(m.buffer, &p.vspace, msgs.memory, m.sharedPages());
        m.n_is_its_own = d.n == null;
        m.n = d.n orelse .from(try p.make(t.seL4_NotificationObject, 0));
        m.interrupt = try h.irqs.msi(m.f.address, irq.thisCore(), m.n, msgs.badge_interrupt);
        try p.give(&spawner, m.n.any(), msgs.slot_interrupt, t.seL4_CanRead, 0);
        for (d.gives) |g| try p.give(&spawner, g.cap, g.slot, g.rights, g.badge);
        if (m.msix) |x| {
            try host.onlyEntry0(&h.config, m.f, x[0], x[1], m.interrupt.message);
        } else try Bus.enableMsi(&h.config, m.f, (try Bus.msi(&h.config, m.f)).?, m.interrupt.message);
        m.has_driver = true;
    }

    /// Have it run, and wait until it listens to its keyboards. `ear` is where its
    /// parent hears it: expect(badge, label) is to wait for that message.
    pub fn run(m: *Controller, h: *host.Machine, ear: anytype, badge: Word, told: Told) !Found {
        try m.process.start();
        try ear.expect(badge, msgs.label_start);
        // The controller was reset, and knows no address of anyone's.
        _ = if (m.space) |*x| try x.allow(&h.config, m.f) else try Bus.allowAllMemory(&h.config, m.f);
        common.put(0, @as(msgs.Start, .{
            .address = m.buffer.device,
            .memory_len = m.buffer.cpu.len,
            .registers_len = @min(m.bar.size, Registers.most),
            .ticks = told.ticks,
            .paged = @intFromBool(told.paged),
            .lines = told.lines,
            .quiet = @intFromBool(told.quiet),
            .target = told.target,
        }));
        caps.reply(caps.message(0, common.words(msgs.Start), 0));
        try ear.expect(badge, msgs.label_ready);
        var found: Found = .{ .ready = common.get(msgs.Ready, 0) };
        if (msgs.most_keyboards < found.ready.set_up) return error.BadMessage;
        for (found.keyboards[0..found.ready.set_up], 0..) |*k, i| k.* = common.get(msgs.Keyboard, common.words(msgs.Ready) + i * common.words(msgs.Keyboard));
        caps.reply(caps.message(0, 0, 0));
        return found;
    }

    /// Stop the driver, wherever it is, and then the controller, and take back
    /// all it had.
    pub fn stop(m: *Controller, h: *host.Machine) !void {
        if (!m.has_driver) return;
        m.has_driver = false;
        try m.process.stop();
        for (0..@min(m.bar.size, Registers.most) / 4096) |i| if (m.needs(i * 4096)) try h.dev.pieces.giveBack(try m.grant(i * 4096), 4096);
        const regs = try m.look(h);
        // Whatever came of it: from here on it reaches no memory, and interrupts nobody.
        const stopped = xhci.reset(regs, m.about);
        try Bus.stop(&h.config, m.f, if (m.msix) |x| .{ x[0], x[1] } else null);
        try m.lookedAt(h, regs);
        try h.irqs.release(m.interrupt);
        if (m.n_is_its_own) try h.objects.cnode.revoke(m.n.cptr(), 64);
        // Without an IOMMU it has the addresses until it was reset.
        try stopped;
        try m.pool.unshare(m.sharedPages());
        try m.pool.free(m.buffer);
        try m.process.deinit();
    }

    pub fn name(m: *const Controller) void {
        const a = m.f.address;
        print("{x:0>2}:{x:0>2}.{d}: ", .{ a.bus, a.dev, a.func });
    }
};
