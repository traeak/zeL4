// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/arch/x86/kernel/cmdline.c:
//   Copyright 2014, General Dynamics C4 Systems
//
// Boot command line options: console_port, debug_port, disable_iommu.
// Serial ports default to COM1, or the first port in the BIOS data area.

const config = @import("config");
const io = @import("../../../machine/io.zig");

pub const cmdline_opt_t = struct {
    console_port: u16 = 0,
    debug_port: u16 = 0,
    disable_iommu: bool = false,
    /// zeL4: draw the debug output on the framebuffer too (PLAN.md, M7 step 4).
    fb_console: bool = false,
    /// zeL4, for tests: give the framebuffer console its own mapping even
    /// below 4 GiB (fbcon.zig).
    fb_console_remap: bool = false,
};

const MAX_CMDLINE_VAL_LEN = 1000;
var cmdline_val: [MAX_CMDLINE_VAL_LEN]u8 = undefined;

fn is_space(c: u8) bool {
    return c <= ' ';
}

/// `cmdline` is NUL-terminated. Returns the value length, or null if absent.
fn parse_opt(cmdline_in: [*:0]const u8, opt: []const u8, value: []u8) ?usize {
    var cmdline = cmdline_in;
    var len: ?usize = null;
    while (true) {
        while (cmdline[0] != 0 and is_space(cmdline[0])) cmdline += 1;
        if (cmdline[0] == 0) break;
        var k: usize = 0;
        while (k < opt.len and cmdline[0] != 0 and cmdline[0] != '=' and !is_space(cmdline[0]) and opt[k] == cmdline[0]) {
            k += 1;
            cmdline += 1;
        }
        if (k == opt.len and cmdline[0] == '=') {
            cmdline += 1;
            var n: usize = 0;
            while (!is_space(cmdline[0]) and n < value.len - 1) {
                value[n] = cmdline[0];
                n += 1;
                cmdline += 1;
            }
            value[n] = 0;
            len = n;
        }
        while (!is_space(cmdline[0])) cmdline += 1;
    }
    return len;
}

fn parse_bool(cmdline_in: [*:0]const u8, opt: []const u8) bool {
    var cmdline = cmdline_in;
    while (true) {
        while (cmdline[0] != 0 and is_space(cmdline[0])) cmdline += 1;
        if (cmdline[0] == 0) return false;
        var k: usize = 0;
        while (k < opt.len and cmdline[0] != 0 and !is_space(cmdline[0]) and opt[k] == cmdline[0]) {
            k += 1;
            cmdline += 1;
        }
        if (k == opt.len and is_space(cmdline[0])) return true;
        while (!is_space(cmdline[0])) cmdline += 1;
    }
}

/// seL4 str_to_long: decimal or 0x-hex; -1 on error.
fn str_to_long(s: []const u8) i64 {
    var base: u8 = 10;
    var str = s;
    if (2 <= str.len and str[0] == '0' and (str[1] == 'x' or str[1] == 'X')) {
        base = 16;
        str = str[2..];
    }
    if (str.len == 0) return -1;
    var val: i64 = 0;
    for (str) |c| {
        const d: u8 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return -1,
        };
        if (base <= d) return -1;
        val = val * base + d;
    }
    return val;
}

/// The first comma-separated value of `str` as a u16 (0 on error).
fn parse_uint16_first(str: []const u8) u16 {
    var end: usize = 0;
    while (end < str.len and str[end] != ',') end += 1;
    const v = str_to_long(str[0..end]);
    return if (v < 0) 0 else @truncate(@as(u64, @intCast(v)));
}

pub fn cmdline_parse(cmdline: [*:0]const u8, opt: *cmdline_opt_t) void {
    // Use the BIOS data area to read the serial configuration.
    const bda_port: *const volatile u16 = @ptrFromInt(0x400);
    const bda_equi: *const volatile u16 = @ptrFromInt(0x410);
    const bda_ports_count = (bda_equi.* >> 9) & 0x7;
    const bda_default: u16 = if (bda_ports_count != 0 and bda_port.* != 0) bda_port.* else 0x3f8;

    if (config.printing) {
        opt.console_port = bda_default;
        if (parse_opt(cmdline, "console_port", &cmdline_val)) |n| opt.console_port = parse_uint16_first(cmdline_val[0..n]);
        if (opt.console_port != 0) {
            io.serial_init(opt.console_port);
            io.x86KSconsolePort = opt.console_port;
        }
        // As upstream: printf writes to the debug port, which is not set yet,
        // so these two lines are not visible.
        io.printf("\nBoot config: parsing cmdline '{s}'\n", .{std.mem.span(cmdline)});
        if (opt.console_port != 0) io.printf("Boot config: console_port = 0x{x}\n", .{opt.console_port});
    }
    if (config.printing or config.debug_build) {
        opt.debug_port = bda_default;
        if (parse_opt(cmdline, "debug_port", &cmdline_val)) |n| opt.debug_port = parse_uint16_first(cmdline_val[0..n]);
        if (opt.debug_port != 0) {
            io.serial_init(opt.debug_port);
            io.x86KSdebugPort = opt.debug_port;
            io.printf("Boot config: debug_port = 0x{x}\n", .{opt.debug_port});
        }
    }

    opt.disable_iommu = parse_bool(cmdline, "disable_iommu");
    io.printf("Boot config: disable_iommu = {s}\n", .{if (opt.disable_iommu) "true" else "false"});

    // zeL4: not printed, so the serial output stays the reference kernel's.
    opt.fb_console = parse_bool(cmdline, "fb_console");
    opt.fb_console_remap = parse_bool(cmdline, "fb_console_remap");
}

const std = @import("std");
