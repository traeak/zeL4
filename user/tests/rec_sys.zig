// SPDX-License-Identifier: BSD-2-Clause
//
// libsel4's stub primitives for user/tests' own instance of the generated
// stubs: the real ones, with the reply to each call recorded (its tag and
// the four message registers it returned in), so a test can print the whole
// reply a stub received, not just its error code.

const sel4_types = @import("sel4_types");
const real = @import("sel4_sys_real");
const Word = sel4_types.seL4_Word;
const MessageInfo = sel4_types.seL4_MessageInfo_t;

pub const seL4_SetMR = real.seL4_SetMR;
pub const seL4_GetMR = real.seL4_GetMR;
pub const seL4_SetCap = real.seL4_SetCap;

pub var last_info: MessageInfo = .{ .words = .{0} };
pub var last_mrs: [4]Word = @splat(0);

pub fn seL4_CallWithMRs(dest: sel4_types.seL4_CPtr, info: MessageInfo, mr0: ?*Word, mr1: ?*Word, mr2: ?*Word, mr3: ?*Word) MessageInfo {
    const r = real.seL4_CallWithMRs(dest, info, mr0, mr1, mr2, mr3);
    last_info = r;
    last_mrs = .{ mr0.?.*, mr1.?.*, mr2.?.*, mr3.?.* };
    return r;
}
