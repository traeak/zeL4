// SPDX-License-Identifier: BSD-2-Clause
//
// The root task of test-clear-iommu: zeL4 clears an I/O page table when it is
// unmapped, and the reference kernel does not (PLAN.md, M9 step 4). On the
// reference a device reaches the pages below through entries that are left.
// Only zeL4 runs this; the rest of the DMA checks are in dma.zig.

const sel4 = @import("sel4.zig");
const c = @import("common.zig");
const dma = @import("dma.zig");
const rt = @import("rt");
const Word = sel4.Word;
const Edu = dma.Edu;
const rw = dma.rw;
const check = c.check;
const slot = c.slot;

pub const panic = rt.panic;

comptime {
    _ = rt; // links in rt's _start
}

/// As main.zig's.
pub const rt_stack_size: usize = 1024 * 1024;

pub fn main(bi: *const c.BootInfo) void {
    const devices = dma.setUp(bi) orelse return;
    const d = &devices[0];
    d.stage = dma.newPage();
    dma.mint(d, 5);
    const first = d.tables;
    _ = dma.map(d, d.stage, rw, dma.stage_addr);

    mappedAgain(d);
    revoked(d);
    tableAsPage(d);
    firstTable(d, first);
    iospaceFirst(d);

    c.print("ZEL4-DMA-CLEAR-END failures={d}\n", .{c.failures});
    if (c.failures == 0) c.print("ZEL4-DMA-CLEAR-OK\n", .{});
}

/// A table mapped again has none of its pages, whether or not they were
/// unmapped meanwhile.
fn mappedAgain(d: *Edu) void {
    const addr = dma.base;
    const page = dma.newPage();
    const other = dma.newPage();
    const table = dma.map(d, page, rw, addr);
    _ = dma.map(d, other, rw, addr + 0x1ff000);
    d.both("under a table", addr, page, true, true);
    dma.unmapPT(table);
    dma.delete(page.io);
    dma.mapPT(table, d, addr);
    d.both("page deleted without its table", addr, page, false, false);
    d.both("page still marked as mapped", addr + 0x1ff000, other, false, false);
    dma.unmap(other);
    _ = dma.map(d, other, rw, addr);
    d.both("the table in use again", addr, other, true, true);
    dma.delete(table);
}

/// The memory of a page revoked while its table was out.
fn revoked(d: *Edu) void {
    const addr = dma.base + 0x200000;
    const ut = slot(21);
    check("retype untyped", c.retypeAt(sel4.UntypedObject, 12, ut));
    const table = dma.map(d, dma.pageFrom(ut), rw, addr);
    dma.unmapPT(table);
    check("revoke", sel4.cnodeRevoke(c.root, ut, c.depth));
    dma.mapPT(table, d, addr);
    d.both("revoked page's memory", addr, dma.pageFrom(ut), false, false);
    dma.delete(table);
}

/// One table more than there are levels is mapped as a page, so the device can
/// write its entries. They must be gone when it is mapped as a table. The
/// kernel rounds a table's address down to what the table covers, so the
/// extra one goes in the first entry of the last level.
fn tableAsPage(d: *Edu) void {
    const addr = dma.base + 0x400000;
    const under = dma.base + 0x600000;
    const page = dma.newPage();
    const victim = dma.newPage();
    _ = dma.map(d, page, rw, addr + 0x1000);
    const table = dma.newTable(d);
    dma.mapPT(table, d, addr);
    d.loadWord(dma.physical(victim) | 3);
    d.fromDevice(addr, 8);
    dma.unmapPT(table);
    dma.mapPT(table, d, under);
    d.both("through an entry the device wrote", under, victim, false, false);
    dma.delete(table);
}

/// The device's first table, whose entries are tables.
fn firstTable(d: *Edu, first: Word) void {
    const addr = dma.base + 0x800000;
    const page = dma.newPage();
    _ = dma.map(d, page, rw, addr);
    d.both("before the first table is unmapped", addr, page, true, true);
    dma.unmapPT(first);
    dma.mapPT(first, d, addr);
    stageAgain(d);
    d.both("first table mapped again", addr, page, false, false);
}

/// With the IOSpace cap deleted first, unmapping the table finds it out of
/// reach; it must be cleared all the same.
fn iospaceFirst(d: *Edu) void {
    const addr = dma.base + 0xa00000;
    const page = dma.newPage();
    const table = dma.map(d, page, rw, addr);
    d.both("before the iospace goes", addr, page, true, true);
    dma.delete(d.space);
    dma.unmapPT(table);
    dma.delete(page.io);
    dma.mint(d, 6);
    stageAgain(d);
    dma.mapPT(table, d, addr);
    d.both("table unmapped after its iospace", addr, page, false, false);
}

fn stageAgain(d: *Edu) void {
    dma.unmap(d.stage);
    _ = dma.map(d, d.stage, rw, dma.stage_addr);
}
