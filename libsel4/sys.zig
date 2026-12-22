// SPDX-License-Identifier: BSD-2-Clause
//
// libsel4's IPC buffer access and system calls for x86_64, following
// libsel4's include/sel4/functions.h, include/sel4/syscalls.h,
// include/sel4/faults.h, arch_include/x86/sel4/arch/syscalls.h,
// sel4_arch_include/x86_64/sel4/sel4_arch/{syscalls,syscalls_syscall,faults,mapping}.h:
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Configuration: non-MCS, CONFIG_SYSCALL (the `syscall` instruction),
// CONFIG_PRINTING and CONFIG_DEBUG_BUILD on; one core or several (M8's SMP
// configuration, CONFIG_ENABLE_SMP_SUPPORT); no benchmarks, VT-x,
// CONFIG_KERNEL_X86_DANGEROUS_MSR, CONFIG_DANGEROUS_CODE_INJECTION,
// CONFIG_SET_TLS_BASE_SELF or CONFIG_KERNEL_INVOCATION_REPORT_ERROR_IPC.
// C names and semantics; C pointers that may be NULL are optional pointers.
//
// The system call convention (syscalls_syscall.h): rdx holds the syscall
// number, rdi the destination cap (in) and badge (out), rsi the message
// info, r10, r8, r9 and r15 message registers 0 to 3. The kernel returns
// with sysret, so rcx and r11 are lost, and the stack pointer is saved in
// rbx across the call.

const cast = @import("sel4_cast").cast;
const types = @import("sel4_types");
const api = @import("api");

const seL4_Word = types.seL4_Word;
const seL4_CPtr = types.seL4_CPtr;
const seL4_Uint32 = types.seL4_Uint32;
const seL4_MessageInfo_t = types.seL4_MessageInfo_t;
const seL4_IPCBuffer = types.seL4_IPCBuffer;
const seL4_Fault_t = types.seL4_Fault_t;

// ---- functions.h ---------------------------------------------------------

/// This thread's IPC buffer (CONFIG_LIB_SEL4_USE_THREAD_LOCALS).
pub threadlocal var __sel4_ipc_buffer: *seL4_IPCBuffer = undefined;

pub fn seL4_SetIPCBuffer(ipc_buffer: *seL4_IPCBuffer) void {
    __sel4_ipc_buffer = ipc_buffer;
}

pub fn seL4_GetIPCBuffer() *seL4_IPCBuffer {
    return __sel4_ipc_buffer;
}

pub fn seL4_GetMR(i: c_int) seL4_Word {
    return seL4_GetIPCBuffer().msg[cast(usize, i)];
}

pub fn seL4_SetMR(i: c_int, mr: seL4_Word) void {
    seL4_GetIPCBuffer().msg[cast(usize, i)] = mr;
}

pub fn seL4_GetUserData() seL4_Word {
    return seL4_GetIPCBuffer().userData;
}

pub fn seL4_SetUserData(data: seL4_Word) void {
    seL4_GetIPCBuffer().userData = data;
}

pub fn seL4_GetBadge(i: c_int) seL4_Word {
    return seL4_GetIPCBuffer().caps_or_badges[cast(usize, i)];
}

pub fn seL4_GetCap(i: c_int) seL4_CPtr {
    return seL4_GetIPCBuffer().caps_or_badges[cast(usize, i)];
}

pub fn seL4_SetCap(i: c_int, cptr: seL4_CPtr) void {
    seL4_GetIPCBuffer().caps_or_badges[cast(usize, i)] = cptr;
}

pub fn seL4_GetCapReceivePath(receiveCNode: ?*seL4_CPtr, receiveIndex: ?*seL4_CPtr, receiveDepth: ?*seL4_Word) void {
    const ipcbuffer = seL4_GetIPCBuffer();
    if (receiveCNode) |p| p.* = ipcbuffer.receiveCNode;
    if (receiveIndex) |p| p.* = ipcbuffer.receiveIndex;
    if (receiveDepth) |p| p.* = ipcbuffer.receiveDepth;
}

