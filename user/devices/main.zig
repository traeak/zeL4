// SPDX-License-Identifier: BSD-2-Clause
//
// M11: what the machine has, found from user level.
//   Step 1, device memory (mem.Device): it maps the first pages of PCI
//   configuration space and checks where frames are by the kernel's word
//   (GetAddress) and what is in them by the same registers read through I/O
//   ports.
//   Step 2, ACPI (user/acpi): from the RSDP in the bootinfo it lists the
//   tables, and the interrupt controllers and configuration space they
//   describe.
//   Step 3, PCI (user/pci): it lists the functions behind every bridge, with
//   their BARs and capabilities, and goes through them again by I/O ports.
//   tools/pci-check reads the list.
//   Step 4, a device for a process: the registers of QEMU's `edu`, if there
//   is one, go to a child (edu.zig), and nothing else does.
// M12, interrupts:
//   Step 1, MSI (user/irq): a second `edu` interrupts this task.
//   Step 2, MSI-X: so does an `e1000e`, by two entries of its table.
//   Step 3, interrupts for a process: the first `edu`'s child sleeps until
//   its device interrupts, and a second `e1000e` goes to a child of its own
//   (e1000e.zig), without its MSI-X table.
//   Step 4, taking it back: `edu`'s child is stopped with a transfer under
//   way, and the `e1000e` goes to a second child, with the same vectors. An
//   interrupt is sent to each core.
// M13, DMA memory (user/dma):
//   Step 1, without an IOMMU: the second `edu` copies from one buffer to
//   another.
//   Step 2, with one: the same by I/O addresses, and what it must not reach.
//   Step 3, for a process: `edu`'s child gets buffers and has the device copy
//   between them. The second `edu` goes to a child too, before the rest.
//   Step 4, taking it back: that child is stopped with a transfer to its
//   buffer under way, and somebody else gets memory. A device is reset.
//
// Physical addresses are printed: the machine decides them, not the kernel.
// DMA buffers' are not: the kernel decides those.
// Marker ZEL4-DEVICES-OK, ZEL4-EDU-OK if there was an `edu`, and ZEL4-MSI-OK
// if there was another, and ZEL4-MSIX-OK if there was an `e1000e`, and
// ZEL4-E1000E-OK if there was another, and ZEL4-RESET-OK if there was a
// `virtio-net-pci`.
//
// Built with `paged`, for a real machine's screen, it waits after each
// page of output, for a photograph.

const std = @import("std");
const sel4 = @import("sel4");
const cast = sel4.cast;
const rt = @import("rt");
const mem = @import("mem");
const acpi = @import("acpi");
const pci = @import("pci");
const proc = @import("proc");
const irq = @import("irq");
const dma = @import("dma");
const msgs = @import("edu_protocol.zig");
const e1000e = @import("e1000e_registers.zig");
const e1000e_msgs = @import("e1000e_protocol.zig");
const options = @import("options");
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;

pub const panic = rt.panic;
/// Calls go deep here, and have much on the stack; past its end is a fault (user/rt).
pub const rt_stack_size: usize = 1024 * 1024;

const page_lines = 40;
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
    const start = rdtsc();
    while (rdtsc() - start < 15 * second) asm volatile ("pause");
}

fn rdtsc() u64 {
    var hi: u32 = undefined;
    const lo = asm volatile ("rdtsc"
        : [lo] "={eax}" (-> u32),
          [hi] "={edx}" (hi),
    );
    return @as(u64, hi) << 32 | lo;
}

comptime {
    _ = rt;
}

var failures: u32 = 0;

fn fail(comptime fmt: []const u8, args: anytype) void {
    print("  FAIL: " ++ fmt ++ "\n", args);
    failures += 1;
}

fn expectEq(what: []const u8, got: u64, want: u64) void {
    print("{s}: 0x{x}\n", .{ what, got });
    if (got != want) fail("expected 0x{x}", .{want});
}

fn expectErr(what: []const u8, got: anytype, want: anyerror) void {
    if (got) |_| {
        print("{s}: ok\n", .{what});
        fail("expected error.{s}", .{@errorName(want)});
    } else |e| {
        print("{s}: error.{s}\n", .{ what, @errorName(e) });
        if (e != want) fail("expected error.{s}", .{@errorName(want)});
    }
}

const root: caps.CNode = .from(t.seL4_CapInitThreadCNode);

// 3968 slots from 0x1000. The 64 from few_slots on are for tests that run out.
var slot_bits: [62]u64 = undefined;
const few_slots = 0x1f80;
var entries: [64]mem.Objects.Entry = undefined;
var pieces: [1024]mem.Device.Pieces.Piece = undefined;

/// A chunk of the extra bootinfo, without its header.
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

/// Tables are memory nobody writes, not registers.
const AcpiMapper = struct {
    dev: *mem.Device,
    pub const Error = mem.Device.Error;
    pub fn map(m: AcpiMapper, paddr: u64, len: u64) mem.Device.Error![]const u8 {
        const p = try m.dev.map(paddr, len, t.seL4_CanRead, t.seL4_X86_WriteBack);
        return @volatileCast(p[0..len]);
    }
};

/// List the tables and what MADT says; returns where PCI configuration
/// space is.
fn listAcpi(dev: *mem.Device, rsdp: []const u8) !acpi.Ecam {
    const tables: acpi.Tables(AcpiMapper) = try .init(.{ .dev = dev }, rsdp);
    print("{s}: {d} tables\n", .{ if (tables.entry_size == 8) "XSDT" else "RSDT", tables.count() });
    for (0..tables.count()) |i| {
        print("0x{x}: ", .{tables.address(i)});
        const h = tables.header(i) catch |e| {
            print("error.{s}\n", .{@errorName(e)});
            continue;
        };
        for (h.signature) |ch| print("{c}", .{if (std.ascii.isPrint(ch)) ch else '?'});
        print(" revision {d}, {d} bytes, {s}\n", .{ h.revision, h.len, if (tables.load(i)) |_| "good" else |e| @errorName(e) });
    }

    const madt: acpi.Madt = try .parse(try tables.find("APIC") orelse return error.NoMadt);
    print("local APIC at 0x{x}\n", .{madt.local_apic});
    var cpus: usize = 0;
    var it = madt.iterator();
    while (try it.next()) |entry| switch (entry) {
        .local_apic => |a| cpus += a.flags & 1,
        .local_x2apic => |a| cpus += a.flags & 1,
        .io_apic => |a| print("I/O APIC {d} at 0x{x}, from interrupt {d}\n", .{ a.id, a.address, a.gsi_base }),
        .isa_override => |a| print("ISA interrupt {d} is {d}, flags 0x{x}\n", .{ a.source, a.gsi, a.flags }),
        .local_apic_address => |a| print("local APIC at 0x{x} instead\n", .{a}),
        .other => {},
    };
    print("processors: {d}\n", .{cpus});
    if (cpus == 0) fail("none", .{});

    // What the firmware says; whether the kernel uses one is another matter.
    const vtd = try tables.find("DMAR") != null;
    const amd_vi = try tables.find("IVRS") != null;
    print("IOMMU, by the firmware: {s}\n", .{if (vtd) "VT-d" else if (amd_vi) "AMD-Vi" else "none"});

    const mcfg: acpi.Mcfg = try .parse(try tables.find("MCFG") orelse return error.NoMcfg);
    var found: ?acpi.Ecam = null;
    for (0..mcfg.count()) |i| {
        const e = try mcfg.get(i);
        print("PCI segment {d}, buses {d} to {d}: configuration space at 0x{x}\n", .{ e.segment, e.first_bus, e.last_bus, e.base });
        if (e.segment == 0 and e.first_bus == 0 and found == null) found = e;
    }
    return found orelse error.NoSegment0;
}

fn reg32(p: [*]volatile u8) u32 {
    return @as(*volatile u32, @ptrCast(@alignCast(p))).*;
}

const PciMapper = struct {
    dev: *mem.Device,
    pub const Error = mem.Device.Error;
    pub fn map(m: PciMapper, paddr: u64, len: u64) mem.Device.Error![*]volatile u8 {
        return m.dev.map(paddr, len, t.seL4_AllRights, t.seL4_X86_Uncacheable);
    }
};
const Ecam = pci.Ecam(PciMapper);

/// Configuration space through ports 0xcf8 and 0xcfc: a pci.Bus Config that
/// can only read, and only the first 256 bytes.
const PortConfig = struct {
    ports: caps.X86_IOPort,
    pub const Error = error{};
    pub fn read(c: *PortConfig, comptime T: type, a: pci.Address, r: u12) PortConfig.Error!T {
        const v = portRead(c.ports, a.bus, @as(u32, a.dev) << 3 | a.func, r & 0xfc);
        return @truncate(v >> @intCast(8 * (r & 3)));
    }
};

const Edu = struct { function: pci.Function, bar: pci.Bar };

const edu_child = @embedFile("edu_child_elf");
const e1000e_child = @embedFile("e1000e_child_elf");
/// Where children's frames are filled (proc.Spawner).
const scratch = 0x5000_4000_0000;
/// The badge of the child's own cap of its notification, which cannot signal.
const child_badge = 0x40;

/// What a process has of a device, for takeBack.
const Handed = struct {
    function: pci.Function,
    /// Its registers.
    address: u64,
    len: u64,
    msix: ?struct { pci.Msix, pci.MsixTable } = null,
    notification: caps.Notification,
    interrupts: []const irq.Interrupt,
};

/// Stop a process and its device, and take the device back. Returns when the
/// device had stopped.
fn takeBack(dev: *mem.Device, config: *Ecam, irqs: *irq.Interrupts, p: *proc.Process, h: Handed) !u64 {
    // One that has sent its exit message is not suspended yet.
    try p.stop();
    try pci.Bus(Ecam).stop(config, h.function, if (h.msix) |x| .{ x[0], x[1] } else null);
    const stopped = rdtsc();
    for (h.interrupts) |i| try irqs.release(i);
    // The child's copy goes too.
    try irqs.objects.cnode.revoke(h.notification.cptr(), 64);
    try irqs.objects.free(h.notification.cptr());
    try dev.pieces.giveBack(h.address, h.len);
    return stopped;
}

