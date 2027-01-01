// SPDX-License-Identifier: BSD-2-Clause
//
// Memory for zeL4 programs (M10 step 2), module `mem`, over the typed
// libsel4 (sel4.caps):
//   Objects   kernel objects of any type, retyped from a list of untypeds
//             into free slots of a CNode
//   VSpace    frames mapped into an address space, with the paging
//             structures (PDPT, page directory, page table) made as the
//             kernel reports them missing
//   Heap      a std.mem.Allocator over a window of the address space,
//             mapping fresh frames as it grows (pages.zig)
//   Device    frames of device memory at chosen physical addresses, and
//             ranges of it mapped (device.zig)
// The bookkeeping (slots.zig, place.zig, pages.zig,
// device.zig) has host tests.
//
// Single-threaded: one thread allocates. Other threads ask it (by IPC)
// or get their own allocators over separate untypeds, slots and windows.
//
// Memory of a single object given back is not returned to its untyped: the
// kernel reuses an untyped's memory only after it is revoked. Freed frames are
// kept and reused by Heap; freed objects' slots are reused. What comes and goes
// as a whole, such as a process, has a Block: an untyped of its own, which
// is revoked at the end and then used again.

const std = @import("std");
const sel4 = @import("sel4");
const cast = sel4.cast;
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;

pub const Slots = @import("slots.zig").Slots;
pub const Untyped = @import("place.zig").Untyped;
pub const pages = @import("pages.zig");
pub const device = @import("device.zig");

/// `Error`, inside types that have their own.
const Outer = Error;

pub const Error = caps.Error || error{
    /// No free slot in the range.
    OutOfSlots,
    /// No untyped has room for the object.
    OutOfUntyped,
};

/// The size of an object of a type as 2^bits bytes; `size_bits` is
/// retype's argument (CNodes: slots as a power of two; untypeds: bytes).
pub fn objectBits(obj_type: Word, size_bits: Word) ?u6 {
    if (63 < size_bits) return null;
    const b: Word = switch (obj_type) {
        t.seL4_UntypedObject => size_bits,
        t.seL4_TCBObject => t.seL4_TCBBits,
        t.seL4_EndpointObject => t.seL4_EndpointBits,
        t.seL4_NotificationObject => t.seL4_NotificationBits,
        t.seL4_CapTableObject => t.seL4_SlotBits + size_bits,
        t.seL4_X86_4K => t.seL4_PageBits,
        t.seL4_X86_LargePageObject => t.seL4_LargePageBits,
        t.seL4_X86_PageTableObject => t.seL4_PageTableBits,
        t.seL4_X86_PageDirectoryObject => t.seL4_PageDirBits,
        t.seL4_X86_PDPTObject => t.seL4_PDPTBits,
        t.seL4_X64_PML4Object => t.seL4_PageBits,
        t.seL4_X86_IOPageTableObject => t.seL4_IOPageTableBits,
        else => return null,
    };
    if (63 < b) return null;
    return cast(u6, b);
}

