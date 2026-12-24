// SPDX-License-Identifier: BSD-2-Clause
//
// Intel's 82574 network controller (M14), QEMU's `e1000e`, written from its
// datasheet: one queue each way, frames up to 1514 bytes without their
// checksum, which the card adds and removes. Single-threaded.
//
// Using it: reset, before it may be a bus master; then init; then, at each
// interrupt, `why`, and all that `received` and `reclaim` have.

const std = @import("std");
const ring = @import("ring.zig");

pub const vendor = 0x8086;
pub const device = 0x10d3;
pub const registers_len = 0x2_0000;

const reg = struct {
    const control = 0x0000;
    const status = 0x0008;
    const causes = 0x00c0;
    const enable = 0x00d0;
    const disable = 0x00d8;
    const vectors = 0x00e4;
    const receive_control = 0x0100;
    const transmit_control = 0x0400;
    const transmit_gap = 0x0410;
    const receive_ring = 0x2800;
    const transmit_ring = 0x3800;
    const missed = 0x4010;
    const multicast = 0x5200;
    const address = 0x5400;
};
/// From a ring's first register.
const at_low = 0x00;
const at_high = 0x04;
const at_len = 0x08;
const at_head = 0x10;
const at_tail = 0x18;

const cause_receive: u32 = 1 << 20;
const cause_transmit: u32 = 1 << 22;

pub const Error = error{
    /// It does not come back from its reset, or has no address of its own.
    NoAnswer,
    /// Nothing is at the other end.
    NoLink,
} || ring.Error;

pub const ring_size = 32;
pub const buffer = 2048;
pub const longest = 1514;
const Descriptors = [ring_size]ring.Descriptor;

/// A page for each ring, and the buffers.
pub const bytes = 2 * 4096 + 2 * ring_size * buffer;
const buffers_at = 2 * 4096;

fn at(registers: usize, offset: usize) *volatile u32 {
    return @ptrFromInt(registers + offset);
}

/// Forget everything, whatever the firmware had it do. Returns its address, the
/// first byte lowest.
pub fn reset(registers: usize) Error!u48 {
    at(registers, reg.disable).* = 0xffff_ffff;
    at(registers, reg.control).* |= 1 << 26;
    // It is not to be read for some microseconds. This is more than that on
    // any processor.
    const start = rdtsc();
    while (rdtsc() - start < 1_000_000) asm volatile ("pause");
    try settle(registers, reg.control, 1 << 26, 0, error.NoAnswer);
    at(registers, reg.disable).* = 0xffff_ffff;
    _ = at(registers, reg.causes).*;
    // It reads its address from its EEPROM, and then says it is valid.
    try settle(registers, reg.address + 4, 1 << 31, 1 << 31, error.NoAnswer);
    return @as(u48, @as(u16, @truncate(at(registers, reg.address + 4).*))) << 32 | at(registers, reg.address).*;
}

/// Whether it sends or receives.
pub fn isOn(registers: usize) bool {
    return (at(registers, reg.receive_control).* | at(registers, reg.transmit_control).*) & 2 != 0;
}

/// Wait until these bits are so. A read takes a while: this is a second or more.
fn settle(registers: usize, offset: usize, bits: u32, want: u32, or_else: Error) Error!void {
    for (0..5_000_000) |_| if (at(registers, offset).* & bits == want) return;
    return or_else;
}

pub const Card = struct {
    registers: usize,
    memory: [*]align(4096) volatile u8,
    rx: ring.Receive(ring_size, buffer),
    tx: ring.Transmit(ring_size, buffer),

    /// After a reset. The card reaches the memory at that address by now. Both
    /// queues interrupt by entry 0 of the MSI-X table.
    pub fn init(registers: usize, memory: *align(4096) volatile [bytes]u8, address: u64) Error!Card {
        const c: Card = .{
            .registers = registers,
            .memory = memory,
            .rx = .init(@ptrCast(memory[0..@sizeOf(Descriptors)]), address + buffers_at),
            .tx = .init(@ptrCast(@alignCast(memory[4096..][0..@sizeOf(Descriptors)])), address + buffers_at + ring_size * buffer),
        };
        for (0..128) |i| c.r(reg.multicast + 4 * i).* = 0;
        for ([_]usize{ reg.receive_ring, reg.transmit_ring }, 0..) |q, i| {
            const where = address + i * 4096;
            c.r(q + at_low).* = @truncate(where);
            c.r(q + at_high).* = @intCast(where >> 32);
            c.r(q + at_len).* = @sizeOf(Descriptors);
            c.r(q + at_head).* = 0;
            c.r(q + at_tail).* = 0;
        }
        c.r(reg.vectors).* = 8 | 8 << 8;
        c.r(reg.enable).* = cause_receive | cause_transmit;
        // The link, up.
        c.r(reg.control).* |= 1 << 6;
        try settle(registers, reg.status, 2, 2, error.NoLink);
        // On, padding short frames; the datasheet's times for collisions, and
        // between frames.
        c.r(reg.transmit_gap).* = 10 | 8 << 10 | 6 << 20;
        c.r(reg.transmit_control).* = 1 << 1 | 1 << 3 | 0xf << 4 | 0x3f << 12;
        // On, broadcasts too, buffers of 2 KiB, without the checksum.
        c.r(reg.receive_control).* = 1 << 1 | 1 << 15 | 1 << 26;
        c.r(reg.receive_ring + at_tail).* = @TypeOf(c.rx).first_tail;
        return c;
    }

    fn r(c: *const Card, offset: usize) *volatile u32 {
        return at(c.registers, offset);
    }

    /// Ask, and so let it interrupt again: before looking at what it did.
    pub fn why(c: *const Card) void {
        _ = c.r(reg.causes).*;
    }

    /// The next frame, or null. It is ours until giveBack.
    pub fn received(c: *const Card) Error!?[]const volatile u8 {
        const f = try c.rx.take() orelse return null;
        return c.memory[buffers_at + @as(usize, f.index) * buffer ..][0..f.len];
    }

    pub fn giveBack(c: *Card) void {
        // On x86 a write to a register comes after all writes to memory before
        // it.
        c.r(reg.receive_ring + at_tail).* = c.rx.give();
    }

    /// Room for a frame to send, or null.
    pub fn room(c: *const Card) ?*volatile [buffer]u8 {
        const i = c.tx.free() orelse return null;
        return c.memory[buffers_at + (ring_size + @as(usize, i)) * buffer ..][0..buffer];
    }

    /// Send so many bytes of it.
    pub fn send(c: *Card, len: u16) void {
        c.tx.add(len);
        c.r(reg.transmit_ring + at_tail).* = c.tx.tail;
    }

    pub fn reclaim(c: *Card) u16 {
        return c.tx.reclaim();
    }

    /// How many frames for us it had no buffer for, since the last time.
    pub fn missed(c: *const Card) u32 {
        return c.r(reg.missed).*;
    }
};

fn rdtsc() u64 {
    var hi: u32 = undefined;
    const lo = asm volatile ("rdtsc"
        : [lo] "={eax}" (-> u32),
          [hi] "={edx}" (hi),
    );
    return @as(u64, hi) << 32 | lo;
}

test {
    _ = ring;
}
