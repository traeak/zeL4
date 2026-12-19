// SPDX-License-Identifier: BSD-2-Clause
//
// Section 8: IOSpace and I/O page table caps (IOMMU configuration only).
//
// No device does DMA here, so this checks what the kernel answers, not what
// the IOMMU does. The output depends on the machine (no IOMMU, three or
// four table levels, reserved regions), which both kernels see alike.
//
// I/O addresses stay below 2^47: the reference's debug build fails an
// assertion for higher ones (PLAN.md, M9 step 3).

const sel4 = @import("sel4.zig");
const c = @import("common.zig");
const Word = sel4.Word;
const Msg = sel4.Msg;
const print = c.print;
const expect = c.expect;
const root = c.root;
const depth = c.depth;
const slot = c.slot;

const vs = sel4.CapInitThreadVSpace;
const master = sel4.CapIOSpace;
const base: Word = 0x10000000;
const high: Word = 0x7ffffffff000;

const w_only: Word = 1;
const r_only: Word = 2;
const rw: Word = 3;

/// The badge that makes an IOSpace cap for a PCI device from the master cap.
fn capData(domain: Word, bus: Word, dev: Word, fun: Word) Word {
    return domain << 16 | bus << 8 | dev << 3 | fun;
}

fn mint(dest: Word, src: Word, badge: Word) Msg {
    return sel4.cnodeMint(root, dest, depth, root, src, depth, sel4.AllRights, badge);
}

fn copy(dest: Word, src: Word, rights: Word) Msg {
    return sel4.cnodeCopy(root, dest, depth, root, src, depth, rights);
}

fn delete(s: Word) Msg {
    return sel4.cnodeDelete(root, s, depth);
}

fn mapPT(table: Word, iospace: Word, addr: Word) Msg {
    return sel4.invoke(table, .X86IOPageTableMap, &.{addr}, &.{iospace});
}

fn unmapPT(table: Word) Msg {
    return sel4.invoke(table, .X86IOPageTableUnmap, &.{}, &.{});
}

fn mapIO(page: Word, iospace: Word, rights: Word, addr: Word) Msg {
    return sel4.invoke(page, .X86PageMapIO, &.{ rights, addr }, &.{iospace});
}

fn unmapPage(page: Word) Msg {
    return sel4.invoke(page, .X86PageUnmap, &.{}, &.{});
}

const max_levels = 6;

/// Map a page at addr, adding the I/O page tables it needs, which go in
/// the slots from tables on. Returns how many it took.
fn build(name: []const u8, iospace: Word, page: Word, rights: Word, addr: Word, tables: Word) Word {
    var n: Word = 0;
    while (n < max_levels) : (n += 1) {
        const m = mapIO(page, iospace, rights, addr);
        if (m.info.label != sel4.FailedLookup) {
            print("{s}: {d} tables, label={d}\n", .{ name, n, m.info.label });
            return n;
        }
        c.check("retype io page table", c.retypeAt(sel4.X86_IOPageTableObject, 0, tables + n));
        expect("map next table", mapPT(tables + n, iospace, addr), sel4.NoError);
    }
    print("{s}: gave up\n  FAIL\n", .{name});
    c.failures += 1;
    return n;
}

const pt = slot(700);
const pt2 = slot(701);
const pt_copy = slot(702);
const frame = slot(703);
const frame2 = slot(704);
const frame_copy = slot(705);
const large = slot(706);
const frame3 = slot(707);
const space = slot(710);
const space2 = slot(711);
const space3 = slot(712);
const tmp = slot(713);
const pts = slot(720);
const pts2 = slot(730);
const pts3 = slot(740);
const left = slot(750);