pub const Objects = struct {
    /// The CNode the slots are in: the caller's CSpace root, addressed
    /// with all 64 bits.
    cnode: caps.CNode,
    slots: *Slots,
    untypeds: []Entry,
    /// How many objects have been retyped.
    made: usize = 0,
    /// Untypeds that were given back, with nothing in them.
    spare: [32]Spare = undefined,
    spares: usize = 0,

    const Spare = struct { slot: Word, bits: u6 };

    pub const Entry = struct { cap: caps.Untyped, ut: Untyped };

    /// A new object in a free slot; returns the slot.
    pub fn alloc(self: *Objects, obj_type: Word, size_bits: Word) Error!Word {
        const bits = objectBits(obj_type, size_bits) orelse return error.InvalidArgument;
        const slot = self.slots.alloc() orelse return error.OutOfSlots;
        for (self.untypeds) |*e| {
            const at = e.ut.place(bits, 1) orelse continue;
            e.cap.retype(obj_type, size_bits, self.cnode, 0, 0, slot, 1) catch |err| {
                self.slots.free(slot);
                return err;
            };
            e.ut.commit(at, bits, 1);
            self.made += 1;
            return slot;
        }
        self.slots.free(slot);
        return error.OutOfUntyped;
    }

    /// Delete the cap in a slot and make the slot free.
    pub fn free(self: *Objects, slot: Word) Error!void {
        try self.cnode.delete(slot, 64);
        self.slots.free(slot);
    }

    /// An untyped of 2^bits bytes with nothing in it, for giveMemory later:
    /// one of that size that was given back, or a new one.
    pub fn takeMemory(self: *Objects, bits: u6) Error!Word {
        for (self.spare[0..self.spares]) |*s| if (s.bits == bits) {
            const slot = s.slot;
            self.spares -= 1;
            s.* = self.spare[self.spares];
            return slot;
        };
        return self.alloc(t.seL4_UntypedObject, bits);
    }

    /// Delete all that was made from an untyped of takeMemory's, and keep it for
    /// the next one. The slots of what was in it are empty then; they are the
    /// caller's to free.
    pub fn giveMemory(self: *Objects, slot: Word, bits: u6) Error!void {
        try self.cnode.revoke(slot, 64);
        // No room to remember it: its memory is lost, as a single object's is.
        if (self.spares == self.spare.len) return self.free(slot);
        self.spare[self.spares] = .{ .slot = slot, .bits = bits };
        self.spares += 1;
    }

    /// Bytes that can't be had any more, but for those given back.
    pub fn used(self: *const Objects) u64 {
        var n: u64 = 0;
        for (self.untypeds) |e| n += e.ut.watermark;
        for (self.spare[0..self.spares]) |s| n -= @as(u64, 1) << s.bits;
        return n;
    }
};

/// Memory for objects that all end together, and the slots of their caps.
pub const Block = struct {
    /// The untyped they are made from.
    slot: Word,
    ut: Untyped,
    /// Their slots, counted from the first one that Objects has.
    slots: std.StaticBitSet(4096) = .empty,

    /// Memory of 2^bits bytes for it, with nothing in it.
    pub fn init(b: *Block, objects: *Objects, bits: u6) Error!void {
        b.slot = try objects.takeMemory(bits);
        // Where it is does not matter to anyone.
        b.ut = .{ .paddr = 0, .size_bits = bits };
        b.slots = .empty;
    }

    /// As Objects.alloc, but out of this memory.
    pub fn alloc(b: *Block, objects: *Objects, obj_type: Word, size_bits: Word) Error!Word {
        const bits = objectBits(obj_type, size_bits) orelse return error.InvalidArgument;
        const at = b.ut.place(bits, 1) orelse return error.OutOfUntyped;
        const slot = objects.slots.alloc() orelse return error.OutOfSlots;
        errdefer objects.slots.free(slot);
        const i = slot - objects.slots.start;
        if (b.slots.capacity() <= i) return error.OutOfSlots;
        try caps.Untyped.from(b.slot).retype(obj_type, size_bits, objects.cnode, 0, 0, slot, 1);
        b.ut.commit(at, bits, 1);
        b.slots.set(cast(usize, i));
        objects.made += 1;
        return slot;
    }

    /// As Objects.free. The memory can be used again when all of it is.
    pub fn free(b: *Block, objects: *Objects, slot: Word) Error!void {
        try objects.free(slot);
        b.slots.unset(cast(usize, slot - objects.slots.start));
    }

    /// Delete all objects in it, whoever has caps of them, and give the memory
    /// and the slots back. After an error it is as it was, or has less in it, and this
    /// can be tried again.
    pub fn deinit(b: *Block, objects: *Objects) Error!void {
        try objects.giveMemory(b.slot, b.ut.size_bits);
        var it = b.slots.iterator(.{});
        while (it.next()) |i| objects.slots.free(objects.slots.start + i);
        b.* = undefined;
    }
};

