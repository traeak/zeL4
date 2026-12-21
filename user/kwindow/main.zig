// SPDX-License-Identifier: BSD-2-Clause
//
// What of the kernel a user address space maps: threads read kernel
// addresses and fault, and the fault's error code (FSR) says whether the
// page is present (bit 0) or not. Without the SKIM window the whole kernel
// window is mapped (supervisor-only): every read faults with the page
// present. With it, only the window (the kernel's text and the entry data,
// from KERNEL_ELF_BASE + 1 MiB rounded up to 2 MiB) is: the physical-memory
// window and the kernel's data are not present. The kernel's own output
// is compared with the reference's (test-bootlog, test-bootlog-skim), and
// each configuration's steps look for its expected lines.

const std = @import("std");
const sel4 = @import("sel4");
const rt = @import("rt");
const caps = sel4.caps;
const t = sel4.types;

pub const panic = rt.panic;
const print = rt.print;

comptime {
    _ = rt;
}

const root: caps.CNode = .from(t.seL4_CapInitThreadCNode);
const depth = t.seL4_WordBits;

const Probe = struct { name: []const u8, addr: u64, show_addr: bool = true };
var probes = [_]Probe{
    // The physical-memory window: PPTR_BASE + 1 MiB (the kernel image).
    .{ .name = "physical memory window", .addr = 0xffffff8000100000 },
    // The kernel image at KERNEL_ELF_BASE: boot code and data, outside the
    // SKIM window.
    .{ .name = "kernel image start", .addr = 0xffffffff80100000 },
    // The IDT, from sidt (UMIP is off): in the SKIM window, since the CPU
    // reads it on every entry. Its address differs between the kernels, so
    // it is not printed. Set in main.
    .{ .name = "the IDT (sidt)", .addr = 0, .show_addr = false },
};

var stacks: [probes.len][4096]u8 align(16) = undefined;
var tlss: [probes.len][4096]u8 align(64) = undefined;
var ipcs: [probes.len]t.seL4_IPCBuffer align(4096) = undefined;

fn reader(addr: usize) callconv(.c) noreturn {
    const p: *const volatile u64 = @ptrFromInt(addr);
    _ = p.*;
    unreachable;
}

/// The largest RAM untyped at or above 16 MiB: the same on both kernels.
fn findUntyped(bi: *const t.seL4_BootInfo) ?usize {
    var best: ?usize = null;
    const n = bi.untyped.end - bi.untyped.start;
    for (bi.untypedList[0..n], 0..) |u, i| {
        if (u.isDevice != 0 or u.paddr < 0x1000000) continue;
        if (best) |b| {
            if (u.sizeBits <= bi.untypedList[b].sizeBits) continue;
        }
        best = i;
    }
    return best;
}

/// The IDT's linear address, from sidt.
fn idtBase() u64 {
    var desc: [10]u8 align(8) = undefined;
    asm volatile ("sidt (%[p])"
        :
        : [p] "r" (&desc),
        : .{ .memory = true });
    return std.mem.readInt(u64, desc[2..10], .little);
}

pub fn main(bi: *const t.seL4_BootInfo) void {
    print("ZEL4-KWIN-BEGIN\n", .{});
    probes[2].addr = idtBase();
    const ui = findUntyped(bi) orelse @panic("no untyped above 16 MiB");
    const ut: caps.Untyped = .from(bi.untyped.start + ui);
    // Fixed slots: the kernel's messages would print slot numbers.
    const ep_slot: caps.Word = 0x1000;
    ut.retype(t.seL4_EndpointObject, 0, root, 0, 0, ep_slot, 1) catch @panic("retype endpoint");
    const ep: caps.Endpoint = .from(ep_slot);
    var faults: usize = 0;
    for (probes, 0..) |p, i| {
        const tcb_slot = ep_slot + 1 + i;
        ut.retype(t.seL4_TCBObject, 0, root, 0, 0, tcb_slot, 1) catch @panic("retype tcb");
        const err = rt.Thread.start(.{
            .tcb = tcb_slot,
            .fault_ep = ep_slot,
            .priority = 100,
            .ipc_buffer = &ipcs[i],
            .ipc_buffer_frame = rt.imageFrameCap(bi, @intFromPtr(&ipcs[i])),
            .stack = &stacks[i],
            .tls = &tlss[i],
            .entry = reader,
            .arg = p.addr,
        });
        if (err != .seL4_NoError) @panic("thread start");
        const got = ep.recv();
        const label = got.info.get_label();
        if (label != t.seL4_Fault_VMFault) {
            print("read {s}: fault label {d}\n", .{ p.name, label });
            continue;
        }
        const addr = caps.getMR(t.seL4_VMFault_Addr);
        const fsr = caps.getMR(t.seL4_VMFault_FSR);
        const what = if (fsr & 1 != 0) "present" else "not present";
        if (p.show_addr) {
            print("read {s}: fault at 0x{x}, fsr 0x{x}: {s}\n", .{ p.name, addr, fsr, what });
        } else print("read {s}: fault, fsr 0x{x}: {s}\n", .{ p.name, fsr, what });
        if (addr == p.addr) faults += 1;
        caps.TCB.from(tcb_slot).@"suspend"() catch {};
    }
    print("ZEL4-KWIN-END faults={d}\n", .{faults});
    if (faults == probes.len) print("ZEL4-KWIN-OK\n", .{});
}
