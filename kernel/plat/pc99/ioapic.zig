// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/plat/pc99/machine/ioapic.c:
//   Copyright 2014, General Dynamics C4 Systems
//

const std = @import("std");
const config = @import("config");
const t = @import("../../types.zig");
const io = @import("../../machine/io.zig");
const hw = @import("hardware.zig");
const m = @import("../../arch/x86/machine.zig");
const f = @import("../../api/failures.zig");

const IOAPIC_REGSEL = 0x00;
const IOAPIC_WINDOW = 0x10;
const IOAPIC_REG_IOAPICVER = 0x01;
const IOAPIC_REG_IOREDTBL = 0x10;
const IOAPICVER_MRE_MASK = 0xff0000;
const IOREDTBL_LOW_INTERRUPT_MASK: u32 = 1 << 16;
const IOREDTBL_LOW_TRIGGER_MODE_SHIFT = 15;
const IOREDTBL_LOW_POLARITY_SHIFT = 13;
const IOREDTBL_HIGH_RESERVED_BITS = 24;

fn IOREDTBL_LOW(reg: t.word_t) t.word_t {
    return IOAPIC_REG_IOREDTBL + reg * 2;
}
fn IOREDTBL_HIGH(reg: t.word_t) t.word_t {
    return IOREDTBL_LOW(reg) + 1;
}

const n_ioapic: usize = @max(1, config.max_num_ioapic);
var ioredtbl_state: [hw.IOAPIC_IRQ_LINES * n_ioapic]u32 = @splat(0);
var ioapic_nirqs: [n_ioapic]u8 = @splat(0);
var num_ioapics: u32 = 0;
var ioapic_target_cpu: t.cpu_id_t = 0;

fn ioapic_write(ioapic: t.word_t, reg: t.word_t, value: u32) void {
    const p: *volatile u32 = @ptrFromInt(hw.PPTR_IOAPIC_START + ioapic * t.BIT(t.PAGE_BITS) + reg);
    p.* = value;
}

fn ioapic_read(ioapic: t.word_t, reg: t.word_t) u32 {
    const p: *volatile u32 = @ptrFromInt(hw.PPTR_IOAPIC_START + ioapic * t.BIT(t.PAGE_BITS) + reg);
    return p.*;
}

fn single_ioapic_init(ioapic: t.word_t) void {
    ioapic_write(ioapic, IOAPIC_REGSEL, IOAPIC_REG_IOAPICVER);
    const nirqs: u32 = ((ioapic_read(ioapic, IOAPIC_WINDOW) & IOAPICVER_MRE_MASK) >> 16) + 1;
    // The MRE field can only express up to 240 lines.
    if (hw.IOAPIC_IRQ_LINES < nirqs) {
        io.printf("single_ioapic_init: ioapic {d} has {d} IRQs,\nwhich is greater than the max handled ({d})\n", .{ ioapic, nirqs, hw.IOAPIC_IRQ_LINES });
        m.halt();
    }
    ioapic_nirqs[ioapic] = @intCast(nirqs);
    // Mask all IRQs; this also sets vector 0, which unmasking asserts against.
    for (0..nirqs) |i| ioapic_map_pin_to_vector(ioapic, i, 0, 0, 0);
}

pub fn ioapic_init(num_nodes: u32, cpu_list: []const t.cpu_id_t, num_ioapic: u32) void {
    _ = num_nodes;
    num_ioapics = num_ioapic;
    ioapic_target_cpu = cpu_list[0];
    for (0..num_ioapic) |i| single_ioapic_init(i);
}