/// An interrupt with this vector, though it would be the last to be given out.
fn sameVector(irqs: *irq.Interrupts, f: pci.Function, n: caps.Notification, badge: Word, vector: u8) !irq.Interrupt {
    var others: [irq.Interrupts.count]irq.Interrupt = undefined;
    var k: usize = 0;
    defer for (others[0..k]) |i| irqs.release(i) catch |e| fail("release: error.{s}", .{@errorName(e)});
    while (true) {
        const i = try irqs.msi(f.address, irq.thisCore(), n, badge);
        if (i.vector == vector) return i;
        others[k] = i;
        k += 1;
    }
}

const edu_dma_source = 0x80;
const edu_dma_destination = 0x88;
const edu_dma_count = 0x90;
const edu_dma_command = 0x98;
/// Its own memory, as its DMA addresses it.
const edu_buffer = 0x40000;
const edu_buffer_len = 4096;
/// QEMU gives it 28 address bits unless told otherwise, and it can't be asked.
const edu_address_bits = 28;

fn reg64At(p: [*]volatile u8, offset: usize) *volatile u64 {
    return @ptrCast(@alignCast(p + offset));
}

/// One transfer of `edu`'s, start to end, between its memory and an address.
/// It takes 100 ms. QEMU stops if a range is not in the device's memory.
fn eduTransfer(regs: [*]volatile u8, way: enum { to_device, to_memory }, at: u64, len: u64) void {
    std.debug.assert(len <= edu_buffer_len);
    reg64At(regs, edu_dma_source).* = if (way == .to_device) at else edu_buffer;
    reg64At(regs, edu_dma_destination).* = if (way == .to_device) edu_buffer else at;
    reg64At(regs, edu_dma_count).* = len;
    reg64At(regs, edu_dma_command).* = if (way == .to_device) 1 else 3;
    while (reg64At(regs, edu_dma_command).* & 1 != 0) asm volatile ("pause");
}

/// Buffers for a device, and it copies one to another. With an IOMMU it
/// reaches nothing else.
fn dmaMemory(dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, edu: Edu, iommu: ?*dma.Iommu) !void {
    const Bus = pci.Bus(Ecam);
    const slots = vspace.objects.slots;
    var io_bits: [2]u64 = undefined;
    var io_frames: [128]Word = undefined;
    var io_tables: [8]Word = undefined;
    const before = ownSlots(vspace);
    var space: ?dma.Space = if (iommu) |x| try .init(x, edu.function.requester, 0x10_0000, &io_bits, &io_frames, &io_tables) else null;
    const to: dma.Device = .{ .limits = .{ .address_bits = edu_address_bits }, .space = if (space) |*s| s else null };
    var bits: [1]u64 = undefined;
    var frames: [64]Word = undefined;
    var pool: dma.Pool = try .init(vspace, 18, 0x5000_2000_0000, &bits, &frames);

    // Two pages and a bit, so that a copy goes over both ends of pages.
    const len = 2 * dma.page + 0x100;
    const a = try pool.alloc(len, to, .read);
    const b = try pool.alloc(len, to, .write);
    expectEq("DMA buffers: pages in use", pool.range.used, 6);
    // I/O addresses have a page between buffers.
    expectEq("  one lies after the other", b.device - a.device, @as(u64, if (iommu == null) 3 else 4) * dma.page);
    const physical = try caps.X86_Page.from(frames[0]).getAddress();
    expectEq("  the device has the physical address", @intFromBool(a.device == physical), @intFromBool(iommu == null));
    for (0..6) |i| {
        if (try caps.X86_Page.from(frames[i]).getAddress() != physical + i * dma.page) fail("page {d} is not where it should be", .{i});
    }
    for (a.cpu, 0..) |*x, i| x.* = byteAt(i);

    const unmapped = ownSlots(vspace);
    const regs = try dev.map(edu.bar.address, edu.bar.size, t.seL4_AllRights, t.seL4_X86_Uncacheable);
    // They stay mapped.
    const regs_slots = ownSlots(vspace) - unmapped;
    _ = if (space) |*s| try s.allow(config, edu.function) else try Bus.allowAllMemory(config, edu.function);
    const at = 0x880;
    eduTransfer(regs, .to_device, a.device + at, edu_buffer_len);
    eduTransfer(regs, .to_memory, b.device + at, edu_buffer_len);
    eduTransfer(regs, .to_device, a.device + len - 0x200, 0x200);
    eduTransfer(regs, .to_memory, b.device + len - 0x200, 0x200);
    _ = try Bus.setCommand(config, edu.function, 0, pci.command.bus_master);
    var copied: usize = 0;
    var kept: usize = 0;
    for (b.cpu, 0..) |x, i| {
        const in = (at <= i and i < at + edu_buffer_len) or len - 0x200 <= i;
        if (in and x == byteAt(i)) copied += 1;
        if (!in and x == 0) kept += 1;
    }
    expectEq("  bytes copied by edu, over the ends of pages", copied, edu_buffer_len + 0x200);
    expectEq("  bytes it was not to write, still 0", kept, len - edu_buffer_len - 0x200);

    // What can't be had.
    expectErr("a buffer for a device with 20 address bits", pool.alloc(1, .{ .limits = .{ .address_bits = 20 }, .space = to.space }, .both), error.OutOfReach);
    expectErr("one larger than the pool", pool.alloc(64 * dma.page + 1, to, .both), error.OutOfReach);
    expectErr("one that must not cross what it is longer than", pool.alloc(len, .{ .limits = .{ .boundary = dma.page }, .space = to.space }, .both), error.OutOfReach);
    expectErr("one larger than what is free", pool.alloc(60 * dma.page, to, .both), error.OutOfPages);
    expectEq("  pages in use after that", pool.range.used, 6);
    const c = try pool.alloc(1, .{ .limits = .{ .address_bits = edu_address_bits, .alignment = 0x8000 }, .space = to.space }, .both);
    expectEq("aligned to 32 KiB", c.device & 0x7fff, 0);

    // Given back and used again: no new frames, and nothing left in them.
    const used = slots.used;
    try pool.free(b);
    const again = try pool.alloc(2 * dma.page + 1, to, .write);
    expectEq("a buffer given back is used again", @intFromBool(again.device == b.device), 1);
    expectEq("  slots for it", slots.used - used, 0);
    var zeros: usize = 0;
    for (@as([*]volatile u8, again.cpu.ptr)[0 .. 3 * dma.page]) |x| zeros += @intFromBool(x == 0);
    expectEq("  zeros in its pages", zeros, 3 * dma.page);
    // Out of slots in the middle: what was made stays usable.
    {
        var few_bits = [_]u64{0};
        var few: mem.Slots = .init(few_slots, &few_bits);
        for (0..63) |_| _ = few.alloc();
        var tight = vspace.objects.*;
        tight.slots = &few;
        // Memory kept there has its slots elsewhere.
        tight.spares = 0;
        var tight_vspace = vspace.*;
        tight_vspace.objects = &tight;
        // Beside the pool, where the paging structures are there.
        const beside = pool.vaddr + 64 * dma.page;
        var small_bits: [1]u64 = undefined;
        var small_frames: [4]Word = undefined;
        expectErr("a pool with one slot", dma.Pool.init(&tight_vspace, 14, beside, &small_bits, &small_frames), error.OutOfSlots);
        expectEq("  slots it left used", few.used - tight.spares, 63);
        few.free(few_slots);
        few.free(few_slots + 1);
        var small: dma.Pool = try .init(&tight_vspace, 14, beside, &small_bits, &small_frames);
        expectErr("three pages with a slot for the second", small.alloc(3 * dma.page, .{}, .both), error.OutOfSlots);
        expectEq("  pages it left in use", small.range.used, 0);
        const two = try small.alloc(2 * dma.page, .{}, .both);
        two.cpu[dma.page] = 1;
        expectEq("  two pages", two.cpu.len, 2 * dma.page);
        small.deinit();
        expectEq("  slots once it is gone", few.used - tight.spares, 61);
    }
    try pool.free(again);
    try pool.free(c);
    if (space) |*s| try confined(config, regs, edu, iommu.?, s, &pool, a);
    try pool.free(a);
    expectEq("pages in use at the end", pool.range.used, 0);
    if (space) |*s| try s.deinit();
    pool.deinit();
    expectEq("slots left over", ownSlots(vspace) - before - regs_slots, 0);
}

