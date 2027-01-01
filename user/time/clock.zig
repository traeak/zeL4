// SPDX-License-Identifier: BSD-2-Clause
//
// The time service as its parent sees it (M21 step 3): the PIT's ports and its
// interrupt are handed to it and taken back, and clients are made known to it.

const sel4 = @import("sel4");
const irq = @import("irq");
const proc = @import("proc");
const host = @import("host");
const acpi = @import("acpi");
pub const msgs = @import("time");
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;

pub const Driver = struct {
    image: []const u8,
    /// Its parent's.
    endpoint: caps.Endpoint,
    badge: Word,
    fault_badge: Word,
    /// Above its clients': it is to wake them in time, and never waits for one.
    priority: Word,
    /// Bytes beyond its image (proc.Config.room).
    room: usize,
    /// Ticks of the time stamp counter in a millisecond.
    ticks: u64,
    /// Where it is asked. It outlives the service.
    asked: caps.Endpoint,
};

/// The PIT, and the process that has it.
pub const Clock = struct {
    pin: acpi.Madt.Pin,
    process: proc.Process,
    asked: caps.Endpoint,
    /// Our cap of the ports.
    ports: Word,
    interrupt: irq.Interrupt,

    /// Channel 0 counts down once from here, and then stays as it is: 0 is the most
    /// there is, 55 ms. The kernel leaves it running over and over, and choosing
    /// another mode alone does not stop QEMU's.
    fn once(c: *const Clock, count: u16) !void {
        const ports: caps.X86_IOPort = .from(c.ports);
        try ports.out8(0x43, 0x30);
        try ports.out8(0x40, count & 0xff);
        try ports.out8(0x40, count >> 8);
    }

    /// Where its interrupt arrives, which is so for good. Mapping the table that says
    /// so takes slots each time, which stay.
    pub fn find(c: *Clock, h: *host.Machine) !void {
        c.pin = try h.isaPin(0);
    }

    /// Make the service. It does not run yet.
    pub fn start(c: *Clock, h: *host.Machine, d: Driver) !void {
        const o = &h.objects;
        c.asked = d.asked;
        c.ports = o.slots.alloc() orelse return error.OutOfSlots;
        errdefer o.slots.free(c.ports);
        try caps.X86_IOPortControl.from(t.seL4_CapIOPortControl).issue(0x40, 0x43, o.cnode, c.ports, 64);
        errdefer o.cnode.delete(c.ports, 64) catch {};

        var spawner = h.spawner();
        c.process = try .create(&spawner, .{ .image = d.image, .endpoint = d.endpoint, .badge = d.badge, .fault_badge = d.fault_badge, .priority = d.priority, .arg = d.ticks, .room = d.room });
        const p = &c.process;
        errdefer p.deinit() catch {};
        const n: caps.Notification = .from(try p.make(t.seL4_NotificationObject, 0));
        // The next interrupt comes long after there is a notification for it: the kernel
        // prints something if there is none.
        try c.once(0);
        c.interrupt = try h.irqs.ioapic(c.pin, n, msgs.interrupt_badge);
        errdefer h.irqs.release(c.interrupt) catch {};
        try p.tcb.bindNotification(n.any());
        try p.give(&spawner, d.asked.any(), msgs.slot_asked, t.seL4_CanRead, 0);
        try p.give(&spawner, .from(c.ports), msgs.slot_ports, t.seL4_AllRights, 0);
        try p.give(&spawner, c.interrupt.handler.any(), msgs.slot_handler, t.seL4_AllRights, 0);
        try p.give(&spawner, n.any(), msgs.slot_interrupt, t.seL4_CanRead, 0);
    }

    /// Have it run, and wait until it can be asked. `ear` is where its parent hears it:
    /// expect(badge, label) is to wait for that message.
    pub fn run(c: *Clock, ear: anytype, badge: Word) !void {
        try c.process.start();
        try ear.expect(badge, msgs.label_ready);
        const failures = caps.getMR(0);
        caps.reply(caps.message(0, 0, 0));
        if (failures != 0) return error.NoInterrupt;
    }

    /// The service as its parent may ask it, as client 0.
    pub fn time(c: *const Clock) msgs.Time {
        return .{ .ep = c.asked };
    }

    /// From now on that client has this notification signalled, with the badge. What
    /// the client asks with is the endpoint, with its number for a badge.
    pub fn meet(c: *Clock, h: *host.Machine, client: usize, n: caps.Notification, badge: Word) !void {
        var spawner = h.spawner();
        try c.process.give(&spawner, n.any(), msgs.slot_wake + client, t.seL4_CanWrite, badge);
    }

    /// That client is about to go: it is not to be woken any more, as the kernel
    /// complains of a signal to what is gone. Its number is another's then.
    pub fn forget(c: *Clock, client: usize) !void {
        try c.time().forget(client);
        try c.process.cnode.delete(msgs.slot_wake + client, c.process.cnode_bits);
    }

    /// The end of it. Nobody may ask it any more.
    pub fn stop(c: *Clock, h: *host.Machine) !void {
        try c.process.stop();
        // With the last cap of the handler the kernel masks the pin. Only then the PIT
        // comes to an end: its last edge may take its time, and nobody hears it.
        try c.process.cnode.delete(msgs.slot_handler, c.process.cnode_bits);
        try h.irqs.release(c.interrupt);
        try c.once(1);
        try c.process.deinit();
        try h.objects.free(c.ports);
    }
};