pub fn ioapic_decode_map_pin_to_vector(ioapic: t.word_t, pin: t.word_t, level: t.word_t, polarity: t.word_t, vector: t.word_t) f.exception_t {
    _ = vector;
    if (num_ioapics == 0) {
        io.userError(@src(), "System has no IOAPICs", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    if (num_ioapics <= ioapic) {
        io.userError(@src(), "Invalid IOAPIC {d}, only have {d}", .{ @as(i64, @bitCast(ioapic)), num_ioapics });
        f.current_syscall_error.type = f.seL4_RangeError;
        f.current_syscall_error.rangeErrorMin = 0;
        f.current_syscall_error.rangeErrorMax = num_ioapics - 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    if (ioapic_nirqs[ioapic] <= pin) {
        io.userError(@src(), "Invalid IOAPIC pin {d}, there are {d} pins", .{ @as(i64, @bitCast(pin)), ioapic_nirqs[ioapic] });
        f.current_syscall_error.type = f.seL4_RangeError;
        f.current_syscall_error.rangeErrorMin = 0;
        f.current_syscall_error.rangeErrorMax = @as(t.word_t, ioapic_nirqs[ioapic]) -% 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (level != 0 and level != 1) {
        io.userError(@src(), "Level should be 0 or 1, not {d}", .{@as(i32, @bitCast(@as(u32, @truncate(level))))});
        f.current_syscall_error.type = f.seL4_RangeError;
        f.current_syscall_error.rangeErrorMin = 0;
        f.current_syscall_error.rangeErrorMax = 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    if (polarity != 0 and polarity != 1) {
        io.userError(@src(), "Polarity should be 0 or 1, not {d}", .{@as(i32, @bitCast(@as(u32, @truncate(polarity))))});
        f.current_syscall_error.type = f.seL4_RangeError;
        f.current_syscall_error.rangeErrorMin = 0;
        f.current_syscall_error.rangeErrorMax = 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    return .EXCEPTION_NONE;
}

pub fn ioapic_map_pin_to_vector(ioapic: t.word_t, pin: t.word_t, level: t.word_t, polarity: t.word_t, vector: t.word_t) void {
    const index = ioapic * hw.IOAPIC_IRQ_LINES + pin;
    ioapic_write(ioapic, IOAPIC_REGSEL, @intCast(IOREDTBL_HIGH(pin)));
    var high = ioapic_read(ioapic, IOAPIC_WINDOW) & @as(u32, @truncate(t.MASK(IOREDTBL_HIGH_RESERVED_BITS)));
    // Delivery mode: physical, by APIC ID.
    high |= ioapic_target_cpu << IOREDTBL_HIGH_RESERVED_BITS;
    ioapic_write(ioapic, IOAPIC_WINDOW, high);
    // No IRQ_INT_OFFSET is added to the vector here.
    ioredtbl_state[index] = IOREDTBL_LOW_INTERRUPT_MASK |
        @as(u32, @truncate(level << IOREDTBL_LOW_TRIGGER_MODE_SHIFT)) |
        @as(u32, @truncate(polarity << IOREDTBL_LOW_POLARITY_SHIFT)) |
        @as(u32, @truncate(vector));
    ioapic_write(ioapic, IOAPIC_REGSEL, @intCast(IOREDTBL_LOW(pin)));
    // The upper 16 bits are reserved.
    ioredtbl_state[index] |= ioapic_read(ioapic, IOAPIC_WINDOW) & ~@as(u32, @truncate(t.MASK(16)));
    ioapic_write(ioapic, IOAPIC_WINDOW, ioredtbl_state[index]);
}

pub fn ioapic_mask(mask: bool, ioapic: u32, pin: u32) void {
    const index = ioapic * hw.IOAPIC_IRQ_LINES + pin;
    // silently ignore requests to non existent parts of the interrupt space
    if (num_ioapics <= ioapic or ioapic_nirqs[ioapic] <= pin) return;
    if (mask) {
        ioredtbl_state[index] |= IOREDTBL_LOW_INTERRUPT_MASK;
    } else {
        ioredtbl_state[index] &= ~IOREDTBL_LOW_INTERRUPT_MASK;
        // An interrupt cannot be unmasked before being mapped to a vector.
        std.debug.assert(ioredtbl_state[index] & 0xff != 0);
    }
    ioapic_write(ioapic, IOAPIC_REGSEL, @intCast(IOREDTBL_LOW(pin)));
    ioapic_write(ioapic, IOAPIC_WINDOW, ioredtbl_state[index]);
}
