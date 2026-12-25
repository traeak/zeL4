// SPDX-License-Identifier: BSD-2-Clause
//
// What a display's driver, its client, and the parent of both agree on (M15).
//
// The client has a buffer with a pixel for each of the screen's, line by line, and
// draws there. It calls the driver's endpoint to have a rectangle of it shown: the
// label is an Op, the words are the rectangle. The answer's label is a Status, and
// its words are the size of the screen. The driver does not map the buffer, it only
// tells the device where it is.
//
// An Op may be done twice, with the same outcome: a client whose driver has gone
// asks the next one again (main.zig). That one has an empty screen, and says so.
//
// A client may have two buffers (M15 step 3), and draw in one while the other is
// shown. Op.frame has all of one shown from then on; its first word is which. Op.show
// is for a part of the one that is shown, or of the first.

pub const Op = enum(u64) { size = 0x400, show = 0x401, frame = 0x402, _ };
pub const Status = enum(u64) {
    ok = 0,
    /// Some of it is not on the screen, or there is none of it, or no such buffer.
    outside,
    /// This driver has shown nothing yet. The first thing has to be all of the
    /// screen, so that nothing is seen that the client did not ask for.
    empty,
    /// The device could not.
    failed,
    /// There is no such Op.
    unsupported,
    _,
};

/// Its size in bytes, for a screen of this size.
pub fn bytes(width: u64, height: u64) u64 {
    return width * height * 4;
}

/// The same in whole pages: from one buffer to the next.
pub fn frameBytes(width: u64, height: u64) u64 {
    return (bytes(width, height) + 4095) & ~@as(u64, 4095);
}

// ---- the client's ----

/// Where it finds its buffer.
pub const data = 0x2000_3000_0000;
/// The slot of the driver's endpoint, to call.
pub const slot_display = 8;
/// Its messages to its parent. Words: the status of asking, the size, and the
/// status of showing a part first.
pub const label_size = 0x410;
/// Words: the status, and how often it had to start over.
pub const label_shown = 0x411;
/// Words: what each of its other requests was answered.
pub const label_others = 0x412;
/// The terminal's. Words: how many frames, how many of them failed, and the status of
/// asking for two there aren't.
pub const label_text = 0x413;

// ---- the driver's ----

/// The slots of its interrupt's notification, to wait on, and of the endpoint it
/// answers.
pub const slot_interrupt = 8;
pub const slot_service = 9;
/// Where its registers are, whole pages, and the memory for its queue.
pub const common = 0x2000_0000_0000;
pub const notify = 0x2000_0100_0000;
pub const memory = 0x2000_1000_0000;
/// No words. The answer has those of Start.
pub const label_start = 0x420;
/// Its queue has this many entries.
pub const queue_size = 16;

pub const Start = struct {
    /// Where the device finds the queue's memory and the client's buffers, and how
    /// long they are together.
    memory: u64,
    data: u64,
    data_len: u64,
    notify_len: u64,
    notify_step: u64,
    /// The request at which it crashes, counted from 1, or 0. The device has been
    /// told to copy by then, and nobody waits for it.
    crash_at: u64,
};
