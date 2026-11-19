// SPDX-License-Identifier: BSD-2-Clause
//
// Root task that prints the bootinfo frame the kernel gave it, so the frames
// built by zeL4 and the reference kernel can be compared line by line
// (`zig build test-bootinfo`). Then it checks that its state survives
// preemption: it spins across many timer ticks (each timeslice expiry
// reschedules it) with values held in FS base, a general register and an AVX
// register, and checks them afterwards.
//
// Uses only the raw x86_64 syscall ABI (SysDebugPutChar, SysDebugHalt).

const std = @import("std");

const SysDebugPutChar: isize = -9;
const SysDebugHalt: isize = -11;

inline fn syscall1(sys: isize, arg: usize) void {
    asm volatile (
        \\movq %%rsp, %%rbx
        \\syscall
        \\movq %%rbx, %%rsp
        :
        : [sys] "{rdx}" (sys),
          [arg] "{rdi}" (arg),
          [info] "{rsi}" (@as(usize, 0)),
        : .{ .rbx = true, .rcx = true, .rsi = true, .rdi = true, .r8 = true, .r9 = true, .r10 = true, .r11 = true, .r15 = true, .memory = true });
}

fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    for (w.buffer[0..w.end]) |c| syscall1(SysDebugPutChar, c);
    w.end = 0;
    var n: usize = 0;
    for (data[0 .. data.len - 1]) |chunk| {
        for (chunk) |c| syscall1(SysDebugPutChar, c);
        n += chunk.len;
    }
    const last = data[data.len - 1];
    for (0..splat) |_| for (last) |c| syscall1(SysDebugPutChar, c);
    return n + last.len * splat;
}

var out_buf: [256]u8 = undefined;
var out: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &out_buf };

fn print(comptime fmt: []const u8, args: anytype) void {
    out.print(fmt, args) catch {};
    out.flush() catch {};
}

pub fn panic(msg: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    print("bidump panic: {s}\n", .{msg});
    syscall1(SysDebugHalt, 0);
    while (true) {}
}

// ---- libsel4 bootinfo layout (x86_64, CONFIG_MAX_NUM_BOOTINFO_UNTYPED_CAPS=230) ----

const SlotRegion = extern struct { start: u64, end: u64 };
const UntypedDesc = extern struct { paddr: u64, sizeBits: u8, isDevice: u8, padding: [6]u8 };
const BootInfo = extern struct {
    extraLen: u64,
    nodeID: u64,
    numNodes: u64,
    numIOPTLevels: u64,
    ipcBuffer: u64,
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
const BootInfoHeader = extern struct { id: u64, len: u64 };

const HEADER_X86_VBE = 1;
const HEADER_X86_MBMMAP = 2;
const HEADER_X86_ACPI_RSDP = 3;
const HEADER_X86_FRAMEBUFFER = 4;
const HEADER_X86_TSC_FREQ = 5;

fn region(name: []const u8, r: SlotRegion) void {
    print("{s}=[{d}..{d})\n", .{ name, r.start, r.end });
}

fn dump(bi: *const BootInfo) u32 {
    print("ZEL4-BI-BEGIN\n", .{});
    print("extraLen={d} nodeID={d} numNodes={d} numIOPTLevels={d}\n", .{ bi.extraLen, bi.nodeID, bi.numNodes, @as(i64, @bitCast(bi.numIOPTLevels)) });
    print("ipcBuffer=0x{x} initThreadCNodeSizeBits={d} initThreadDomain={d}\n", .{ bi.ipcBuffer, bi.initThreadCNodeSizeBits, bi.initThreadDomain });
    region("empty", bi.empty);
    region("sharedFrames", bi.sharedFrames);
    region("userImageFrames", bi.userImageFrames);
    region("userImagePaging", bi.userImagePaging);
    region("ioSpaceCaps", bi.ioSpaceCaps);
    region("extraBIPages", bi.extraBIPages);
    region("untyped", bi.untyped);
    const n = bi.untyped.end - bi.untyped.start;
    for (bi.untypedList[0..@min(n, bi.untypedList.len)], 0..) |u, i| {
        print("untyped {d}: paddr=0x{x} sizeBits={d} {s}\n", .{ i, u.paddr, u.sizeBits, if (u.isDevice != 0) "device" else "ram" });
    }

    // Extra bootinfo: a sequence of chunks, each starting with a header,
    // in the frames after the bootinfo frame.
    var tsc_mhz: u32 = 0;
    const extra_base = @intFromPtr(bi) + 4096;
    var off: usize = 0;
    while (off < bi.extraLen) {
        const h: *align(1) const BootInfoHeader = @ptrFromInt(extra_base + off);
        print("extra id={d} len={d}\n", .{ h.id, h.len });
        const body: [*]const u8 = @ptrFromInt(extra_base + off + @sizeOf(BootInfoHeader));
        switch (h.id) {
            HEADER_X86_ACPI_RSDP => {
                print("  rsdp:", .{});
                for (body[0 .. h.len - @sizeOf(BootInfoHeader)]) |b| print(" {x:0>2}", .{b});
                print("\n", .{});
            },
            HEADER_X86_MBMMAP => {
                const mmap_length = std.mem.readInt(u32, body[0..4], .little);
                print("  mmap_length={d}\n", .{mmap_length});
                var e: usize = 0;
                while (e < mmap_length) : (e += 24) {
                    const ent = body[4 + e ..][0..24];
                    print("  mmap size={d} base=0x{x} length=0x{x} type={d}\n", .{
                        std.mem.readInt(u32, ent[0..4], .little),
                        std.mem.readInt(u64, ent[4..12], .little),
                        std.mem.readInt(u64, ent[12..20], .little),
                        std.mem.readInt(u32, ent[20..24], .little),
                    });
                }
            },
            HEADER_X86_TSC_FREQ => {
                tsc_mhz = std.mem.readInt(u32, body[0..4], .little);
                // Measured at boot, so it varies between runs.
                print("  tsc_freq {s}\n", .{if (tsc_mhz != 0) "nonzero" else "zero"});
            },
            else => {},
        }
        if (h.len == 0) break;
        off += h.len;
    }
    print("ZEL4-BI-END\n", .{});
    return tsc_mhz;
}

fn rdtsc() u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("rdtsc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
    );
    return (@as(u64, hi) << 32) | lo;
}

