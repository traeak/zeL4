// SPDX-License-Identifier: BSD-2-Clause
//
// Shared harness for user/tests: output, result checks, the bootinfo, test
// slots and the test untyped.

const std = @import("std");
const sel4 = @import("sel4.zig");
const Word = sel4.Word;
const Msg = sel4.Msg;

// ---- output ----

fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    for (w.buffer[0..w.end]) |c| sel4.putChar(c);
    w.end = 0;
    var n: usize = 0;
    for (data[0 .. data.len - 1]) |chunk| {
        for (chunk) |c| sel4.putChar(c);
        n += chunk.len;
    }
    const last = data[data.len - 1];
    for (0..splat) |_| for (last) |c| sel4.putChar(c);
    return n + last.len * splat;
}

var out_buf: [256]u8 = undefined;
var out: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &out_buf };

pub fn print(comptime fmt: []const u8, args: anytype) void {
    out.print(fmt, args) catch {};
    out.flush() catch {};
}


pub var failures: u32 = 0;

/// Print a syscall's reply: label (the error code for a kernel reply),
/// length and the message registers it carries.
pub fn show(name: []const u8, m: Msg) void {
    print("{s}: label={d} len={d}", .{ name, m.info.label, m.info.length });
    for (m.mr[0..@min(m.info.length, m.mr.len)]) |w| print(" {x}", .{w});
    print("\n", .{});
}

/// Like show, and count a failure if the label is not the expected one.
/// Both kernels must agree on everything printed; the expectation only
/// catches tests that do not test what they claim.
pub fn expect(name: []const u8, m: Msg, label: Word) void {
    show(name, m);
    if (m.info.label != label) {
        print("  FAIL: expected label {d}\n", .{label});
        failures += 1;
    }
}

pub fn expectEq(name: []const u8, got: Word, want: Word) void {
    print("{s}: {x}\n", .{ name, got });
    if (got != want) {
        print("  FAIL: expected {x}\n", .{want});
        failures += 1;
    }
}

// ---- bootinfo (libsel4 bootinfo_types.h, 230 untyped caps) ----

pub const SlotRegion = extern struct { start: u64, end: u64 };
pub const UntypedDesc = extern struct { paddr: u64, sizeBits: u8, isDevice: u8, padding: [6]u8 };
pub const BootInfo = extern struct {
    extraLen: u64,
    nodeID: u64,
    numNodes: u64,
    numIOPTLevels: u64,
    ipcBuffer: *sel4.IPCBuffer,
    empty: SlotRegion,
    sharedFrames: SlotRegion,
    userImageFrames: SlotRegion,
    userImagePaging: SlotRegion,
    ioSpaceCaps: SlotRegion,
    extraBIPages: SlotRegion,
    initThreadCNodeSizeBits: u64,
    initThreadDomain: u64,
    untyped: SlotRegion,
    untypedList: [230]UntypedDesc,
};

// ---- the root CNode ----

pub const root = sel4.CapInitThreadCNode;
pub const depth = sel4.WordBits;

/// Slots for test objects, well inside the root CNode's empty region.
pub const slot_base: Word = 0x40000;
pub fn slot(i: Word) Word {
    return slot_base + i;
}

/// The untyped all test objects come from, found by address so that it is
/// the same on both kernels.
pub var ut: Word = 0;
pub var ut_paddr: Word = 0;
pub var ut_bits: u8 = 0;

pub var bi: *const BootInfo = undefined;

pub fn findUntyped() void {
    const n = bi.untyped.end - bi.untyped.start;
    for (bi.untypedList[0..n], 0..) |u, i| {
        if (u.isDevice == 0 and u.paddr >= 0x1000000 and u.sizeBits >= 22 and u.sizeBits > ut_bits) {
            ut = bi.untyped.start + i;
            ut_paddr = u.paddr;
            ut_bits = u.sizeBits;
        }
    }
    if (ut == 0) @panic("no untyped above 16 MiB");
    print("test untyped: paddr={x} sizeBits={d}\n", .{ ut_paddr, ut_bits });
}

/// Report a step that must succeed: print only if it did not.
pub fn check(name: []const u8, m: Msg) void {
    if (m.info.label != 0) {
        show(name, m);
        print("  FAIL: setup step failed\n", .{});
        failures += 1;
    }
}

/// Retype one object from the test untyped into the given root CNode slot.
pub fn retypeAt(ty: Word, size_bits: Word, dest: Word) Msg {
    return sel4.untypedRetype(ut, ty, size_bits, root, 0, 0, dest, 1);
}

pub fn retype(ty: Word, size_bits: Word, offset: Word, num: Word) Msg {
    return sel4.untypedRetype(ut, ty, size_bits, root, 0, 0, slot_base + offset, num);
}

