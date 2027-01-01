// SPDX-License-Identifier: BSD-2-Clause
//
// Processes (M10 step 3), module `proc`, over the typed libsel4 and
// user/mem: a child with its own CSpace and address space, loaded from
// an ELF executable the parent holds (embedded in its image: boot modules
// are not relied on, the kernel loads only the first), started with a
// fault endpoint, talking to its parent over an endpoint.
//
// The child is a program on user/rt with `rt_process` (rt.process says
// how its CSpace is laid out). Its parent:
//   - makes a CNode, a PML4 (given an ASID) and a TCB from its Objects;
//   - puts in the CNode the caps of rt.process: the CNode itself (with
//     the guard that makes 64-bit cptrs resolve), the TCB, the PML4, and
//     its endpoint twice, with the process's badge and its fault badge
//     (send and grant-reply: what calls and faults need);
//   - loads each segment page by page: a new frame, mapped at a scratch
//     page of its own address space, zeroed, the segment's bytes copied
//     in, unmapped, then mapped into the child with the segment's rights
//     (writable or read-only);
//   - gives the child an IPC buffer frame past its image, configures
//     the TCB (fault endpoint: the child's slot_fault) and starts it at
//     the image's entry with the IPC buffer's address and an argument.
// The child's stack and TLS are in its image (rt's), so they come with it.
//
// Below the stack is a page with nothing in it (user.ld).
//
// Single-threaded, as user/mem: the thread that owns the Objects does
// all of this. The caps of a process's objects, frames and paging structures
// are in the parent's CSpace; all of them are made from one untyped, the
// process's own (mem.Block), and deinit takes them and it back. Device memory
// (mapDevice) and shared buffers (dma.Pool) are not in there: who
// gave them takes them back.

const std = @import("std");
const sel4 = @import("sel4");
const mem = @import("mem");
const rt = @import("rt");
pub const elf = @import("elf.zig");
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;
const slots = rt.process;

pub const Error = mem.Error || elf.Error;

/// What processes are made from: the parent's allocators, and a page of
/// its address space through which frames are filled.
pub const Spawner = struct {
    objects: *mem.Objects,
    /// The parent's address space.
    vspace: *mem.VSpace,
    /// A page-aligned address in it that nothing else uses: each frame is
    /// mapped there while it is filled.
    scratch: Word,
    asid_pool: caps.X86_ASIDPool = .from(t.seL4_CapInitThreadASIDPool),
    /// The authority for children's priorities.
    authority: caps.TCB = .from(t.seL4_CapInitThreadTCB),
};

pub const Config = struct {
    /// The ELF executable, read by elf.parse.
    image: []const u8,
    /// The parent's endpoint: the child gets it in slot_parent badged
    /// `badge`, and in slot_fault badged `fault_badge`.
    endpoint: caps.Endpoint,
    badge: Word,
    fault_badge: Word,
    priority: Word,
    /// The child's main gets it.
    arg: Word = 0,
    /// The child's CNode has 2^cnode_bits slots.
    cnode_bits: u6 = 8,
    /// Its memory: room for so many bytes beyond what its image takes, for
    /// Process.make, mapFrame, and the paging structures of what it is given.
    /// It gets all of a power of two, and never more than that.
    room: usize = 64 * elf.page_size,

    /// The size of all that is made for it.
    fn memoryBits(c: *const Config, img: *const elf.Image) Error!u6 {
        // Its PML4 and TCB, its IPC buffer, and three paging structures each for
        // the image and the IPC buffer.
        var n: u64 = 9 * elf.page_size;
        for (img.segments()) |s| n += std.mem.alignForward(u64, s.vaddr + s.memsz, elf.page_size) - std.mem.alignBackward(u64, s.vaddr, elf.page_size);
        n = std.math.add(u64, n, c.room) catch return error.InvalidArgument;
        n = std.math.add(u64, n, std.mem.alignForward(u64, @as(u64, 1) << (c.cnode_bits + t.seL4_SlotBits), elf.page_size)) catch return error.InvalidArgument;
        // No untyped is larger.
        if (@as(u64, 1) << t.seL4_MaxUntypedBits < n) return error.OutOfUntyped;
        return sel4.cast(u6, std.math.log2_int_ceil(u64, n));
    }
};