/// Spin for `ticks` TSC ticks with known values in FS base, r12 and ymm7,
/// then check them. The kernel's 2 ms timer interrupts this many times, and
/// each 5-tick timeslice expiry reschedules the thread.
fn preemption_check(ticks: u64) bool {
    const fs_val: u64 = 0x0000_1234_5678_9000;
    asm volatile ("wrfsbase %[v]"
        :
        : [v] "r" (fs_val),
    );
    // (Memory operands go through registers: Zig's "m" constraint passes
    // the address of a pointer rather than the value.)
    const pattern: @Vector(4, u64) = .{ 0x1111, 0x2222, 0x3333, 0x4444 };
    var got_fs: u64 = undefined;
    var got_r12: u64 = undefined;
    var got_ymm: @Vector(4, u64) = undefined;
    const start = rdtsc();
    asm volatile (
        \\vmovdqu (%[pat]), %%ymm7
        \\movq $0x5a5a5a5a, %%r12
        \\1:
        \\rdtsc
        \\shlq $32, %%rdx
        \\orq %%rdx, %%rax
        \\subq %[start], %%rax
        \\cmpq %[ticks], %%rax
        \\jb 1b
        \\vmovdqu %%ymm7, (%[ymm])
        \\movq %%r12, %[r12]
        \\rdfsbase %[fs]
        : [r12] "=r" (got_r12),
          [fs] "=r" (got_fs),
        : [pat] "r" (&pattern),
          [ymm] "r" (&got_ymm),
          [start] "r" (start),
          [ticks] "r" (ticks),
        : .{ .rax = true, .rdx = true, .r12 = true, .ymm7 = true, .memory = true });
    const ok_ymm = @reduce(.And, got_ymm == pattern);
    print("preemption: fs {s}, r12 {s}, ymm7 {s}\n", .{
        if (got_fs == fs_val) "ok" else "BAD",
        if (got_r12 == 0x5a5a5a5a) "ok" else "BAD",
        if (ok_ymm) "ok" else "BAD",
    });
    return got_fs == fs_val and got_r12 == 0x5a5a5a5a and ok_ymm;
}

/// seL4 starts the root task with no stack; rdi holds the bootinfo address.
export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\leaq stack+16384(%%rip), %%rsp
        \\call %[main:P]
        \\ud2
        :
        : [main] "X" (&main),
    );
}

export var stack: [16 * 1024]u8 align(16) = undefined;

fn main(bootinfo: usize) callconv(.c) noreturn {
    const tsc_mhz = dump(@ptrFromInt(bootinfo));
    // About 100 ms: 50 timer ticks, 10 timeslice expiries.
    const ticks: u64 = @as(u64, if (tsc_mhz != 0) tsc_mhz else 1000) * 100_000;
    if (preemption_check(ticks)) print("ZEL4-PREEMPT-OK\n", .{});
    syscall1(SysDebugHalt, 0);
    while (true) {}
}
