// SPDX-License-Identifier: BSD-2-Clause
//
// Memory that a device reads and writes (M13). A Pool is one untyped, made
// into frames in order, so that a buffer of several pages is in one piece for
// the device too. Buffers have whole pages.
//
// Without an IOMMU the device uses physical addresses and nothing keeps it to
// its buffers: its driver is trusted with all of memory (PLAN.md, M13).
//
// The memory is mapped cached: a PCI device sees what the caches hold.

const sel4 = @import("sel4");
const caps = sel4.caps;
const t = sel4.types;
const mem = @import("mem");
const pages = @import("pages.zig");
const cast = sel4.cast;

const Word = caps.Word;

pub const Limits = pages.Limits;
pub const page = pages.page;

pub const Error = mem.Error || pages.Error;

pub const Buffer = struct {
    /// Volatile: the device changes it.
    cpu: []align(page) volatile u8,
    /// Where the device finds it.
    device: u64,
    /// The first of its pages in the pool.
    first: usize,
};

pub const Pool = struct {
    vspace: *mem.VSpace,
    untyped: caps.Untyped,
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
            .untyped = .from(try vspace.objects.alloc(t.seL4_UntypedObject, size_bits)),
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

    /// Give the frames and their slots back. Their memory stays used
    /// (mem.Objects), and no device may use it any more.
    pub fn deinit(p: *Pool) void {
        const objects = p.vspace.objects;
        objects.cnode.revoke(p.untyped.cptr(), 64) catch {};
        for (p.frames[0..p.made]) |f| objects.slots.free(f);
        objects.free(p.untyped.cptr()) catch {};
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

    /// A buffer of zeros that a device with these limits can use.
    pub fn alloc(p: *Pool, len: usize, limits: Limits) Error!Buffer {
        const first = try p.range.alloc(len, limits);
        errdefer p.range.free(first, len);
        try p.grow(first + cast(usize, pages.Range.pages(len)));
        const start: [*]align(page) volatile u8 = @ptrFromInt(p.vaddr + first * page);
        // All of its last page: what is there was somebody else's.
        @memset(start[0 .. cast(usize, pages.Range.pages(len)) * page], 0);
        return .{ .cpu = start[0..len], .device = p.range.address(first), .first = first };
    }

    /// Give a buffer back. No device uses it any more.
    pub fn free(p: *Pool, b: Buffer) void {
        p.range.free(b.first, b.cpu.len);
    }
};