pub fn seL4_SetCapReceivePath(receiveCNode: seL4_CPtr, receiveIndex: seL4_CPtr, receiveDepth: seL4_Word) void {
    const ipcbuffer = seL4_GetIPCBuffer();
    ipcbuffer.receiveCNode = receiveCNode;
    ipcbuffer.receiveIndex = receiveIndex;
    ipcbuffer.receiveDepth = receiveDepth;
}

// ---- syscalls_syscall.h --------------------------------------------------

/// A syscall number as the word C passes (the negative enum sign-extends).
inline fn sysno(s: api.syscall_t) seL4_Word {
    return @bitCast(@as(i64, @backingInt(s)));
}

pub inline fn x64_sys_send(sys: seL4_Word, dest: seL4_Word, info: seL4_Word, msg0: seL4_Word, msg1: seL4_Word, msg2: seL4_Word, msg3: seL4_Word) void {
    asm volatile (
        \\movq %%rsp, %%rbx
        \\syscall
        \\movq %%rbx, %%rsp
        :
        : [sys] "{rdx}" (sys),
          [dest] "{rdi}" (dest),
          [info] "{rsi}" (info),
          [mr0] "{r10}" (msg0),
          [mr1] "{r8}" (msg1),
          [mr2] "{r9}" (msg2),
          [mr3] "{r15}" (msg3),
        : .{ .rbx = true, .rcx = true, .r11 = true });
}

pub inline fn x64_sys_reply(sys: seL4_Word, info: seL4_Word, msg0: seL4_Word, msg1: seL4_Word, msg2: seL4_Word, msg3: seL4_Word) void {
    asm volatile (
        \\movq %%rsp, %%rbx
        \\syscall
        \\movq %%rbx, %%rsp
        :
        : [sys] "{rdx}" (sys),
          [info] "{rsi}" (info),
          [mr0] "{r10}" (msg0),
          [mr1] "{r8}" (msg1),
          [mr2] "{r9}" (msg2),
          [mr3] "{r15}" (msg3),
        : .{ .rbx = true, .rcx = true, .r11 = true });
}

pub inline fn x64_sys_send_null(sys: seL4_Word, dest: seL4_Word, info: seL4_Word) void {
    asm volatile (
        \\movq %%rsp, %%rbx
        \\syscall
        \\movq %%rbx, %%rsp
        :
        : [sys] "{rdx}" (sys),
          [dest] "{rdi}" (dest),
          [info] "{rsi}" (info),
        : .{ .rcx = true, .rbx = true, .r11 = true });
}

/// The reply argument is unused without MCS.
pub inline fn x64_sys_recv(sys: seL4_Word, src: seL4_Word, out_badge: *seL4_Word, out_info: *seL4_Word, out_mr0: *seL4_Word, out_mr1: *seL4_Word, out_mr2: *seL4_Word, out_mr3: *seL4_Word, reply: seL4_Word) void {
    _ = reply;
    var badge: seL4_Word = undefined;
    var info: seL4_Word = undefined;
    var mr0: seL4_Word = undefined;
    var mr1: seL4_Word = undefined;
    var mr2: seL4_Word = undefined;
    var mr3: seL4_Word = undefined;
    asm volatile (
        \\movq %%rsp, %%rbx
        \\syscall
        \\movq %%rbx, %%rsp
        : [badge] "={rdi}" (badge),
          [info] "={rsi}" (info),
          [mr0] "={r10}" (mr0),
          [mr1] "={r8}" (mr1),
          [mr2] "={r9}" (mr2),
          [mr3] "={r15}" (mr3),
        : [sys] "{rdx}" (sys),
          [src] "{rdi}" (src),
        : .{ .rcx = true, .rbx = true, .r11 = true, .memory = true });
    out_badge.* = badge;
    out_info.* = info;
    out_mr0.* = mr0;
    out_mr1.* = mr1;
    out_mr2.* = mr2;
    out_mr3.* = mr3;
}

