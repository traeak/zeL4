// SPDX-License-Identifier: BSD-2-Clause
//
// What the file service and its clients agree on (M22 step 2). There is nothing in it to
// write by.
//
// A client calls: the label is an Op, and the first words are as it says. The answer's
// label is a Status, and its first word the service's generation: how many there were
// before this one. What was read comes in a buffer that the client shares with the
// service, each client with its own; it is right from the answer to the next call.
//
// A call may come twice (user/init), and has the same outcome then: the client says where
// an open file goes, and from where on it reads. What is open is gone with the service
// that had it, so to read one has to name the generation in which it was opened.

const std = @import("std");

pub const Op = enum(u64) {
    /// Words: where to, 0 to most_open - 1; the path's length; the path, eight bytes in a
    /// word. What was open there is closed. The answer: whether it is a folder, and the
    /// size. "" is the folder at the root.
    open = 0x340,
    /// Words: which, its generation, the first byte, how many. The answer: how many there are in
    /// the buffer: fewer at the file's end, and none behind it.
    read,
    /// The next one in a folder. Words: which, its generation, where: 0 at first, then as
    /// answered. The answer: where the next one is, whether this is a folder, its size,
    /// the length of its name, which is in the buffer: 0 if there is no more.
    list,
    /// Words: which. It need not be open.
    close,
    /// No words. The answer: see About.
    about,
    _,
};

pub const Status = enum(u64) {
    ok = 0,
    not_found,
    /// The path goes on behind a file, or it was to be listed.
    not_a_folder,
    is_a_folder,
    /// Nothing is, there, or it was another service that had it.
    not_open,
    /// Such a call there is not.
    refused,
    /// The disk could not.
    read_failed,
    /// There is no such disk any more.
    no_disk,
    /// No file system on it that this service can read.
    no_volume,
    /// What the disk says can't be so.
    damaged,
    /// Or rt.process.gone_label: there is no such service any more.
    _,
};

pub const About = struct {
    /// FAT16 or FAT32.
    bits: u64,
    partition: u64,
    clusters: u64,
    /// It was taken out of use in order.
    clean: u64,
    /// Calls of Op.read that this service has answered, and how many clients have had more than a few.
    reads: u64,
    readers: u64,
};
/// So many are more than a few.
pub const few = 10;

pub const most_open = 8;
pub const most_clients = 8;
/// In bytes.
pub const most_path = 800;
pub const buffer_len = 4 * 4096;

/// A client's badge: its number, and behind that which run of a program it is. What the
/// one with that number had before is closed.
pub fn badgeOf(number: u64, run: u64) u64 {
    std.debug.assert(number < most_clients);
    return run % (1 << 16) << 8 | number;
}

/// Where a client finds its buffer, and where the service does those of all.
pub const buffer = 0x2000_5000_0000;
pub const buffers = 0x2000_4000_0000;

// ---- the service's ----

pub const slot_clients = 8;
pub const slot_disk = 9;
/// By which user/init asks it whether it is well: bound to its thread, and here.
pub const slot_asked = 10;
