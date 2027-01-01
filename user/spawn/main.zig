// SPDX-License-Identifier: BSD-2-Clause
//
// M10 step 3: processes (user/proc) on both kernels. The root task loads
// the child (user/spawn/child.zig, embedded in its image) three times,
// each a process with its own CSpace and address space, and talks to it
// over one endpoint, the child's messages and faults told apart by badge:
//   1  reports its image (.data, .bss, TLS, .rodata as the ELF file has
//      them), calls to add, faults writing to an unmapped address (the
//      parent maps a frame there and resumes it), reads back what it
//      wrote, and exits
//   2  reports its image, which child 1's writes did not change (its own
//      frames), and faults writing to its code (mapped read-only)
//   3  panics, a user exception (ud2)
//   4  runs over its stack, and faults in the page below it
// Then hundreds more, each taken back before the next one starts (M21 step 1):
// one that has ended, one waiting for an answer, one that faulted, one that
// never ran, one with all of its memory used. What is in use afterwards is what was after
// the first of each. And with too few slots, making one fails at each of them in
// turn, and leaves nothing.
// Images the loader must refuse come before all of them. Only the root task prints,
// while the child waits for its reply (but for child 3's panic, printed
// while the root task waits). Nothing printed depends on the kernel or
// the build: no slots, no code addresses. Marker ZEL4-SPAWN-OK.

const std = @import("std");
const sel4 = @import("sel4");
const rt = @import("rt");
const mem = @import("mem");
const proc = @import("proc");
const msgs = @import("protocol.zig");
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;

pub const panic = rt.panic;
const print = rt.print;

comptime {
    _ = rt;
}

const child_image = @embedFile("spawn_child_elf");

var failures: u32 = 0;

fn expect(what: []const u8, ok: bool) void {
    print("{s}: {s}\n", .{ what, if (ok) "ok" else "FAIL" });
    if (!ok) failures += 1;
}

fn expectEq(what: []const u8, got: Word, want: Word) void {
    print("{s}: 0x{x}\n", .{ what, got });
    if (got != want) {
        print("  FAIL: expected 0x{x}\n", .{want});
        failures += 1;
    }
}

fn expectErr(what: []const u8, got: proc.Error!proc.Process, want: anyerror) void {
    if (got) |_| {
        print("{s}: made\n  FAIL: expected error.{s}\n", .{ what, @errorName(want) });
        failures += 1;
    } else |e| {
        print("{s}: error.{s}\n", .{ what, @errorName(e) });
        if (e != want) {
            print("  FAIL: expected error.{s}\n", .{@errorName(want)});
            failures += 1;
        }
    }
}

fn stopHere() noreturn {
    print("ZEL4-SPAWN-END failures={d}\n", .{failures});
    sel4.sys.seL4_DebugHalt();
    unreachable;
}

fn must(comptime T: type, what: []const u8, x: anyerror!T) T {
    return x catch |e| {
        print("{s}: error.{s}\n  FAIL\n", .{ what, @errorName(e) });
        failures += 1;
        stopHere();
    };
}

/// The next message, which must come from `badge` with `label`; any
/// other ends the test (what follows would wait for ever).
fn next(ep: caps.Endpoint, badge: Word, label: Word) caps.MessageInfo {
    const m = ep.recv();
    if (m.badge != badge or m.info.get_label() != label) {
        print("expected badge 0x{x} label 0x{x}, got badge 0x{x} label 0x{x}\n  FAIL\n", .{ badge, label, m.badge, m.info.get_label() });
        failures += 1;
        stopHere();
    }
    return m.info;
}

fn replyEmpty() void {
    caps.reply(caps.message(0, 0, 0));
}

/// A child's report of its image, then of its counter.
fn imageReport(ep: caps.Endpoint, id: Word) void {
    _ = next(ep, id, msgs.label_image);
    expect("  .data as in the file", caps.getMR(0) == 1);
    expect("  .bss zero", caps.getMR(1) == 1);
    expect("  TLS as in the file", caps.getMR(2) == 1);
    expect("  .rodata as in the file", caps.getMR(3) == 1);
    replyEmpty();
    _ = next(ep, id, msgs.label_count);
    expectEq("  its counter, after one increment", caps.getMR(0), 1);
    replyEmpty();
}

const root: caps.CNode = .from(t.seL4_CapInitThreadCNode);

var slot_bits: [56]u64 = undefined; // 3584 slots from 0x1000
/// The rest, for failures.
const few_start = 0x1000 + 56 * 64;
var few_bits: [8]u64 = undefined;
var entries: [64]mem.Objects.Entry = undefined;