pub fn run() void {
    print("== iommu\n", .{});
    print("levels {x}, iospace cap type {d}\n", .{ c.bi.numIOPTLevels, sel4.capIdentify(master) });

    c.check("retype pt2", c.retypeAt(sel4.X86_IOPageTableObject, 0, pt2));
    c.check("retype frame", c.retypeAt(sel4.X86_4K, 0, frame));
    c.check("retype frame2", c.retypeAt(sel4.X86_4K, 0, frame2));
    c.check("retype frame3", c.retypeAt(sel4.X86_4K, 0, frame3));
    c.check("retype large", c.retypeAt(sel4.X86_LargePageObject, 0, large));
    expect("retype io page table", c.retypeAt(sel4.X86_IOPageTableObject, 0, pt), sel4.NoError);
    print("io page table cap type {d}\n", .{sel4.capIdentify(pt)});

    // What fails without an IOSpace cap.
    expect("pt bad label", sel4.invoke(pt, .X86PageTableMap, &.{base}, &.{root}), sel4.IllegalOperation);
    expect("map pt truncated", sel4.invoke(pt, .X86IOPageTableMap, &.{}, &.{root}), sel4.TruncatedMessage);
    expect("map pt no cap", sel4.invoke(pt, .X86IOPageTableMap, &.{base}, &.{}), sel4.TruncatedMessage);
    expect("map pt into a cnode", mapPT(pt, root, base), sel4.InvalidCapability);
    expect("copy unmapped pt", copy(pt_copy, pt, sel4.AllRights), sel4.IllegalOperation);
    expect("unmap unmapped pt", unmapPT(pt), sel4.NoError);
    expect("map io truncated", sel4.invoke(frame, .X86PageMapIO, &.{rw}, &.{root}), sel4.TruncatedMessage);
    expect("map io no cap", sel4.invoke(frame, .X86PageMapIO, &.{ rw, base }, &.{}), sel4.TruncatedMessage);
    expect("map io into a cnode", mapIO(frame, root, rw, base), sel4.InvalidCapability);
    expect("map io large page", mapIO(large, root, rw, base), sel4.InvalidCapability);
    if (sel4.capIdentify(master) == 0) {
        c.show("mint from no iospace", mint(space, master, capData(5, 0, 30, 3)));
        expect("delete pt", delete(pt), sel4.NoError);
        return;
    }

    ioSpaceCaps();
    tableContents();
    mappings();
    unmapOrders();
    reservedDevice();
    leaveMappings();
}

fn ioSpaceCaps() void {
    expect("iospace has no invocations", sel4.invoke(master, .X86IOPageTableMap, &.{base}, &.{root}), sel4.IllegalOperation);
    expect("mint domain 0", mint(space, master, capData(0, 0, 30, 3)), sel4.IllegalOperation);
    // Refused if reserved regions took the first domains.
    c.show("mint domain 1", mint(tmp, master, capData(1, 0, 29, 0)));
    _ = delete(tmp);
    expect("mint domain 0xffff", mint(tmp, master, capData(0xffff, 0xff, 31, 7)), sel4.NoError);
    expect("delete it", delete(tmp), sel4.NoError);
    expect("mint badge with high bits", mint(tmp, master, 0xffffffff00000000 | capData(5, 0, 28, 0)), sel4.NoError);
    expect("delete it too", delete(tmp), sel4.NoError);
    expect("mint", mint(space, master, capData(5, 0, 30, 3)), sel4.NoError);
    print("iospace cap type {d}\n", .{sel4.capIdentify(space)});
    expect("mint from minted", mint(space2, space, capData(6, 0, 30, 4)), sel4.IllegalOperation);
    expect("copy master", copy(tmp, master, sel4.AllRights), sel4.NoError);
    expect("mutate master copy", sel4.cnodeMutate(root, space2, depth, root, tmp, depth, capData(6, 0, 30, 4)), sel4.IllegalOperation);
    expect("mutate minted", sel4.cnodeMutate(root, space2, depth, root, space, depth, capData(6, 0, 30, 4)), sel4.IllegalOperation);
    expect("mint through master copy", mint(space2, tmp, capData(6, 0, 30, 4)), sel4.NoError);
    expect("delete master copy", delete(tmp), sel4.NoError);

    // The master cap and device 0 name no device.
    expect("map pt with master", mapPT(pt, master, base), sel4.InvalidCapability);
    expect("map io with master", mapIO(frame, master, rw, base), sel4.InvalidCapability);
    expect("mint device 0", mint(space3, master, capData(7, 0, 0, 0)), sel4.NoError);
    expect("map pt for device 0", mapPT(pt, space3, base), sel4.InvalidCapability);
    expect("delete device 0", delete(space3), sel4.NoError);
}

