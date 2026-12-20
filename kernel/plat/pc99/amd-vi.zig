// SPDX-License-Identifier: GPL-2.0-only
//
// AMD-Vi, the AMD I/O Virtualization Technology (CONFIG_IOMMU). Upstream has
// no counterpart: it supports Intel VT-d only (intel-vtd.zig). Written from
// the AMD I/O Virtualization Technology (IOMMU) Specification, 48882.
//
// The IOMMUs share one device table, which has an entry for every PCI
// requester ID. An entry that is not valid would let the device's DMA
// through, so all of them are valid from the start and grant no access until
// an I/O page table is mapped (PLAN.md, M9 step 5).

const std = @import("std");
const config = @import("config");
const t = @import("../../types.zig");
const io = @import("../../machine/io.zig");
const hw = @import("hardware.zig");
const acpi = @import("acpi.zig");
const pci = @import("pci.zig");
const sel4 = @import("../../api/sel4.zig");
const kboot = @import("../../kernel/boot.zig");
const m = @import("../../arch/x86/machine.zig");
const sd = @import("../../arch/x86/model/statedata.zig");
const apic = @import("../../arch/x86/kernel/apic.zig");
const boot_sys = @import("../../arch/x86/kernel/boot_sys.zig");

comptime {
    if (!config.iommu) @compileError("amd-vi.zig is for CONFIG_IOMMU only");
}

// MMIO registers
const DEVTAB_REG = 0x0000;
const CMDBUF_REG = 0x0008;
const EVTLOG_REG = 0x0010;
const CONTROL_REG = 0x0018;
const EXCL_BASE_REG = 0x0020;
const EXCL_LIMIT_REG = 0x0028;
const EFR_REG = 0x0030;
const CMD_HEAD_REG = 0x2000;
const CMD_TAIL_REG = 0x2008;
const EVT_HEAD_REG = 0x2010;
const EVT_TAIL_REG = 0x2018;
const STATUS_REG = 0x2020;

// CONTROL_REG
const CONTROL_IOMMU_EN: u64 = 1 << 0;
const CONTROL_HT_TUN_EN: u64 = 1 << 1;
const CONTROL_EVENT_LOG_EN: u64 = 1 << 2;
const CONTROL_EVENT_INT_EN: u64 = 1 << 3;
const CONTROL_PASS_PW: u64 = 1 << 8;
const CONTROL_RES_PASS_PW: u64 = 1 << 9;
const CONTROL_COHERENT: u64 = 1 << 10;
const CONTROL_ISOC: u64 = 1 << 11;
const CONTROL_CMD_BUF_EN: u64 = 1 << 12;

// STATUS_REG; the first two are cleared by writing 1
const STATUS_EVENT_OVERFLOW: u64 = 1 << 0;
const STATUS_EVENT_LOG_INT: u64 = 1 << 1;
const STATUS_EVENT_LOG_RUN: u64 = 1 << 3;

// EFR_REG: Host Address Translation Size, 0 for four levels; 3 is reserved
const EFR_HATS = 10;
const EFR_HATS_MASK = 3;

/// Command buffer and event log: a page each, 256 entries of 16 bytes.
const RING_SIZE_BITS = t.PAGE_BITS;
const RING_SIZE: u32 = 1 << RING_SIZE_BITS;
const RING_ENTRY_SIZE = 16;
const RING_LENGTH_CODE: u64 = 8 << 56;

const CMD_COMPLETION_WAIT: u64 = 1 << 60;
const CMD_INVALIDATE_DEVTAB_ENTRY: u64 = 2 << 60;
const CMD_INVALIDATE_IOMMU_PAGES: u64 = 3 << 60;
const COMPLETION_WAIT_STORE: u64 = 1 << 0;
const COMPLETION_WAIT_FLUSH: u64 = 1 << 2;
/// With the S bit and the PDE bit: every address, page directories too.
const INVALIDATE_ALL_ADDRESSES: u64 = 0x7ffffffffffff000 | 1 << 0 | 1 << 1;