pub const VSpace = struct {
    root: caps.X64_PML4,
    objects: *Objects,
    /// What the paging structures are made from, if not from `objects`.
    block: ?Block = null,
    /// Paging structures made, by kind.
    pdpts: usize = 0,
    pds: usize = 0,
    pts: usize = 0,

    /// Map a frame at vaddr, making the missing paging structures.
    pub fn map(self: *VSpace, frame: caps.X86_Page, vaddr: Word, rights: t.seL4_CapRights_t, attr: t.seL4_X86_VMAttributes) Error!void {
        var tries: usize = 0;
        while (true) : (tries += 1) {
            frame.map(self.root.any(), vaddr, rights, attr) catch |err| {
                // At most one of each level is missing.
                if (err != error.FailedLookup or 3 <= tries) return err;
                try self.makeLevel(caps.getMR(t.SEL4_MAPPING_LOOKUP_LEVEL), vaddr);
                continue;
            };
            return;
        }
    }

    /// An object that ends with this address space if it has memory of its own.
    pub fn make(self: *VSpace, obj_type: Word, size_bits: Word) Error!Word {
        return if (self.block) |*b| b.alloc(self.objects, obj_type, size_bits) else self.objects.alloc(obj_type, size_bits);
    }

    /// Delete one of make's before that.
    pub fn free(self: *VSpace, slot: Word) Error!void {
        return if (self.block) |*b| b.free(self.objects, slot) else self.objects.free(slot);
    }

    fn makeLevel(self: *VSpace, level: Word, vaddr: Word) Error!void {
        const attr = t.seL4_X86_Default_VMAttributes;
        switch (level) {
            t.SEL4_MAPPING_LOOKUP_NO_PDPT => {
                const s = try self.make(t.seL4_X86_PDPTObject, 0);
                caps.X86_PDPT.from(s).map(self.root, vaddr, attr) catch |e| return self.drop(s, e);
                self.pdpts += 1;
            },
            t.SEL4_MAPPING_LOOKUP_NO_PD => {
                const s = try self.make(t.seL4_X86_PageDirectoryObject, 0);
                caps.X86_PageDirectory.from(s).map(self.root.any(), vaddr, attr) catch |e| return self.drop(s, e);
                self.pds += 1;
            },
            t.SEL4_MAPPING_LOOKUP_NO_PT => {
                const s = try self.make(t.seL4_X86_PageTableObject, 0);
                caps.X86_PageTable.from(s).map(self.root.any(), vaddr, attr) catch |e| return self.drop(s, e);
                self.pts += 1;
            },
            else => return error.FailedLookup,
        }
    }

    /// A paging structure that could not be mapped: delete its cap and
    /// free the slot (its memory stays used until the untyped is revoked).
    fn drop(self: *VSpace, slot: Word, err: Error) Error {
        self.free(slot) catch {};
        return err;
    }
};

/// Frames for Heap: new 4 KiB frames from Objects, mapped read-write
/// through a VSpace. New frames are zeroed by the kernel; reused ones keep
/// what they held.
pub const FrameBackend = struct {
    objects: *Objects,
    vspace: *VSpace,

    pub fn newFrame(b: *FrameBackend) ?u64 {
        return b.objects.alloc(t.seL4_X86_4K, 0) catch null;
    }
    pub fn map(b: *FrameBackend, f: u64, vaddr: usize) bool {
        b.vspace.map(.from(f), vaddr, t.seL4_ReadWrite, t.seL4_X86_Default_VMAttributes) catch return false;
        return true;
    }
    pub fn unmap(_: *FrameBackend, f: u64) void {
        caps.X86_Page.from(f).unmap() catch {};
    }
};

pub const Heap = pages.PageAllocator(*FrameBackend);