/// Read I/O page table entries. An unmapped table keeps its entries, so one
/// that held a page at the last level can be mapped one level up, where the
/// page counts as a table. The CPU can read that page, so it shows what the
/// kernel puts in a table: addresses and rights. (Three levels.)
fn tableContents() void {
    const page = slot(780);
    const page_copy = slot(781);
    const g = slot(782);
    const tables = slot(790);
    const vaddr: Word = 0x8000000000;
    // Entry 128 of its table at each of the last two levels.
    const addr = base + 128 * 0x1000;

    c.check("retype page", c.retypeAt(sel4.X86_4K, 0, page));
    for (0..3) |i| c.check("retype g", c.retypeAt(sel4.X86_4K, 0, g + i));
    expect("copy page", copy(page_copy, page, sel4.AllRights), sel4.NoError);
    cpuTables(vaddr);
    expect("page map copy", sel4.invoke(page_copy, .X86PageMap, &.{ vaddr, rw, 0 }, &.{vs}), sel4.NoError);

    if (build("map io page", space2, page, rw, addr, tables) == 3) {
        expect("last table out", unmapPT(tables + 2), sel4.NoError);
        expect("second table out", unmapPT(tables + 1), sel4.NoError);
        expect("last table one level up", mapPT(tables + 2, space2, addr), sel4.NoError);
        for ([_]Word{ r_only, w_only, rw }, 0..) |rights, i| {
            expect("map io through page", mapIO(g + i, space2, rights, base + (i + 1) * 0x1000), sel4.NoError);
        }
        const words: [*]const volatile Word = @ptrFromInt(vaddr);
        print("entries: {x} {x} {x} {x} {x}\n", .{ words[0], words[1], words[2], words[3], words[4] });
        expect("unmap one", unmapPage(g + 1), sel4.NoError);
        print("entries: {x} {x} {x} {x} {x}\n", .{ words[0], words[1], words[2], words[3], words[4] });
    }
    expect("delete its iospace", delete(space2), sel4.NoError);
    expect("page unmap copy", unmapPage(page_copy), sel4.NoError);
    cpuTablesDelete();
}

fn mappings() void {
    expect("map io, no tables", mapIO(frame, space, rw, base), sel4.FailedLookup);
    const n = build("map io", space, frame, rw, base, pts);

    // The same place again, with a page and with a table.
    expect("map io over page", mapIO(frame2, space, rw, base + 0xfff), sel4.DeleteFirst);
    expect("map pt over page", mapPT(pt, space, base), sel4.DeleteFirst);
    expect("map io mapped page", mapIO(frame, space, rw, base + 0x1000), sel4.InvalidCapability);
    expect("map mapped pt", mapPT(pts, space, base), sel4.InvalidCapability);

    // Rights.
    expect("map io no rights", mapIO(frame2, space, 0, base + 0x1000), sel4.InvalidArgument);
    expect("map io grant only", mapIO(frame2, space, 0xc, base + 0x1000), sel4.InvalidArgument);
    expect("map io write only", mapIO(frame2, space, w_only, base + 0x1000), sel4.NoError);
    expect("copy frame read-only", copy(frame_copy, frame2, r_only), sel4.NoError);
    expect("write only through read-only cap", mapIO(frame_copy, space, w_only, base + 0x2000), sel4.InvalidArgument);
    expect("read-write through read-only cap", mapIO(frame_copy, space, rw, base + 0x2000), sel4.NoError);
    expect("large page", mapIO(large, space, rw, base + 0x200000), sel4.InvalidCapability);

    // A frame is mapped for a device or for the CPU, not both.
    expect("page map of io frame", sel4.invoke(frame, .X86PageMap, &.{ 0x8000000000, rw, 0 }, &.{vs}), sel4.InvalidCapability);
    c.show("page address", sel4.invoke(frame, .X86PageGetAddress, &.{}, &.{}));
    expect("unmap io frame", unmapPage(frame), sel4.NoError);
    expect("unmap it again", unmapPage(frame), sel4.NoError);
    cpuMapped();
    expect("map io after unmap", mapIO(frame, space, rw, base), sel4.NoError);
    expect("delete read-only copy", delete(frame_copy), sel4.NoError);
    expect("map where it was", mapIO(frame3, space, r_only, base + 0x2000), sel4.NoError);

    // A device whose number is the root task's ASID (1).
    expect("mint device 0:0.1", mint(space3, master, capData(7, 0, 0, 1)), sel4.NoError);
    expect("unmap frame3", unmapPage(frame3), sel4.NoError);
    _ = build("map io for 0:0.1", space3, frame3, rw, base, pts2);
    expect("page map of its frame", sel4.invoke(frame3, .X86PageMap, &.{ base, rw, 0 }, &.{vs}), sel4.IllegalOperation);
    expect("unmap frame3 again", unmapPage(frame3), sel4.NoError);

    // Table caps.
    expect("copy mapped pt", copy(pt_copy, pts + n - 1, sel4.AllRights), sel4.NoError);
    expect("unmap copied pt", unmapPT(pts + n - 1), sel4.RevokeFirst);
    expect("delete pt copy", delete(pt_copy), sel4.NoError);

    // One table more than there are levels goes where a page would.
    expect("map pt as a page", mapPT(pt, space, base + 0x200000), sel4.NoError);
    c.show("map pt2 below it", mapPT(pt2, space, base + 0x200000));
    c.show("map io there", mapIO(frame3, space, rw, base + 0x200000));
    expect("unmap pt2", unmapPT(pt2), sel4.NoError);
    expect("unmap pt", unmapPT(pt), sel4.NoError);

    // A high address needs tables of its own, all but the first.
    _ = build("map io high", space, frame3, r_only, high, pts3);
    expect("unmap high", unmapPage(frame3), sel4.NoError);
}