/// What the device can't reach. `a` is a buffer it may only read. The kernel
/// reports each refusal, so nothing is printed while a transfer is under way.
fn confined(config: *Ecam, regs: [*]volatile u8, edu: Edu, iommu: *dma.Iommu, space: *dma.Space, pool: *dma.Pool, a: dma.Buffer) !void {
    if (!t.CONFIG_IOMMU) unreachable;
    const objects = iommu.objects;
    const Bus = pci.Bus(Ecam);
    const to: dma.Device = .{ .limits = .{ .address_bits = edu_address_bits }, .space = space };
    // Any other's: only its owner may let a device in.
    var other = edu.function;
    other.requester.dev ^= 1;
    if (space.allow(config, other)) |_| fail("another device let in", .{}) else |e| print("another device let in: error.{s}\n", .{@errorName(e)});
    {
        var bits: [1]u64 = undefined;
        var frames: [64]Word = undefined;
        var tables: [1]Word = undefined;
        expectErr("a second space for the device", dma.Space.init(iommu, edu.function.requester, 0x10_0000, &bits, &frames, &tables), error.Taken);
        expectErr("a space with address 0", dma.Space.init(iommu, other.requester, 0, &bits, &frames, &tables), error.InvalidArgument);
        expectErr("one that ends in the interrupts' addresses", dma.Space.init(iommu, other.requester, 0xfedc_1000, &bits, &frames, &tables), error.InvalidArgument);
        expectErr("one that begins there", dma.Space.init(iommu, other.requester, 0xfeef_f000, &bits, &frames, &tables), error.InvalidArgument);
        expectErr("one past the last address", dma.Space.init(iommu, other.requester, @as(u64, 1) << 48, &bits, &frames, &tables), error.InvalidArgument);
        // The same addresses for another device, and a table too few.
        var s: dma.Space = try .init(iommu, other.requester, 0x10_0000, &bits, &frames, &tables);
        const used = .{ objects.slots.used, pool.range.used };
        expectErr("a buffer without room for its tables", pool.alloc(1, .{ .space = &s }, .both), error.OutOfTables);
        expectEq("  slots and pages it left used", objects.slots.used - used[0] + pool.range.used - used[1], 1);
        expectEq("  another domain than the first's", @intFromBool(s.domain != space.domain), 1);
        try s.deinit();
        s = try .init(iommu, other.requester, 0x10_0000, &bits, &frames, &tables);
        try s.deinit();
    }

    const pattern = 0x5a;
    const b = try pool.alloc(dma.page, to, .both);
    const c = try pool.alloc(dma.page, to, .both);
    _ = try space.allow(config, edu.function);
    // Its memory gets bytes that are nowhere else.
    @memset(c.cpu, 0xc3);
    eduTransfer(regs, .to_device, c.device, 0x100);
    @memset(b.cpu, pattern);
    @memset(c.cpu, pattern);
    eduTransfer(regs, .to_memory, b.device, 0x100);
    expectEq("a buffer: bytes written", countOf(b.cpu, 0xc3), 0x100);
    @memset(b.cpu, pattern);
    @memset(a.cpu, pattern);
    eduTransfer(regs, .to_memory, a.device, 8);
    expectEq("one it may only read: bytes written", a.cpu.len - countOf(a.cpu, pattern), 0);
    eduTransfer(regs, .to_memory, b.device + dma.page, 8);
    eduTransfer(regs, .to_memory, pool.range.address(b.first), 8);
    expectEq("past a buffer's end, and its physical address: bytes written", 2 * dma.page - countOf(b.cpu, pattern) - countOf(c.cpu, pattern), 0);
    const freed = b.device;
    const cpu = b.cpu;
    try pool.free(b);
    eduTransfer(regs, .to_memory, freed, 8);
    expectEq("a buffer given back: bytes written", dma.page - countOf(cpu, pattern), 0);
    eduTransfer(regs, .to_memory, c.device, 8);
    expectEq("the one behind it: bytes written", countOf(c.cpu, 0xc3), 8);
    _ = try Bus.setCommand(config, edu.function, 0, pci.command.bus_master);

    // An address in use that we did not give out, as with a region that the
    // firmware reserves: the next buffer goes past it.
    const taken = try objects.alloc(t.seL4_X86_4K, 0);
    try caps.X86_Page.from(taken).mapIO(.from(space.cap), t.seL4_CanRead, freed);
    const past = try pool.alloc(dma.page, to, .both);
    // Nor does it fit between that one and `c`, two pages on.
    expectEq("an address in use is gone past: pages", (past.device - freed) / dma.page, 4);
    try objects.free(taken);
    // The second page of two: the first is mapped by then, and is not to stay.
    const second_page = past.device + 3 * dma.page;
    const other_page = try objects.alloc(t.seL4_X86_4K, 0);
    try caps.X86_Page.from(other_page).mapIO(.from(space.cap), t.seL4_CanRead, second_page);
    const used = objects.slots.used;
    const two = try pool.alloc(2 * dma.page, to, .both);
    expectEq("the same for the second page of two: pages", (two.device - past.device) / dma.page, 4);
    expectEq("  slots for it", objects.slots.used - used, 2);
    try objects.free(other_page);
    const free_page = try objects.alloc(t.seL4_X86_4K, 0);
    try caps.X86_Page.from(free_page).mapIO(.from(space.cap), t.seL4_CanRead, second_page - dma.page);
    try objects.free(free_page);
    try pool.free(two);
    try pool.free(past);
    try pool.free(c);
}

fn countOf(s: []const volatile u8, what: u8) usize {
    var n: usize = 0;
    for (s) |x| n += @intFromBool(x == what);
    return n;
}

fn byteAt(i: usize) u8 {
    return @truncate(i *% 7 +% i / 256 +% 1);
}

/// How often the end of `edu`'s driver is tried, if it takes too long each time.
const most_tries = 5;

/// The buffers of `edu`'s driver. It stays where it was made.
const Lent = struct {
    io_bits: [2]u64,
    io_frames: [128]Word,
    io_tables: [8]Word,
    space: ?dma.Space,
    bits: [1]u64,
    frames: [16]Word,
    pool: dma.Pool,
    out: dma.Buffer,
    in: dma.Buffer,
    /// Not for the device, so with an IOMMU it is mapped nowhere for it.
    ours: dma.Buffer,
    out_shared: [3]Word,
    in_shared: [3]Word,

    fn init(l: *Lent, vspace: *mem.VSpace, edu: Edu, iommu: ?*dma.Iommu) !void {
        l.space = if (iommu) |x| try .init(x, edu.function.requester, 0x10_0000, &l.io_bits, &l.io_frames, &l.io_tables) else null;
        const to: dma.Device = .{ .limits = .{ .address_bits = edu_address_bits }, .space = if (l.space) |*s| s else null };
        l.pool = try .init(vspace, 16, 0x5000_2100_0000, &l.bits, &l.frames);
        l.out = try l.pool.alloc(msgs.buffer_len, to, .read);
        l.in = try l.pool.alloc(msgs.buffer_len, to, .write);
        l.ours = try l.pool.alloc(dma.page, .{}, .both);
        @memset(l.ours.cpu, 0x5a);
    }
};

/// What became of a driver that crashed with a transfer under way.
const Lost = struct {
    /// Its fault.
    addr: Word,
    fsr: Word,
    command: u16,
    /// When the device was stopped, and when it was a bus master again.
    stopped: u64,
    again: u64,
    /// Whether its buffers were free at once, and who got memory next.
    free: bool,
    next_owner: dma.Buffer,
    /// Slots in use while its buffers were.
    last: usize,
};

/// Hear of its fault, and take back what it had while the device is still to write to
/// its second buffer. Returns when that is over.
fn lose(dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, irqs: *irq.Interrupts, edu: Edu, ep: caps.Endpoint, p: *proc.Process, n: caps.Notification, i: irq.Interrupt, lent: *Lent) !Lost {
    const Bus = pci.Bus(Ecam);
    var l: Lost = undefined;
    try next(ep, 2, t.seL4_Fault_VMFault);
    l.addr = caps.getMR(t.seL4_VMFault_Addr);
    l.fsr = caps.getMR(t.seL4_VMFault_FSR);
    l.stopped = try takeBack(dev, config, irqs, p, .{ .function = edu.function, .address = edu.bar.address, .len = edu.bar.size, .notification = n, .interrupts = &.{i} });
    l.command = try Bus.setCommand(config, edu.function, 0, 0);
    // Its buffers: out of the device's reach, then out of the child's.
    l.last = slotsHeld(vspace, p);
    l.free = try lent.pool.takeBack(&.{ lent.out, lent.in }, false);
    try lent.pool.unshare(&lent.out_shared);
    try lent.pool.unshare(&lent.in_shared);
    if (lent.space) |*s| try s.deinit();
    // Somebody else gets as much, and the device is a bus master before
    // anyone has reset it, with the transfer to do yet.
    l.next_owner = try lent.pool.alloc(2 * (lent.in.first - lent.out.first) * dma.page, .{}, .both);
    @memset(l.next_owner.cpu, 0x5a);
    _ = try Bus.setCommand(config, edu.function, pci.command.bus_master, 0);
    l.again = rdtsc();
    pause(second / 5);
    _ = try Bus.setCommand(config, edu.function, 0, pci.command.bus_master);
    return l;
}