/// The reply argument is unused without MCS.
pub inline fn x64_sys_send_recv(sys: seL4_Word, dest: seL4_Word, out_dest: *seL4_Word, info: seL4_Word, out_info: *seL4_Word, in_out_mr0: *seL4_Word, in_out_mr1: *seL4_Word, in_out_mr2: *seL4_Word, in_out_mr3: *seL4_Word, reply: seL4_Word) void {
    _ = reply;
    var info_out: seL4_Word = undefined;
    var dest_out: seL4_Word = undefined;
    var mr0: seL4_Word = undefined;
    var mr1: seL4_Word = undefined;
    var mr2: seL4_Word = undefined;
    var mr3: seL4_Word = undefined;
    asm volatile (
        \\movq %%rsp, %%rbx
        \\syscall
        \\movq %%rbx, %%rsp
        : [info_out] "={rsi}" (info_out),
          [mr0_out] "={r10}" (mr0),
          [mr1_out] "={r8}" (mr1),
          [mr2_out] "={r9}" (mr2),
          [mr3_out] "={r15}" (mr3),
          [dest_out] "={rdi}" (dest_out),
        : [sys] "{rdx}" (sys),
          [dest] "{rdi}" (dest),
          [info] "{rsi}" (info),
          [mr0] "{r10}" (in_out_mr0.*),
          [mr1] "{r8}" (in_out_mr1.*),
          [mr2] "{r9}" (in_out_mr2.*),
          [mr3] "{r15}" (in_out_mr3.*),
        : .{ .rcx = true, .rbx = true, .r11 = true, .memory = true });
    out_info.* = info_out;
    out_dest.* = dest_out;
    in_out_mr0.* = mr0;
    in_out_mr1.* = mr1;
    in_out_mr2.* = mr2;
    in_out_mr3.* = mr3;
}

pub inline fn x64_sys_null(sys: seL4_Word) void {
    asm volatile (
        \\movq %%rsp, %%rbx
        \\syscall
        \\movq %%rbx, %%rsp
        :
        : [sys] "{rdx}" (sys),
        : .{ .rbx = true, .rcx = true, .rsi = true, .rdi = true, .r11 = true });
}

inline fn memoryBarrier() void {
    asm volatile ("" ::: .{ .memory = true });
}

// ---- sel4_arch/syscalls.h ------------------------------------------------

pub fn seL4_Send(dest: seL4_CPtr, msgInfo: seL4_MessageInfo_t) void {
    x64_sys_send(sysno(.SysSend), dest, msgInfo.words[0], seL4_GetMR(0), seL4_GetMR(1), seL4_GetMR(2), seL4_GetMR(3));
}

pub fn seL4_SendWithMRs(dest: seL4_CPtr, msgInfo: seL4_MessageInfo_t, mr0: ?*seL4_Word, mr1: ?*seL4_Word, mr2: ?*seL4_Word, mr3: ?*seL4_Word) void {
    x64_sys_send(sysno(.SysSend), dest, msgInfo.words[0], orZero(mr0), orZero(mr1), orZero(mr2), orZero(mr3));
}

pub fn seL4_NBSend(dest: seL4_CPtr, msgInfo: seL4_MessageInfo_t) void {
    x64_sys_send(sysno(.SysNBSend), dest, msgInfo.words[0], seL4_GetMR(0), seL4_GetMR(1), seL4_GetMR(2), seL4_GetMR(3));
}

pub fn seL4_NBSendWithMRs(dest: seL4_CPtr, msgInfo: seL4_MessageInfo_t, mr0: ?*seL4_Word, mr1: ?*seL4_Word, mr2: ?*seL4_Word, mr3: ?*seL4_Word) void {
    x64_sys_send(sysno(.SysNBSend), dest, msgInfo.words[0], orZero(mr0), orZero(mr1), orZero(mr2), orZero(mr3));
}

pub fn seL4_Reply(msgInfo: seL4_MessageInfo_t) void {
    x64_sys_reply(sysno(.SysReply), msgInfo.words[0], seL4_GetMR(0), seL4_GetMR(1), seL4_GetMR(2), seL4_GetMR(3));
}