const fault_badge = 0x80;

/// What a process is doing when it is taken back.
const State = enum { ended, waiting, faulted, never_ran, full };

fn one(spawner: *proc.Spawner, config: proc.Config, state: State) !void {
    var c = config;
    c.badge = 5;
    c.fault_badge = fault_badge | 5;
    c.arg = switch (state) {
        .waiting => 1,
        .faulted => 6,
        else => 5,
    };
    var p: proc.Process = try .create(spawner, c);
    if (state != .never_ran) try p.start();
    switch (state) {
        .ended, .full => _ = next(c.endpoint, 5, rt.process.exit_label),
        .waiting => _ = next(c.endpoint, 5, msgs.label_image),
        .faulted => _ = next(c.endpoint, fault_badge | 5, t.seL4_Fault_VMFault),
        .never_ran => {},
    }
    if (state == .full) {
        // One that is deleted before the process ends: its slot is free, and not freed
        // again then, when it may be another's.
        try p.vspace.free(try p.make(t.seL4_X86_4K, 0));
        // It gets what it has, and nothing of anyone else's.
        const before = spawner.objects.used();
        while (p.make(t.seL4_X86_4K, 0)) |_| {} else |e| if (e != error.OutOfUntyped) return e;
        if (spawner.objects.used() != before) return error.MemoryOfOthers;
    }
    try p.deinit();
}

/// More than there are slots for, if they were not used again.
fn many(spawner: *proc.Spawner, config: proc.Config) void {
    const rounds = 60;
    const o = spawner.objects;
    var first: [2]u64 = undefined;
    for (0..rounds) |i| {
        for (std.enums.values(State)) |s| must(void, @tagName(s), one(spawner, config, s));
        if (i == 0) first = .{ o.used(), o.slots.used };
    }
    print("processes, one after the other: {d}\n", .{rounds * std.enums.values(State).len});
    expectEq("  bytes in use since the first of each", o.used() -% first[0], 0);
    expectEq("  slots", o.slots.used -% first[1], 0);
}

/// Have making a process fail for want of a slot, at the first one it needs, at the
/// second one, and so on, until there are enough.
fn tooFew(objects: *mem.Objects, vspace: *mem.VSpace, config: proc.Config) void {
    var few: mem.Slots = .init(few_start, &few_bits);
    var o: mem.Objects = .{ .cnode = root, .slots = &few, .untypeds = objects.untypeds };
    var v: mem.VSpace = .{ .root = vspace.root, .objects = &o };
    // Where it is filled, all is there since the first process.
    var spawner: proc.Spawner = .{ .objects = &o, .vspace = &v, .scratch = 0x2000_0000_0000 };
    // All are taken but those at the end, one more each time.
    for (0..few.capacity()) |_| _ = few.alloc();
    var in_use: ?u64 = null;
    var wrong: usize = 0;
    for (0..few.capacity()) |n| {
        if (proc.Process.create(&spawner, config)) |made| {
            var p = made;
            must(void, "  and taking it back", p.deinit());
            expect("a process fails for want of a slot, until it has enough", 30 < n);
            break;
        } else |e| if (e != error.OutOfSlots) must(void, "too few slots", e);
        // The one slot of the memory that is kept for the next.
        if (few.used + n != few.capacity() + o.spares) wrong += 1;
        if (o.spares != 0) {
            in_use = in_use orelse o.used();
            if (in_use.? != o.used()) wrong += 1;
        }
        few.free(few_start + few.capacity() - 1 - n);
    } else expect("enough slots", false);
    expectEq("  times that something of it was left", wrong, 0);
}

