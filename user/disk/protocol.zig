// SPDX-License-Identifier: BSD-2-Clause
//
// What a disk's driver, its client, and the parent of both agree on (M14).
//
// The client calls the driver's endpoint: the label is an Op, the words are a
// first sector, how many, and where in the data buffer. The answer's label is
// a Status, and its words the disk's size, and how many requests but for Op.size
// this driver has had: fewer than before, and it is another one. The data buffer is
// mapped into both, and is the driver's from the call to its answer.
//
// An Op may be done twice, with the same outcome: a client whose driver has
// gone asks the next one again (main.zig).

pub const sector = 512;

pub const Op = enum(u64) { read = 0x300, write = 0x301, flush = 0x302, size = 0x303, _ };
pub const Status = enum(u64) {
    ok = 0,
    /// Some of it is behind the last sector, or there is none of it.
    outside_disk,
    /// Not within the data buffer.
    outside_buffer,
    /// The disk could not.
    io_error,
    /// The disk can't do this at all, or there is no such Op.
    unsupported,
    /// This client may read only.
    not_allowed,
    _,
};

/// In a client's badge: it may read only.
pub const badge_reads_only: u64 = 1 << 16;

/// Where both find the data buffer.
pub const data = 0x2000_3000_0000;
pub const data_len = 4 * 4096;

// ---- the client's ----

/// The slot of the driver's endpoint, to call.
pub const slot_disk = 8;
/// Its messages to its parent. Words: the size, and the status of asking.
pub const label_size = 0x310;
/// Words: the status, and how many sectors are what the image has.
pub const label_read = 0x311;
/// After writing some. Words: the status of writing, that of reading, how many
/// are what it wrote, and how many of those beside them what the image has.
pub const label_written = 0x312;
/// Words: what each of its wrong requests was answered.
pub const label_refused = 0x313;
/// Words: the status of a flush.
pub const label_flushed = 0x314;
/// Words: the status of reading the sector that some disks can't read, and of
/// the one before it.
pub const label_unreadable = 0x315;

/// What it reads, and what of that it writes.
pub const read_first = 96;
pub const read_count = 24;
pub const write_first = 101;
pub const write_count = 9;
/// Added to a sector's number, for data that is not the image's.
pub const other = 1 << 40;

// ---- the driver's ----

/// The slots of its interrupt's notification, to wait on, and of the endpoint
/// it answers.
pub const slot_interrupt = 8;
pub const slot_service = 9;
/// The badge of its interrupt, and that by which user/init asks it whether it is well.
/// Both come where clients call too, whose badges are small.
pub const badge_interrupt: u64 = 1 << 32;
pub const badge_asked: u64 = 1 << 33;
/// Its argument: its parent is user/init. It prints nothing itself, says when it is
/// ready, and has the notification bound to its thread.
pub const arg_service = 1;
/// Where its registers are, by kind of region, whole pages of each; and the
/// memory for its queue.
pub const common = 0x2000_0000_0000;
pub const notify = 0x2000_0100_0000;
pub const own = 0x2000_0200_0000;
pub const memory = 0x2000_1000_0000;
/// No words. The answer has those of Start.
pub const label_start = 0x320;
/// Its queue has this many entries.
pub const queue_size = 16;

pub const Start = struct {
    /// Where the device finds the queue's memory and the data buffer.
    memory: u64,
    data: u64,
    /// The lengths of the regions, and the step from bell to bell.
    notify_len: u64,
    notify_step: u64,
    own_len: u64,
    /// The request at which it goes wrong, counted from 1, or 0: it has the
    /// device write to the address after this, which it was not given, asks for
    /// what the client wants, and crashes.
    crash_at: u64,
    target: u64,
};
