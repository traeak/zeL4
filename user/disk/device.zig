// SPDX-License-Identifier: BSD-2-Clause
//
// A disk as the one sees it who gives it to drivers (M14; a file of its own since M21
// step 5, for user/disk and user/init): finding its registers, making a driver process
// for it, and taking all back, whatever the driver is doing. Of what is on the disk
// nothing is known here.

const std = @import("std");
const sel4 = @import("sel4");
const mem = @import("mem");
const pci = @import("pci");
const dma = @import("dma");
const irq = @import("irq");
const proc = @import("proc");
const host = @import("host");
const virtio = @import("virtio");
const nvme = @import("nvme");
pub const msgs = @import("protocol.zig");
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;
const Ecam = host.Ecam;
const Bus = host.Bus;

/// Ticks of the time stamp counter in a second. To be set first.
pub var second: u64 = 0;

fn rdtsc() u64 {
    var hi: u32 = undefined;
    const lo = asm volatile ("rdtsc"
        : [lo] "={eax}" (-> u32),
          [hi] "={edx}" (hi),
    );
    return @as(u64, hi) << 32 | lo;
}

/// Some of the disk's registers, whole pages that nobody else has.
pub const Registers = struct {
    paddr: u64,
    data: []volatile u8,

    /// Map them here, at vaddr. The parent of a driver looks at them first, and
    /// gives them back before the driver gets them.
    pub fn map(dev: *mem.Device, paddr: u64, len: u64, vaddr: usize) !Registers {
        var at: u64 = 0;
        while (at < len) : (at += 4096) {
            const frame = try dev.pieces.take(paddr + at, 12);
            try dev.vspace.map(.from(frame), vaddr + at, t.seL4_AllRights, t.seL4_X86_Uncacheable);
        }
        return .{ .paddr = paddr, .data = @as([*]volatile u8, @ptrFromInt(vaddr))[0..len] };
    }

    pub fn giveBack(r: Registers, dev: *mem.Device) !void {
        try dev.pieces.giveBack(r.paddr, r.data.len);
    }
};

/// The regions of a disk that a driver needs, and where they are.
pub const Found = struct {
    function: pci.Function,
    regions: virtio.Regions,
    common: u64,
    notify: u64,
    own: u64,
    own_len: u32,
    msix: pci.Msix,
    table: pci.MsixTable,

    /// Refuses a disk that would go past the IOMMU, if there is one. Its driver
    /// can't be asked.
    pub fn get(dev: *mem.Device, config: *Ecam, f: pci.Function, iommu: bool) !Found {
        var room: [6]pci.Bar = undefined;
        const bars = try Bus.bars(config, f, &room);
        const r = try virtio.find(config, f, bars) orelse return error.NotVirtio;
        const own = r.device orelse return error.NoRegisters;
        const m = try Bus.msix(config, f, bars) orelse return error.NoMsix;
        const common = try grant(bars, r.common, m);
        const look = try Registers.map(dev, common, r.common.len, 0x5000_1000_0000);
        const offered = (virtio.Device{ .common = @ptrCast(@alignCast(look.data)), .notify = &.{}, .notify_step = 0 }).offers();
        try look.giveBack(dev);
        if (iommu and offered & virtio.feature.access_platform == 0) return error.PastTheIommu;
        return .{
            .function = f,
            .regions = r,
            .common = common,
            .notify = try grant(bars, r.notify, m),
            .own = try grant(bars, own, m),
            .own_len = own.len,
            .msix = m,
            .table = try host.mapTable(dev, bars, m),
        };
    }

    fn grant(bars: []const pci.Bar, r: virtio.Region, m: pci.Msix) !u64 {
        for (bars) |b| if (b.index == r.bar) return b.grant(r.offset, r.len, m);
        unreachable; // virtio.find looked
    }
};

pub const Clock = struct {
    pub fn ms(_: Clock, n: u64) void {
        pause(n * (second / 1000));
    }
};

pub fn pause(ticks: u64) void {
    const start = rdtsc();
    while (rdtsc() - start < ticks) asm volatile ("pause");
}

pub const Kind = enum { virtio, nvme };

