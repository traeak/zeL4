// SPDX-License-Identifier: BSD-2-Clause
//
// How a program breaks a service whose thread it was given, for the tests of what
// becomes of it (M21 step 4).

const std = @import("std");
const sel4 = @import("sel4");
const caps = sel4.caps;
const t = sel4.types;

/// It goes on where nothing is, whatever it was doing.
pub fn crash(slot: caps.Word) !void {
    var regs = std.mem.zeroes(t.seL4_UserContext);
    // The first register only, which says where.
    try caps.TCB.from(slot).writeRegisters(1, 0, 1, &regs);
}

/// It does nothing any more.
pub fn hang(slot: caps.Word) !void {
    try caps.TCB.from(slot).@"suspend"();
}