const send_and_reply = t.seL4_CapRights_new(1, 0, 0, 1);

pub const Process = struct {
    tcb: caps.TCB,
    cnode: caps.CNode,
    cnode_bits: u6,
    vspace: mem.VSpace,
    entry: Word,
    ipc_buffer: Word,
    arg: Word,
    /// Frames the image and the IPC buffer took.
    frames: usize = 0,

    /// Make a process from an image; it does not run until start. If this fails,
    /// nothing is left of it.
    pub fn create(s: *Spawner, c: Config) Error!Process {
        if (c.cnode_bits < 2 or 32 < c.cnode_bits) return error.InvalidArgument;
        const img = try elf.parse(c.image);
        const o = s.objects;
        // Made where it stays: it is large, and the stack may be small.
        var p: Process = .{
            .tcb = undefined,
            .cnode = undefined,
            .cnode_bits = c.cnode_bits,
            .vspace = .{ .root = undefined, .objects = o, .block = .{ .slot = undefined, .ut = undefined } },
            .entry = img.entry,
            .ipc_buffer = img.end() + elf.page_size,
            .arg = c.arg,
        };
        try p.vspace.block.?.init(o, try c.memoryBits(&img));
        errdefer p.deinit() catch {};
        const cnode_slot = try p.make(t.seL4_CapTableObject, c.cnode_bits);
        const pml4_slot = try p.make(t.seL4_X64_PML4Object, 0);
        const tcb_slot = try p.make(t.seL4_TCBObject, 0);
        p.cnode = .from(cnode_slot);
        p.vspace.root = .from(pml4_slot);
        p.tcb = .from(tcb_slot);
        try s.asid_pool.assign(p.vspace.root.any());

        // The CSpace of rt.process. The guard takes the bits above the
        // CNode's index, so that cptrs are plain slot numbers.
        const guard = t.seL4_CNode_CapData_new(0, 64 - @as(Word, c.cnode_bits)).words[0];
        const root = o.cnode;
        try p.cnode.mint(slots.slot_cnode, c.cnode_bits, root, cnode_slot, 64, t.seL4_AllRights, guard);
        try p.cnode.copy(slots.slot_tcb, c.cnode_bits, root, tcb_slot, 64, t.seL4_AllRights);
        try p.cnode.copy(slots.slot_vspace, c.cnode_bits, root, pml4_slot, 64, t.seL4_AllRights);
        try p.cnode.mint(slots.slot_parent, c.cnode_bits, root, c.endpoint.cptr(), 64, send_and_reply, c.badge);
        try p.cnode.mint(slots.slot_fault, c.cnode_bits, root, c.endpoint.cptr(), 64, send_and_reply, c.fault_badge);

        for (img.segments()) |seg| try p.load(s, c.image, seg);
        // The IPC buffer, past a page left unmapped after the image.
        const ipc_frame = try p.mapFrame(p.ipc_buffer, t.seL4_ReadWrite);

        try p.tcb.configure(slots.slot_fault, p.cnode, guard, p.vspace.root.any(), 0, p.ipc_buffer, .from(ipc_frame));
        try p.tcb.setPriority(s.authority, c.priority);
        return p;
    }

    /// Fill each page of a segment and map it into the child.
    fn load(p: *Process, s: *Spawner, image: []const u8, seg: elf.Segment) Error!void {
        const rights = if (seg.flags & elf.PF_W != 0) t.seL4_ReadWrite else t.seL4_CanRead;
        const file_end = seg.vaddr + seg.filesz;
        var page = std.mem.alignBackward(Word, seg.vaddr, elf.page_size);
        const end = std.mem.alignForward(Word, seg.vaddr + seg.memsz, elf.page_size);
        while (page < end) : (page += elf.page_size) {
            const frame = try p.make(t.seL4_X86_4K, 0);
            try s.vspace.map(.from(frame), s.scratch, t.seL4_ReadWrite, t.seL4_X86_Default_VMAttributes);
            const dst: *[elf.page_size]u8 = @ptrFromInt(s.scratch);
            // A new frame is zero, but zero it anyway: the loader does not
            // depend on where its frames come from.
            @memset(dst, 0);
            // The segment's file bytes that fall in this page.
            const lo = @max(page, seg.vaddr);
            const hi = @min(page + elf.page_size, file_end);
            if (lo < hi) @memcpy(dst[lo - page .. hi - page], image[seg.offset + (lo - seg.vaddr) ..][0 .. hi - lo]);
            try caps.X86_Page.from(frame).unmap();
            try p.vspace.map(.from(frame), page, rights, t.seL4_X86_Default_VMAttributes);
            p.frames += 1;
        }
    }

    /// Map a new (zero) frame into the child at vaddr: for its IPC buffer,
    /// or to answer a page fault. Returns the frame's slot in the parent's
    /// CSpace.
    pub fn mapFrame(p: *Process, vaddr: Word, rights: t.seL4_CapRights_t) Error!Word {
        const frame = try p.make(t.seL4_X86_4K, 0);
        errdefer p.vspace.free(frame) catch {};
        try p.vspace.map(.from(frame), vaddr, rights, t.seL4_X86_Default_VMAttributes);
        p.frames += 1;
        return frame;
    }

    /// Hand the child device memory: whole pages from paddr, mapped at
    /// vaddr, uncached. The frames are taken, so nobody else can map them;
    /// they must not be mapped already. dev.pieces.giveBack takes them away
    /// again. An error on the way leaves the pages before it mapped.
    pub fn mapDevice(p: *Process, dev: *mem.Device, paddr: Word, len: Word, vaddr: Word) mem.Device.Error!void {
        const large = 1 << 21;
        if (len == 0 or (paddr | len | vaddr) % elf.page_size != 0) return error.InvalidArgument;
        _ = std.math.add(Word, paddr, len) catch return error.InvalidArgument;
        var at: Word = 0;
        while (at < len) {
            const bits: u6 = if ((paddr + at | vaddr + at) % large == 0 and large <= len - at) 21 else 12;
            const frame = try dev.pieces.take(paddr + at, bits);
            try p.vspace.map(.from(frame), vaddr + at, t.seL4_ReadWrite, t.seL4_X86_Uncacheable);
            at += @as(Word, 1) << bits;
        }
    }

    /// Run the child: main(arg) on its own stack, its IPC buffer set.
    pub fn start(p: *Process) Error!void {
        var regs = std.mem.zeroes(t.seL4_UserContext);
        regs.rip = p.entry;
        regs.rdi = p.ipc_buffer;
        regs.rsi = p.arg;
        try p.tcb.writeRegisters(1, 0, @sizeOf(t.seL4_UserContext) / @sizeOf(Word), &regs);
    }

    /// Stop the child (it stays as it is: its caps and memory are kept).
    pub fn stop(p: *Process) Error!void {
        try p.tcb.@"suspend"();
    }

    /// The end of the child, whatever it is doing, and of all that was made for
    /// it: its memory and its slots are for others then. A call it has made can't be
    /// answered any more, and one it was to answer is not (mem.Block.deinit says
    /// what an error leaves).
    pub fn deinit(p: *Process) Error!void {
        try p.vspace.block.?.deinit(p.vspace.objects);
        p.* = undefined;
    }

    /// An object that ends with the child, out of its memory, such as the
    /// notification of its interrupt. The parent has its cap, in the slot this
    /// returns; mem.VSpace.free deletes it before that.
    pub fn make(p: *Process, obj_type: Word, size_bits: Word) Error!Word {
        return p.vspace.make(obj_type, size_bits);
    }

    /// Put a cap of the parent's into a free slot of the child's CNode
    /// (rt.process.first_free or above).
    pub fn give(p: *Process, s: *Spawner, src: caps.CPtr, slot: Word, rights: t.seL4_CapRights_t, badge: Word) Error!void {
        if (slot < slots.first_free) return error.InvalidArgument;
        try p.cnode.mint(slot, p.cnode_bits, s.objects.cnode, src.cptr(), 64, rights, badge);
    }
};