/// The first disk of that kind, if there is one.
pub fn find(config: *Ecam, kind: Kind) !?pci.Function {
    return findNext(config, kind, 0);
}

/// The one after so many of that kind.
pub fn findNext(config: *Ecam, kind: Kind, before: usize) !?pci.Function {
    var left = before;
    var walk: Bus.Walk = .init(config);
    while (try walk.next()) |f| if (switch (kind) {
        .virtio => f.vendor == virtio.vendor and (f.device == 0x1042 or f.device == 0x1001),
        .nvme => f.class == nvme.class,
    }) {
        if (left == 0) return f;
        left -= 1;
    };
    return null;
}

/// A disk of either kind, as its driver's parent sees it.
pub const Target = struct {
    kind: Kind,
    function: pci.Function,
    msix: pci.Msix,
    table: pci.MsixTable,
    /// How much memory its driver has for its queues.
    queue_bytes: usize,
    /// The registers the driver gets. The first are those that say whether the
    /// disk is on.
    parts: [3]Part,
    n_parts: usize,
    /// For Start.
    notify_step: u64 = 0,

    const Part = struct { paddr: u64 = 0, len: u64 = 0, vaddr: usize = 0 };

    pub fn ofVirtio(found: *const Found) Target {
        const r = found.regions;
        return .{
            .kind = .virtio,
            .function = found.function,
            .msix = found.msix,
            .table = found.table,
            .queue_bytes = virtio.blk.bytes(msgs.queue_size),
            .parts = .{
                .{ .paddr = found.common, .len = r.common.len, .vaddr = msgs.common },
                .{ .paddr = found.notify, .len = r.notify.len, .vaddr = msgs.notify },
                .{ .paddr = found.own, .len = found.own_len, .vaddr = msgs.own },
            },
            .n_parts = 3,
            .notify_step = r.notify_step,
        };
    }

    pub fn ofNvme(dev: *mem.Device, config: *Ecam, f: pci.Function) !Target {
        var room: [6]pci.Bar = undefined;
        const bars = try Bus.bars(config, f, &room);
        const m = try Bus.msix(config, f, bars) orelse return error.NoMsix;
        const at = for (bars) |b| {
            if (b.index == 0) break try b.grant(0, nvme.registers_len, m);
        } else return error.NoRegisters;
        return .{
            .kind = .nvme,
            .function = f,
            .msix = m,
            .table = try host.mapTable(dev, bars, m),
            .queue_bytes = nvme.bytes,
            .parts = .{ .{ .paddr = at, .len = nvme.registers_len, .vaddr = msgs.common }, .{}, .{} },
            .n_parts = 1,
        };
    }

    pub fn look(d: *const Target, dev: *mem.Device) !Registers {
        return .map(dev, d.parts[0].paddr, d.parts[0].len, 0x5000_1000_0000);
    }

    /// What the disk says about being on: 0 after a reset.
    pub fn state(d: *const Target, r: Registers) u64 {
        return switch (d.kind) {
            .virtio => @as(*volatile virtio.Common, @ptrCast(@alignCast(r.data))).device_status,
            .nvme => @intFromBool(nvme.isOn(r.data)),
        };
    }
};