const EVENT_IO_PAGE_FAULT = 2;
const EVENT_TRIES = 100000;
/// In an event's flags: the transaction was a write.
const EVENT_FLAG_RW = 1 << 5;

// Device table entries: four 64-bit words. The second holds the domain ID;
// the rest of it, and the other two, stay 0: interrupts are not remapped.
const DEVTAB_ENTRIES = 1 << 16;
const DTE_WORDS = 4;
const DTE_SIZE_BITS = 5;
const DEVTAB_SIZE_BITS = 16 + DTE_SIZE_BITS;
const DEVTAB_PAGES = 1 << (DEVTAB_SIZE_BITS - t.PAGE_BITS);
const DTE_V: u64 = 1 << 0;
const DTE_TV: u64 = 1 << 1;
/// The number of levels in a device table entry, the level of the next table
/// in a page table entry (0: the entry maps a page).
const LEVEL_SHIFT = 9;
const PTE_PR: u64 = 1 << 0;
const IR: u64 = 1 << 61;
const IW: u64 = 1 << 62;
const ADDR_MASK: u64 = 0x000ffffffffff000;

/// As VT-d's when it has the choice: 39-bit I/O addresses.
const PT_LEVELS = 3;

/// The registers used take this much of each IOMMU's window.
pub const MMIO_PAGES = 4;

const iommu_id_t = u32;

var devtab: [*][DTE_WORDS]u64 = undefined;
var cmdbuf: [acpi.MAX_NUM_IVHD][*]volatile [2]u64 = undefined;
var evtlog: [acpi.MAX_NUM_IVHD][*]volatile [2]u64 = undefined;
var cmd_tail: [acpi.MAX_NUM_IVHD]u32 = @splat(0);
/// COMPLETION_WAIT stores the number of the wait here.
var completion: u64 align(8) = 0;
var completion_count: u64 = 0;

inline fn reg(i: iommu_id_t, offset: u32) *volatile u64 {
    return @ptrFromInt(hw.PPTR_DRHU_START + (@as(t.word_t, i) * MMIO_PAGES << t.PAGE_BITS) + offset);
}

// ---- commands ----

fn ring_doorbell(i: iommu_id_t) void {
    m.x86_mfence();
    reg(i, CMD_TAIL_REG).* = cmd_tail[i];
}

fn queue_command(i: iommu_id_t, first: u64, second: u64) void {
    const next = (cmd_tail[i] + RING_ENTRY_SIZE) % RING_SIZE;
    if (next == reg(i, CMD_HEAD_REG).* & (RING_SIZE - 1)) {
        ring_doorbell(i);
        while (next == reg(i, CMD_HEAD_REG).* & (RING_SIZE - 1)) {}
    }
    const slot = &cmdbuf[i][cmd_tail[i] / RING_ENTRY_SIZE];
    slot[0] = first;
    slot[1] = second;
    m.flushCacheRange(@intFromPtr(slot), 4);
    cmd_tail[i] = next;
}

/// Wait until the commands queued so far, and the DMA they concern, are done.
fn completion_wait(i: iommu_id_t) void {
    completion_count +%= 1;
    queue_command(i, CMD_COMPLETION_WAIT | hw.kpptr_to_paddr(&completion) | COMPLETION_WAIT_STORE | COMPLETION_WAIT_FLUSH, completion_count);
    ring_doorbell(i);
    const done: *volatile u64 = &completion;
    while (done.* != completion_count) {}
}

/// A device table entry has changed. What the IOMMU holds for the device's
/// domain goes too.
fn invalidate_device(dev: pci.dev_id_t) void {
    var i: iommu_id_t = 0;
    while (i < sd.x86KSnumDrhu) : (i += 1) queue_command(i, CMD_INVALIDATE_DEVTAB_ENTRY | dev, 0);
    invalidate_iotlb(dev);
}

