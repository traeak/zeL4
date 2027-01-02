// SPDX-License-Identifier: BSD-2-Clause
//
// Where user/init puts what its processes get, besides the keys (M21 steps 3 and 4), and
// what they say to it.

/// The time service, and for those who wait for nothing else the notification it signals.
pub const time = 9;
pub const woken = 10;
/// The time service again, as a client that it has no room for.
pub const beyond = 11;
/// The badges of what wakes those whose threads are bound to it: the time, and
/// init, which asks a service whether it is well. No driver, and no client, has them.
pub const badge_woken: u64 = 1 << 32;
pub const badge_asked: u64 = 1 << 33;

/// Where a service that stands for others hears its clients (trial.zig), and these ask
/// it. And where the one that takes the place of a service that was given up hears or
/// tells that one's clients (gone.zig).
pub const door = 12;
pub const trials = 16;

/// The disks, and where a second one's data buffer is mapped. The first one's is where
/// user/disk/protocol.zig says.
pub const disks = 20;
pub const second_data = 0x2000_3100_0000;
/// What sectors.zig does to a disk's driver.
pub const how_crash = 1;
pub const how_hang = 2;

/// The file service, which readers.zig asks, and the disk it reads, without leave to
/// write there.
pub const files = 24;
pub const files_disk = 25;
/// Which of its parts it is to do.
pub const readers_alone = 0;
pub const readers_at_once = 1;
pub const readers_later = 2;

/// Threads of services, for programs that break them: so many slots for each door.
pub const threads = 32;
pub const thread_step = 8;
/// The first is that of a service there is one of, and the keyboards' drivers' come
/// behind that.
pub const thread_only = 0;
pub const thread_keyboards = 1;

/// From watch.zig, no words. The answer: for how many microseconds to sleep now, or 0:
/// until it is signalled.
pub const label_tick = 0x620;
