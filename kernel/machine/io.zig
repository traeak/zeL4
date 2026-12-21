// SPDX-License-Identifier: GPL-2.0-only
//
// Kernel console output. Ported from seL4 src/plat/pc99/machine/io.c,
// include/drivers/uart.h and src/machine/io.c:
//   Copyright 2014, General Dynamics C4 Systems
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Upstream's printf is replaced by std.fmt through a Writer whose sink is the
// debug serial port; format strings use Zig syntax but the message text
// follows upstream so boot logs can be compared.

const std = @import("std");
const config = @import("config");
const machine = @import("../arch/x86/machine.zig");
const fbcon = @import("../plat/pc99/fbcon.zig");

/// Serial ports chosen by the command line (or BIOS data area).
pub var x86KSconsolePort: u16 = 0;
pub var x86KSdebugPort: u16 = 0;

/// Before cmdline parsing has picked a port, panics fall back to COM1.
const fallback_port: u16 = 0x3f8;

pub fn serial_init(port: u16) void {
    while (machine.in8(port + 5) & 0x60 == 0) {} // wait until not busy
    machine.out8(port + 1, 0x00); // disable generating interrupts
    machine.out8(port + 3, 0x80); // line control register: command: set divisor
    machine.out8(port, 0x01); // set low byte of divisor to 0x01 = 115200 baud
    machine.out8(port + 1, 0x00); // set high byte of divisor to 0x00
    machine.out8(port + 3, 0x03); // line control register: set 8 bit, no parity, 1 stop bit
    machine.out8(port + 4, 0x0b); // modem control register: set DTR/RTS/OUT2
    _ = machine.in8(port); // clear receiver port
    _ = machine.in8(port + 5); // clear line status port
    _ = machine.in8(port + 6); // clear modem status port
}

fn uart_drv_putchar_port(port: u16, c: u8) void {
    // Upstream writes to I/O port 0 when no debug port is set; zeL4 drops the
    // character instead.
    if (port == 0) return;
    while (machine.in8(port + 5) & 0x20 == 0) {}
    machine.out8(port, c);
}

pub fn uart_drv_putchar(c: u8) void {
    uart_drv_putchar_port(x86KSdebugPort, c);
}

/// UART console requires printing a '\r' (CR) before any '\n' (LF).
pub fn kernel_putDebugChar(c: u8) void {
    if (!config.printing) return;
    // zeL4: the framebuffer console gets exactly what the debug port gets,
    // drawn first (PLAN.md, M7 step 4).
    if (x86KSdebugPort != 0) fbcon.putchar(c);
    if (c == '\n') uart_drv_putchar('\r');
    uart_drv_putchar(c);
}

fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    for (w.buffer[0..w.end]) |c| kernel_putDebugChar(c);
    w.end = 0;
    var n: usize = 0;
    for (data[0 .. data.len - 1]) |chunk| {
        for (chunk) |c| kernel_putDebugChar(c);
        n += chunk.len;
    }
    const last = data[data.len - 1];
    for (0..splat) |_| {
        for (last) |c| kernel_putDebugChar(c);
    }
    n += last.len * splat;
    return n;
}

var console: std.Io.Writer = .{
    .vtable = &.{ .drain = drain },
    .buffer = &.{},
};

/// printf replacement. Output is lost (not an error) when no port is set up.
pub fn printf(comptime fmt: []const u8, args: anytype) void {
    if (!config.printing) return;
    console.print(fmt, args) catch {};
}

/// Print and halt (seL4's fail()/halt()), usable before the console is set up.
pub fn panicHandler(msg: []const u8, first_trace_addr: ?usize) noreturn {
    _ = first_trace_addr;
    if (x86KSdebugPort == 0) x86KSdebugPort = fallback_port;
    printf("\nzeL4 kernel panic: {s}\n", .{msg});
    machine.halt();
}

/// Report an error in a user request (seL4 userError), in upstream's format:
/// CPU, function/line, current thread, its name and its restart PC. The
/// function and line are zeL4's, so they differ from the reference kernel's.
pub fn userError(comptime src: std.builtin.SourceLocation, comptime fmt: []const u8, args: anytype) void {
    if (!config.printing) return;
    const ks = @import("../model/statedata.zig");
    const tcb = @import("../object/tcb.zig");
    const athread = @import("../arch/x86/kernel/thread.zig");
    const cur = ks.NODE_STATE().ksCurThread;
    // ANSI_DARK "<<" ANSI_GREEN "seL4(CPU %u)" ANSI_DARK " [...]: " M ">>" ANSI_RESET
    printf("\x1b[0m\x1b[1m<<\x1b[0m\x1b[32mseL4(CPU {d})\x1b[0m\x1b[1m [{s}/{d} T0x{x} \"{s}\" @{x}]: " ++ fmt ++ ">>\x1b[0m\n", .{
        // THREAD_NAME: the name only in debug builds.
        ks.CURRENT_CPU_INDEX(), src.fn_name, src.line, @intFromPtr(cur), if (config.debug_build) tcb.threadName(cur) else "", athread.getRestartPC(cur),
    } ++ args);
}

/// The SysDebugPutChar channel (seL4 kernel_putchar).
pub fn kernel_putchar(c: u8) void {
    kernel_putDebugChar(c);
}