/// Splits device untypeds with retypes from Objects' slots. The caps of
/// split untypeds stay in their slots.
pub const DeviceBackend = struct {
    objects: *Objects,

    pub const Error = error{OutOfSlots} || caps.Error;

    fn retype(b: DeviceBackend, cap: u64, obj_type: Word, size_bits: Word, slot: Word) caps.Error!void {
        return caps.Untyped.from(cap).retype(obj_type, size_bits, b.objects.cnode, 0, 0, slot, 1);
    }

    pub fn split(b: DeviceBackend, cap: u64, half_bits: u6) DeviceBackend.Error![2]u64 {
        const slots = b.objects.slots;
        const lower = slots.alloc() orelse return error.OutOfSlots;
        errdefer slots.free(lower);
        const upper = slots.alloc() orelse return error.OutOfSlots;
        errdefer slots.free(upper);
        try b.retype(cap, t.seL4_UntypedObject, half_bits, lower);
        // Without its only child the untyped starts again from its start.
        errdefer b.objects.cnode.delete(lower, 64) catch {};
        try b.retype(cap, t.seL4_UntypedObject, half_bits, upper);
        return .{ lower, upper };
    }

    pub fn frame(b: DeviceBackend, cap: u64, bits: u6) DeviceBackend.Error!u64 {
        const slot = b.objects.slots.alloc() orelse return error.OutOfSlots;
        errdefer b.objects.slots.free(slot);
        try b.retype(cap, if (bits == device.large_bits) t.seL4_X86_LargePageObject else t.seL4_X86_4K, 0, slot);
        return slot;
    }

    pub fn revoke(b: DeviceBackend, cap: u64, made: u64) DeviceBackend.Error!void {
        try b.objects.cnode.revoke(cap, 64);
        b.objects.slots.free(made);
    }
};

/// Device memory by physical address: `pieces.take` for a frame with one
/// owner until `pieces.giveBack`, `map` to see a range of it, for good.
pub const Device = struct {
    pub const Pieces = device.Pieces(DeviceBackend);
    pub const Error = Pieces.AnyError || Outer || error{
        /// The window of virtual addresses is used up.
        OutOfWindow,
    };
    const large: Word = 1 << device.large_bits;

    vspace: *VSpace,
    pieces: Pieces,
    /// Unused virtual addresses, from `next` (a multiple of 2 MiB) up to
    /// `end`. Each range gets 2 MiB blocks of its own.
    next: Word,
    end: Word,

    /// Map the pages of `len` bytes from paddr, neither of which has to be
    /// aligned; returns where the byte at paddr is. A page can be in several
    /// ranges, if their attributes are the same. If the range cannot be
    /// had, nothing is changed; if the kernel refuses or memory or slots run
    /// out on the way, what was mapped stays, unused.
    pub fn map(self: *Device, paddr: Word, len: Word, rights: t.seL4_CapRights_t, attr: t.seL4_X86_VMAttributes) Device.Error![*]volatile u8 {
        if (len == 0) return error.InvalidArgument;
        const last = std.math.add(Word, paddr, len - 1) catch return error.InvalidArgument;
        try self.pieces.check(paddr, last, attr);
        // Virtual and physical addresses agree in their low 21 bits, so
        // that large frames fit.
        const first_block = paddr & ~(large - 1);
        const span = (last - first_block | large - 1) + 1;
        if (self.end - self.next < span) return error.OutOfWindow;
        const base = self.next;
        self.next += span;

        var at = paddr & ~@as(Word, (1 << device.page_bits) - 1);
        while (at <= last) {
            const f = try self.pieces.share(at, last, attr);
            const cap = if (f.fresh) f.cap else try self.copy(f.cap);
            try self.vspace.map(.from(cap), base + (f.paddr - first_block), rights, attr);
            at = f.paddr + (@as(Word, 1) << f.bits);
        }
        return @ptrFromInt(base + (paddr - first_block));
    }

    /// A frame cap has one mapping, so a second one needs a second cap.
    fn copy(self: *Device, cap: Word) Device.Error!Word {
        const objects = self.pieces.backend.objects;
        const slot = objects.slots.alloc() orelse return error.OutOfSlots;
        errdefer objects.slots.free(slot);
        try objects.cnode.copy(slot, 64, objects.cnode, cap, 64, t.seL4_AllRights);
        return slot;
    }
};

