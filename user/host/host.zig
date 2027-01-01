// SPDX-License-Identifier: BSD-2-Clause
//
// What a root task that gives devices to processes needs of the machine (M21
// step 2): its memory and slots, the ACPI tables, the PCI functions, the IOMMU,
// interrupts, and a function's MSI-X table, which no driver gets.
//
// How a device is handed over and taken back differs with the device: a USB
// controller is reset by its registers, a disk by a function level reset, and
// some network cards not at all. So that is left to who knows the device, and
// here are the parts it is made of.

const std = @import("std");
const sel4 = @import("sel4");
const mem = @import("mem");
const acpi = @import("acpi");
const pci = @import("pci");
const dma = @import("dma");
const irq = @import("irq");
const proc = @import("proc");
const cast = sel4.cast;
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;

/// Where children's frames are filled (proc.Spawner).
pub const scratch = 0x5000_4000_0000;

/// It is large, and the parts of it point at each other: it is made where it
/// stays (init).
pub const Machine = struct {
    slots: mem.Slots,
    objects: mem.Objects,
    tables: acpi.Tables(AcpiMapper),
    vspace: mem.VSpace,
    dev: mem.Device,
    config: Ecam,
    irqs: irq.Interrupts,
    iommus: ?dma.Iommu,

    /// Slots from 0x1000, to the end of the CNode but for two words' worth.
    slot_bits: [62]u64,
    entries: [64]mem.Objects.Entry,
    /// A device's registers may be 256 pages, each a piece of its own.
    pieces: [2048]mem.Device.Pieces.Piece,

    pub fn init(m: *Machine, bi: *const t.seL4_BootInfo) !void {
        m.slots = .init(0x1000, &m.slot_bits);
        m.objects = .{ .cnode = .from(t.seL4_CapInitThreadCNode), .slots = &m.slots, .untypeds = &.{} };
        m.vspace = .{ .root = .from(t.seL4_CapInitThreadVSpace), .objects = &m.objects };
        m.dev = .{
            .vspace = &m.vspace,
            .pieces = .{ .backend = .{ .objects = &m.objects }, .list = &m.pieces },
            .next = 0x6000_0000_0000,
            .end = 0x6001_0000_0000,
        };
        m.irqs = .{ .objects = &m.objects };
        var n: usize = 0;
        for (bi.untypedList[0 .. bi.untyped.end - bi.untyped.start], 0..) |u, i| {
            const cap = bi.untyped.start + i;
            const bits = cast(u6, u.sizeBits);
            if (u.isDevice != 0) {
                try m.dev.pieces.add(cap, u.paddr, bits);
            } else if (0x1000000 <= u.paddr and n < m.entries.len) {
                m.entries[n] = .{ .cap = .from(cap), .ut = .{ .paddr = u.paddr, .size_bits = bits } };
                n += 1;
            }
        }
        m.objects.untypeds = m.entries[0..n];

        const rsdp = extra(bi, t.SEL4_BOOTINFO_HEADER_X86_ACPI_RSDP) orelse return error.NoRsdp;
        m.tables = try .init(.{ .dev = &m.dev }, rsdp);
        const mcfg: acpi.Mcfg = try .parse(try m.tables.find("MCFG") orelse return error.NoMcfg);
        const window = for (0..mcfg.count()) |i| {
            const e = try mcfg.get(i);
            if (e.segment == 0 and e.first_bus == 0) break e;
        } else return error.NoSegment0;
        m.config = .{ .mapper = .{ .dev = &m.dev }, .base = window.base, .first_bus = window.first_bus, .last_bus = window.last_bus };
        m.iommus = .init(&m.objects, bi);
    }

    /// The pin of an ISA interrupt. The table is mapped for it each time.
    pub fn isaPin(m: *Machine, source: u8) !acpi.Madt.Pin {
        const madt: acpi.Madt = try .parse(try m.tables.find("APIC") orelse return error.NoMadt);
        return try madt.isa(source) orelse error.NoPin;
    }

    /// Makes processes of this memory.
    pub fn spawner(m: *Machine) proc.Spawner {
        return .{ .objects = &m.objects, .vspace = &m.vspace, .scratch = scratch };
    }

    /// Slots in use, but for what stays: our paging structures, and memory that
    /// is kept for the next one who wants some.
    pub fn held(m: *const Machine) usize {
        const v = &m.vspace;
        return m.slots.used - m.objects.spares - v.pdpts - v.pds - v.pts;
    }

    /// Null: there is none, or the kernel does not use it.
    pub fn iommu(m: *Machine) ?*dma.Iommu {
        return if (m.iommus) |*x| x else null;
    }
};

/// Something the kernel adds to the boot info.
pub fn extra(bi: *const t.seL4_BootInfo, id: Word) ?[]const u8 {
    const base: [*]const u8 = @ptrFromInt(@intFromPtr(bi) + t.seL4_BootInfoFrameSize);
    var at: usize = 0;
    while (at < bi.extraLen) {
        const h: *align(1) const t.seL4_BootInfoHeader = @ptrCast(base + at);
        if (h.id == id) return base[at + @sizeOf(t.seL4_BootInfoHeader) .. at + h.len];
        at += h.len;
    }
    return null;
}

/// Ticks of the time stamp counter in a microsecond.
pub fn mhz(bi: *const t.seL4_BootInfo) u64 {
    return if (extra(bi, t.SEL4_BOOTINFO_HEADER_X86_TSC_FREQ)) |b| std.mem.readInt(u32, b[0..4], .little) else 3000;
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
pub const Ecam = pci.Ecam(PciMapper);
pub const Bus = pci.Bus(Ecam);

/// The physical address of something in a function's BARs, which Bus.msix found.
pub fn place(bars: []const pci.Bar, p: pci.Msix.Place) u64 {
    for (bars) |b| if (b.index == p.bar) return b.address + p.offset;
    unreachable; // Bus.msix looked
}

/// The MSI-X table, for us.
pub fn mapTable(dev: *mem.Device, bars: []const pci.Bar, m: pci.Msix) !pci.MsixTable {
    const uc = t.seL4_X86_Uncacheable;
    return .{
        .entries = m.entries,
        .table = @ptrCast(@alignCast(try dev.map(place(bars, m.table), m.tableLen(), t.seL4_AllRights, uc))),
        .pending = @ptrCast(@alignCast(try dev.map(place(bars, m.pending), m.pendingLen(), t.seL4_CanRead, uc))),
    };
}

/// Have the function send this message, and no other, by entry 0 of its table.
pub fn onlyEntry0(config: *Ecam, f: pci.Function, m: pci.Msix, table: pci.MsixTable, message: pci.Message) !void {
    try Bus.setMsix(config, f, m, .masked);
    table.maskAll();
    table.set(0, message);
    table.mask(0, false);
    try Bus.setMsix(config, f, m, .on);
}
