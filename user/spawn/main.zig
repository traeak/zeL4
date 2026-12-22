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
// Images the loader must refuse come first. Only the root task prints,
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

var slot_bits: [64]u64 = undefined; // 4096 slots from 0x1000
var entries: [64]mem.Objects.Entry = undefined;

const fault_badge = 0x80;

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
    _ = must(Word, "  a frame there", p1.mapFrame(&spawner, std.mem.alignBackward(Word, addr, 4096), t.seL4_ReadWrite));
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

    if (failures == 0) print("ZEL4-SPAWN-OK\n", .{}) else stopHere();
}
