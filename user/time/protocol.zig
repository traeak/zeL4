// SPDX-License-Identifier: BSD-2-Clause
//
// What the time service, its clients, and the parent of both agree on (M21 step 3).
//
// A client asks, and is answered at once. When its time comes its notification is
// signalled: the one it waits on for other things too, or one bound to its thread,
// so that it can wait for whichever comes first. Take that as a hint, and ask what
// time it is: one may be under way when an alarm is set anew or given up. If the service
// fails and there is another, all clients are signalled, and the alarms are lost: who is
// woken too early sets his again.
//
// A client is known by its badge. Each has one alarm.

const sel4 = @import("sel4");
const caps = sel4.caps;
const Word = caps.Word;
pub const most_clients = @import("alarms.zig").most;

// ---- the service's slots ----

/// The endpoint it is asked at, the PIT's ports, its interrupt, and the notification
/// of that, which is bound to its thread.
pub const slot_asked = 8;
pub const slot_ports = 9;
pub const slot_handler = 10;
pub const slot_interrupt = 11;
/// The notification of client 0, and then the others'.
pub const slot_wake = 16;
/// The badge of its interrupt. No client has it.
pub const interrupt_badge: Word = 1 << 32;

// ---- what it is asked ----

/// To its parent: it works, or so many things went wrong. The answer: what the time stamp
/// counter was when the time began, which is not with this service if there was another.
pub const label_ready = 0x600;
/// No words. The answer: microseconds since the time began, and ticks of the time stamp
/// counter in a millisecond.
pub const label_now = 0x601;
/// To be woken after so many microseconds, or at that time. An alarm that was set
/// is not any more.
pub const label_in = 0x602;
pub const label_at = 0x603;
/// Not to be woken. The answer: whether it would have been.
pub const label_cancel = 0x604;
/// The answer: how many interrupts came so far, and how many clients wait.
pub const label_count = 0x605;
/// The labels of answers.
pub const label_done = 0;
pub const label_refused = 1;

pub const Error = error{Refused};

/// The service, as a client sees it. The cap has to allow calls.
pub const Time = struct {
    ep: caps.Endpoint,

    fn ask(c: Time, label: Word, words: []const Word) Error!void {
        for (words, 0..) |w, i| caps.setMR(i, w);
        const m = c.ep.call(caps.message(label, words.len, 0));
        if (m.get_label() != label_done) return error.Refused;
    }

    /// Microseconds since the first service started.
    pub fn now(c: Time) Error!u64 {
        try c.ask(label_now, &.{});
        return caps.getMR(0);
    }

    /// Ticks of the time stamp counter in a millisecond.
    pub fn ticks(c: Time) Error!u64 {
        try c.ask(label_now, &.{});
        return caps.getMR(1);
    }

    pub fn wakeIn(c: Time, us: u64) Error!void {
        try c.ask(label_in, &.{us});
    }

    pub fn wakeAt(c: Time, us: u64) Error!void {
        try c.ask(label_at, &.{us});
    }

    pub fn cancel(c: Time) Error!bool {
        try c.ask(label_cancel, &.{});
        return caps.getMR(0) != 0;
    }

    pub fn count(c: Time) Error!struct { interrupts: u64, waiting: u64 } {
        try c.ask(label_count, &.{});
        return .{ .interrupts = caps.getMR(0), .waiting = caps.getMR(1) };
    }
};
