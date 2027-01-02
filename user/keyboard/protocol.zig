// SPDX-License-Identifier: BSD-2-Clause
//
// What a USB controller's driver, the client that gets its keys, and the
// parent of both agree on (M20 step 4). There is a driver for each controller.
//
// A driver sends the client a message for each key that changes, and waits
// until the client takes it: no key is lost or told twice, and a slow client
// stops the keyboards, not their driver's memory. It asks for no answer. The
// first message of each driver says that none of its keys are down: a client
// whose driver was stopped while a key was held lets go of it then.

const xhci = @import("xhci");
const Change = xhci.keys.Change;

/// Controllers, and so drivers.
pub const most_drivers = 4;
pub const most_keyboards = xhci.most_keyboards;

// ---- a driver's ----

/// The slots of its interrupt's notification, to wait on, and of the client's
/// endpoint, to send to.
pub const slot_interrupt = 8;
pub const slot_client = 9;
/// The time service (user/time), if its argument says that it has it.
pub const slot_time = 10;
/// What signals its notification: its controller, the time, and its parent, which
/// wants to know whether it is well (rt.process.alive_label).
pub const badge_interrupt = 1;
pub const badge_time = 2;
pub const badge_asked = 4;
/// Bits of its argument: its parent prints what it says; it has the time.
pub const arg_say = 1;
pub const arg_time = 2;
/// Where its controller's registers are, those pages that it needs, and its memory.
pub const registers = 0x2000_0000_0000;
pub const memory = 0x2000_1000_0000;

/// To its parent, no words. The answer has those of Start.
pub const label_start = 0x500;
pub const Start = struct {
    /// Where the controller finds the memory, and how long that is.
    address: u64,
    memory_len: u64,
    registers_len: u64,
    /// Ticks of the time stamp counter in a millisecond.
    ticks: u64,
    /// Whether it waits after each page of output, and lines on this one.
    paged: u64,
    lines: u64,
    /// It is not the first one, and says only what goes wrong.
    quiet: u64,
    /// As a bug would, have the keyboard's descriptor written to this address,
    /// which it was not given; or 0.
    target: u64,
};
/// Its keyboards are listened to, or it has failed. Words: those of Ready, and
/// of a Keyboard for each that is set up.
pub const label_ready = 0x501;
pub const Ready = struct {
    lines: u64 = 0,
    failures: u64 = 0,
    started: u64 = 0,
    /// Ports with a device, and keyboards among those.
    devices: u64 = 0,
    keyboards: u64 = 0,
    set_up: u64 = 0,
    /// It listens to them. If not, it does nothing any more.
    works: u64 = 0,
};
pub const Keyboard = struct {
    port: u64,
    speed: u64,
    vendor: u64,
    product: u64,
    /// Of endpoint 0.
    first_packet: u64,
    configuration: u64,
    interface: u64,
    endpoint: u64,
    packet: u64,
    interval: u64,
};
/// Something other than a key came. Words: a Trouble, and for the last one what
/// the controller said.
pub const label_trouble = 0x502;
pub const Trouble = enum(u64) {
    /// A report with fewer bytes than it has to have.
    short,
    /// A keyboard's endpoint had stopped, and was started again.
    restarted,
    /// More keys down than a keyboard can tell.
    too_many,
    /// A keyboard was pulled out, and one failed.
    gone,
    failed,
    /// The driver can't go on.
    broken,
    _,
};

// ---- the client's ----

/// The slot of the endpoint its keys come to. A driver's badge is its number
/// and 1.
pub const slot_keys = 8;
/// From a driver. One word, a key's. And none: no key of its is down.
pub const label_key = 0x510;
pub const label_begin = 0x511;
/// To the parent: a key is held, of the driver with this number. There is no
/// answer, but another driver in its place, which begins.
pub const label_held = 0x512;
/// It is through. Words: those of Done, and how many keys went down on each
/// keyboard of each driver.
pub const label_done = 0x513;

pub const Line = enum(u64) { nothing, wrong, right, _ };
pub const Done = struct {
    /// Of the line that was to be typed.
    line: u64 = 0,
    /// How often the key that was held was told again, when first, and how long
    /// the next ten took.
    repeated: u64 = 0,
    delay_ms: u64 = 0,
    ten_ms: u64 = 0,
    /// Keys that were down when another driver came.
    released: u64 = 0,
    /// Lines after that, and characters in them.
    lines: u64 = 0,
    characters: u64 = 0,
    /// Messages that were none, and keys that went down twice, or up without
    /// having been down.
    bad: u64 = 0,
    odd: u64 = 0,
};

/// What is to be typed; tools/qemu-check has it too.
pub const wanted = "Hello, zeL4: 6*7=42!";

pub const Key = struct {
    /// Of its driver's keyboards.
    keyboard: u8,
    change: Change,

    pub fn word(k: Key) u64 {
        const c = k.change;
        return c.key | @as(u64, @backingInt(c.what)) << 8 | @as(u64, @as(u8, @bitCast(c.modifiers))) << 16 | @as(u64, @intFromBool(c.caps)) << 24 | @as(u64, k.keyboard) << 32;
    }

    /// Null: it is no key's. A driver can be wrong about anything.
    pub fn parse(w: u64) ?Key {
        if (w >> 40 != 0 or w >> 25 & 0x7f != 0) return null;
        const keyboard: u8 = @truncate(w >> 32);
        if (most_keyboards <= keyboard) return null;
        return .{ .keyboard = keyboard, .change = .{
            .key = @truncate(w),
            .what = switch (@as(u8, @truncate(w >> 8))) {
                0 => .down,
                1 => .up,
                2 => .again,
                else => return null,
            },
            .modifiers = @bitCast(@as(u8, @truncate(w >> 16))),
            .caps = w >> 24 & 1 != 0,
        } };
    }
};