pub fn invalidate_iotlb(dev: pci.dev_id_t) void {
    var i: iommu_id_t = 0;
    while (i < sd.x86KSnumDrhu) : (i += 1) {
        queue_command(i, CMD_INVALIDATE_IOMMU_PAGES | @as(u64, domain(dev)) << 32, INVALIDATE_ALL_ADDRESSES);
        completion_wait(i);
    }
}

// ---- device table ----

/// The IOTLB is tagged with the domain ID, so devices with different tables
/// must not share one. A device's own ID is used, not the number in the
/// IOSpace cap, which user space picks.
inline fn domain(dev: pci.dev_id_t) u16 {
    return @intCast(dev);
}

/// No access. TV and the number of levels are set, so that the IOMMU looks
/// for a translation, finds none, and reports it.
const dte_blocked: u64 = DTE_V | DTE_TV | PT_LEVELS << LEVEL_SHIFT;

fn write_dte(dev: pci.dev_id_t, value: u64) void {
    // The domain ID never changes, so one 64-bit store is enough.
    @as(*volatile u64, &devtab[dev][0]).* = value;
    m.flushCacheRange(@intFromPtr(&devtab[dev]), DTE_SIZE_BITS);
}

pub fn device_mapped(dev: pci.dev_id_t) bool {
    return devtab[dev][0] & IR != 0;
}

/// Physical address of the device's first I/O page table.
pub fn device_root(dev: pci.dev_id_t) t.paddr_t {
    return devtab[dev][0] & ADDR_MASK;
}

pub fn map_device(dev: pci.dev_id_t, root: t.paddr_t) void {
    write_dte(dev, dte_blocked | root | IR | IW);
    invalidate_device(dev);
}

pub fn unmap_device(dev: pci.dev_id_t) void {
    write_dte(dev, dte_blocked);
    invalidate_device(dev);
}

// ---- I/O page table entries ----

/// `next_level` is 0 for a page, else the level of the table at `paddr`,
/// where the last table is level 1.
pub fn pte_new(paddr: t.paddr_t, write: u1, read: u1, next_level: t.word_t) u64 {
    return PTE_PR | next_level << LEVEL_SHIFT | paddr | (if (read != 0) IR else 0) | (if (write != 0) IW else 0);
}

pub fn pte_present(pte: u64) bool {
    return pte & PTE_PR != 0;
}

pub fn pte_addr(pte: u64) t.paddr_t {
    return pte & ADDR_MASK;
}

// ---- events ----

fn process_event(i: iommu_id_t, event: [2]u64) void {
    const code = event[0] >> 60;
    const flags = (event[0] >> 48) & 0xfff;
    const source_id: u32 = @intCast(event[0] & 0xffff);

    if (code == EVENT_IO_PAGE_FAULT) {
        io.printf("IOMMU: DMA {s} page fault ", .{if (flags & EVENT_FLAG_RW == 0) "read" else "write"});
        io.printf("from 0x{x} (bus: 0x{x}/dev: 0x{x}/fun: 0x{x}) ", .{ source_id, pci.get_pci_bus(source_id), pci.get_pci_dev(source_id), pci.get_pci_fun(source_id) });
        io.printf("on address 0x{x}:{x} ", .{ event[1] >> 32, event[1] & 0xffffffff });
        io.printf("with flags 0x{x}\n", .{flags});
    } else {
        io.printf("IOMMU 0x{x}: event 0x{x}:{x}\n", .{ i, event[0], event[1] });
    }
}