/// Give `edu`'s registers to a process, then its interrupt, and hear what it
/// did with them.
fn eduProcess(dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, irqs: *irq.Interrupts, edu: Edu, iommu: ?*dma.Iommu) !void {
    const Bus = pci.Bus(Ecam);
    const objects = vspace.objects;
    if (!edu.bar.hasOwnPages() or edu.bar.size != msgs.registers_len) return error.NotTheBarExpected;

    // Set first, so that clearing it is seen to do something.
    const on = try Bus.setCommand(config, edu.function, pci.command.bus_master, 0);
    expectEq("edu may be a bus master", @intFromBool(on & pci.command.bus_master != 0), 1);
    const off = try Bus.setCommand(config, edu.function, pci.command.memory, pci.command.io | pci.command.bus_master);
    expectEq("now it may not: its command register", off & 7, pci.command.memory);

    // A page for the device to try to write to.
    const target = try objects.alloc(t.seL4_X86_4K, 0);
    const target_at = 0x5000_0000_0000;
    try vspace.map(.from(target), target_at, t.seL4_ReadWrite, t.seL4_X86_Default_VMAttributes);
    const word: *volatile u64 = @ptrFromInt(target_at);
    const pattern = 0x5a5a_5a5a_5a5a_5a5a;
    word.* = pattern;

    const ep: caps.Endpoint = .from(try objects.alloc(t.seL4_EndpointObject, 0));
    var spawner: proc.Spawner = .{ .objects = objects, .vspace = vspace, .scratch = scratch };
    var p: proc.Process = try .create(&spawner, .{
        .image = edu_child,
        .endpoint = ep,
        .badge = 1,
        .fault_badge = 2,
        .priority = 100,
        .arg = try caps.X86_Page.from(target).getAddress(),
    });
    try p.mapDevice(dev, edu.bar.address, edu.bar.size, msgs.registers);
    expectErr("its registers are the child's", dev.map(edu.bar.address, 4, t.seL4_CanRead, t.seL4_X86_Uncacheable), error.Taken);
    try p.start();

    try next(ep, 1, msgs.label_answers);
    expectEq("  edu's identification", caps.getMR(0), 0x0100_00ed);
    expectEq("  a word inverted", caps.getMR(1), ~@as(u32, msgs.inverted_word));
    expectEq("  10 factorial", caps.getMR(2), 3628800);
    caps.reply(caps.message(0, 0, 0));
    try next(ep, 1, msgs.label_transfer);
    expectEq("  after its transfer to our memory, there is", word.*, pattern);

    // Its interrupt. Now it could have the device write there.
    const m = try Bus.msi(config, edu.function) orelse return error.NoMsi;
    var n: caps.Notification = .from(try objects.alloc(t.seL4_NotificationObject, 0));
    var i = try irqs.msi(edu.function.address, irq.thisCore(), n, 1);
    try Bus.enableMsi(config, edu.function, m, i.message);

    // Buffers for the child, and one behind them that it does not hear of.
    const before = slotsHeld(vspace, &p);
    var lent: Lent = undefined;
    try lent.init(vspace, edu, iommu);
    const pool = &lent.pool;
    const out = lent.out;
    const in = lent.in;
    const ours = lent.ours;
    const in_pages = in.first - out.first;
    expectEq("our own buffer is behind the child's", ours.first - in.first, in_pages);
    const out_shared = &lent.out_shared;
    const in_shared = &lent.in_shared;
    expectErr("a buffer shared at no page's address", pool.share(out, &p.vspace, msgs.buffer_out + 8, out_shared), error.InvalidArgument);
    expectErr("  and with too few words", pool.share(out, &p.vspace, msgs.buffer_out, out_shared[0..2]), error.InvalidArgument);
    try pool.share(out, &p.vspace, msgs.buffer_out, out_shared);
    // The last page a process can have, and then one more: the first is not
    // to stay.
    const used = slotsHeld(vspace, &p);
    expectErr("  and past the last address", pool.share(in, &p.vspace, 0x7fff_ffff_e000, in_shared), error.InvalidArgument);
    expectEq("  slots that took", slotsHeld(vspace, &p) - used, 0);
    try pool.share(in, &p.vspace, msgs.buffer_in, in_shared);
    var held = slotsHeld(vspace, &p) - before;
    // The device drops the bits above these, and would write elsewhere.
    expectEq("our page is within the device's address bits", try caps.X86_Page.from(target).getAddress() >> edu_address_bits, 0);

    const allowed = if (lent.space) |*s| try s.allow(config, edu.function) else try Bus.allowAllMemory(config, edu.function);
    expectEq("edu may interrupt, and be a bus master: its command register", allowed & 7, pci.command.memory | pci.command.bus_master);
    try p.give(&spawner, n.any(), msgs.slot_interrupt, t.seL4_CanRead, child_badge);
    caps.setMR(0, out.device);
    caps.setMR(1, in.device);
    caps.reply(caps.message(0, 2, 0));
    try next(ep, 1, msgs.label_interrupted);
    expectEq("  before: no interrupt", caps.getMR(0), 0);
    expectEq("  the child waited for one, with badge", caps.getMR(1), 1);
    expectEq("  the device's reason", caps.getMR(2), 1);
    expectEq("  12 factorial", caps.getMR(3), 479001600);
    caps.reply(caps.message(0, 0, 0));
    try next(ep, 1, msgs.label_copied);
    expectEq("  its data went through the device and back: bytes", caps.getMR(0), msgs.copy_len);
    expectEq("  the zeros beside them", caps.getMR(1), msgs.buffer_len - msgs.copy_len);
    expectEq("  the child was woken, times", caps.getMR(2), 2);
    expectEq("  we see them too: bytes", copiedBytes(in.cpu), msgs.copy_len);
    caps.reply(caps.message(0, 0, 0));
    try next(ep, 1, msgs.label_behind);
    expectEq("  a transfer to behind its buffer; its own data", caps.getMR(0), msgs.copy_len);
    expectEq("  the zeros beside them", caps.getMR(1), msgs.buffer_len - msgs.copy_len);
    const reached: usize = if (iommu == null) 8 else 0;
    expectEq("  bytes it wrote to a buffer of ours", dma.page - countOf(ours.cpu, 0x5a), reached);
    caps.reply(caps.message(0, 0, 0));
    try next(ep, 1, msgs.label_second_transfer);
    expectEq("  another transfer, under way when the child sleeps", caps.getMR(0), 1);
    expectEq("  the child was woken, with badge", caps.getMR(1), 1);
    expectEq("  the device's reason", caps.getMR(2), 0x100);
    expectEq("  the transfer is under way", caps.getMR(3), 0);
    // Only an IOMMU stops this one.
    expectEq("  it reached our memory", @intFromBool(word.* != pattern), @intFromBool(iommu == null));
    expectEq("  the child's data is as it was: bytes", copiedBytes(in.cpu), msgs.copy_len);
    caps.reply(caps.message(0, 0, 0));
    try next(ep, 1, msgs.label_signalled);
    expectEq("  the child cannot signal it itself", caps.getMR(0), 0);

    // It starts one more, to its second buffer, and is stopped by a fault.
    // Nothing may be printed before the transfer is over: that takes time.
    word.* = pattern;
    var start = rdtsc();
    caps.reply(caps.message(0, 0, 0));
    var lost = try lose(dev, vspace, config, irqs, edu, ep, &p, n, i, &lent);
    // The transfer takes 100 ms from when the child started it. If we were held up for
    // so long that it was over before the device was a bus master again, this has shown
    // nothing. Then it is done again, with another child, and nobody hears of this one.
    const enough = 90 * (second / 1000);
    for (1..most_tries) |_| {
        if (lost.again - start < enough) break;
        if (!lost.free and !try lent.pool.takeBack(&.{ lent.out, lent.in }, true)) return error.NotFree;
        try lent.pool.free(lost.next_owner);
        try lent.pool.free(lent.ours);
        lent.pool.deinit();
        try p.deinit();

        p = try .create(&spawner, .{
            .image = edu_child,
            .endpoint = ep,
            .badge = 1,
            .fault_badge = 2,
            .priority = 100,
            .arg = try caps.X86_Page.from(target).getAddress() | msgs.only_last,
        });
        try p.mapDevice(dev, edu.bar.address, edu.bar.size, msgs.registers);
        n = .from(try objects.alloc(t.seL4_NotificationObject, 0));
        i = try irqs.msi(edu.function.address, irq.thisCore(), n, 1);
        try Bus.enableMsi(config, edu.function, m, i.message);
        const without = slotsHeld(vspace, &p);
        try lent.init(vspace, edu, iommu);
        try lent.pool.share(lent.out, &p.vspace, msgs.buffer_out, &lent.out_shared);
        try lent.pool.share(lent.in, &p.vspace, msgs.buffer_in, &lent.in_shared);
        held = slotsHeld(vspace, &p) - without;
        _ = if (lent.space) |*s| try s.allow(config, edu.function) else try Bus.allowAllMemory(config, edu.function);
        try p.give(&spawner, n.any(), msgs.slot_interrupt, t.seL4_CanRead, child_badge);
        try p.start();
        try next(ep, 1, msgs.label_last);
        caps.setMR(0, lent.in.device);
        start = rdtsc();
        caps.reply(caps.message(0, 1, 0));
        lost = try lose(dev, vspace, config, irqs, edu, ep, &p, n, i, &lent);
    }
    const free = lost.free;
    const next_owner = lost.next_owner;
    const buffers = [_]dma.Buffer{ lent.out, lent.in };
    // These stay mapped.
    const unmapped = slotsHeld(vspace, &p);
    const regs = try dev.map(edu.bar.address, edu.bar.size, t.seL4_AllRights, t.seL4_X86_Uncacheable);
    const regs_slots = slotsHeld(vspace, &p) - unmapped;
    expectEq("  a fault, reading past the registers, at", lost.addr, msgs.registers + msgs.registers_len);
    expectEq("  its fsr (read, not present)", lost.fsr, 4);
    expectEq("taken back, edu's command register", lost.command & 7, pci.command.memory);
    expectEq("  it was stopped with the transfer under way", @intFromBool(lost.stopped - start < enough), 1);
    expectEq("  and a bus master again before its end", @intFromBool(lost.again - start < enough), 1);
    expectEq("  its registers are ours: the transfer is over", reg32At(regs, edu_dma_command).* & 1, 0);
    expectEq("  the device's reason", reg32At(regs, edu_interrupt_status).*, 0x100);
    expectEq("  and there is still", word.*, pattern);
    reg32At(regs, edu_acknowledge).* = 0xffff_ffff;

    // Without an IOMMU the child's pages are not to be had yet, and the
    // device did write there.
    expectEq("  the child's buffers are free at once", @intFromBool(free), @intFromBool(iommu != null));
    expectEq("  the next owner has their pages", @intFromBool(next_owner.first == out.first), @intFromBool(iommu != null));
    expectEq("  the next owner's bytes that changed", next_owner.cpu.len - countOf(next_owner.cpu, 0x5a), 0);
    if (!free) {
        var wrote: usize = 0;
        for (in.cpu[0..8], 0..) |x, k| wrote += @intFromBool(x == byteAt(msgs.copy_at + k));
        expectEq("  bytes the device wrote to the child's old buffer", wrote, 8);
        // It has nothing left to do, which is as good as a reset.
        expectEq("  after a reset they are free", @intFromBool(try pool.takeBack(&buffers, true)), 1);
    }
    try pool.free(next_owner);
    const cleared = try pool.alloc(2 * in_pages * dma.page, .{}, .both);
    expectEq("  their pages again", cleared.first, out.first);
    expectEq("  with nothing in them: zeros", countOf(cleared.cpu, 0), cleared.cpu.len);
    try pool.free(cleared);
    try pool.free(ours);
    expectEq("  pages still in use", pool.range.used, 0);
    pool.deinit();
    expectEq("  slots its buffers held, still held", held + slotsHeld(vspace, &p) - regs_slots - lost.last, 0);
    if (iommu) |x| expectEq("  requester IDs still taken", x.ids.count(), 0);
    try objects.free(target);
}