/// The frame mapped for the CPU cannot be mapped for a device.
fn cpuMapped() void {
    const vaddr: Word = 0x8000000000;
    cpuTables(vaddr);
    expect("page map", sel4.invoke(frame, .X86PageMap, &.{ vaddr, rw, 0 }, &.{vs}), sel4.NoError);
    expect("map io of cpu frame", mapIO(frame, space, rw, base), sel4.InvalidCapability);
    expect("page unmap", unmapPage(frame), sel4.NoError);
    cpuTablesDelete();
}

const pdpt = slot(714);
const pd = slot(715);
const cpu_pt = slot(716);

fn cpuTables(vaddr: Word) void {
    c.check("retype pdpt", c.retypeAt(sel4.X86_PDPTObject, 0, pdpt));
    c.check("retype pd", c.retypeAt(sel4.X86_PageDirectoryObject, 0, pd));
    c.check("retype cpu pt", c.retypeAt(sel4.X86_PageTableObject, 0, cpu_pt));
    c.check("map pdpt", sel4.invoke(pdpt, .X86PDPTMap, &.{ vaddr, 0 }, &.{vs}));
    c.check("map pd", sel4.invoke(pd, .X86PageDirectoryMap, &.{ vaddr, 0 }, &.{vs}));
    c.check("map cpu pt", sel4.invoke(cpu_pt, .X86PageTableMap, &.{ vaddr, 0 }, &.{vs}));
}

fn cpuTablesDelete() void {
    c.check("delete cpu pt", delete(cpu_pt));
    c.check("delete pd", delete(pd));
    c.check("delete pdpt", delete(pdpt));
}

