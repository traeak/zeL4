// SPDX-License-Identifier: BSD-2-Clause
//
// Memory that a device reads and writes (M13). A Pool is one untyped, made
// into frames in order, so that a buffer of several pages is in one piece for
// the device too. Buffers have whole pages.
//
// Where there is an IOMMU, a device has a Space: I/O addresses, at which it
// finds its buffers and nothing else. Without one it uses physical addresses
// and nothing keeps it to its buffers: its driver is trusted with all of
// memory (PLAN.md, M13). Who uses a buffer can't tell which it is.
//
// The memory is mapped cached: a PCI device sees what the caches hold.

const std = @import("std");
const sel4 = @import("sel4");
const caps = sel4.caps;
const t = sel4.types;
const mem = @import("mem");
const pci = @import("pci");
const pages = @import("pages.zig");
const cast = sel4.cast;

const Word = caps.Word;

pub const Limits = pages.Limits;
pub const page = pages.page;

pub const Error = mem.Error || pages.Error || error{
    /// Another Space is for devices whose DMA seems to come from there.
    Taken,
    /// The I/O page tables don't fit in what the caller gave.
    OutOfTables,
    /// Every domain number is in use.
    OutOfDomains,
};

/// What a device may do with a buffer. Only an IOMMU sees to it.
pub const Access = enum { read, write, both };

/// Who a buffer is for.
pub const Device = struct {
    limits: Limits = .{},
    /// Null: it uses physical addresses.
    space: ?*Space = null,
};

pub const Buffer = struct {
    /// Volatile: the device changes it.
    cpu: []align(page) volatile u8,
    /// Where the device finds it.
    device: u64,
    /// The first of its pages in the pool.
    first: usize,
    /// Where it is mapped for the device, and the first page there.
    space: ?*Space,
    io_first: usize = 0,
};

pub const Pool = struct {
    vspace: *mem.VSpace,
    untyped: caps.Untyped,
    size_bits: u6,
    range: pages.Range,
    /// The frames' caps, a page each.
    frames: []Word,
    /// Where the pool is for the CPU.
    vaddr: usize,
    /// Pages below these have a frame, and are mapped.
    made: usize = 0,
    mapped: usize = 0,

    /// A pool of 2^size_bits bytes, which will be mapped at vaddr as it is
    /// used. The caller provides a bit and a word for each page.
    pub fn init(vspace: *mem.VSpace, size_bits: u6, vaddr: usize, bits: []u64, frames: []Word) Error!Pool {
        if (size_bits < t.seL4_PageBits) return error.InvalidArgument;
        const count = @as(usize, 1) << (size_bits - t.seL4_PageBits);
        if (frames.len < count or bits.len * 64 < count or vaddr & (page - 1) != 0) return error.InvalidArgument;
        var p: Pool = .{
            .vspace = vspace,
            .untyped = .from(try vspace.objects.takeMemory(size_bits)),
            .size_bits = size_bits,
            .range = undefined,
            .frames = frames[0..count],
            .vaddr = vaddr,
        };
        // Where it is, only a frame can tell.
        errdefer p.deinit();
        try p.grow(1);
        p.range = .init(try caps.X86_Page.from(frames[0]).getAddress(), count, bits);
        return p;
    }

    /// Give the memory and the slots back. No device may use it any more: it may
    /// be anyone's next.
    pub fn deinit(p: *Pool) void {
        const objects = p.vspace.objects;
        // If this fails, what is left is lost, and stays in its slots.
        objects.giveMemory(p.untyped.cptr(), p.size_bits) catch return;
        for (p.frames[0..p.made]) |f| objects.slots.free(f);
    }

    /// Have the first n pages made and mapped. If that fails, it goes on from
    /// there next time.
    fn grow(p: *Pool, n: usize) Error!void {
        const objects = p.vspace.objects;
        while (p.made < n) : (p.made += 1) {
            const slot = objects.slots.alloc() orelse return error.OutOfSlots;
            errdefer objects.slots.free(slot);
            // Nothing else is made from the untyped, so this is page `made`.
            try p.untyped.retype(t.seL4_X86_4K, 0, objects.cnode, 0, 0, slot, 1);
            p.frames[p.made] = slot;
        }
        while (p.mapped < n) : (p.mapped += 1) {
            try p.vspace.map(.from(p.frames[p.mapped]), p.vaddr + p.mapped * page, t.seL4_ReadWrite, t.seL4_X86_Default_VMAttributes);
        }
    }

    /// A buffer of zeros that the device can use.
    pub fn alloc(p: *Pool, len: usize, d: Device, access: Access) Error!Buffer {
        // With a Space the limits are for its addresses, not for these.
        const first = try p.range.alloc(len, if (d.space == null) d.limits else .{});
        errdefer p.range.free(first, len);
        const n = cast(usize, pages.Range.pages(len));
        try p.grow(first + n);
        const start: [*]align(page) volatile u8 = @ptrFromInt(p.vaddr + first * page);
        // All of its last page: what is there was somebody else's.
        @memset(start[0 .. n * page], 0);
        var b: Buffer = .{ .cpu = start[0..len], .device = p.range.address(first), .first = first, .space = d.space };
        if (d.space) |s| {
            b.io_first = try s.map(p.frames[first..][0..n], len, d.limits, access);
            b.device = s.range.address(b.io_first);
        }
        return b;
    }

    /// Give a buffer back. With a Space the device can't reach it from now on.
    /// Without one it must not use it any more.
    pub fn free(p: *Pool, b: Buffer) Error!void {
        if (b.space) |s| try s.unmap(b.io_first, b.cpu.len);
        p.range.free(b.first, b.cpu.len);
    }

    /// Take back all buffers of someone who is gone, from one device that has
    /// been stopped (pci.Bus.stop). With a Space they are free from now on,
    /// unless the device keeps translations, as QEMU's virtio-gpu does for
    /// memory attached to it: such a one has to be reset with a Space too.
    /// Without one the device still has their addresses, and goes on there as
    /// soon as it is a bus master again. So they stay taken until it was
    /// reset, by pci.Bus.reset or by its next driver: false until then, and
    /// the caller asks again.
    pub fn takeBack(p: *Pool, buffers: []const Buffer, was_reset: bool) Error!bool {
        if (!was_reset) for (buffers) |b| {
            if (b.space == null) return false;
        };
        for (buffers) |b| try p.free(b);
        return true;
    }

    /// Map a buffer into another address space too, a process's, at vaddr.
    /// The process gets no cap of it. The caller provides a word for each
    /// page, and gives them to unshare before the buffer is given back.
    /// Nothing may be there: the kernel would put the buffer in its place.
    pub fn share(p: *Pool, b: Buffer, to: *mem.VSpace, vaddr: usize, shared: []Word) Error!void {
        const n = cast(usize, pages.Range.pages(b.cpu.len));
        if (shared.len != n or vaddr & (page - 1) != 0) return error.InvalidArgument;
        const objects = p.vspace.objects;
        var k: usize = 0;
        errdefer p.unshare(shared[0..k]) catch {};
        while (k < n) : (k += 1) {
            // A cap has one mapping only, and the frame's own is ours.
            const slot = objects.slots.alloc() orelse return error.OutOfSlots;
            errdefer objects.slots.free(slot);
            try objects.cnode.copy(slot, 64, objects.cnode, p.frames[b.first + k], 64, t.seL4_AllRights);
            errdefer objects.cnode.delete(slot, 64) catch {};
            try to.map(.from(slot), vaddr + k * page, t.seL4_ReadWrite, t.seL4_X86_Default_VMAttributes);
            shared[k] = slot;
        }
    }

    /// Take what share mapped out of that address space again.
    pub fn unshare(p: *Pool, shared: []const Word) Error!void {
        for (shared) |slot| try p.vspace.objects.free(slot);
    }
};