const Clock = struct {
    pub fn ms(_: Clock, n: u64) void {
        pause(n * (second / 1000));
    }
};

/// Reset QEMU's network card by itself. No other machine's: whoever has a
/// device must know that it is reset.
fn resetFunction(dev: *mem.Device, config: *Ecam, f: pci.Function, edu: Edu) !void {
    const Bus = pci.Bus(Ecam);
    const a = f.address;
    print("reset of {x:0>2}:{x:0>2}.{d}\n", .{ a.bus, a.dev, a.func });
    var room: [6]pci.Bar = undefined;
    const bars = try Bus.bars(config, f, &room);
    // Virtio's common registers, of which one says how far a driver is.
    const place: pci.Msix.Place = blk: {
        var it = try Bus.capabilities(config, f);
        while (try it.next()) |c| {
            if (c.id != 0x09 or try config.read(u8, a, @as(u12, c.at) + 3) != 1) continue;
            break :blk .{ .bar = @intCast(try config.read(u8, a, @as(u12, c.at) + 4)), .offset = try config.read(u32, a, @as(u12, c.at) + 8) };
        }
        return error.NoRegisters;
    };
    const status = (try dev.map(placeOf(bars, place), 0x38, t.seL4_AllRights, t.seL4_X86_Uncacheable)) + 0x14;
    status[0] = 0;
    status[0] = 1;
    expectEq("  a driver is there", status[0], 1);
    _ = try Bus.setCommand(config, f, pci.command.memory | pci.command.bus_master, 0);
    expectEq("  reset", @intFromBool(try Bus.reset(config, f, Clock{})), 1);
    expectEq("  its command register", try Bus.setCommand(config, f, 0, 0) & 6, pci.command.memory);
    var room_2: [6]pci.Bar = undefined;
    const after = try Bus.bars(config, f, &room_2);
    var same: usize = 0;
    for (bars, after) |x, y| same += @intFromBool(std.meta.eql(x, y));
    expectEq("  BARs as before", same, bars.len);
    expectEq("  no driver is there", status[0], 0);
    expectEq("edu can't be reset by itself", @intFromBool(try Bus.reset(config, edu.function, Clock{})), 0);
}

/// Slots in use, but for what stays: the paging structures of our address space,
/// and memory that is kept for the next one who wants some.
fn ownSlots(vspace: *const mem.VSpace) usize {
    return vspace.objects.slots.used - vspace.objects.spares - vspace.pdpts - vspace.pds - vspace.pts;
}

/// The same, but for a process's paging structures too.
fn slotsHeld(vspace: *const mem.VSpace, p: *const proc.Process) usize {
    const v = &p.vspace;
    return ownSlots(vspace) - v.pdpts - v.pds - v.pts;
}

/// How much of what the child has `edu` copy is in its second buffer.
fn copiedBytes(in: []const volatile u8) usize {
    var n: usize = 0;
    for (msgs.copy_at..msgs.copy_at + msgs.copy_len) |i| n += @intFromBool(in[i] == byteAt(i));
    return n;
}

/// The badge of an interrupt, or 0 if none comes for a time: long when one
/// is wanted, short when not. It is polled for, so that one that does not
/// come is a failure and no hang.
fn interrupt(n: caps.Notification, wanted: bool) Word {
    const start = rdtsc();
    const patience = if (wanted) 5 * second else second / 10;
    while (rdtsc() - start < patience) {
        const badge = n.poll();
        if (badge != 0) return badge;
        asm volatile ("pause");
    }
    return 0;
}

/// The local APIC's ID of one of the kernel's cores.
fn apicOf(core: Word) !u8 {
    if (!t.CONFIG_ENABLE_SMP_SUPPORT) return irq.thisCore();
    const self: caps.TCB = .from(t.seL4_CapInitThreadTCB);
    try self.setAffinity(core);
    const id = irq.thisCore();
    try self.setAffinity(0);
    return id;
}

const edu_interrupt_status = 0x24;
const edu_raise = 0x60;
const edu_acknowledge = 0x64;

/// Have an `edu` interrupt us.
fn msi(bi: *const t.seL4_BootInfo, dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, irqs: *irq.Interrupts, edu: Edu) !void {
    const Bus = pci.Bus(Ecam);
    const objects = vspace.objects;
    const f = edu.function;
    const regs = try dev.map(edu.bar.address, edu.bar.size, t.seL4_AllRights, t.seL4_X86_Uncacheable);
    const m = try Bus.msi(config, f) orelse return error.NoMsi;
    print("MSI of {x:0>2}:{x:0>2}.{d}: {d}-bit address, {s}\n", .{ f.address.bus, f.address.dev, f.address.func, @as(u32, if (m.wide) 64 else 32), if (m.maskable) "can be masked" else "no mask" });

    const n: caps.Notification = .from(try objects.alloc(t.seL4_NotificationObject, 0));
    const slots = objects.slots.used;
    const one = try irqs.msi(f.address, irq.thisCore(), n, 1);
    const two = try irqs.msi(f.address, irq.thisCore(), n, 2);
    print("messages: 0x{x} to 0x{x}, 0x{x} to 0x{x}\n", .{ one.message.data, one.message.address, two.message.data, two.message.address });

    _ = try Bus.setCommand(config, f, pci.command.memory | pci.command.bus_master, 0);
    try Bus.enableMsi(config, f, m, one.message);
    const raise = reg32At(regs, edu_raise);
    const acknowledge = reg32At(regs, edu_acknowledge);
    raise.* = 1;
    expectEq("an interrupt, with badge", interrupt(n, true), 1);
    expectEq("  the device's reason", reg32At(regs, edu_interrupt_status).*, 1);
    raise.* = 2;
    expectEq("another, the first not acknowledged to the kernel", interrupt(n, true), 1);
    expectEq("  the device's reasons", reg32At(regs, edu_interrupt_status).*, 3);
    acknowledge.* = 3;
    expectEq("  and once it is told", reg32At(regs, edu_interrupt_status).*, 0);
    expectEq("no other", interrupt(n, false), 0);

    // An MSI is a write to memory.
    _ = try Bus.setCommand(config, f, 0, pci.command.bus_master);
    raise.* = 1;
    expectEq("not a bus master: none", interrupt(n, false), 0);
    _ = try Bus.setCommand(config, f, pci.command.bus_master, 0);
    expectEq("a bus master again: that one is lost", interrupt(n, false), 0);
    acknowledge.* = 1;

    try Bus.enableMsi(config, f, m, two.message);
    raise.* = 1;
    expectEq("with the other message, badge", interrupt(n, true), 2);
    acknowledge.* = 1;

    // To each core. Only that it arrives is seen here, and that one for a
    // processor that is not there does not.
    const cores: Word = if (t.CONFIG_ENABLE_SMP_SUPPORT) bi.numNodes else 1;
    var last: ?u8 = null;
    for (0..cores) |core| {
        const apic = try apicOf(core);
        if (last == apic) fail("core {d} is the one before it", .{core});
        last = apic;
        const i = try irqs.msi(f.address, apic, n, 16 + core);
        try Bus.enableMsi(config, f, m, i.message);
        print("to core {d}: 0x{x} to 0x{x}\n", .{ core, i.message.data, i.message.address });
        raise.* = 1;
        expectEq("  badge", interrupt(n, true), 16 + core);
        acknowledge.* = 1;
        try Bus.disableMsi(config, f, m);
        try irqs.release(i);
    }
    const nowhere = try irqs.msi(f.address, 0xfe, n, 3);
    try Bus.enableMsi(config, f, m, nowhere.message);
    raise.* = 1;
    expectEq("to no processor: none", interrupt(n, false), 0);
    acknowledge.* = 1;
    try irqs.release(nowhere);

    try Bus.enableMsi(config, f, m, two.message);
    try Bus.disableMsi(config, f, m);
    raise.* = 1;
    expectEq("turned off: none", interrupt(n, false), 0);
    acknowledge.* = 1;
    _ = try Bus.setCommand(config, f, 0, pci.command.bus_master);
    try irqs.release(one);
    try irqs.release(two);

    // Every vector the kernel has, and then none.
    var all: [irq.Interrupts.count]irq.Interrupt = undefined;
    for (&all) |*i| i.* = try irqs.msi(f.address, 0, n, 1);
    expectErr("one interrupt too many", irqs.msi(f.address, 0, n, 1), error.OutOfVectors);
    const spare = objects.slots.alloc() orelse return error.OutOfSlots;
    expectErr("the kernel's own limit", irqs.control.getMSI(objects.cnode, spare, 64, 0, 0, 0, 0, all.len), error.RangeError);
    objects.slots.free(spare);
    for (all) |i| try irqs.release(i);
    expectEq("slots left over", objects.slots.used - slots, 0);
}

/// The causes of the interrupts so far, after which there are no more of
/// them, nor any on their way.
fn settle(causes: *volatile u32, n: caps.Notification) u32 {
    const c = causes.*;
    _ = interrupt(n, false);
    return c & (e1000e.receive | e1000e.transmit);
}

