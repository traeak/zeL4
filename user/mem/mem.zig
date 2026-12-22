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
// The bookkeeping (slots.zig, place.zig, pages.zig) has host tests.
//
// Single-threaded: one thread allocates. Other threads ask it (by IPC)
// or get their own allocators over separate untypeds, slots and windows.
//
// Memory given back is not returned to its untyped: the kernel reuses an
// untyped's memory only after it is revoked. Freed frames are kept and
// reused by Heap; freed objects' slots are reused.

const std = @import("std");
const sel4 = @import("sel4");
const cast = sel4.cast;
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;

pub const Slots = @import("slots.zig").Slots;
pub const Untyped = @import("place.zig").Untyped;
pub const pages = @import("pages.zig");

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
};

pub const VSpace = struct {
    root: caps.X64_PML4,
    objects: *Objects,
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

    fn makeLevel(self: *VSpace, level: Word, vaddr: Word) Error!void {
        const attr = t.seL4_X86_Default_VMAttributes;
        switch (level) {
            t.SEL4_MAPPING_LOOKUP_NO_PDPT => {
                const s = try self.objects.alloc(t.seL4_X86_PDPTObject, 0);
                caps.X86_PDPT.from(s).map(self.root, vaddr, attr) catch |e| return self.drop(s, e);
                self.pdpts += 1;
            },
            t.SEL4_MAPPING_LOOKUP_NO_PD => {
                const s = try self.objects.alloc(t.seL4_X86_PageDirectoryObject, 0);
                caps.X86_PageDirectory.from(s).map(self.root.any(), vaddr, attr) catch |e| return self.drop(s, e);
                self.pds += 1;
            },
            t.SEL4_MAPPING_LOOKUP_NO_PT => {
                const s = try self.objects.alloc(t.seL4_X86_PageTableObject, 0);
                caps.X86_PageTable.from(s).map(self.root.any(), vaddr, attr) catch |e| return self.drop(s, e);
                self.pts += 1;
            },
            else => return error.FailedLookup,
        }
    }

    /// A paging structure that could not be mapped: delete its cap and
    /// free the slot (its memory stays used until the untyped is revoked).
    fn drop(self: *VSpace, slot: Word, err: Error) Error {
        self.objects.free(slot) catch {};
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

