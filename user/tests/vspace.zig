// SPDX-License-Identifier: BSD-2-Clause
//
// Section 4: x86_64 paging structures, frame mapping, ASID pools.
// Mappings go at 512 GiB (PML4 slot 1), which the root task does not use.

const std = @import("std");
const sel4 = @import("sel4.zig");
const c = @import("common.zig");
const w = @import("workers.zig");
const Word = sel4.Word;
const Msg = sel4.Msg;
const print = c.print;
const expect = c.expect;
const expectEq = c.expectEq;
const root = c.root;
const depth = c.depth;
const slot = c.slot;

const vs = sel4.CapInitThreadVSpace;
const base: Word = 0x8000000000;
const rw: Word = 0x3;
const ro: Word = 0x2;

fn map(label: sel4.Label, cap: Word, vspace: Word, vaddr: Word) Msg {
    return sel4.invoke(cap, label, &.{ vaddr, 0 }, &.{vspace});
}

fn mapPage(cap: Word, vspace: Word, vaddr: Word, rights: Word) Msg {
    return sel4.invoke(cap, .X86PageMap, &.{ vaddr, rights, 0 }, &.{vspace});
}

fn showMsg(name: []const u8, m: Msg) void {
    print("{s}: badge={x} label={x} len={d}", .{ name, m.badge, m.info.label, m.info.length });
    for (m.mr[0..@min(m.info.length, 8)]) |v| print(" {x}", .{v});
    print("\n", .{});
}

/// Have worker 0 read address a, and report what happened: the value, or
/// the VM fault (after which the worker is restarted).
fn workerRead(name: []const u8, a: Word) void {
    w.start(0, .read, &.{a});
    expect("let worker run", w.setPriority(sel4.CapInitThreadTCB, sel4.CapInitThreadTCB, 50), sel4.NoError);
    expect("root back up", w.setPriority(sel4.CapInitThreadTCB, sel4.CapInitThreadTCB, 255), sel4.NoError);
    const f = sel4.nbRecv(w.faultEp());
    // A fault carries the worker's fault badge; a failed non-blocking
    // receive has badge 0 (and no defined message info).
    if (f.badge != 0) {
        showMsg(name, f);
        const regs = w.startRegs(0);
        expect("restart", w.writeRegisters(w.tcbSlot(0), false, &regs), sel4.NoError);
        sel4.reply(0, &.{}, &.{});
    } else {
        showMsg(name, w.report());
    }
}

fn workerWrite(name: []const u8, a: Word, v: Word) void {
    w.start(0, .write, &.{ a, v });
    expect("let worker run", w.setPriority(sel4.CapInitThreadTCB, sel4.CapInitThreadTCB, 50), sel4.NoError);
    expect("root back up", w.setPriority(sel4.CapInitThreadTCB, sel4.CapInitThreadTCB, 255), sel4.NoError);
    const f = sel4.nbRecv(w.faultEp());
    // A fault carries the worker's fault badge; a failed non-blocking
    // receive has badge 0 (and no defined message info).
    if (f.badge != 0) {
        showMsg(name, f);
        const regs = w.startRegs(0);
        expect("restart", w.writeRegisters(w.tcbSlot(0), false, &regs), sel4.NoError);
        sel4.reply(0, &.{}, &.{});
    } else {
        showMsg(name, w.report());
    }
}

