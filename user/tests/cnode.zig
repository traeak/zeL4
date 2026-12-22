// SPDX-License-Identifier: BSD-2-Clause
//
// Section 1: CNode invocations, untyped retype, delete and revoke.

const sel4 = @import("sel4.zig");
const cast = @import("sel4").cast;
const Word = sel4.Word;
const c = @import("common.zig");
const print = c.print;
const expect = c.expect;
const expectEq = c.expectEq;
const root = c.root;
const depth = c.depth;
const slot = c.slot;
const retype = c.retype;

pub fn run() void {
    print("== cnode and untyped\n", .{});

    // Every initial cap's type.
    print("initial cap types:", .{});
    for (0..sel4.NumInitialCaps) |cap| print(" {d}", .{sel4.capIdentify(cap)});
    print("\n", .{});

    // Invoking an empty slot. NBSend: a non-blocking send of an invalid cap
    // only logs (a blocking one would fault the root task).
    sel4.nbSend(slot(0), 0, &.{}, &.{});
    print("nbsend to empty slot: returned\n", .{});

    // Decode errors on the root CNode.
    expect("cnode bad label", sel4.invoke(root, .InvalidInvocation, &.{}, &.{}), sel4.IllegalOperation);
    expect("cnode copy truncated", sel4.invoke(root, .CNodeCopy, &.{ slot(0), depth }, &.{}), sel4.TruncatedMessage);
    expect("cnode copy no src root", sel4.invoke(root, .CNodeCopy, &.{ slot(0), depth, sel4.CapInitThreadTCB, depth, sel4.AllRights }, &.{}), sel4.TruncatedMessage);
    expect("cnode copy depth 65", sel4.cnodeCopy(root, slot(0), 65, root, sel4.CapInitThreadTCB, depth, sel4.AllRights), sel4.RangeError);
    expect("cnode copy depth 0", sel4.cnodeCopy(root, slot(0), 0, root, sel4.CapInitThreadTCB, depth, sel4.AllRights), sel4.RangeError);
    expect("cnode copy depth 13", sel4.cnodeCopy(root, slot(0), 13, root, sel4.CapInitThreadTCB, depth, sel4.AllRights), sel4.FailedLookup);
    expect("cnode copy into occupied", sel4.cnodeCopy(root, sel4.CapInitThreadTCB, depth, root, sel4.CapInitThreadTCB, depth, sel4.AllRights), sel4.DeleteFirst);
    expect("cnode copy from empty", sel4.cnodeCopy(root, slot(0), depth, root, slot(1), depth, sel4.AllRights), sel4.FailedLookup);
    expect("cnode copy src not cnode", sel4.cnodeCopy(root, slot(0), depth, sel4.CapInitThreadTCB, 0, depth, sel4.AllRights), sel4.FailedLookup);
    expect("cnode copy irq control", sel4.cnodeCopy(root, slot(0), depth, root, sel4.CapIRQControl, depth, sel4.AllRights), sel4.IllegalOperation);
    expect("cnode delete empty", sel4.cnodeDelete(root, slot(0), depth), sel4.NoError);
    expect("cnode revoke empty", sel4.cnodeRevoke(root, slot(0), depth), sel4.NoError);
    expect("cnode savecaller", sel4.cnodeSaveCaller(root, slot(0), depth), sel4.NoError);
    expect("cnode cancel badged on tcb", sel4.cnodeCancelBadgedSends(root, sel4.CapInitThreadTCB, depth), sel4.IllegalOperation);

    // Untyped retype argument checks.
    expect("retype truncated", sel4.invoke(c.ut, .UntypedRetype, &.{ sel4.EndpointObject, 0, 0, 0, slot(0) }, &.{root}), sel4.TruncatedMessage);
    expect("retype bad type", retype(sel4.ObjectTypeCount, 0, 0, 1), sel4.InvalidArgument);
    expect("retype huge type", retype(1 << 63, 0, 0, 1), sel4.InvalidArgument);
    expect("retype untyped size 64", retype(sel4.UntypedObject, 64, 0, 1), sel4.RangeError);
    expect("retype untyped size 3", retype(sel4.UntypedObject, 3, 0, 1), sel4.InvalidArgument);
    expect("retype cnode size 0", retype(sel4.CapTableObject, 0, 0, 1), sel4.InvalidArgument);
    expect("retype cnode size 63", retype(sel4.CapTableObject, 63, 0, 1), sel4.RangeError);
    expect("retype count 0", retype(sel4.EndpointObject, 0, 0, 0), sel4.RangeError);
    expect("retype count 257", retype(sel4.EndpointObject, 0, 0, 257), sel4.RangeError);
    const root_slots = @as(Word, 1) << cast(u6, c.bi.initThreadCNodeSizeBits);
    expect("retype offset past cnode", sel4.untypedRetype(c.ut, sel4.EndpointObject, 0, root, 0, 0, root_slots, 1), sel4.RangeError);
    expect("retype window past cnode", sel4.untypedRetype(c.ut, sel4.EndpointObject, 0, root, 0, 0, root_slots - 1, 2), sel4.RangeError);
    expect("retype into occupied", sel4.untypedRetype(c.ut, sel4.EndpointObject, 0, root, 0, 0, sel4.CapInitThreadTCB, 1), sel4.DeleteFirst);
    expect("retype node not cnode", sel4.untypedRetype(c.ut, sel4.EndpointObject, 0, root, sel4.CapInitThreadTCB, depth, 0, 1), sel4.FailedLookup);
    expect("retype node depth 65", sel4.untypedRetype(c.ut, sel4.EndpointObject, 0, root, root, 65, 0, 1), sel4.RangeError);
    expect("retype too big", retype(sel4.UntypedObject, c.ut_bits + 1, 0, 1), sel4.NotEnoughMemory);
    expect("retype on tcb", sel4.untypedRetype(sel4.CapInitThreadTCB, sel4.EndpointObject, 0, root, 0, 0, slot(0), 1), sel4.IllegalOperation);

    // One of each object, and their cap types.
    const objs = [_]struct { ty: Word, bits: Word }{
        .{ .ty = sel4.EndpointObject, .bits = 0 },
        .{ .ty = sel4.NotificationObject, .bits = 0 },
        .{ .ty = sel4.CapTableObject, .bits = 4 },
        .{ .ty = sel4.TCBObject, .bits = 0 },
        .{ .ty = sel4.UntypedObject, .bits = 12 },
        .{ .ty = sel4.X86_4K, .bits = 0 },
        .{ .ty = sel4.X86_PageTableObject, .bits = 0 },
        .{ .ty = sel4.X86_PageDirectoryObject, .bits = 0 },
        .{ .ty = sel4.X86_PDPTObject, .bits = 0 },
        .{ .ty = sel4.X64_PML4Object, .bits = 0 },
        .{ .ty = sel4.X86_LargePageObject, .bits = 0 },
    };
    for (objs, 0..) |o, i| {
        const m = retype(o.ty, o.bits, i, 1);
        print("retype type {d}: label={d} cap type {d}\n", .{ o.ty, m.info.label, sel4.capIdentify(slot(i)) });
        if (m.info.label != 0) c.failures += 1;
    }
    expect("retype over existing objects", retype(sel4.EndpointObject, 0, 0, 1), sel4.DeleteFirst);

    // Several at once, into a sub-CNode (slot 2 holds a 16-slot CNode).
    expect("retype 16 notifications into sub-cnode", sel4.untypedRetype(c.ut, sel4.NotificationObject, 0, root, slot(2), depth, 0, 16), sel4.NoError);
    expect("retype 17 into sub-cnode", sel4.untypedRetype(c.ut, sel4.NotificationObject, 0, root, slot(2), depth, 1, 16), sel4.RangeError);

    // Copy, mint, move, mutate and rotate an endpoint cap.
    const ep = slot(0);
    expect("copy ep", sel4.cnodeCopy(root, slot(20), depth, root, ep, depth, sel4.AllRights), sel4.NoError);
    expect("mint ep badge 42", sel4.cnodeMint(root, slot(21), depth, root, ep, depth, sel4.AllRights, 0x42), sel4.NoError);
    expect("mint badged ep again", sel4.cnodeMint(root, slot(22), depth, root, slot(21), depth, sel4.AllRights, 0x43), sel4.IllegalOperation);
    expect("mint badged ep badge 0", sel4.cnodeMint(root, slot(22), depth, root, slot(21), depth, 0x3, 0), sel4.IllegalOperation);
    expect("copy badged ep fewer rights", sel4.cnodeCopy(root, slot(22), depth, root, slot(21), depth, 0x3), sel4.NoError);
    expect("mint ep no rights", sel4.cnodeMint(root, slot(23), depth, root, ep, depth, 0, 0x44), sel4.NoError);
    expect("move ep", sel4.cnodeMove(root, slot(24), depth, root, slot(23), depth), sel4.NoError);
    expectEq("moved-from slot type", sel4.capIdentify(slot(23)), 0);
    expect("mutate ep badge", sel4.cnodeMutate(root, slot(25), depth, root, slot(20), depth, 0x55), sel4.IllegalOperation);
    expect("mutate badged ep", sel4.cnodeMutate(root, slot(26), depth, root, slot(21), depth, 0x56), sel4.IllegalOperation);
    expect("rotate eps", sel4.cnodeRotate(root, slot(27), depth, 0x61, root, slot(20), depth, 0x62, root, slot(24), depth), sel4.IllegalOperation);
    expect("rotate pivot is src", sel4.cnodeRotate(root, slot(28), depth, 0, root, slot(24), depth, 0, root, slot(24), depth), sel4.IllegalOperation);
    expect("rotate pivot occupied dest", sel4.cnodeRotate(root, slot(20), depth, 0, root, slot(21), depth, 0, root, slot(24), depth), sel4.DeleteFirst);
    expect("mutate cnode guard", sel4.cnodeMutate(root, slot(29), depth, root, slot(2), depth, 0x3c), sel4.NoError);
    expect("mutate cnode bad guard", sel4.cnodeMutate(root, slot(28), depth, root, slot(29), depth, 0x7ff), sel4.IllegalOperation);
    // Rotate CNode caps (their guard data may be updated in place).
    expect("copy cnode a", sel4.cnodeCopy(root, slot(40), depth, root, slot(29), depth, sel4.AllRights), sel4.NoError);
    expect("copy cnode b", sel4.cnodeCopy(root, slot(41), depth, root, slot(29), depth, sel4.AllRights), sel4.NoError);
    expect("rotate cnodes", sel4.cnodeRotate(root, slot(42), depth, 0x3c, root, slot(41), depth, 0x81, root, slot(40), depth), sel4.NoError);
    expect("rotate swap", sel4.cnodeRotate(root, slot(42), depth, 0x3c, root, slot(41), depth, 0, root, slot(42), depth), sel4.NoError);
    for (40..43) |i| print("slot {d}: type {d}\n", .{ i, sel4.capIdentify(slot(i)) });
    expect("delete rotated a", sel4.cnodeDelete(root, slot(41), depth), sel4.NoError);
    expect("delete rotated b", sel4.cnodeDelete(root, slot(42), depth), sel4.NoError);
    expect("cancel badged sends", sel4.cnodeCancelBadgedSends(root, slot(21), depth), sel4.NoError);
    expect("cancel unbadged sends", sel4.cnodeCancelBadgedSends(root, ep, depth), sel4.NoError);
    for (20..30) |i| print("slot {d}: type {d}\n", .{ i, sel4.capIdentify(slot(i)) });

    // Revoke the original endpoint: every copy derived from it goes.
    expect("revoke ep", sel4.cnodeRevoke(root, ep, depth), sel4.NoError);
    for (20..30) |i| print("after revoke slot {d}: type {d}\n", .{ i, sel4.capIdentify(slot(i)) });
    expect("delete ep", sel4.cnodeDelete(root, ep, depth), sel4.NoError);

    // A copy of an untyped cap with children cannot be made.
    expect("copy untyped with children", sel4.cnodeCopy(root, slot(30), depth, root, c.ut, depth, sel4.AllRights), sel4.RevokeFirst);
    // A child untyped can be copied once empty, and its copy used.
    expect("copy child untyped", sel4.cnodeCopy(root, slot(30), depth, root, slot(4), depth, sel4.AllRights), sel4.NoError);
    expect("retype from copy", sel4.untypedRetype(slot(30), sel4.EndpointObject, 0, root, 0, 0, slot(31), 1), sel4.NoError);
    expect("retype from original after copy", sel4.untypedRetype(slot(4), sel4.EndpointObject, 0, root, 0, 0, slot(32), 1), sel4.NotEnoughMemory);
    expect("retype child untyped full", sel4.untypedRetype(slot(4), sel4.UntypedObject, 12, root, 0, 0, slot(33), 1), sel4.NotEnoughMemory);

    // Delete a CNode holding caps, a TCB and a page directory.
    expect("delete sub-cnode copy", sel4.cnodeDelete(root, slot(29), depth), sel4.NoError);
    expect("delete sub-cnode", sel4.cnodeDelete(root, slot(2), depth), sel4.NoError);
    expect("delete tcb", sel4.cnodeDelete(root, slot(3), depth), sel4.NoError);
    expect("delete pd", sel4.cnodeDelete(root, slot(7), depth), sel4.NoError);

    // Revoking the test untyped deletes everything made from it, and its
    // memory can be used again (the untyped is reset).
    expect("revoke untyped", sel4.cnodeRevoke(root, c.ut, depth), sel4.NoError);
    for (0..34) |i| {
        const ty = sel4.capIdentify(slot(i));
        if (ty != 0) print("slot {d} survived revoke: type {d}\n", .{ i, ty });
    }
    expect("retype all of it", retype(sel4.UntypedObject, c.ut_bits, 0, 1), sel4.NoError);
    expect("retype more", retype(sel4.EndpointObject, 0, 1, 1), sel4.NotEnoughMemory);
    expect("revoke again", sel4.cnodeRevoke(root, c.ut, depth), sel4.NoError);

    // Fill a CNode with 256 endpoints in one call (the fan-out limit), then
    // revoke them all at once.
    expect("retype 256 endpoints", retype(sel4.EndpointObject, 0, 0, 256), sel4.NoError);
    expect("revoke 256", sel4.cnodeRevoke(root, c.ut, depth), sel4.NoError);

    // A revoke long enough to be preempted (and restarted) by the timer:
    // 256 CNodes of 4096 slots, each emptied slot by slot as a zombie.
    expect("retype 256 cnodes", retype(sel4.CapTableObject, 12, 0, 256), sel4.NoError);
    expect("revoke 256 cnodes", sel4.cnodeRevoke(root, c.ut, depth), sel4.NoError);
    for (0..256) |i| {
        const ty = sel4.capIdentify(slot(i));
        if (ty != 0) print("slot {d} survived revoke: type {d}\n", .{ i, ty });
    }

    // Memory left after objects of different alignments.
    _ = retype(sel4.EndpointObject, 0, 0, 1);
    _ = retype(sel4.X86_4K, 0, 1, 1);
    expect("retype too much after two", retype(sel4.UntypedObject, c.ut_bits - 1, 2, 2), sel4.NotEnoughMemory);
    expect("revoke for later", sel4.cnodeRevoke(root, c.ut, depth), sel4.NoError);
}
