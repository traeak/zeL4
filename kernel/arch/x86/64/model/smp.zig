// SPDX-License-Identifier: GPL-2.0-only
//
// Per-node data for x86_64 SMP. Ported from seL4
// include/arch/x86/arch/64/mode/model/smp.h and src/arch/x86/64/model/smp.c:
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Only the SMP configuration uses this file. A node finds its nodeInfo_t
// through the GS base: IA32_KERNEL_GS_BASE holds node_info[node] while
// user code runs, and the kernel entry stubs swap it in with swapgs.
// With the SKIM window, nodeSkimScratch is the word the return to user mode
// keeps rcx in while it changes address space (c_traps.zig).

const std = @import("std");
const config = @import("config");
const t = @import("../../../../types.zig");
const m = @import("../../machine.zig");
const sd = @import("../../model/statedata.zig");
const stack = @import("../../../../machine/stack.zig");

pub const cpu_id_t = t.word_t;

pub const nodeInfo_t = extern struct {
    /// The first field's alignment pads the struct to whole cache lines
    /// (upstream's PAD_TO_NEXT_CACHE_LN).
    stackTop: usize align(config.cache_ln_sz),
    irqStack: usize,
    /// This is the address (+8 bytes) of the 'Error' register of the user
    /// context of the current thread. This address is designed so that the
    /// 'syscall' trap code can do
    /// movq %gs:16, %rsp
    /// pushq $-1
    /// pushq %rcx (rcx holds NextIP)
    /// pushq %r11 (r11 holds RFLAGS)
    /// etc etc
    /// This value needs to be updated every time we switch to the user
    currentThreadUserContext: t.word_t,
    index: cpu_id_t,
};

comptime {
    // The trap entry stubs use these offsets (traps.zig); the reference
    // kernel's debug info (gdb ptype /o nodeInfo_t) has the same layout.
    std.debug.assert(@offsetOf(nodeInfo_t, "stackTop") == 0);
    std.debug.assert(@offsetOf(nodeInfo_t, "irqStack") == 8);
    std.debug.assert(@offsetOf(nodeInfo_t, "currentThreadUserContext") == 16);
    std.debug.assert(@offsetOf(nodeInfo_t, "index") == 24);
    std.debug.assert(@sizeOf(nodeInfo_t) % config.cache_ln_sz == 0);
}

pub export var node_info: [config.max_num_nodes]nodeInfo_t = std.mem.zeroes([config.max_num_nodes]nodeInfo_t);

// we only need 1 word of scratch space, which we know we will at least get
// by the size of the nodeInfo_t struct so we define this array as char to
// ensure it is sized correctly. We need each element of the array to be
// precisely the same size as each element of node_info so that the offset
// between the element of each array is a constant (the linker script's
// nodeSkimScratchOffset). In the SKIM window; empty without it.
const skim_nodes = if (config.kernel_skim_window) config.max_num_nodes else 0;
pub var nodeSkimScratch: [skim_nodes][@sizeOf(nodeInfo_t)]u8 align(config.cache_ln_sz) linksection(sd.SKIM_BSS) = std.mem.zeroes([skim_nodes][@sizeOf(nodeInfo_t)]u8);

comptime {
    if (config.kernel_skim_window) {
        std.debug.assert(@sizeOf(@TypeOf(node_info)) == @sizeOf(@TypeOf(nodeSkimScratch)));
        @export(&nodeSkimScratch, .{ .name = "nodeSkimScratch" });
    }
}

pub inline fn getCurrentCPUIndex() cpu_id_t {
    return asm ("movq %%gs:" ++ std.fmt.comptimePrint("{d}", .{@offsetOf(nodeInfo_t, "index")}) ++ ", %[result]"
        : [result] "=r" (-> cpu_id_t),
    );
}

pub fn mode_init_tls(cpu_index: cpu_id_t) void {
    node_info[cpu_index].stackTop = @intFromPtr(&stack.kernel_stack_alloc[cpu_index]) + stack.size;
    node_info[cpu_index].irqStack = @intFromPtr(&sd.x64KSIRQStack[cpu_index][0]);
    node_info[cpu_index].index = cpu_index;
    m.x86_wrmsr(m.IA32_KERNEL_GS_BASE_MSR, @intFromPtr(&node_info[cpu_index]));
    m.swapgs();
}
