// SPDX-License-Identifier: BSD-2-Clause
//
// Interrupts from devices (M12): a vector, the handler cap for it, the
// notification it signals, and the message the device is to write
// (pci.Bus.enableMsi).
//
// The kernel does not check who raises a vector. A device that can write to
// memory can raise any of them, and an IOMMU does not stop it (PLAN.md,
// M12): take an interrupt as a hint, and ask the device.
//
// The kernel cannot mask such an interrupt either. The next one comes
// whether or not the handler was acknowledged, so there is no need to.

const sel4 = @import("sel4");
const caps = sel4.caps;
const t = sel4.types;
const mem = @import("mem");
const pci = @import("pci");
const acpi = @import("acpi");
const vectors = @import("vectors.zig");
const cast = sel4.cast;

const Word = caps.Word;

pub const Error = mem.Error || error{
    /// Every vector has been given out.
    OutOfVectors,
};

pub const Interrupt = struct {
    vector: u8,
    handler: caps.IRQHandler,
    /// The badged copy of the notification's cap that the kernel signals.
    signal: Word,
    message: pci.Message,
};

pub const Interrupts = struct {
    control: caps.IRQControl = .from(t.seL4_CapIRQControl),
    objects: *mem.Objects,
    vectors: vectors.Vectors(count) = .{},

    /// The kernel takes 0 to 107 (its irq_user_max less irq_user_min).
    /// libsel4's VECTOR_MAX, 109, is upstream's and two too many.
    pub const count = 108;

    /// An interrupt for a message of this function's, which will signal the
    /// notification with the badge. It is sent to the processor whose local
    /// APIC has the ID (thisCore).
    pub fn msi(self: *Interrupts, a: pci.Address, apic: u8, to: caps.Notification, badge: Word) Error!Interrupt {
        const cnode = self.objects.cnode;
        const slots = self.objects.slots;
        const vector = self.vectors.alloc() orelse return error.OutOfVectors;
        errdefer self.vectors.free(vector);

        const signal = slots.alloc() orelse return error.OutOfSlots;
        errdefer slots.free(signal);
        try cnode.mint(signal, 64, cnode, to.cptr(), 64, t.seL4_AllRights, badge);
        errdefer cnode.delete(signal, 64) catch {};

        const handler = slots.alloc() orelse return error.OutOfSlots;
        errdefer slots.free(handler);
        // The kernel keeps the function's address and does nothing with it.
        try self.control.getMSI(cnode, handler, 64, a.bus, a.dev, a.func, 0, vector);
        errdefer cnode.delete(handler, 64) catch {};
        try caps.IRQHandler.from(handler).setNotification(.from(signal));
        return .{
            .vector = vector,
            .handler = .from(handler),
            .signal = signal,
            .message = vectors.message(apic, vector + t.IRQ_OFFSET),
        };
    }

    /// An interrupt that arrives at a pin of an I/O APIC. The kernel masks the pin from
    /// each interrupt to its acknowledgement, and one may have come before there was
    /// a notification: acknowledge it once before waiting. The device writes no message.
    pub fn ioapic(self: *Interrupts, pin: acpi.Madt.Pin, to: caps.Notification, badge: Word) Error!Interrupt {
        const cnode = self.objects.cnode;
        const slots = self.objects.slots;
        const vector = self.vectors.alloc() orelse return error.OutOfVectors;
        errdefer self.vectors.free(vector);

        const signal = slots.alloc() orelse return error.OutOfSlots;
        errdefer slots.free(signal);
        try cnode.mint(signal, 64, cnode, to.cptr(), 64, t.seL4_AllRights, badge);
        errdefer cnode.delete(signal, 64) catch {};

        const handler = slots.alloc() orelse return error.OutOfSlots;
        errdefer slots.free(handler);
        try self.control.getIOAPIC(cnode, handler, 64, pin.io_apic, pin.pin, @intFromBool(pin.level), @intFromBool(pin.low), vector);
        errdefer cnode.delete(handler, 64) catch {};
        try caps.IRQHandler.from(handler).setNotification(.from(signal));
        return .{ .vector = vector, .handler = .from(handler), .signal = signal, .message = .{ .address = 0, .data = 0 } };
    }

    /// Give an interrupt back. The device no longer raises it.
    pub fn release(self: *Interrupts, i: Interrupt) Error!void {
        try self.objects.free(i.handler.cptr());
        try self.objects.free(i.signal);
        self.vectors.free(i.vector);
    }
};

/// The local APIC's ID of the processor this runs on.
pub fn thisCore() u8 {
    var ebx: u32 = undefined;
    asm volatile ("cpuid"
        : [ebx] "={ebx}" (ebx),
        : [leaf] "{eax}" (@as(u32, 1)),
          [sub] "{ecx}" (@as(u32, 0)),
        : .{ .eax = true, .ecx = true, .edx = true });
    return cast(u8, ebx >> 24);
}