/// The machine's IOMMUs, which the kernel drives as one.
pub const Iommu = struct {
    objects: *mem.Objects,
    /// Levels of I/O page tables.
    levels: u6,
    /// Requester IDs that have a Space.
    ids: std.StaticBitSet(1 << 16) = .empty,
    /// Domain numbers in use, or that the kernel refuses. The IOMMU keeps
    /// translations by them, so no two Spaces may have the same.
    domains: std.StaticBitSet(256) = .empty,

    /// Null if the kernel uses none.
    pub fn init(objects: *mem.Objects, bi: *const t.seL4_BootInfo) ?Iommu {
        // Without CONFIG_IOMMU the number is not one.
        if (!t.CONFIG_IOMMU or bi.numIOPTLevels == 0) return null;
        return .{ .objects = objects, .levels = cast(u6, bi.numIOPTLevels) };
    }

    fn index(a: pci.Address) u16 {
        return @as(u16, a.bus) << 8 | @as(u16, a.dev) << 3 | a.func;
    }
};

/// The memory that the devices behind one requester ID can reach.
pub const Space = struct {
    iommu: *Iommu,
    /// pci.Function.requester of its devices.
    requester: pci.Address,
    domain: u8,
    cap: Word,
    range: pages.Range,
    /// The cap a page is mapped by: a frame's cap has one mapping only.
    frames: []Word,
    tables: []Word,
    n_tables: usize = 0,

    /// Writes there are interrupts and reach no memory.
    const interrupts: u64 = 0xfee0_0000;
    const interrupts_len: u64 = 0x10_0000;

    /// I/O addresses from `base` on, a page for each of `frames`. The caller
    /// provides a bit for each too, and a word for each I/O page table: one
    /// for every 2 MiB, and those above them. Address 0 is not to be had.
    pub fn init(iommu: *Iommu, requester: pci.Address, base: u64, bits: []u64, frames: []Word, tables: []Word) Error!Space {
        // The kernel's part of this is not there then (Iommu.init is null).
        if (!t.CONFIG_IOMMU) unreachable;
        const len = @as(u64, frames.len) * page;
        const end = std.math.add(u64, base, len) catch return error.InvalidArgument;
        if (base == 0 or base & (page - 1) != 0 or len == 0 or bits.len * 64 < frames.len) return error.InvalidArgument;
        if (@as(u64, 1) << (iommu.levels * 9 + 12) < end) return error.InvalidArgument;
        if (base < interrupts + interrupts_len and interrupts < end) return error.InvalidArgument;

        const objects = iommu.objects;
        const id = Iommu.index(requester);
        if (iommu.ids.isSet(id)) return error.Taken;
        const slot = objects.slots.alloc() orelse return error.OutOfSlots;
        errdefer objects.slots.free(slot);
        var domain: usize = 1;
        while (true) : (domain += 1) {
            if (domain == iommu.domains.capacity()) return error.OutOfDomains;
            if (iommu.domains.isSet(domain)) continue;
            const badge = t.seL4_X86_IOSpace_CapData_t.new(domain, requester.bus, requester.dev, requester.func);
            objects.cnode.mint(slot, 64, objects.cnode, t.seL4_CapIOSpace, 64, t.seL4_AllRights, badge.words[0]) catch |e| {
                // The first ones are for the regions the firmware reserves.
                if (e != error.IllegalOperation) return e;
                iommu.domains.set(domain);
                continue;
            };
            break;
        }
        iommu.domains.set(domain);
        iommu.ids.set(id);
        var s: Space = .{
            .iommu = iommu,
            .requester = requester,
            .domain = @intCast(domain),
            .cap = slot,
            .range = .init(base, frames.len, bits),
            .frames = frames,
            .tables = tables,
        };
        // A device that runs over a buffer's end finds nothing there.
        s.range.guard = 1;
        return s;
    }

    /// Give everything back. No buffer has a mapping here any more, and the
    /// devices are not bus masters.
    pub fn deinit(s: *Space) Error!void {
        const objects = s.iommu.objects;
        while (s.n_tables != 0) : (s.n_tables -= 1) try objects.free(s.tables[s.n_tables - 1]);
        try objects.free(s.cap);
        s.iommu.domains.unset(s.domain);
        s.iommu.ids.unset(Iommu.index(s.requester));
    }

    /// Let a device be a bus master: it reaches what is mapped here. Any
    /// interrupt it can raise all the same (PLAN.md, M12).
    pub fn allow(s: *const Space, config: anytype, f: pci.Function) !u16 {
        if (!std.meta.eql(f.requester, s.requester)) return error.OtherRequester;
        return pci.Bus(@TypeOf(config.*)).setCommand(config, f, pci.command.memory | pci.command.bus_master, 0);
    }

    /// Map frames one after the other. Returns the first page.
    fn map(s: *Space, frames: []const Word, len: usize, limits: Limits, access: Access) Error!usize {
        while (true) {
            const first = try s.range.alloc(len, limits);
            var n: usize = 0;
            const e = for (frames) |f| {
                s.mapPage(f, first + n, access) catch |e| break e;
                n += 1;
            } else return first;
            for (first..first + n) |i| try s.iommu.objects.free(s.frames[i]);
            s.range.free(first, len);
            // In use, and not by us: a region that the firmware reserves.
            if (e != error.DeleteFirst) return e;
            s.range.exclude(first + n);
        }
    }

    fn mapPage(s: *Space, frame: Word, i: usize, access: Access) Error!void {
        if (!t.CONFIG_IOMMU) unreachable;
        const objects = s.iommu.objects;
        const slot = objects.slots.alloc() orelse return error.OutOfSlots;
        errdefer objects.slots.free(slot);
        try objects.cnode.copy(slot, 64, objects.cnode, frame, 64, t.seL4_AllRights);
        errdefer objects.cnode.delete(slot, 64) catch {};
        const rights = switch (access) {
            .read => t.seL4_CanRead,
            .write => t.seL4_CanWrite,
            .both => t.seL4_ReadWrite,
        };
        const at = s.range.address(i);
        var missing: usize = s.iommu.levels;
        while (true) : (missing -= 1) {
            caps.X86_Page.from(slot).mapIO(.from(s.cap), rights, at) catch |e| {
                if (e != error.FailedLookup or missing == 0) return e;
                try s.addTable(at);
                continue;
            };
            break;
        }
        s.frames[i] = slot;
    }

    /// The next level that is missing for an address.
    fn addTable(s: *Space, at: u64) Error!void {
        if (!t.CONFIG_IOMMU) unreachable;
        if (s.n_tables == s.tables.len) return error.OutOfTables;
        const table = try s.iommu.objects.alloc(t.seL4_X86_IOPageTableObject, 0);
        errdefer s.iommu.objects.free(table) catch {};
        try caps.X86_IOPageTable.from(table).map(.from(s.cap), at);
        s.tables[s.n_tables] = table;
        s.n_tables += 1;
    }

    fn unmap(s: *Space, first: usize, len: usize) Error!void {
        // Deleting the cap takes the mapping away.
        for (first..first + cast(usize, pages.Range.pages(len))) |i| try s.iommu.objects.free(s.frames[i]);
        s.range.free(first, len);
    }
};