/// What drivers of one disk are made with, one after the other.
pub const Host = struct {
    dev: *mem.Device,
    vspace: *mem.VSpace,
    config: *Ecam,
    target: *const Target,
    irqs: *irq.Interrupts,
    space: ?*dma.Space,
    pool: *dma.Pool,
    /// For the client too, which has its own caps of it.
    data: dma.Buffer,

    /// Slots in use, but for what stays when a driver goes: paging structures,
    /// and the frames and I/O page tables that the pool and the space keep.
    fn held(h: *const Host, p: *const proc.Process) usize {
        const kept = h.pool.made + if (h.space) |s| s.n_tables else 0;
        var n = h.vspace.objects.slots.used - kept;
        for ([_]*const mem.VSpace{ h.vspace, &p.vspace }) |v| n -= v.pdpts + v.pds + v.pts;
        return n;
    }

    /// Make a driver. It does not run yet, and the disk reaches no memory.
    pub fn start(h: *const Host, o: Options) !Driver {
        const f = h.target.function;
        const objects = h.vspace.objects;
        var spawner: proc.Spawner = .{ .objects = objects, .vspace = h.vspace, .scratch = host.scratch };
        var d: Driver = undefined;
        d.process = try .create(&spawner, .{ .image = o.image, .endpoint = o.endpoint, .badge = o.badge, .fault_badge = o.fault_badge, .priority = o.priority, .arg = o.arg, .room = o.room });
        const p = &d.process;
        const before = h.held(p);
        for (h.target.parts[0..h.target.n_parts]) |r| try p.mapDevice(h.dev, r.paddr, r.len, r.vaddr);

        d.memory = try h.pool.alloc(h.target.queue_bytes, .{ .space = h.space }, .both);
        try h.pool.share(d.memory, &p.vspace, msgs.memory, d.memory_pages[0..pagesFor(h.target.queue_bytes)]);
        try h.pool.share(h.data, &p.vspace, msgs.data, &d.data_pages);

        d.n_is_its_own = o.n == null;
        d.notification = o.n orelse .from(try p.make(t.seL4_NotificationObject, 0));
        d.interrupt = try h.irqs.msi(f.address, irq.thisCore(), d.notification, msgs.badge_interrupt);
        try p.give(&spawner, d.notification.any(), msgs.slot_interrupt, t.seL4_CanRead, 0);
        try p.give(&spawner, o.service.any(), msgs.slot_service, t.seL4_CanRead, 0);
        try host.onlyEntry0(h.config, f, h.target.msix, h.target.table, d.interrupt.message);

        d.slots = h.held(p) - before;
        return d;
    }

    /// Have it run, and tell it what it asks for first. `ear` is where its parent hears
    /// it: expect(badge, label) is to wait for that message.
    pub fn run(h: *const Host, d: *Driver, ear: anytype, badge: Word, goes_wrong: struct { at: u64 = 0, target: u64 = 0 }) !void {
        const f = h.target.function;
        try d.process.start();
        try ear.expect(badge, msgs.label_start);
        // The disk has been reset, and knows no address of anyone's.
        _ = if (h.space) |s| try s.allow(h.config, f) else try Bus.allowAllMemory(h.config, f);
        const s: msgs.Start = .{
            .memory = d.memory.device,
            .data = h.data.device,
            .notify_len = h.target.parts[1].len,
            .notify_step = h.target.notify_step,
            .own_len = h.target.parts[2].len,
            .crash_at = goes_wrong.at,
            .target = goes_wrong.target,
        };
        const names = @typeInfo(msgs.Start).@"struct".field_names;
        inline for (names, 0..) |name, i| caps.setMR(i, @field(s, name));
        caps.reply(caps.message(0, names.len, 0));
    }

    /// Stop a driver and its disk, and take back all it had but the data,
    /// which are the client's. The disk forgets what it was asked.
    pub fn stop(h: *const Host, d: *Driver) !void {
        const f = h.target.function;
        const before = h.held(&d.process);
        try d.process.stop();
        try Bus.stop(h.config, f, .{ h.target.msix, h.target.table });
        if (!try Bus.reset(h.config, f, Clock{})) return error.NoReset;
        try h.irqs.release(d.interrupt);
        if (d.n_is_its_own) {
            try h.vspace.objects.cnode.revoke(d.notification.cptr(), 64);
            try d.process.vspace.free(d.notification.cptr());
        }
        for (h.target.parts[0..h.target.n_parts]) |r| try h.dev.pieces.giveBack(r.paddr, r.len);
        try h.pool.unshare(d.memory_pages[0..pagesFor(h.target.queue_bytes)]);
        try h.pool.unshare(&d.data_pages);
        if (!try h.pool.takeBack(&.{d.memory}, true)) return error.NotFree;
        d.slots -= before - h.held(&d.process);
        try d.process.deinit();
    }
};

/// What a driver gets, but for the disk.
pub const Options = struct {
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
    /// Where its clients call.
    service: caps.Endpoint,
};

