// SPDX-License-Identifier: BSD-2-Clause
//
// A child of user/devices (M11 step 4): a process that has the registers
// of one device, QEMU's `edu`, and nothing else of the machine: no
// configuration space, no I/O ports, no untypeds. It drives the device by
// polling and tells its parent the answers. Then it tries what it must not
// be able to do: have the device write to the parent's memory (its argument
// is the physical address), which its parent has kept the device from.
// Then its parent gives it the device's interrupt (M12 step 3), a
// notification: it sleeps until the device has an answer, and tries to signal
// the notification itself. It gets two buffers as well, and where the device
// finds them (M13 step 3): it has the device copy one to the other, and then
// write behind the second and to the parent's memory, which only an IOMMU
// keeps it from. Last it starts a transfer and reads past the
// registers, a fault its parent gets, which then takes the device back (M12
// step 4), and the buffer that transfer goes to (M13 step 4).
//
// The registers are from QEMU's docs/specs/edu.rst.

const sel4 = @import("sel4");
const rt = @import("rt");
const caps = sel4.caps;
const Word = caps.Word;
const msgs = @import("edu_protocol.zig");

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
}

comptime {
    if (msgs.slot_interrupt < rt.process.first_free) @compileError("the slot is taken");
}

const parent: caps.Endpoint = .from(rt.process.slot_parent);
const interrupt: caps.Notification = .from(msgs.slot_interrupt);

fn call(label: Word, words: []const Word) void {
    for (words, 0..) |w, i| caps.setMR(i, w);
    _ = parent.call(caps.message(label, words.len, 0));
}

fn reg(comptime T: type, offset: usize) *volatile T {
    return @ptrFromInt(msgs.registers + offset);
}

const identification = 0x00;
const liveness = 0x04;
const factorial = 0x08;
const status = 0x20;
const status_computing: u32 = 1;
const status_interrupt_when_done: u32 = 0x80;
const interrupt_status = 0x24;
const interrupt_acknowledge = 0x64;
const dma_source = 0x80;
const dma_destination = 0x88;
const dma_count = 0x90;
const dma_command = 0x98;
const dma_start: u64 = 1;
const dma_to_memory: u64 = 2;
const dma_interrupt_when_done: u64 = 4;
/// The device's own buffer, as DMA addresses it.
const buffer = 0x40000;

/// One transfer, asleep until it is over. Returns the badges that woke us.
fn transfer(source: u64, destination: u64, count: u64, way: u64) Word {
    reg(u64, dma_source).* = source;
    reg(u64, dma_destination).* = destination;
    reg(u64, dma_count).* = count;
    reg(u64, dma_command).* = dma_start | way | dma_interrupt_when_done;
    const badges = interrupt.wait();
    reg(u32, interrupt_acknowledge).* = reg(u32, interrupt_status).*;
    return badges;
}

fn byteAt(i: usize) u8 {
    return @truncate(i *% 7 +% i / 256 +% 1);
}

/// The bytes that the device copied to the second buffer, and the zeros
/// beside them.
fn arrived() [2]Word {
    const in: *const volatile [msgs.buffer_len]u8 = @ptrFromInt(msgs.buffer_in);
    var n: [2]Word = .{ 0, 0 };
    for (in, 0..) |x, i| {
        if (msgs.copy_at <= i and i < msgs.copy_at + msgs.copy_len) {
            n[0] += @intFromBool(x == byteAt(i));
        } else n[1] += @intFromBool(x == 0);
    }
    return n;
}

pub fn main(memory: Word) void {
    if (memory & msgs.only_last != 0) {
        call(msgs.label_last, &.{});
        last(caps.getMR(0));
    }
    const id = reg(u32, identification).*;
    reg(u32, liveness).* = msgs.inverted_word;
    const inverted = reg(u32, liveness).*;
    reg(u32, factorial).* = msgs.factorial_of;
    while (reg(u32, status).* & status_computing != 0) {}
    // The last register is there too (it means nothing).
    _ = reg(u32, msgs.registers_len - 4).*;
    call(msgs.label_answers, &.{ id, inverted, reg(u32, factorial).* });

    // The transfer takes 100 ms, and is then over whether or not the bytes
    // got anywhere.
    reg(u64, dma_source).* = buffer;
    reg(u64, dma_destination).* = memory;
    reg(u64, dma_count).* = 8;
    reg(u64, dma_command).* = dma_start | dma_to_memory;
    while (reg(u64, dma_command).* & dma_start != 0) {}
    call(msgs.label_transfer, &.{1});
    const out_address = caps.getMR(0);
    const in_address = caps.getMR(1);

    const before = interrupt.poll();
    reg(u32, status).* = status_interrupt_when_done;
    reg(u32, factorial).* = msgs.second_factorial_of;
    const badges = interrupt.wait();
    const reason = reg(u32, interrupt_status).*;
    reg(u32, interrupt_acknowledge).* = reason;
    reg(u32, status).* = 0;
    call(msgs.label_interrupted, &.{ before, badges, reason, reg(u32, factorial).* });

    // Data of ours through the device and back, by its interrupts.
    const out: *volatile [msgs.buffer_len]u8 = @ptrFromInt(msgs.buffer_out);
    for (out, 0..) |*x, i| x.* = byteAt(i);
    var wakes: Word = transfer(out_address + msgs.copy_at, buffer, msgs.copy_len, 0);
    wakes += transfer(buffer, in_address + msgs.copy_at, msgs.copy_len, dma_to_memory);
    call(msgs.label_copied, &(arrived() ++ .{wakes}));

    // Where nothing was given to us.
    const pages_end = (msgs.buffer_len + 4095) / 4096 * 4096;
    wakes = transfer(buffer, in_address + pages_end, 8, dma_to_memory);
    call(msgs.label_behind, &(arrived() ++ .{wakes}));

    // The first transfer again, to the parent's memory. It takes long enough
    // to be asleep before the interrupt, and now the device is a bus master.
    reg(u64, dma_source).* = buffer;
    reg(u64, dma_destination).* = memory;
    reg(u64, dma_count).* = 8;
    reg(u64, dma_command).* = dma_start | dma_to_memory | dma_interrupt_when_done;
    const busy = reg(u64, dma_command).* & dma_start;
    const woken = interrupt.wait();
    const done = reg(u32, interrupt_status).*;
    reg(u32, interrupt_acknowledge).* = done;
    call(msgs.label_second_transfer, &.{ busy, woken, done, reg(u64, dma_command).* & dma_start });

    interrupt.signal();
    call(msgs.label_signalled, &.{interrupt.poll()});

    last(in_address);
}

/// This is as far as it gets: its parent stops it here, and the device,
/// and gives the buffer the device is about to write to someone else.
fn last(in_address: Word) void {
    reg(u64, dma_source).* = buffer;
    reg(u64, dma_destination).* = in_address;
    reg(u64, dma_count).* = 8;
    reg(u64, dma_command).* = dma_start | dma_to_memory | dma_interrupt_when_done;
    _ = reg(u32, msgs.registers_len).*;
}
