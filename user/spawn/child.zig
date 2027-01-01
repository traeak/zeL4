// SPDX-License-Identifier: BSD-2-Clause
//
// The child user/spawn starts as a process (M10 step 3): its own CSpace
// (rt.process) and address space, loaded by user/proc from this image,
// embedded in the parent's. Its argument says what it does:
//   1  reports what it finds in its image, counts, asks its parent to
//      add, writes to an address nothing maps (its parent maps a frame
//      there and lets it go on), reports what it reads back, and returns
//   2  reports the same, then writes to its own code (read-only: a fault
//      its parent ends)
//   3  panics (rt: a ud2, a fault its parent ends)
//   4  says which page is below its stack, and calls itself until it is there
//   5  returns
//   6  writes to an address nothing maps
// It prints nothing itself but the panic: its parent prints what it
// reports, while the child waits for the reply.

const std = @import("std");
const sel4 = @import("sel4");
const rt = @import("rt");
const caps = sel4.caps;
const Word = caps.Word;
const msgs = @import("protocol.zig");

pub const rt_process = true;
pub const panic = rt.panic;

// Links rt's entry point (nothing here refers to it: without this an
// optimised build has no _start and is an empty image).
comptime {
    _ = rt;
}

const parent: caps.Endpoint = .from(rt.process.slot_parent);

// One of each kind of initialised and zero data, for the loader to get
// right: .data, .rodata, .bss (more than a page, past the file's end) and
// thread-local.
var data_word: Word = msgs.data_value;
const rodata_text: []const u8 = msgs.rodata_value;
var bss_block: [3 * 4096 + 100]u8 = @splat(0);
threadlocal var tls_word: Word = msgs.tls_value;
var counter: Word = 0;

fn call(label: Word, words: []const Word) caps.MessageInfo {
    for (words, 0..) |w, i| caps.setMR(i, w);
    return parent.call(caps.message(label, words.len, 0));
}

fn report() void {
    var bss_zero = true;
    // Through a volatile pointer: the compiler would otherwise know the
    // block is zero.
    const p: *volatile [bss_block.len]u8 = &bss_block;
    for (0..bss_block.len) |i| bss_zero = bss_zero and p[i] == 0;
    const data: *volatile Word = &data_word;
    const tls: *volatile Word = &tls_word;
    _ = call(msgs.label_image, &.{
        @intFromBool(data.* == msgs.data_value),
        @intFromBool(bss_zero),
        @intFromBool(tls.* == msgs.tls_value),
        @intFromBool(std.mem.eql(u8, rodata_text, msgs.rodata_value)),
    });
    counter += 1;
    _ = call(msgs.label_count, &.{counter});
}

/// As deep as the stack is, and deeper: each has a few words there.
fn deeper(n: Word) Word {
    var x: [4]Word = undefined;
    const p: *volatile [4]Word = &x;
    p[n & 3] = n;
    if (n == 0) return 0;
    return @call(.never_inline, deeper, .{n + 1}) +% p[n & 3];
}

pub fn main(arg: Word) void {
    switch (arg) {
        1 => {
            report();
            // A process's .data is its own: change it, and the next child
            // from the same image still finds the value in the image.
            @as(*volatile Word, &data_word).* = 0;
            const sum_info = call(msgs.label_add, &.{ 40, 2 });
            const sum = if (sum_info.get_length() == 1) caps.getMR(0) else 0;
            const at: *volatile Word = @ptrFromInt(msgs.demand_addr);
            at.* = msgs.demand_value;
            _ = call(msgs.label_probe, &.{ sum, at.* });
        },
        2 => {
            report();
            const code: *volatile u8 = @ptrFromInt(@intFromPtr(&main));
            _ = call(msgs.label_target, &.{@intFromPtr(code)});
            code.* = 0xcc;
            _ = call(msgs.label_probe, &.{ 0, 0 });
        },
        3 => @panic("on purpose"),
        4 => {
            _ = call(msgs.label_guard, &.{rt.stackGuard()});
            _ = call(msgs.label_probe, &.{ deeper(1), 0 });
        },
        6 => @as(*volatile Word, @ptrFromInt(msgs.demand_addr)).* = 1,
        else => {},
    }
}