/// Have an `e1000e` interrupt us by MSI-X. Its registers are in its first
/// BAR, the table in another.
fn msix(dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, irqs: *irq.Interrupts, f: pci.Function) !void {
    const Bus = pci.Bus(Ecam);
    const objects = vspace.objects;
    var room: [6]pci.Bar = undefined;
    const bars = try Bus.bars(config, f, &room);
    const m = try Bus.msix(config, f, bars) orelse return error.NoMsix;
    print("MSI-X of {x:0>2}:{x:0>2}.{d}: {d} entries in BAR {d} at 0x{x}, pending bits in BAR {d} at 0x{x}\n", .{ f.address.bus, f.address.dev, f.address.func, m.entries, m.table.bar, m.table.offset, m.pending.bar, m.pending.offset });
    if (m.entries != 5) return error.NotTheTableExpected;
    const regs = try dev.map(bars[0].address, bars[0].size, t.seL4_AllRights, t.seL4_X86_Uncacheable);
    e1000e.reset(@intFromPtr(regs));
    const table = try mapTable(dev, bars, m);

    const n: caps.Notification = .from(try objects.alloc(t.seL4_NotificationObject, 0));
    const one = try irqs.msi(f.address, irq.thisCore(), n, 1);
    const two = try irqs.msi(f.address, irq.thisCore(), n, 2);
    _ = try Bus.setCommand(config, f, pci.command.memory | pci.command.bus_master, 0);
    try Bus.setMsix(config, f, m, .masked);
    table.maskAll();
    table.set(0, one.message);
    table.set(4, two.message);

    const raise = reg32At(regs, e1000e.raise);
    const causes = reg32At(regs, e1000e.causes);
    reg32At(regs, e1000e.vectors).* = e1000e.receive_by_0_transmit_by_4;
    _ = causes.*;
    reg32At(regs, e1000e.enable).* = e1000e.receive | e1000e.transmit;

    table.mask(0, false);
    raise.* = e1000e.receive;
    expectEq("with everything masked: none", interrupt(n, false), 0);
    expectEq("  entry 0 is pending", @intFromBool(table.isPending(0)), 1);
    try Bus.setMsix(config, f, m, .on);
    expectEq("unmasked, entry 0's badge", interrupt(n, true), 1);
    expectEq("  entry 0 is pending", @intFromBool(table.isPending(0)), 0);
    expectEq("  the cause", settle(causes, n), e1000e.receive);

    raise.* = e1000e.transmit;
    expectEq("entry 4, masked: none", interrupt(n, false), 0);
    expectEq("  entries 0 and 4 are pending", @as(u64, @intFromBool(table.isPending(0))) << 1 | @intFromBool(table.isPending(4)), 1);
    table.mask(4, false);
    expectEq("unmasked, entry 4's badge", interrupt(n, true), 2);
    expectEq("  the cause", settle(causes, n), e1000e.transmit);

    raise.* = e1000e.receive;
    expectEq("entry 0 again, badge", interrupt(n, true), 1);
    expectEq("  the cause", settle(causes, n), e1000e.receive);
    // The two change places.
    table.set(0, two.message);
    table.mask(0, false);
    raise.* = e1000e.receive;
    expectEq("with entry 4's message, badge", interrupt(n, true), 2);
    expectEq("  the cause", settle(causes, n), e1000e.receive);

    reg32At(regs, e1000e.disable).* = 0xffff_ffff;
    table.maskAll();
    try Bus.setMsix(config, f, m, .off);
    _ = try Bus.setCommand(config, f, 0, pci.command.bus_master);
    try irqs.release(one);
    try irqs.release(two);
}

fn mapTable(dev: *mem.Device, bars: []const pci.Bar, m: pci.Msix) !pci.MsixTable {
    const uc = t.seL4_X86_Uncacheable;
    return .{
        .entries = m.entries,
        .table = @ptrCast(@alignCast(try dev.map(placeOf(bars, m.table), m.tableLen(), t.seL4_AllRights, uc))),
        .pending = @ptrCast(@alignCast(try dev.map(placeOf(bars, m.pending), m.pendingLen(), t.seL4_CanRead, uc))),
    };
}

/// Give an `e1000e`'s registers and interrupts to a process, but not its
/// MSI-X table. Then take it all back, and give it to another.
fn e1000eProcess(dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, irqs: *irq.Interrupts, f: pci.Function) !void {
    const Bus = pci.Bus(Ecam);
    const objects = vspace.objects;
    var room: [6]pci.Bar = undefined;
    const bars = try Bus.bars(config, f, &room);
    const m = try Bus.msix(config, f, bars) orelse return error.NoMsix;
    if (m.entries != 5 or bars[0].size != e1000e_msgs.registers_len) return error.NotTheDeviceExpected;
    const holder = for (bars) |b| {
        if (b.index == m.table.bar) break b;
    } else unreachable;
    const found = try Bus.setCommand(config, f, 0, 0);
    _ = try Bus.setCommand(config, f, pci.command.memory, pci.command.io | pci.command.bus_master);
    const table = try mapTable(dev, bars, m);
    const registers = try bars[0].grant(0, bars[0].size, m);
    const vectors_before = irqs.vectors.taken.count();
    const frames_before = dev.pieces.countTaken();

    const ep: caps.Endpoint = .from(try objects.alloc(t.seL4_EndpointObject, 0));
    var spawner: proc.Spawner = .{ .objects = objects, .vspace = vspace, .scratch = scratch };
    const p_config: proc.Config = .{ .image = e1000e_child, .endpoint = ep, .badge = 1, .fault_badge = 2, .priority = 100 };
    var p: proc.Process = try .create(&spawner, p_config);
    try p.mapDevice(dev, registers, bars[0].size, e1000e_msgs.registers);
    const page = m.table.offset & ~@as(u64, 4095);
    expectErr("the MSI-X table's page for the child", holder.grant(page, 4096, m), error.HoldsMsixTable);
    expectErr("  its frame, which is ours", p.mapDevice(dev, holder.address + page, 4096, e1000e_msgs.table), error.Taken);

    const n: caps.Notification = .from(try objects.alloc(t.seL4_NotificationObject, 0));
    const one = try irqs.msi(f.address, irq.thisCore(), n, 1);
    const two = try irqs.msi(f.address, irq.thisCore(), n, 2);
    try p.give(&spawner, n.any(), e1000e_msgs.slot_interrupt, t.seL4_CanRead, child_badge);
    try arm(config, f, m, table, one, two);
    try p.start();
    try e1000eChild(config, f, ep, n, .{ 1, 2 });
    // It leaves interrupts of both kinds, one held by the mask.
    table.mask(4, true);
    caps.reply(caps.message(0, 0, 0));
    try next(ep, 2, t.seL4_Fault_VMFault);
    const addr = caps.getMR(t.seL4_VMFault_Addr);
    expectEq("  a fault, writing to the table's page, at", addr, e1000e_msgs.table);
    expectEq("  its fsr (write, not present)", caps.getMR(t.seL4_VMFault_FSR), 6);
    _ = try p.mapFrame(addr, t.seL4_ReadWrite);
    caps.reply(caps.message(0, 0, 0));
    try next(ep, 1, rt.process.exit_label);
    expectEq("  the child exited, with", caps.getMR(0), 0);
    expectEq("  it left an interrupt", interrupt(n, true), 1);
    expectEq("  and one that is pending", @intFromBool(table.isPending(4)), 1);

    _ = try takeBack(dev, config, irqs, &p, .{ .function = f, .address = registers, .len = bars[0].size, .msix = .{ m, table }, .notification = n, .interrupts = &.{ one, two } });
    expectEq("taken back, its command register", try Bus.setCommand(config, f, 0, 0) & 7, pci.command.memory);
    // The device repeats an interrupt from a timer, once, and that may be late:
    // when it was stopped already, and then the bit is set again. It is lost
    // like the others if the device is stopped once more.
    const taken_back = rdtsc();
    while (rdtsc() - taken_back < second and (table.isPending(0) or table.isPending(4))) try Bus.stop(config, f, .{ m, table });
    expectEq("  nothing is pending", @intFromBool(table.isPending(0) or table.isPending(4)), 0);
    expectEq("  vectors not given back", irqs.vectors.taken.count() - vectors_before, 0);
    expectEq("  frames not given back", dev.pieces.countTaken() - frames_before, 0);

    // For the next: another notification, the same vectors.
    const n2: caps.Notification = .from(try objects.alloc(t.seL4_NotificationObject, 0));
    const three = try sameVector(irqs, f, n2, 4, one.vector);
    const four = try sameVector(irqs, f, n2, 8, two.vector);
    expectEq("the same vectors again", @intFromBool(three.vector == one.vector and four.vector == two.vector), 1);
    try arm(config, f, m, table, three, four);
    // The device is as the first child left it. We have it interrupt.
    const regs_at = 0x5000_1000_0000;
    const frame = try dev.pieces.take(registers, 12);
    try vspace.map(.from(frame), regs_at, t.seL4_ReadWrite, t.seL4_X86_Uncacheable);
    e1000e.reg(regs_at, e1000e.raise).* = e1000e.receive | e1000e.transmit;
    expectEq("an interrupt before the next child has it: none", interrupt(n2, false), 0);
    try dev.pieces.giveBack(registers, 4096);

    var q: proc.Process = try .create(&spawner, p_config);
    try q.mapDevice(dev, registers, bars[0].size, e1000e_msgs.registers);
    try q.give(&spawner, n2.any(), e1000e_msgs.slot_interrupt, t.seL4_CanRead, child_badge);
    try q.start();
    try e1000eChild(config, f, ep, n2, .{ 4, 8 });
    _ = try takeBack(dev, config, irqs, &q, .{ .function = f, .address = registers, .len = bars[0].size, .msix = .{ m, table }, .notification = n2, .interrupts = &.{ three, four } });
    expectEq("taken back, vectors not given back", irqs.vectors.taken.count() - vectors_before, 0);
    expectEq("  frames not given back", dev.pieces.countTaken() - frames_before, 0);
    // It waits for an answer, and would go on to its registers, a fault. It
    // gets our priority, or it would never run while we wait.
    try q.tcb.setPriority(spawner.authority, 255);
    caps.reply(caps.message(0, 0, 0));
    pause(second / 10);
    expectEq("  the child is stopped: nothing from it", ep.nbRecv().badge, 0);
    // The ports as they were: QEMU tells tools/pci-check only of those that
    // are on.
    _ = try Bus.setCommand(config, f, found & pci.command.io, 0);
}