pub fn seL4_ReplyWithMRs(msgInfo: seL4_MessageInfo_t, mr0: ?*seL4_Word, mr1: ?*seL4_Word, mr2: ?*seL4_Word, mr3: ?*seL4_Word) void {
    x64_sys_reply(sysno(.SysReply), msgInfo.words[0], orZero(mr0), orZero(mr1), orZero(mr2), orZero(mr3));
}

pub fn seL4_Signal(dest: seL4_CPtr) void {
    x64_sys_send_null(sysno(.SysSend), dest, seL4_MessageInfo_t.new(0, 0, 0, 1).words[0]);
}

pub fn seL4_Recv(src: seL4_CPtr, sender: ?*seL4_Word) seL4_MessageInfo_t {
    return recvToBuffer(.SysRecv, src, sender);
}

pub fn seL4_RecvWithMRs(src: seL4_CPtr, sender: ?*seL4_Word, mr0: ?*seL4_Word, mr1: ?*seL4_Word, mr2: ?*seL4_Word, mr3: ?*seL4_Word) seL4_MessageInfo_t {
    var info: seL4_MessageInfo_t = undefined;
    var badge: seL4_Word = undefined;
    var msg0: seL4_Word = undefined;
    var msg1: seL4_Word = undefined;
    var msg2: seL4_Word = undefined;
    var msg3: seL4_Word = undefined;

    x64_sys_recv(sysno(.SysRecv), src, &badge, &info.words[0], &msg0, &msg1, &msg2, &msg3, 0);

    if (mr0) |p| p.* = msg0;
    if (mr1) |p| p.* = msg1;
    if (mr2) |p| p.* = msg2;
    if (mr3) |p| p.* = msg3;

    if (sender) |p| p.* = badge;

    return info;
}

pub fn seL4_NBRecv(src: seL4_CPtr, sender: ?*seL4_Word) seL4_MessageInfo_t {
    return recvToBuffer(.SysNBRecv, src, sender);
}

pub fn seL4_Call(dest: seL4_CPtr, msgInfo: seL4_MessageInfo_t) seL4_MessageInfo_t {
    var info: seL4_MessageInfo_t = undefined;
    var dest_out: seL4_Word = undefined;
    var mr0 = seL4_GetMR(0);
    var mr1 = seL4_GetMR(1);
    var mr2 = seL4_GetMR(2);
    var mr3 = seL4_GetMR(3);

    x64_sys_send_recv(sysno(.SysCall), dest, &dest_out, msgInfo.words[0], &info.words[0], &mr0, &mr1, &mr2, &mr3, 0);

    seL4_SetMR(0, mr0);
    seL4_SetMR(1, mr1);
    seL4_SetMR(2, mr2);
    seL4_SetMR(3, mr3);

    return info;
}

pub fn seL4_CallWithMRs(dest: seL4_CPtr, msgInfo: seL4_MessageInfo_t, mr0: ?*seL4_Word, mr1: ?*seL4_Word, mr2: ?*seL4_Word, mr3: ?*seL4_Word) seL4_MessageInfo_t {
    var info: seL4_MessageInfo_t = undefined;
    var dest_out: seL4_Word = undefined;
    var msg0: seL4_Word = 0;
    var msg1: seL4_Word = 0;
    var msg2: seL4_Word = 0;
    var msg3: seL4_Word = 0;

    loadMRs(msgInfo, mr0, mr1, mr2, mr3, &msg0, &msg1, &msg2, &msg3);

    x64_sys_send_recv(sysno(.SysCall), dest, &dest_out, msgInfo.words[0], &info.words[0], &msg0, &msg1, &msg2, &msg3, 0);

    if (mr0) |p| p.* = msg0;
    if (mr1) |p| p.* = msg1;
    if (mr2) |p| p.* = msg2;
    if (mr3) |p| p.* = msg3;

    return info;
}

