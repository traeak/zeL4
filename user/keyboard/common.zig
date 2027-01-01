// SPDX-License-Identifier: BSD-2-Clause
//
// What user/keyboard and its children have in common (M20): output, a page at a
// time on a real machine's screen, time, messages, and a controller's registers.

const std = @import("std");
const sel4 = @import("sel4");
const rt = @import("rt");
const caps = sel4.caps;

pub var failures: u64 = 0;
/// Ticks of the time stamp counter in a millisecond.
pub var ticks: u64 = 3_000_000;
/// Wait after each page of output, for a photograph.
pub var paged = false;
pub var lines: u64 = 0;
/// Say only what goes wrong.
pub var quiet = false;

const page_lines = 30;

pub fn print(comptime fmt: []const u8, args: anytype) void {
    if (!quiet) printAlways(fmt, args);
}

fn printAlways(comptime fmt: []const u8, args: anytype) void {
    rt.print(fmt, args);
    lines += comptime std.mem.count(u8, fmt, "\n");
    if (!paged or lines < page_lines) return;
    lines = 0;
    rt.print("---- more in 15 seconds ----\n", .{});
    ms(15_000);
}

pub fn fail(comptime fmt: []const u8, args: anytype) void {
    printAlways("  FAIL: " ++ fmt ++ "\n", args);
    failures += 1;
}

pub fn rdtsc() u64 {
    var hi: u32 = undefined;
    const lo = asm volatile ("rdtsc"
        : [lo] "={eax}" (-> u32),
          [hi] "={edx}" (hi),
    );
    return @as(u64, hi) << 32 | lo;
}

/// In milliseconds.
pub fn now() u64 {
    return rdtsc() / ticks;
}

pub fn pause(n: u64) void {
    const start = rdtsc();
    while (rdtsc() - start < n) asm volatile ("pause");
}

pub fn ms(n: u64) void {
    pause(n * ticks);
}

/// A struct's fields as words of a message, from the one numbered `first` on.
pub fn put(first: usize, s: anytype) void {
    inline for (@typeInfo(@TypeOf(s)).@"struct".field_names, 0..) |name, i| caps.setMR(first + i, @field(s, name));
}

pub fn get(comptime T: type, first: usize) T {
    var s: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names, 0..) |name, i| @field(s, name) = caps.getMR(first + i);
    return s;
}

pub fn words(comptime T: type) usize {
    return @typeInfo(T).@"struct".field_names.len;
}

/// A controller's registers, as user/xhci wants them.
pub const Registers = struct {
    data: []volatile u8,
    /// Parts of them, from and to, that are not for whoever has this.
    others: [2][2]usize = @splat(.{ 0, 0 }),

    /// No controller has more, and what is behind that is not looked at.
    pub const most = 1 << 20;

    pub fn isOthers(r: Registers, at: usize) bool {
        for (r.others) |o| if (o[0] <= at and at < o[1]) return true;
        return false;
    }

    pub fn len(r: Registers) usize {
        return r.data.len;
    }
    /// As if nothing were there, where it is another's.
    pub fn read(r: Registers, at: usize) u32 {
        if (r.isOthers(at)) return 0xffff_ffff;
        return @as(*volatile u32, @ptrCast(@alignCast(r.data[at..][0..4]))).*;
    }
    pub fn write(r: Registers, at: usize, v: u32) void {
        if (r.isOthers(at)) return;
        @as(*volatile u32, @ptrCast(@alignCast(r.data[at..][0..4]))).* = v;
    }
    pub fn read8(r: Registers, at: usize) u8 {
        return if (r.isOthers(at)) 0xff else r.data[at];
    }
    pub fn write8(r: Registers, at: usize, v: u8) void {
        if (!r.isOthers(at)) r.data[at] = v;
    }
    pub fn us(_: Registers, n: u64) void {
        pause(n * (ticks / 1000));
    }
    pub fn ms(_: Registers, n: u64) void {
        pause(n * ticks);
    }
};