fn process_events(i: iommu_id_t) void {
    const status = reg(i, STATUS_REG).*;

    // Cleared first: an event that comes later raises the interrupt again.
    // Only what is in the log now is handled, so this ends.
    reg(i, STATUS_REG).* = STATUS_EVENT_LOG_INT;
    const tail: u32 = @intCast(reg(i, EVT_TAIL_REG).* & (RING_SIZE - 1));
    var head: u32 = @intCast(reg(i, EVT_HEAD_REG).* & (RING_SIZE - 1));

    while (head != tail) {
        const slot = &evtlog[i][head / RING_ENTRY_SIZE];
        // The tail can move before the event is in memory. An event is
        // cleared once it is handled and no event has code 0, so this waits
        // for it, but not for ever.
        var tries: u32 = 0;
        while (slot[0] >> 60 == 0 and tries < EVENT_TRIES) : (tries += 1) std.atomic.spinLoopHint();
        process_event(i, slot.*);
        slot[0] = 0;
        slot[1] = 0;
        head = (head + RING_ENTRY_SIZE) % RING_SIZE;
    }
    reg(i, EVT_HEAD_REG).* = head;

    if (status & STATUS_EVENT_OVERFLOW != 0) {
        // Events were lost. Logging starts again once it was off.
        io.printf("IOMMU 0x{x}: event log overflow\n", .{i});
        const control = reg(i, CONTROL_REG).*;
        reg(i, CONTROL_REG).* = control & ~CONTROL_EVENT_LOG_EN;
        while (reg(i, STATUS_REG).* & STATUS_EVENT_LOG_RUN != 0) {}
        reg(i, STATUS_REG).* = STATUS_EVENT_OVERFLOW;
        reg(i, CONTROL_REG).* = control;
    }
}

pub fn amdvi_handle_fault() void {
    var i: iommu_id_t = 0;
    while (i < sd.x86KSnumDrhu) : (i += 1) process_events(i);
}

// ---- the interrupt, set up in the IOMMU's PCI function ----

const PCI_COMMAND = 0x04;
const PCI_COMMAND_MASTER = 1 << 2;
const PCI_CAPABILITIES = 0x34;
const PCI_CAP_MSI = 0x05;
const MSI_ENABLE = 1 << 16;
const MSI_MULTIPLE = 7 << 20;
const MSI_64BIT = 1 << 23;

fn pci_select(dev: pci.dev_id_t, offset: u32) void {
    m.out32(0xcf8, 0x80000000 | dev << 8 | (offset & 0xfc));
}

fn pci_read32(dev: pci.dev_id_t, offset: u32) u32 {
    pci_select(dev, offset);
    return m.in32(0xcfc);
}

fn pci_write32(dev: pci.dev_id_t, offset: u32, value: u32) void {
    pci_select(dev, offset);
    m.out32(0xcfc, value);
}

fn enable_msi(dev: pci.dev_id_t, cpu_id: t.cpu_id_t) bool {
    const apic_base: u32 = @truncate(apic.apic_get_base_paddr());
    if (apic_base == 0) return false;

    var cap = pci_read32(dev, PCI_CAPABILITIES) & 0xfc;
    // There is room for 48 capabilities: a longer list is a loop.
    for (0..48) |_| {
        if (cap == 0) return false;
        const header = pci_read32(dev, cap);
        if (header & 0xff == PCI_CAP_MSI) {
            const data_offset: u32 = if (header & MSI_64BIT != 0) 12 else 8;
            pci_write32(dev, cap + 4, apic_base | cpu_id << 12);
            if (header & MSI_64BIT != 0) pci_write32(dev, cap + 8, 0);
            pci_write32(dev, cap + data_offset, hw.int_iommu);
            // The upper half of the command register is the status, whose
            // bits are cleared by writing 1.
            pci_write32(dev, PCI_COMMAND, (pci_read32(dev, PCI_COMMAND) & 0xffff) | PCI_COMMAND_MASTER);
            pci_write32(dev, cap, (header & ~@as(u32, MSI_MULTIPLE)) | MSI_ENABLE);
            return true;
        }
        cap = (header >> 8) & 0xfc;
    }
    return false;
}

// ---- boot ----