pub fn seL4_ReplyRecv(dest: seL4_CPtr, msgInfo: seL4_MessageInfo_t, sender: ?*seL4_Word) seL4_MessageInfo_t {
    var info: seL4_MessageInfo_t = undefined;
    var badge: seL4_Word = undefined;
    var mr0 = seL4_GetMR(0);
    var mr1 = seL4_GetMR(1);
    var mr2 = seL4_GetMR(2);
    var mr3 = seL4_GetMR(3);

    x64_sys_send_recv(sysno(.SysReplyRecv), dest, &badge, msgInfo.words[0], &info.words[0], &mr0, &mr1, &mr2, &mr3, 0);

    seL4_SetMR(0, mr0);
    seL4_SetMR(1, mr1);
    seL4_SetMR(2, mr2);
    seL4_SetMR(3, mr3);

    if (sender) |p| p.* = badge;

    return info;
}

pub fn seL4_ReplyRecvWithMRs(dest: seL4_CPtr, msgInfo: seL4_MessageInfo_t, sender: ?*seL4_Word, mr0: ?*seL4_Word, mr1: ?*seL4_Word, mr2: ?*seL4_Word, mr3: ?*seL4_Word) seL4_MessageInfo_t {
    var info: seL4_MessageInfo_t = undefined;
    var badge: seL4_Word = undefined;
    var msg0: seL4_Word = 0;
    var msg1: seL4_Word = 0;
    var msg2: seL4_Word = 0;
    var msg3: seL4_Word = 0;

    loadMRs(msgInfo, mr0, mr1, mr2, mr3, &msg0, &msg1, &msg2, &msg3);

    x64_sys_send_recv(sysno(.SysReplyRecv), dest, &badge, msgInfo.words[0], &info.words[0], &msg0, &msg1, &msg2, &msg3, 0);

    if (mr0) |p| p.* = msg0;
    if (mr1) |p| p.* = msg1;
    if (mr2) |p| p.* = msg2;
    if (mr3) |p| p.* = msg3;

    if (sender) |p| p.* = badge;

    return info;
}

pub fn seL4_Yield() void {
    x64_sys_null(sysno(.SysYield));
    memoryBarrier();
}

pub fn seL4_DebugPutChar(c: u8) void {
    var unused0: seL4_Word = 0;
    var unused1: seL4_Word = 0;
    var unused2: seL4_Word = 0;
    var unused3: seL4_Word = 0;
    var unused4: seL4_Word = 0;
    var unused5: seL4_Word = 0;

    // C passes the (signed) char as a word: it sign-extends.
    const w: seL4_Word = @bitCast(@as(i64, @as(i8, @bitCast(c))));
    x64_sys_send_recv(sysno(.SysDebugPutChar), w, &unused0, 0, &unused1, &unused2, &unused3, &unused4, &unused5, 0);
}

pub fn seL4_DebugPutString(str: [*:0]const u8) void {
    var s = str;
    while (s[0] != 0) : (s += 1) seL4_DebugPutChar(s[0]);
}

pub fn seL4_DebugDumpScheduler() void {
    var unused0: seL4_Word = 0;
    var unused1: seL4_Word = 0;
    var unused2: seL4_Word = 0;
    var unused3: seL4_Word = 0;
    var unused4: seL4_Word = 0;
    var unused5: seL4_Word = 0;

    x64_sys_send_recv(sysno(.SysDebugDumpScheduler), 0, &unused0, 0, &unused1, &unused2, &unused3, &unused4, &unused5, 0);
}

pub fn seL4_DebugHalt() void {
    x64_sys_null(sysno(.SysDebugHalt));
    memoryBarrier();
}

pub fn seL4_DebugSnapshot() void {
    x64_sys_null(sysno(.SysDebugSnapshot));
    memoryBarrier();
}

pub fn seL4_DebugCapIdentify(cap: seL4_CPtr) seL4_Uint32 {
    var unused0: seL4_Word = 0;
    var unused1: seL4_Word = 0;
    var unused2: seL4_Word = 0;
    var unused3: seL4_Word = 0;
    var unused4: seL4_Word = 0;
    var out: seL4_Word = undefined;

    x64_sys_send_recv(sysno(.SysDebugCapIdentify), cap, &out, 0, &unused0, &unused1, &unused2, &unused3, &unused4, 0);
    return @truncate(out);
}