/// A disk with all that outlives its drivers, for user/init. It stays where it is.
pub const Disk = struct {
    target: Target,
    space: ?dma.Space,
    pool: dma.Pool,
    h: Host,
    driver: Driver,
    has_driver: bool = false,
    /// The caps by which the data buffer is mapped into its client, one at a time.
    client_pages: [pagesFor(msgs.data_len)]Word,
    has_client: bool = false,

    io_map: [1]u64,
    io_frames: [64]Word,
    io_tables: [8]Word,
    pool_map: [1]u64,
    pool_frames: [64]Word,

    /// Look at its registers. What that takes stays.
    pub fn open(d: *Disk, m: *host.Machine, kind: Kind, f: pci.Function) !void {
        d.has_driver = false;
        d.has_client = false;
        d.target = switch (kind) {
            .virtio => .ofVirtio(&try Found.get(&m.dev, &m.config, f, m.iommu() != null)),
            .nvme => try .ofNvme(&m.dev, &m.config, f),
        };
        // The pieces that they are cut from stay, whoever has them.
        for (d.target.parts[0..d.target.n_parts]) |r| {
            var at: u64 = 0;
            while (at < r.len) : (at += 4096) _ = try m.dev.pieces.take(r.paddr + at, 12);
            try m.dev.pieces.giveBack(r.paddr, r.len);
        }
    }

    /// Take it from the firmware, which may have left it on, and make the memory for
    /// its drivers and its clients.
    pub fn prepare(d: *Disk, m: *host.Machine, number: usize) !void {
        const f = d.target.function;
        _ = try Bus.setCommand(&m.config, f, pci.command.memory, pci.command.bus_master);
        if (!try Bus.reset(&m.config, f, Clock{})) return error.NoReset;
        d.space = if (m.iommu()) |x| try .init(x, f.requester, 0x10_0000, &d.io_map, &d.io_frames, &d.io_tables) else null;
        d.pool = try .init(&m.vspace, 18, 0x5000_3000_0000 + (number << 18), &d.pool_map, &d.pool_frames);
        d.h = .{
            .dev = &m.dev,
            .vspace = &m.vspace,
            .config = &m.config,
            .target = &d.target,
            .irqs = &m.irqs,
            .space = if (d.space) |*s| s else null,
            .pool = &d.pool,
            .data = undefined,
        };
        d.h.data = try d.pool.alloc(msgs.data_len, .{ .space = d.h.space }, .both);
    }

    pub fn start(d: *Disk, o: Options) !void {
        d.driver = try d.h.start(o);
        d.has_driver = true;
        if (o.n) |n| try d.driver.process.tcb.bindNotification(n.any());
    }

    pub fn stop(d: *Disk) !void {
        if (!d.has_driver) return;
        d.has_driver = false;
        try d.h.stop(&d.driver);
    }

    /// Give all back. It has no driver and no client any more.
    pub fn finish(d: *Disk) !void {
        try d.pool.free(d.h.data);
        if (d.space) |*s| try s.deinit();
        d.pool.deinit();
    }

    /// Map the data buffer into a client.
    pub fn share(d: *Disk, p: *proc.Process, vaddr: usize) !void {
        if (d.has_client) return error.HasClient;
        try d.pool.share(d.h.data, &p.vspace, vaddr, &d.client_pages);
        d.has_client = true;
    }

    pub fn unshare(d: *Disk) !void {
        if (!d.has_client) return;
        d.has_client = false;
        try d.pool.unshare(&d.client_pages);
    }
};

pub const Driver = struct {
    process: proc.Process,
    /// Slots with what it was given; once it was stopped, how many of them are
    /// still in use.
    slots: usize,
    memory: dma.Buffer,
    /// The caps by which its two buffers are mapped into it.
    memory_pages: [@max(pagesFor(virtio.blk.bytes(msgs.queue_size)), pagesFor(nvme.bytes))]Word,
    data_pages: [pagesFor(msgs.data_len)]Word,
    notification: caps.Notification,
    n_is_its_own: bool,
    interrupt: irq.Interrupt,
};

pub fn pagesFor(len: usize) usize {
    return (len + dma.page - 1) / dma.page;
}