/// The pages amdvi_init takes from it_alloc_paging. Two regions of one
/// device can share tables, so with reserved regions this may be too many.
pub fn amdvi_get_n_paging(rmrr_list: *const acpi.acpi_rmrr_list_t) t.word_t {
    if (sd.x86KSnumDrhu == 0) return 0;

    var size: t.word_t = DEVTAB_PAGES + 2 * @as(t.word_t, sd.x86KSnumDrhu);
    for (rmrr_list.entries[0..rmrr_list.num]) |entry| {
        const region: t.v_region_t = .{ .start = entry.base, .end = @as(t.word_t, entry.limit) + 1 };
        size += 1; // the first table
        for (1..PT_LEVELS) |level| size += kboot.get_n_paging(region, sel4.seL4_PageBits + level * sel4.seL4_IOPageTableIndexBits);
    }
    return size;
}

pub fn amdvi_init_num_iopts(num_iommus: u32) bool {
    sd.x86KSnumDrhu = num_iommus;
    sd.x86KSFirstValidIODomain = 0;
    sd.x86KSnumIODomainIDBits = 16;
    sd.x86KSnumIOPTLevels = PT_LEVELS;

    var i: iommu_id_t = 0;
    while (i < num_iommus) : (i += 1) {
        const features = reg(i, EFR_REG).*;
        io.printf("IOMMU 0x{x}: features 0x{x}\n", .{ i, features });
        if ((features >> EFR_HATS) & EFR_HATS_MASK == EFR_HATS_MASK) {
            io.printf("IOMMU 0x{x}: no I/O page tables\n", .{i});
            return false;
        }
    }
    io.printf("IOMMU: Using {d} page-table levels\n", .{sd.x86KSnumIOPTLevels});
    return true;
}

/// Let a device reach a page of a region reserved for it, at its own address.
fn map_reserved_page(dev: pci.dev_id_t, addr: t.paddr_t) void {
    if (!device_mapped(dev)) {
        const root = kboot.it_alloc_paging();
        m.flushCacheRange(root, sel4.seL4_IOPageTableBits);
        write_dte(dev, dte_blocked | hw.pptr_to_paddr(root) | IR | IW);
        sd.x86KSFirstValidIODomain += 1;
    }
    var table: [*]u64 = @ptrFromInt(hw.paddr_to_pptr(device_root(dev)));
    var level: t.word_t = PT_LEVELS - 1;
    while (true) : (level -= 1) {
        const slot = &table[(addr >> @intCast(sel4.seL4_PageBits + sel4.seL4_IOPageTableIndexBits * level)) & t.MASK(sel4.seL4_IOPageTableIndexBits)];
        if (level == 0) {
            slot.* = pte_new(addr, 1, 1, 0);
            m.flushCacheRange(@intFromPtr(slot), sel4.seL4_IOPageTableEntryBits);
            return;
        }
        if (!pte_present(slot.*)) {
            const next = kboot.it_alloc_paging();
            m.flushCacheRange(next, sel4.seL4_IOPageTableBits);
            slot.* = pte_new(hw.pptr_to_paddr(next), 1, 1, level);
            m.flushCacheRange(@intFromPtr(slot), sel4.seL4_IOPageTableEntryBits);
        }
        table = @ptrFromInt(hw.paddr_to_pptr(pte_addr(slot.*)));
    }
}

fn create_device_table(rmrr_list: *const acpi.acpi_rmrr_list_t) void {
    const start = kboot.it_alloc_paging();
    for (1..DEVTAB_PAGES) |page| {
        const next = kboot.it_alloc_paging();
        std.debug.assert(next == start + page * t.BIT(t.PAGE_BITS));
    }
    devtab = @ptrFromInt(start);
    for (0..DEVTAB_ENTRIES) |dev| devtab[dev] = .{ dte_blocked, domain(@intCast(dev)), 0, 0 };

    for (rmrr_list.entries[0..rmrr_list.num]) |entry| {
        var addr: t.paddr_t = t.ROUND_DOWN(entry.base, t.PAGE_BITS);
        while (addr <= entry.limit) : (addr += t.BIT(t.PAGE_BITS)) map_reserved_page(entry.device, addr);
    }
    var line = start;
    while (line < start + t.BIT(DEVTAB_SIZE_BITS)) : (line += t.BIT(t.PAGE_BITS)) m.flushCacheRange(line, t.PAGE_BITS);
}