pub fn run() void {
    print("== vspace\n", .{});
    const pdpt = slot(300);
    const pd = slot(301);
    const pt = slot(302);
    const frame = slot(303);
    const frame2 = slot(304);
    const frame_copy = slot(305);
    const large = slot(306);
    const pml4 = slot(307);
    const pool_ut = slot(308);
    const pool = slot(309);
    const pdpt2 = slot(310);
    const pt2 = slot(311);
    c.check("retype pdpt", c.retypeAt(sel4.X86_PDPTObject, 0, pdpt));
    c.check("retype pd", c.retypeAt(sel4.X86_PageDirectoryObject, 0, pd));
    c.check("retype pt", c.retypeAt(sel4.X86_PageTableObject, 0, pt));
    c.check("retype frame", c.retypeAt(sel4.X86_4K, 0, frame));
    c.check("retype frame2", c.retypeAt(sel4.X86_4K, 0, frame2));
    c.check("retype large", c.retypeAt(sel4.X86_LargePageObject, 0, large));
    c.check("retype pml4", c.retypeAt(sel4.X64_PML4Object, 0, pml4));
    c.check("retype pdpt2", c.retypeAt(sel4.X86_PDPTObject, 0, pdpt2));
    c.check("retype pt2", c.retypeAt(sel4.X86_PageTableObject, 0, pt2));

    // Missing levels.
    expect("map page, no tables", mapPage(frame, vs, base, rw), sel4.FailedLookup);
    expect("map pt, no pd", map(.X86PageTableMap, pt, vs, base), sel4.FailedLookup);
    expect("map pd, no pdpt", map(.X86PageDirectoryMap, pd, vs, base), sel4.FailedLookup);
    // Bad arguments.
    expect("map pdpt truncated", sel4.invoke(pdpt, .X86PDPTMap, &.{base}, &.{vs}), sel4.TruncatedMessage);
    expect("map pdpt no vspace", sel4.invoke(pdpt, .X86PDPTMap, &.{ base, 0 }, &.{}), sel4.TruncatedMessage);
    expect("map pdpt into non-vspace", map(.X86PDPTMap, pdpt, pt, base), sel4.InvalidCapability);
    expect("map pdpt in kernel half", map(.X86PDPTMap, pdpt, vs, 0xffffff8000000000), sel4.InvalidArgument);
    expect("map pdpt at user top", map(.X86PDPTMap, pdpt, vs, 0x7ffffffff000), sel4.NoError);
    expect("unmap pdpt", sel4.invoke(pdpt, .X86PDPTUnmap, &.{}, &.{}), sel4.NoError);
    expect("map pdpt into unassigned pml4", map(.X86PDPTMap, pdpt, pml4, base), sel4.InvalidCapability);
    // Build the levels down to a page.
    expect("map pdpt", map(.X86PDPTMap, pdpt, vs, base), sel4.NoError);
    expect("map pdpt again", map(.X86PDPTMap, pdpt, vs, base + (1 << 39)), sel4.InvalidCapability);
    expect("map pdpt2 over pdpt", map(.X86PDPTMap, pdpt2, vs, base), sel4.DeleteFirst);
    expect("map pd", map(.X86PageDirectoryMap, pd, vs, base), sel4.NoError);
    expect("map pt", map(.X86PageTableMap, pt, vs, base), sel4.NoError);
    expect("map pt2 over pt", map(.X86PageTableMap, pt2, vs, base), sel4.DeleteFirst);
    expect("map page misaligned", mapPage(frame, vs, base + 0x800, rw), sel4.AlignmentError);
    expect("map page in kernel half", mapPage(frame, vs, 0xffffff8000000000, rw), sel4.InvalidArgument);
    expect("map page at user top", mapPage(frame, vs, 0x7ffffffff000, rw), sel4.InvalidArgument);
    expect("map page", mapPage(frame, vs, base, rw), sel4.NoError);
    showMsg("page address", sel4.invoke(frame, .X86PageGetAddress, &.{}, &.{}));
    print("frame cap type: {d}\n", .{sel4.capIdentify(frame)});
    // x86 frames replace whatever page is mapped there.
    expect("map page over page", mapPage(frame2, vs, base, rw), sel4.NoError);
    expect("map page elsewhere while mapped", mapPage(frame, vs, base + 0x1000, rw), sel4.InvalidArgument);
    expect("remap page in place read-only", mapPage(frame, vs, base, ro), sel4.NoError);
    expect("remap page in place read-write", mapPage(frame, vs, base, rw), sel4.NoError);

    // The page is zeroed memory, shared through a copy of its cap.
    const p: *volatile [512]Word = @ptrFromInt(base);
    expectEq("fresh page word", p[7], 0);
    p[7] = 0x1234567;
    expect("copy frame cap", sel4.cnodeCopy(root, frame_copy, depth, root, frame, depth, ro), sel4.NoError);
    expect("map copy read-only", mapPage(frame_copy, vs, base + 0x1000, ro), sel4.NoError);
    const q: *volatile [512]Word = @ptrFromInt(base + 0x1000);
    expectEq("word through copy", q[7], 0x1234567);
    expect("map copy rw from ro cap", mapPage(frame_copy, vs, base + 0x1000, rw), sel4.NoError);
    workerWrite("worker writes read-only mapping", base + 0x1000 + 8, 5);
    workerRead("worker reads read-only mapping", base + 0x1000 + 7 * 8);
    workerWrite("worker writes rw mapping", base + 8, 0x77);
    expectEq("root sees worker write", p[1], 0x77);

    // Unmapping and deleting remove mappings.
    expect("unmap copy", sel4.invoke(frame_copy, .X86PageUnmap, &.{}, &.{}), sel4.NoError);
    expect("unmap copy again", sel4.invoke(frame_copy, .X86PageUnmap, &.{}, &.{}), sel4.NoError);
    workerRead("worker reads unmapped page", base + 0x1000);
    expect("delete mapped frame cap", sel4.cnodeDelete(root, frame, depth), sel4.NoError);
    workerRead("worker reads deleted page", base);
    expect("map frame2", mapPage(frame2, vs, base, rw), sel4.NoError);
    expect("unmap pt with page", sel4.invoke(pt, .X86PageTableUnmap, &.{}, &.{}), sel4.NoError);
    workerRead("worker reads below unmapped pt", base);
    expect("map page with pt gone", mapPage(frame_copy, vs, base + 0x2000, rw), sel4.FailedLookup);
    expect("frame2 still thinks it is mapped", mapPage(frame2, vs, base + 0x3000, rw), sel4.InvalidArgument);
    expect("unmap frame2", sel4.invoke(frame2, .X86PageUnmap, &.{}, &.{}), sel4.NoError);

    // A large page, mapped at PD level.
    expect("map large misaligned", mapPage(large, vs, base + 0x100000, rw), sel4.AlignmentError);
    expect("map large", mapPage(large, vs, base + 0x200000, rw), sel4.NoError);
    expect("map pt over large", map(.X86PageTableMap, pt2, vs, base + 0x200000), sel4.DeleteFirst);
    const l: *volatile [512]Word = @ptrFromInt(base + 0x200000 + 0x1ff000);
    l[511] = 0xabc;
    expectEq("large page last word", l[511], 0xabc);
    showMsg("large page address", sel4.invoke(large, .X86PageGetAddress, &.{}, &.{}));
    expect("unmap pd under large page", sel4.invoke(pd, .X86PageDirectoryUnmap, &.{}, &.{}), sel4.NoError);
    workerRead("worker reads below unmapped pd", base + 0x200000);
    expect("unmap pdpt", sel4.invoke(pdpt, .X86PDPTUnmap, &.{}, &.{}), sel4.NoError);

    // ASID pools: a new pool from a 4 KiB untyped, and a new PML4 in it.
    c.check("retype pool untyped", c.retypeAt(sel4.UntypedObject, 12, pool_ut));
    expect("make pool truncated", sel4.invoke(sel4.CapASIDControl, .X86ASIDControlMakePool, &.{pool}, &.{ pool_ut, root }), sel4.TruncatedMessage);
    expect("make pool from tcb", sel4.invoke(sel4.CapASIDControl, .X86ASIDControlMakePool, &.{ pool, depth }, &.{ sel4.CapInitThreadTCB, root }), sel4.InvalidCapability);
    expect("make pool", sel4.invoke(sel4.CapASIDControl, .X86ASIDControlMakePool, &.{ pool, depth }, &.{ pool_ut, root }), sel4.NoError);
    print("pool cap type: {d}\n", .{sel4.capIdentify(pool)});
    expect("make pool from used untyped", sel4.invoke(sel4.CapASIDControl, .X86ASIDControlMakePool, &.{ slot(312), depth }, &.{ pool_ut, root }), sel4.RevokeFirst);
    expect("assign non-pml4", sel4.invoke(pool, .X86ASIDPoolAssign, &.{}, &.{pdpt}), sel4.InvalidCapability);
    expect("assign pml4", sel4.invoke(pool, .X86ASIDPoolAssign, &.{}, &.{pml4}), sel4.NoError);
    expect("assign pml4 again", sel4.invoke(pool, .X86ASIDPoolAssign, &.{}, &.{pml4}), sel4.InvalidCapability);
    expect("map pdpt into new pml4", map(.X86PDPTMap, pdpt, pml4, base), sel4.NoError);
    expect("map pd into new pml4", map(.X86PageDirectoryMap, pd, pml4, base), sel4.NoError);
    expect("map pt into new pml4", map(.X86PageTableMap, pt, pml4, base), sel4.NoError);
    expect("map frame copy into new pml4", mapPage(frame_copy, pml4, base, rw), sel4.NoError);
    // Deleting the pool takes the ASID away: the PML4 can no longer be used.
    expect("delete pool", sel4.cnodeDelete(root, pool, depth), sel4.NoError);
    expect("map pt2 after pool gone", map(.X86PageTableMap, pt2, pml4, base + 0x200000), sel4.FailedLookup);
    expect("unmap frame copy after pool gone", sel4.invoke(frame_copy, .X86PageUnmap, &.{}, &.{}), sel4.NoError);
    expect("revoke pool untyped", sel4.cnodeRevoke(root, pool_ut, depth), sel4.NoError);
    expect("make pool again", sel4.invoke(sel4.CapASIDControl, .X86ASIDControlMakePool, &.{ pool, depth }, &.{ pool_ut, root }), sel4.NoError);
    expect("delete pml4", sel4.cnodeDelete(root, pml4, depth), sel4.NoError);
    for (300..313) |i| print("slot {d}: type {d}\n", .{ i, sel4.capIdentify(slot(i)) });
}