/// Tables, pages and the IOSpace cap unmapped or deleted in other orders
/// than they were mapped.
fn unmapOrders() void {
    // The tables mappings() left: frame at base, frame2 (write only) after it.
    var last: Word = 0;
    while (last + 1 < max_levels and sel4.capIdentify(pts + last + 1) != 0) last += 1;

    // An unmapped table keeps its entries, and has them when mapped again.
    expect("unmap last table", unmapPT(pts + last), sel4.NoError);
    expect("map io without it", mapIO(frame3, space, rw, base + 0x3000), sel4.FailedLookup);
    expect("map it again", mapPT(pts + last, space, base), sel4.NoError);
    expect("its page is still there", mapIO(frame3, space, rw, base), sel4.DeleteFirst);
    // A page unmapped while its table is out stays in the table.
    expect("unmap last table again", unmapPT(pts + last), sel4.NoError);
    expect("unmap page meanwhile", unmapPage(frame), sel4.NoError);
    expect("map the table again", mapPT(pts + last, space, base), sel4.NoError);
    expect("the page's entry is left", mapIO(frame, space, rw, base), sel4.DeleteFirst);

    // Delete a mapped table: the level above takes a new one.
    expect("delete last table", delete(pts + last), sel4.NoError);
    expect("map pt in its place", mapPT(pt, space, base), sel4.NoError);
    expect("map io in pt", mapIO(frame, space, rw, base), sel4.NoError);
    // frame2 was in the deleted table; unmapping it must leave frame3, now
    // at its address, alone.
    expect("map io at frame2's address", mapIO(frame3, space, rw, base + 0x1000), sel4.NoError);
    expect("unmap frame2", unmapPage(frame2), sel4.NoError);
    expect("frame3 is still there", mapIO(frame2, space, rw, base + 0x1000), sel4.DeleteFirst);
    expect("unmap frame3", unmapPage(frame3), sel4.NoError);
    expect("delete mapped frame", delete(frame), sel4.NoError);
    expect("map io in place of deleted", mapIO(frame2, space, rw, base), sel4.NoError);

    // The first table out, the others and the page still marked as mapped.
    expect("unmap first table", unmapPT(pts), sel4.NoError);
    expect("map io without any", mapIO(frame3, space, rw, base + 0x3000), sel4.FailedLookup);
    expect("pt2 as first table", mapPT(pt2, space, base), sel4.NoError);
    expect("unmap page not reached", unmapPage(frame2), sel4.NoError);
    expect("unmap table not reached", unmapPT(pt), sel4.NoError);
    expect("old first table as second", mapPT(pts, space, base), sel4.NoError);
    // The old second table has the same place, but is not in it any more.
    expect("unmap old second table", unmapPT(pts + 1), sel4.NoError);

    // Deleting an IOSpace cap with a copy leaves the mappings; the last one
    // takes the first table out.
    expect("copy iospace", copy(tmp, space, sel4.AllRights), sel4.NoError);
    expect("delete iospace", delete(space), sel4.NoError);
    expect("map below second table", mapPT(pt, tmp, base), sel4.NoError);
    // With three levels this reaches pt, which still has frame2's entry.
    c.show("map io through all", mapIO(frame3, tmp, rw, base));
    expect("delete last iospace", delete(tmp), sel4.NoError);
    expect("mint it again", mint(space, master, capData(9, 0, 30, 3)), sel4.NoError);
    expect("no tables now", mapIO(frame3, space, rw, base), sel4.FailedLookup);
    expect("pt2 still marked", mapPT(pt2, space, base), sel4.InvalidCapability);
    expect("other first table", unmapPT(pts), sel4.NoError);
    expect("map other first table", mapPT(pts, space, base), sel4.NoError);
    // pt2 is not the device's first table any more.
    expect("unmap pt2", unmapPT(pt2), sel4.NoError);
    // It stays, with what the tables below it still hold.
    expect("first table stays", mapIO(frame3, space, rw, base), sel4.DeleteFirst);
    expect("delete first table", delete(pts), sel4.NoError);
    expect("delete second table", delete(pt2), sel4.NoError);
    expect("delete pt", delete(pt), sel4.NoError);
    expect("delete iospace for good", delete(space), sel4.NoError);
}

/// 0:2.0 has a reserved region in some of the DMAR tables of tools/dmar;
/// then the kernel has made tables for it.
fn reservedDevice() void {
    const region: Word = 0x7e000000;
    c.show("mint 0:2.0", mint(space, master, capData(0x20, 0, 2, 0)));
    c.show("map io in region", mapIO(frame3, space, rw, region + 0x1000));
    c.show("map io after region", mapIO(frame3, space, rw, region + 0x4000));
    _ = unmapPage(frame3);
    const n = build("map io elsewhere", space, frame3, rw, base, slot(760));
    c.show("unmap", unmapPage(frame3));
    var i = n;
    while (0 < i) {
        i -= 1;
        c.check("delete table", delete(slot(760) + i));
    }
    c.show("map io in region again", mapIO(frame3, space, rw, region + 0x1000));
    c.show("delete 0:2.0", delete(space));
    c.show("mint 0:2.0 again", mint(space, master, capData(0x21, 0, 2, 0)));
    c.show("map io after delete", mapIO(frame3, space, rw, region + 0x1000));
    c.show("delete it", delete(space));
}

/// Mappings that stay: the tables can be read from outside (QEMU's
/// monitor) and compared, as nothing a root task sees shows them.
fn leaveMappings() void {
    expect("mint last", mint(space, master, capData(0x1234, 3, 17, 5)), sel4.NoError);
    c.check("retype r", c.retypeAt(sel4.X86_4K, 0, left));
    c.check("retype w", c.retypeAt(sel4.X86_4K, 0, left + 1));
    c.check("retype rw", c.retypeAt(sel4.X86_4K, 0, left + 2));
    _ = build("last, read only", space, left, r_only, base, slot(770));
    expect("last, write only", mapIO(left + 1, space, w_only, base + 0x1000), sel4.NoError);
    expect("last, read-write", mapIO(left + 2, space, rw, base + 0x2000), sel4.NoError);
}