/// Entry 0 raises one, entry 4 the other, once it may be a bus master.
fn arm(config: *Ecam, f: pci.Function, m: pci.Msix, table: pci.MsixTable, one: irq.Interrupt, two: irq.Interrupt) !void {
    const Bus = pci.Bus(Ecam);
    try Bus.setMsix(config, f, m, .masked);
    table.maskAll();
    table.set(0, one.message);
    table.set(4, two.message);
    table.mask(0, false);
    table.mask(4, false);
    try Bus.setMsix(config, f, m, .on);
}

/// Hear a child that was started out, up to its last message, which is not
/// answered.
fn e1000eChild(config: *Ecam, f: pci.Function, ep: caps.Endpoint, n: caps.Notification, badges: [2]Word) !void {
    try next(ep, 1, e1000e_msgs.label_quiet);
    expectEq("the child finds no interrupt", caps.getMR(0), 0);
    const allowed = try pci.Bus(Ecam).allowAllMemory(config, f);
    expectEq("the e1000e is quiet, and may reach all memory: its command register", allowed & 7, pci.command.memory | pci.command.bus_master);
    expectEq("  and interrupt: none before it is told to", interrupt(n, false), 0);
    for ([_]Word{ badges[0], badges[1], badges[0] }, [_]Word{ e1000e.receive, e1000e.transmit, e1000e.receive }) |badge, cause| {
        caps.reply(caps.message(0, 0, 0));
        try next(ep, 1, e1000e_msgs.label_interrupted);
        expectEq("  the child waited for an interrupt, with badge", caps.getMR(0), badge);
        expectEq("  the cause", caps.getMR(1), cause);
        // What the device repeated arrives meanwhile, and the child drops it.
        pause(second / 10);
    }
    caps.reply(caps.message(0, 0, 0));
    try next(ep, 1, e1000e_msgs.label_leaving);
}

fn pause(ticks: u64) void {
    const start = rdtsc();
    while (rdtsc() - start < ticks) asm volatile ("pause");
}

/// Where it is in memory. The BAR is one of these.
fn placeOf(bars: []const pci.Bar, p: pci.Msix.Place) u64 {
    for (bars) |b| if (b.index == p.bar) return b.address + p.offset;
    unreachable;
}

fn reg32At(p: [*]volatile u8, offset: usize) *volatile u32 {
    return @ptrCast(@alignCast(p + offset));
}

/// The next message, which must be this one.
fn next(ep: caps.Endpoint, badge: Word, label: Word) !void {
    const m = ep.recv();
    if (m.badge == badge and m.info.get_label() == label) return;
    print("expected badge {d} label 0x{x}, got badge {d} label 0x{x}\n", .{ badge, label, m.badge, m.info.get_label() });
    return error.WrongMessage;
}

const Listed = struct { functions: usize = 0, last_bus: u8 = 0, edu: ?Edu = null, second_edu: ?Edu = null, e1000e: ?pci.Function = null, second_e1000e: ?pci.Function = null, virtio_net: ?pci.Function = null };

/// List the PCI functions.
fn listPci(config: *Ecam) !Listed {
    const Bus = pci.Bus(Ecam);
    var found: Listed = .{};
    var walk: Bus.Walk = .init(config);
    while (true) {
        const f = walk.next() catch |e| {
            fail("a bus: error.{s}", .{@errorName(e)});
            continue;
        } orelse return found;
        found.functions += 1;
        found.last_bus = @max(found.last_bus, f.address.bus);
        // Nothing may be printed while this one sizes the display's.
        var room: [6]pci.Bar = undefined;
        const bars = Bus.bars(config, f, &room);
        if (f.vendor == 0x8086 and f.device == 0x10d3) {
            if (found.e1000e == null) found.e1000e = f else if (found.second_e1000e == null) found.second_e1000e = f;
        }
        if (f.vendor == 0x1af4 and f.device == 0x1041 and found.virtio_net == null) found.virtio_net = f;
        const a = f.address;
        print("{x:0>2}:{x:0>2}.{d} {x:0>4}:{x:0>4} class {x:0>6} revision {x:0>2}\n", .{ a.bus, a.dev, a.func, f.vendor, f.device, f.class, f.revision });
        const r = f.requester;
        if (!std.meta.eql(r, a)) print("  does DMA as {x:0>2}:{x:0>2}.{d}\n", .{ r.bus, r.dev, r.func });
        if (f.bridge) |b| print("  bridge to buses {d} to {d}{s}\n", .{ b.secondary, b.subordinate, if (b.followed) "" else ", not followed" });
        if (bars) |list| {
            for (list) |b| print("  BAR {d}: {s}{s} at 0x{x}, size 0x{x}\n", .{
                b.index,
                switch (b.kind) {
                    .io => "I/O ports",
                    .mem32 => "32-bit memory",
                    .mem64 => "64-bit memory",
                },
                if (b.prefetchable) ", prefetchable," else "",
                b.address,
                b.size,
            });
            if (f.vendor == 0x1234 and f.device == 0x11e8 and list.len != 0) {
                const edu: Edu = .{ .function = f, .bar = list[0] };
                if (found.edu == null) found.edu = edu else if (found.second_edu == null) found.second_edu = edu;
            }
            if (Bus.msix(config, f, list)) |has| {
                if (has) |m| print("  MSI-X: {d} entries in BAR {d} at 0x{x}, pending bits in BAR {d} at 0x{x}\n", .{ m.entries, m.table.bar, m.table.offset, m.pending.bar, m.pending.offset });
            } else |e| print("  MSI-X: error.{s}\n", .{@errorName(e)});
        } else |e| print("  BARs: error.{s}\n", .{@errorName(e)});
        if (Bus.msi(config, f)) |has| {
            if (has) |m| print("  MSI: up to {d} messages, {d}-bit address, {s}\n", .{ m.messages, @as(u32, if (m.wide) 64 else 32), if (m.maskable) "can be masked" else "no mask" });
        } else |e| print("  MSI: error.{s}\n", .{@errorName(e)});
        var express = false;
        var it = try Bus.capabilities(config, f);
        var some = false;
        while (it.next() catch |e| {
            print("  capabilities: error.{s}\n", .{@errorName(e)});
            continue;
        }) |c| {
            print("{s} 0x{x:0>2} at 0x{x}", .{ if (some) "," else "  capabilities", c.id, c.at });
            some = true;
            if (c.id == pci.cap.pci_express) express = true;
        }
        if (some) print("\n", .{});
        if (!express) continue;
        some = false;
        var ext = Bus.extendedCapabilities(config, f);
        while (ext.next() catch |e| {
            print("  extended capabilities: error.{s}\n", .{@errorName(e)});
            continue;
        }) |c| {
            print("{s} 0x{x:0>4} at 0x{x}", .{ if (some) "," else "  extended", c.id, c.at });
            some = true;
        }
        if (some) print("\n", .{});
    }
}

/// The same functions by both ways, in the same order, with the same
/// headers but for the status register.
fn compareWithPorts(config: *Ecam, ports: caps.X86_IOPort) !usize {
    var by_port: PortConfig = .{ .ports = ports };
    var walk: pci.Bus(Ecam).Walk = .init(config);
    var other: pci.Bus(PortConfig).Walk = .init(&by_port);
    var same: usize = 0;
    while (true) {
        const f = try walk.next();
        const g = try other.next();
        if (!std.meta.eql(f, g)) {
            fail("the ports have another function here", .{});
            return same;
        }
        const a = (f orelse return same).address;
        for (0..16) |i| {
            const r: u12 = @intCast(4 * i);
            const mask: u32 = if (r == pci.reg.command) 0xffff else 0xffff_ffff;
            const x = try config.read(u32, a, r) & mask;
            const y = try by_port.read(u32, a, r) & mask;
            if (x != y) fail("{x:0>2}:{x:0>2}.{d} register 0x{x}: 0x{x}, by port 0x{x}", .{ a.bus, a.dev, a.func, r, x, y });
        }
        same += 1;
    }
}

/// `devfn` is 8 times the device and the function.
fn portRead(ports: caps.X86_IOPort, bus: u32, devfn: u32, reg: u32) u32 {
    ports.out32(0xcf8, 0x80000000 | bus << 16 | devfn << 8 | reg) catch |e| fail("out32: {s}", .{@errorName(e)});
    return ports.in32(0xcfc) catch |e| {
        fail("in32: {s}", .{@errorName(e)});
        return 0;
    };
}