/// Copies the name, with its terminating NUL, into the IPC buffer's
/// message words (C's strcpy, unbounded as there).
pub fn seL4_DebugNameThread(tcb: seL4_CPtr, name: [*:0]const u8) void {
    const dst: [*]u8 = @ptrCast(&seL4_GetIPCBuffer().msg);
    var i: usize = 0;
    while (true) : (i += 1) {
        dst[i] = name[i];
        if (name[i] == 0) break;
    }

    var unused0: seL4_Word = 0;
    var unused1: seL4_Word = 0;
    var unused2: seL4_Word = 0;
    var unused3: seL4_Word = 0;
    var unused4: seL4_Word = 0;
    var unused5: seL4_Word = 0;

    x64_sys_send_recv(sysno(.SysDebugNameThread), tcb, &unused0, 0, &unused1, &unused2, &unused3, &unused4, &unused5, 0);
}

fn debugGetThreadAffinity(tcb: seL4_CPtr) seL4_Word {
    var unused0: seL4_Word = 0;
    var unused1: seL4_Word = 0;
    var unused2: seL4_Word = 0;
    var unused3: seL4_Word = 0;
    var unused4: seL4_Word = 0;

    var affinity: seL4_Word = 0;

    x64_sys_send_recv(sysno(.SysDebugGetThreadAffinity), tcb, &affinity, 0, &unused0, &unused1, &unused2, &unused3, &unused4, 0);
    return affinity;
}

/// With CONFIG_ENABLE_SMP_SUPPORT only; `void` without it (check.zig reads
/// a `void` declaration as absent).
pub const seL4_DebugGetThreadAffinity = if (types.CONFIG_ENABLE_SMP_SUPPORT) debugGetThreadAffinity else {};

/// The receive half shared by seL4_Recv and seL4_NBRecv: message
/// registers 0 to 3 go to the IPC buffer.
inline fn recvToBuffer(comptime sys: api.syscall_t, src: seL4_CPtr, sender: ?*seL4_Word) seL4_MessageInfo_t {
    var info: seL4_MessageInfo_t = undefined;
    var badge: seL4_Word = undefined;
    var mr0: seL4_Word = undefined;
    var mr1: seL4_Word = undefined;
    var mr2: seL4_Word = undefined;
    var mr3: seL4_Word = undefined;

    x64_sys_recv(sysno(sys), src, &badge, &info.words[0], &mr0, &mr1, &mr2, &mr3, 0);

    seL4_SetMR(0, mr0);
    seL4_SetMR(1, mr1);
    seL4_SetMR(2, mr2);
    seL4_SetMR(3, mr3);

    if (sender) |p| p.* = badge;

    return info;
}

/// `(mr != seL4_Null) ? *mr : 0`.
inline fn orZero(mr: ?*seL4_Word) seL4_Word {
    return if (mr) |p| p.* else 0;
}

/// The *WithMRs senders read only the words the message length covers.
inline fn loadMRs(msgInfo: seL4_MessageInfo_t, mr0: ?*seL4_Word, mr1: ?*seL4_Word, mr2: ?*seL4_Word, mr3: ?*seL4_Word, msg0: *seL4_Word, msg1: *seL4_Word, msg2: *seL4_Word, msg3: *seL4_Word) void {
    const length = seL4_MessageInfo_t.get_length(msgInfo);
    if (mr0 != null and 0 < length) msg0.* = mr0.?.*;
    if (mr1 != null and 1 < length) msg1.* = mr1.?.*;
    if (mr2 != null and 2 < length) msg2.* = mr2.?.*;
    if (mr3 != null and 3 < length) msg3.* = mr3.?.*;
}

