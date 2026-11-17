// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/api/syscall.c:
//   Copyright 2014, General Dynamics C4 Systems
//
// M2 scope: interrupt entry. System calls come with M4; schedule() and
// activateThread() with M3 (until then the idle thread simply resumes).

const config = @import("config");
const io = @import("../machine/io.zig");
const hw = @import("../plat/pc99/hardware.zig");
const irq = @import("../plat/pc99/interrupt.zig");
const interrupt = @import("../object/interrupt.zig");

fn checkInterrupt(was_interrupt_entry: bool) void {
    const i = irq.getActiveIRQ();
    if (i != hw.irqInvalid) {
        interrupt.handleInterrupt(i);
    } else {
        if (config.irq_reporting and was_interrupt_entry) io.printf("Spurious interrupt!\n", .{});
        irq.handleSpuriousIRQ();
    }
}

pub fn handleInterruptEntry() void {
    checkInterrupt(true);
}
