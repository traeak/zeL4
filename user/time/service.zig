// SPDX-License-Identifier: BSD-2-Clause
//
// The time service (M21 step 3), a process: what time it is since it started, and
// waking whoever asked when it is time. It has the PIT's ports and interrupt, and
// the notifications of its clients, to signal them.
//
// What time it is the time stamp counter says. The PIT only wakes this process: it
// is loaded for the first alarm, for 55 ms at most, and not at all while nobody waits.
// An interrupt is a hint, and may come when nobody waits for one. But an edge that
// comes while the kernel has the pin masked, from an interrupt to its
// acknowledgement, is lost: so each is acknowledged before the PIT is loaded.

const sel4 = @import("sel4");
const rt = @import("rt");
const msgs = @import("protocol.zig");
const alarms = @import("alarms.zig");
const caps = sel4.caps;
const Word = caps.Word;

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
    if (msgs.slot_asked < rt.process.first_free) @compileError("the slot is taken");
}

const parent: caps.Endpoint = .from(rt.process.slot_parent);
const asked: caps.Endpoint = .from(msgs.slot_asked);
const ports: caps.X86_IOPort = .from(msgs.slot_ports);
const handler: caps.IRQHandler = .from(msgs.slot_handler);
const interrupt: caps.Notification = .from(msgs.slot_interrupt);

var list: alarms.Alarms = .{};
var rate: alarms.Rate = undefined;
var started: u64 = undefined;
var interrupts: u64 = 0;

fn rdtsc() u64 {
    var hi: u32 = undefined;
    const lo = asm volatile ("rdtsc"
        : [lo] "={eax}" (-> u32),
          [hi] "={edx}" (hi),
    );
    return @as(u64, hi) << 32 | lo;
}

/// In ticks since it started.
fn now() u64 {
    return rdtsc() - started;
}

/// Channel 0 once, after so many microseconds (mode 0), both bytes of the count.
fn load(us: u64) !void {
    const n = alarms.count(us);
    try ports.out8(0x43, 0x30);
    try ports.out8(0x40, n & 0xff);
    try ports.out8(0x40, n >> 8);
}

/// Wake whose time has come, and see to it that the next one is.
fn wake() !void {
    while (list.due(now())) |client| caps.Notification.from(msgs.slot_wake + client).signal();
    _, const at = list.first() orelse return;
    try load(rate.micros(at -| now()));
}

const Answer = struct { Word, usize };
const refused: Answer = .{ msgs.label_refused, 0 };

fn answer(client: Word, info: caps.MessageInfo) Answer {
    if (msgs.most_clients <= client) return refused;
    const word = caps.getMR(0);
    const words: usize = switch (info.get_label()) {
        msgs.label_in, msgs.label_at, msgs.label_forget => 1,
        else => 0,
    };
    if (info.get_length() != words) return refused;
    switch (info.get_label()) {
        msgs.label_now => {
            caps.setMR(0, rate.micros(now()));
            caps.setMR(1, rate.ticks);
            return .{ msgs.label_done, 2 };
        },
        msgs.label_in => list.set(client, now() +| rate.ticksIn(word)),
        msgs.label_at => list.set(client, rate.ticksIn(word)),
        msgs.label_cancel => {
            caps.setMR(0, @intFromBool(list.cancel(client)));
            return .{ msgs.label_done, 1 };
        },
        msgs.label_count => {
            caps.setMR(0, interrupts);
            caps.setMR(1, list.waiting());
            return .{ msgs.label_done, 2 };
        },
        msgs.label_forget => {
            if (client != 0 or msgs.most_clients <= word) return refused;
            _ = list.cancel(word);
        },
        else => return refused,
    }
    return .{ msgs.label_done, 0 };
}

/// One interrupt, to know that they come.
fn works() !bool {
    // One may be there from before.
    _ = interrupt.poll();
    try handler.ack();
    try load(1000);
    const end = now() + 1000 * rate.ticks;
    while (now() < end) if (interrupt.poll() != 0) {
        try handler.ack();
        return true;
    };
    return false;
}

fn run() !void {
    const good = try works();
    rt.print("an interrupt of the PIT: {s}\n", .{if (good) "comes" else "FAIL: none comes"});
    caps.setMR(0, @intFromBool(!good));
    _ = parent.call(caps.message(msgs.label_ready, 1, 0));
    var m = asked.recv();
    while (true) {
        // A signal changes the badge only: the rest is from the message before.
        if (m.badge == msgs.interrupt_badge) {
            interrupts += 1;
            try handler.ack();
            try wake();
            m = asked.recv();
            continue;
        }
        const label, const words = answer(m.badge, m.info);
        // What it is told is in the message registers, and waking uses them.
        caps.reply(caps.message(label, words, 0));
        try wake();
        m = asked.recv();
    }
}

/// The argument: ticks of the time stamp counter in a millisecond.
pub fn main(arg: Word) void {
    started = rdtsc();
    rate = .{ .ticks = arg };
    rt.sayTo(rt.process.slot_parent);
    run() catch |e| rt.print("FAIL: error.{s}\n", .{@errorName(e)});
}
