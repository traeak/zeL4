// SPDX-License-Identifier: BSD-2-Clause
//
// It takes the place of a service that user/init has given up (M21 step 4), so that
// nobody waits for that: each call is answered by rt.process.gone_label, or the client
// that the service would send to is sent that once.

const sel4 = @import("sel4");
const rt = @import("rt");
const slots = @import("slots.zig");
const caps = sel4.caps;
const Word = caps.Word;

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
}

const door: caps.Endpoint = .from(slots.door);

/// The argument: whether it is to tell, and not to answer.
pub fn main(tells: Word) void {
    const gone = caps.message(rt.process.gone_label, 0, 0);
    if (tells != 0) {
        door.send(gone);
        // It ends with init.
        _ = caps.TCB.from(rt.process.slot_tcb).@"suspend"() catch {};
    }
    _ = door.recv();
    while (true) _ = door.replyRecv(gone);
}