fn run(bi: *const t.seL4_BootInfo) !void {
    var slots: mem.Slots = .init(0x1000, &slot_bits);
    var n: usize = 0;
    const count = bi.untyped.end - bi.untyped.start;
    var dev: mem.Device = undefined;
    var objects: mem.Objects = .{ .cnode = root, .slots = &slots, .untypeds = &.{} };
    var vspace: mem.VSpace = .{ .root = .from(t.seL4_CapInitThreadVSpace), .objects = &objects };
    dev = .{
        .vspace = &vspace,
        .pieces = .{ .backend = .{ .objects = &objects }, .list = &pieces },
        .next = 0x6000_0000_0000,
        .end = 0x6001_0000_0000,
    };
    for (bi.untypedList[0..count], 0..) |u, i| {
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
    const window = try listAcpi(&dev, rsdp);
    const cfg = window.base;

    // ---- PCI configuration space ----
    const port_slot = slots.alloc().?;
    try caps.X86_IOPortControl.from(t.seL4_CapIOPortControl).issue(0xcf8, 0xcff, root, port_slot, 64);
    const ports: caps.X86_IOPort = .from(port_slot);
    const uc = t.seL4_X86_Uncacheable;

    // Two buses: 2 MiB, one frame.
    const made = slots.used;
    const two = try dev.map(cfg, 2 << 20, t.seL4_CanRead, uc);
    var frames: usize = 0;
    for (dev.pieces.list[0..dev.pieces.n]) |p| {
        if (p.state == .shared and p.attr == uc) frames += 1;
    }
    expectEq("frames for two buses", frames, 1);
    if (slots.used == made) fail("no slots used", .{});
    expectEq("device 0", @intFromBool(reg32(two) == portRead(ports, 0, 0, 0) and reg32(two) != 0xffffffff), 1);
    var same: usize = 0;
    var present: usize = 0;
    for (0..64) |d| {
        const id = reg32(two + (d << 15));
        if (id != 0xffffffff) present += 1;
        if (id == portRead(ports, cast(u32, d / 32), cast(u32, d % 32 * 8), 0)) same += 1;
    }
    expectEq("devices whose IDs agree with the ports", same, 64);
    if (present < 2) fail("only {d} devices", .{present});
    // One page of it again, at another address, by its large frame.
    const last_dev = try dev.map(cfg + (31 << 15) + 8, 4, t.seL4_CanRead, uc);
    expectEq("a second mapping reads the same", @intFromBool(reg32(last_dev) == portRead(ports, 0, 31 * 8, 8)), 1);
    if (last_dev == two + (31 << 15) + 8) fail("not another address", .{});
    expectErr("with other attributes", dev.map(cfg, 4, t.seL4_CanRead, t.seL4_X86_WriteBack), error.OtherAttributes);

    // ---- every PCI function ----
    var config: Ecam = .{ .mapper = .{ .dev = &dev }, .base = cfg, .first_bus = window.first_bus, .last_bus = window.last_bus };
    const found = try listPci(&config);
    print("PCI functions: {d}\n", .{found.functions});
    expectEq("of them the same by the ports", try compareWithPorts(&config, ports), found.functions);

    var iommus: ?dma.Iommu = .init(&objects, bi);
    print("the kernel {s} an IOMMU\n", .{if (iommus == null) "does not use" else "uses"});
    if (found.virtio_net) |f| if (found.edu) |edu| {
        const failed = failures;
        try resetFunction(&dev, &config, f, edu);
        if (failures == failed) print("ZEL4-RESET-OK\n", .{});
    };

    // ---- a device for a process ----
    var irqs: irq.Interrupts = .{ .objects = &objects };
    if (found.edu) |edu| {
        const failed = failures;
        const iommu: ?*dma.Iommu = if (iommus) |*x| x else null;
        try eduProcess(&dev, &vspace, &config, &irqs, edu, iommu);
        // The other one may be behind a bridge, and do DMA under its ID.
        if (found.second_edu) |other| {
            print("the second edu for a process\n", .{});
            try eduProcess(&dev, &vspace, &config, &irqs, other, iommu);
        }
        if (failures == failed) print("ZEL4-EDU-OK\n", .{});
    } else print("no edu to hand to a process\n", .{});

    // ---- interrupts ----
    if (found.second_edu) |edu| {
        const failed = failures;
        try msi(bi, &dev, &vspace, &config, &irqs, edu);
        if (failures == failed) print("ZEL4-MSI-OK\n", .{});
    } else print("no second edu to interrupt\n", .{});
    if (found.second_edu) |edu| {
        const failed = failures;
        const iommu: ?*dma.Iommu = if (iommus) |*x| x else null;
        print("DMA by {s} addresses\n", .{if (iommu == null) "physical" else "I/O"});
        try dmaMemory(&dev, &vspace, &config, edu, iommu);
        if (failures == failed) print("ZEL4-DMAMEM-OK\n", .{});
    }
    if (found.e1000e) |f| {
        const failed = failures;
        try msix(&dev, &vspace, &config, &irqs, f);
        if (failures == failed) print("ZEL4-MSIX-OK\n", .{});
    } else print("no e1000e to interrupt\n", .{});
    if (found.second_e1000e) |f| {
        const failed = failures;
        try e1000eProcess(&dev, &vspace, &config, &irqs, f);
        if (failures == failed) print("ZEL4-E1000E-OK\n", .{});
    } else print("no second e1000e for a process\n", .{});

    // ---- frames from 512 GiB up ----
    // There the kernel's untypeds are not multiples of their size, and the
    // first one's address in the kernel is 0. Nothing is read or written.
    for ([_]u64{ 0x80_0000_0000, 0x123_4567_8000 }) |at| {
        const f = try dev.pieces.take(at, 12);
        expectEq("frame high up at", try caps.X86_Page.from(f).getAddress(), at);
        try dev.pieces.giveBack(at, 1 << 12);
    }

    // ---- frames for one owner, from the top down and from the bottom up ----
    // In the registers of the last 32 buses, which nobody has mapped.
    const top_bus = window.last_bus & 0xe0;
    if (window.last_bus - top_bus != 31 or top_bus <= found.last_bus | 1) {
        print("a machine without 32 buses to spare: no frames taken\n", .{});
        return;
    }
    const top = cfg + (@as(u64, top_bus) << 20);
    for ([_]struct { off: u64, bits: u6 }{
        .{ .off = 0x7ff000, .bits = 12 },
        .{ .off = 0x400000, .bits = 12 },
        .{ .off = 0x405000, .bits = 12 },
        .{ .off = 0x800000, .bits = 21 },
        .{ .off = 0x200000, .bits = 21 },
        .{ .off = 0x404000, .bits = 12 },
    }) |x| {
        const f = try dev.pieces.take(top + x.off, x.bits);
        expectEq("frame at", try caps.X86_Page.from(f).getAddress(), top + x.off);
    }
    expectErr("the same again", dev.pieces.take(top + 0x405000, 12), error.Taken);
    expectErr("a mapped one", dev.pieces.take(cfg, 21), error.Taken);
    expectErr("a large one around pages", dev.pieces.take(top + 0x600000, 21), error.TooSmall);
    // A free page, then one that has an owner: refused before anything is made.
    const before = [_]u64{ slots.used, dev.pieces.n, dev.next };
    expectErr("mapping up to one that has an owner", dev.map(top + 0x403fff, 2, t.seL4_CanRead, uc), error.Taken);
    const after = [_]u64{ slots.used, dev.pieces.n, dev.next };
    expectEq("and nothing changed", @intFromBool(std.mem.eql(u64, &before, &after)), 1);
    expectErr("RAM", dev.pieces.take(0x1000000, 12), error.NoUntyped);
    expectErr("mapping past the last address", dev.map(~@as(Word, 0), 2, t.seL4_CanRead, uc), error.InvalidArgument);
    expectErr("mapping nothing", dev.map(cfg, 0, t.seL4_CanRead, uc), error.InvalidArgument);

    // ---- out of slots in the middle of a split ----
    {
        var bits = [_]u64{0};
        var few: mem.Slots = .init(few_slots, &bits);
        // Three left: one split, and half of the next.
        for (0..61) |_| _ = few.alloc();
        var tight: mem.Objects = .{ .cnode = root, .slots = &few, .untypeds = &.{} };
        dev.pieces.backend.objects = &tight;
        expectErr("a frame with three slots", dev.pieces.take(top + 0x1000000, 12), error.OutOfSlots);
        dev.pieces.backend.objects = &objects;
        expectEq("slots used by then", few.used, 63);
        const f = try dev.pieces.take(top + 0x1000000, 12);
        expectEq("frame at", try caps.X86_Page.from(f).getAddress(), top + 0x1000000);
    }

    // ---- a frame given back, and every cap of it gone ----
    {
        const at = top + 0x405000;
        // This one has been split off, so there is only the frame to make.
        try dev.pieces.giveBack(top + 0x404000, 4096);
        const used = slots.used;
        const old = try dev.pieces.take(top + 0x404000, 12);
        expectEq("slots for a frame", slots.used - used, 1);
        const second_cap = slots.alloc().?;
        try root.copy(second_cap, 64, root, old, 64, t.seL4_AllRights);
        try dev.pieces.giveBack(top + 0x404000, 4096);
        // An empty slot can be copied to.
        if (root.copy(second_cap, 64, root, port_slot, 64, t.seL4_AllRights)) |_| {
            try objects.free(second_cap);
        } else |e| fail("the copy is there: error.{s}", .{@errorName(e)});
        expectEq("  and once it is given back", slots.used - used, 0);
        try dev.pieces.giveBack(at, 4096);
        expectErr("  twice", dev.pieces.giveBack(at, 4096), error.NotTaken);
        const f = try dev.pieces.take(at, 12);
        expectEq("frame again at", try caps.X86_Page.from(f).getAddress(), at);
        expectErr("a mapped one given back", dev.pieces.giveBack(cfg, 2 << 20), error.NotTaken);
    }

    var small = dev;
    small.end = small.next + (2 << 20);
    expectErr("a range larger than the window", small.map(cfg + 0xa00000, (2 << 20) + 1, t.seL4_CanRead, uc), error.OutOfWindow);
}

pub fn main(bi: *const t.seL4_BootInfo) void {
    const mhz: u64 = if (extra(bi, t.SEL4_BOOTINFO_HEADER_X86_TSC_FREQ)) |b| std.mem.readInt(u32, b[0..4], .little) else 3000;
    second = mhz * 1_000_000;
    print("ZEL4-DEVICES-BEGIN\n", .{});
    run(bi) catch |e| fail("error.{s}", .{@errorName(e)});
    print("ZEL4-DEVICES-END failures={d}\n", .{failures});
    if (failures == 0) print("ZEL4-DEVICES-OK\n", .{});
}