fn enable(i: iommu_id_t, ivhd: acpi.acpi_ivhd_t, cpu_id: t.cpu_id_t) bool {
    cmdbuf[i] = @ptrFromInt(kboot.it_alloc_paging());
    evtlog[i] = @ptrFromInt(kboot.it_alloc_paging());
    m.flushCacheRange(@intFromPtr(cmdbuf[i]), RING_SIZE_BITS);
    m.flushCacheRange(@intFromPtr(evtlog[i]), RING_SIZE_BITS);

    // Firmware may have left it on.
    reg(i, CONTROL_REG).* = 0;
    reg(i, EXCL_BASE_REG).* = 0;
    reg(i, EXCL_LIMIT_REG).* = 0;
    reg(i, STATUS_REG).* = STATUS_EVENT_OVERFLOW | STATUS_EVENT_LOG_INT;
    reg(i, DEVTAB_REG).* = hw.pptr_to_paddr(@intFromPtr(devtab)) | (DEVTAB_PAGES - 1);
    reg(i, CMDBUF_REG).* = hw.pptr_to_paddr(@intFromPtr(cmdbuf[i])) | RING_LENGTH_CODE;
    reg(i, EVTLOG_REG).* = hw.pptr_to_paddr(@intFromPtr(evtlog[i])) | RING_LENGTH_CODE;
    reg(i, CMD_HEAD_REG).* = 0;
    reg(i, CMD_TAIL_REG).* = 0;
    reg(i, EVT_HEAD_REG).* = 0;
    reg(i, EVT_TAIL_REG).* = 0;
    cmd_tail[i] = 0;

    if (!enable_msi(ivhd.device, cpu_id)) {
        io.printf("IOMMU 0x{x}: no message signalled interrupt\n", .{i});
        return false;
    }

    io.printf("IOMMU 0x{x}: enabling...", .{i});
    var control = CONTROL_EVENT_LOG_EN | CONTROL_EVENT_INT_EN | CONTROL_CMD_BUF_EN;
    // What the firmware says the hardware needs.
    for ([_]u64{ CONTROL_HT_TUN_EN, CONTROL_PASS_PW, CONTROL_RES_PASS_PW, CONTROL_ISOC }, 0..) |bit, flag| {
        if ((ivhd.flags >> @intCast(flag)) & 1 != 0) control |= bit;
    }
    if (ivhd.flags & acpi.IVHD_FLAG_COHERENT != 0) control |= CONTROL_COHERENT;
    reg(i, CONTROL_REG).* = control;
    reg(i, CONTROL_REG).* = control | CONTROL_IOMMU_EN;

    // Nothing the IOMMU held before counts. QEMU also lets a device through
    // until its entry is invalidated.
    for (0..DEVTAB_ENTRIES) |dev| {
        queue_command(i, CMD_INVALIDATE_DEVTAB_ENTRY | dev, 0);
        queue_command(i, CMD_INVALIDATE_IOMMU_PAGES | @as(u64, domain(@intCast(dev))) << 32, INVALIDATE_ALL_ADDRESSES);
    }
    completion_wait(i);
    io.printf(" enabled\n", .{});
    return true;
}

pub fn amdvi_init(cpu_id: t.cpu_id_t, rmrr_list: *const acpi.acpi_rmrr_list_t) bool {
    if (sd.x86KSnumDrhu == 0) return true;

    create_device_table(rmrr_list);
    var i: iommu_id_t = 0;
    while (i < sd.x86KSnumDrhu) : (i += 1) {
        if (!enable(i, boot_sys.boot_state.ivhd_list[i], cpu_id)) return false;
    }
    return true;
}
