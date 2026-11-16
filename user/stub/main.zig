// SPDX-License-Identifier: BSD-2-Clause
//
// M0 stub root task. Prints a marker through the seL4_DebugPutChar syscall and
// halts the kernel. It exists so that every milestone up to M5 has a user image
// to boot, and it uses nothing beyond the raw x86_64 syscall ABI.

const SysDebugPutChar: isize = -9;
const SysDebugHalt: isize = -11;

/// Raw x86_64 seL4 syscall: number in rdx, first argument (dest) in rdi.
/// The kernel clobbers rcx/r11 (syscall) and the stub convention saves rsp in rbx.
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

fn putc(c: u8) void {
    syscall1(SysDebugPutChar, c);
}

fn puts(s: []const u8) void {
    for (s) |c| putc(c);
}

fn hex(v: usize) void {
    puts("0x");
    var shift: u6 = 60;
    while (true) : (shift -= 4) {
        putc("0123456789abcdef"[(v >> shift) & 0xf]);
        if (shift == 0) break;
    }
}

/// seL4 starts the root task with no stack; rdi holds the bootinfo frame address.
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
    puts("zeL4 stub root task: bootinfo at ");
    hex(bootinfo);
    puts("\nZEL4-STUB-OK\n");
    syscall1(SysDebugHalt, 0);
    while (true) {}
}