pub fn main(bi: *const t.seL4_BootInfo) void {
    print("ZEL4-SPAWN-BEGIN\n", .{});
    var slots: mem.Slots = .init(0x1000, &slot_bits);
    var n: usize = 0;
    const count = bi.untyped.end - bi.untyped.start;
    for (bi.untypedList[0..count], 0..) |u, i| {
        if (u.isDevice != 0 or u.paddr < 0x1000000 or n == entries.len) continue;
        entries[n] = .{ .cap = .from(bi.untyped.start + i), .ut = .{ .paddr = u.paddr, .size_bits = sel4.cast(u6, u.sizeBits) } };
        n += 1;
    }
    var objects: mem.Objects = .{ .cnode = root, .slots = &slots, .untypeds = entries[0..n] };
    var vspace: mem.VSpace = .{ .root = .from(t.seL4_CapInitThreadVSpace), .objects = &objects };
    var spawner: proc.Spawner = .{ .objects = &objects, .vspace = &vspace, .scratch = 0x2000_0000_0000 };
    const ep: caps.Endpoint = .from(must(Word, "an endpoint", objects.alloc(t.seL4_EndpointObject, 0)));

    const config: proc.Config = .{ .image = child_image, .endpoint = ep, .badge = 0, .fault_badge = 0, .priority = 100 };

    // ---- images the loader refuses ----
    var bad = config;
    bad.image = "not an executable";
    expectErr("an image that is not ELF", proc.Process.create(&spawner, bad), error.NotElf);
    bad.image = child_image[0..100];
    expectErr("the child image, cut short", proc.Process.create(&spawner, bad), error.Truncated);

    // ---- child 1 ----
    var c = config;
    c.badge = 1;
    c.fault_badge = fault_badge | 1;
    c.arg = 1;
    var p1 = must(proc.Process, "child 1", proc.Process.create(&spawner, c));
    must(void, "start child 1", p1.start());
    print("child 1:\n", .{});
    imageReport(ep, 1);
    _ = next(ep, 1, msgs.label_add);
    caps.setMR(0, caps.getMR(0) + caps.getMR(1));
    caps.reply(caps.message(0, 1, 0));
    // The write to nothing: a fault on the child's fault endpoint.
    _ = next(ep, fault_badge | 1, t.seL4_Fault_VMFault);
    const addr = caps.getMR(t.seL4_VMFault_Addr);
    const fsr = caps.getMR(t.seL4_VMFault_FSR);
    expectEq("  a fault, writing at", addr, msgs.demand_addr);
    expectEq("  its fsr (write, not present)", fsr, 0x6);
    _ = must(Word, "  a frame there", p1.mapFrame(std.mem.alignBackward(Word, addr, 4096), t.seL4_ReadWrite));
    // An empty reply restarts the faulting instruction.
    replyEmpty();
    _ = next(ep, 1, msgs.label_probe);
    expectEq("  40 + 2, as its parent answered", caps.getMR(0), 42);
    expectEq("  read back from the new frame", caps.getMR(1), msgs.demand_value);
    replyEmpty();
    _ = next(ep, 1, rt.process.exit_label);
    expectEq("  exited, with", caps.getMR(0), 0);

    // ---- child 2 ----
    c.badge = 2;
    c.fault_badge = fault_badge | 2;
    c.arg = 2;
    var p2 = must(proc.Process, "child 2", proc.Process.create(&spawner, c));
    must(void, "start child 2", p2.start());
    print("child 2:\n", .{});
    imageReport(ep, 2);
    _ = next(ep, 2, msgs.label_target);
    const target = caps.getMR(0);
    replyEmpty();
    _ = next(ep, fault_badge | 2, t.seL4_Fault_VMFault);
    expect("  a fault, writing to its code at the address it named", caps.getMR(t.seL4_VMFault_Addr) == target);
    expectEq("  its fsr (write, present)", caps.getMR(t.seL4_VMFault_FSR), 0x7);
    must(void, "  stopped", p2.stop());

    // ---- child 3 ----
    c.badge = 3;
    c.fault_badge = fault_badge | 3;
    c.arg = 3;
    var p3 = must(proc.Process, "child 3", proc.Process.create(&spawner, c));
    print("child 3:\n", .{});
    must(void, "start child 3", p3.start());
    _ = next(ep, fault_badge | 3, t.seL4_Fault_UserException);
    expectEq("  a user exception, number", caps.getMR(t.seL4_UserException_Number), 6);
    must(void, "  stopped", p3.stop());

    // ---- child 4 ----
    c.badge = 4;
    c.fault_badge = fault_badge | 4;
    c.arg = 4;
    var p4 = must(proc.Process, "child 4", proc.Process.create(&spawner, c));
    print("child 4:\n", .{});
    must(void, "start child 4", p4.start());
    _ = next(ep, 4, msgs.label_guard);
    const guard = caps.getMR(0);
    replyEmpty();
    _ = next(ep, fault_badge | 4, t.seL4_Fault_VMFault);
    expect("  a fault in the page below its stack", caps.getMR(t.seL4_VMFault_Addr) -% guard < 4096);
    expectEq("  its fsr (write, not present)", caps.getMR(t.seL4_VMFault_FSR), 0x6);

    print("all four taken back\n", .{});
    for ([_]*proc.Process{ &p1, &p2, &p3, &p4 }) |p| must(void, "  taking one back", p.deinit());
    many(&spawner, config);
    tooFew(&objects, &vspace, config);

    if (failures == 0) print("ZEL4-SPAWN-OK\n", .{}) else stopHere();
}