/// arch/syscalls.h (non-MCS): a receive on a notification.
pub fn seL4_Wait(src: seL4_CPtr, sender: ?*seL4_Word) void {
    _ = seL4_Recv(src, sender);
}

pub fn seL4_Poll(src: seL4_CPtr, sender: ?*seL4_Word) seL4_MessageInfo_t {
    return seL4_NBRecv(src, sender);
}

// ---- faults.h, sel4_arch/faults.h ----------------------------------------

pub fn seL4_getArchFault(tag: seL4_MessageInfo_t) seL4_Fault_t {
    return switch (seL4_MessageInfo_t.get_label(tag)) {
        types.seL4_Fault_UnknownSyscall => seL4_Fault_t.UnknownSyscall_new(
            seL4_GetMR(types.seL4_UnknownSyscall_RAX),
            seL4_GetMR(types.seL4_UnknownSyscall_RBX),
            seL4_GetMR(types.seL4_UnknownSyscall_RCX),
            seL4_GetMR(types.seL4_UnknownSyscall_RDX),
            seL4_GetMR(types.seL4_UnknownSyscall_RSI),
            seL4_GetMR(types.seL4_UnknownSyscall_RDI),
            seL4_GetMR(types.seL4_UnknownSyscall_RBP),
            seL4_GetMR(types.seL4_UnknownSyscall_R8),
            seL4_GetMR(types.seL4_UnknownSyscall_R9),
            seL4_GetMR(types.seL4_UnknownSyscall_R10),
            seL4_GetMR(types.seL4_UnknownSyscall_R11),
            seL4_GetMR(types.seL4_UnknownSyscall_R12),
            seL4_GetMR(types.seL4_UnknownSyscall_R13),
            seL4_GetMR(types.seL4_UnknownSyscall_R14),
            seL4_GetMR(types.seL4_UnknownSyscall_R15),
            seL4_GetMR(types.seL4_UnknownSyscall_FaultIP),
            seL4_GetMR(types.seL4_UnknownSyscall_SP),
            seL4_GetMR(types.seL4_UnknownSyscall_FLAGS),
            seL4_GetMR(types.seL4_UnknownSyscall_Syscall),
        ),
        types.seL4_Fault_UserException => seL4_Fault_t.UserException_new(
            seL4_GetMR(types.seL4_UserException_FaultIP),
            seL4_GetMR(types.seL4_UserException_SP),
            seL4_GetMR(types.seL4_UserException_FLAGS),
            seL4_GetMR(types.seL4_UserException_Number),
            seL4_GetMR(types.seL4_UserException_Code),
        ),
        types.seL4_Fault_VMFault => seL4_Fault_t.VMFault_new(
            seL4_GetMR(types.seL4_VMFault_IP),
            seL4_GetMR(types.seL4_VMFault_Addr),
            seL4_GetMR(types.seL4_VMFault_PrefetchFault),
            seL4_GetMR(types.seL4_VMFault_FSR),
        ),
        else => seL4_Fault_t.NullFault_new(),
    };
}

pub fn seL4_getFault(tag: seL4_MessageInfo_t) seL4_Fault_t {
    return switch (seL4_MessageInfo_t.get_label(tag)) {
        types.seL4_Fault_CapFault => seL4_Fault_t.CapFault_new(
            seL4_GetMR(types.seL4_CapFault_IP),
            seL4_GetMR(types.seL4_CapFault_Addr),
            seL4_GetMR(types.seL4_CapFault_InRecvPhase),
            seL4_GetMR(types.seL4_CapFault_LookupFailureType),
            seL4_GetMR(types.seL4_CapFault_BitsLeft),
            seL4_GetMR(types.seL4_CapFault_GuardMismatch_GuardFound),
            seL4_GetMR(types.seL4_CapFault_GuardMismatch_BitsFound),
        ),
        else => seL4_getArchFault(tag),
    };
}

// ---- sel4_arch/mapping.h -------------------------------------------------

pub fn seL4_MappingFailedLookupLevel() seL4_Word {
    return seL4_GetMR(types.SEL4_MAPPING_LOOKUP_LEVEL);
}
