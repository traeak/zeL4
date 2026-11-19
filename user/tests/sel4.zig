// SPDX-License-Identifier: BSD-2-Clause
//
// Minimal raw seL4 interface for user/tests (x86_64, non-MCS, syscall
// instruction). Message marshalling follows libsel4's generated
// sel4_client.h; the Zig libsel4 proper comes with M5.
//
// Each thread's FS base points at its Tls block, whose first word is the
// address of its IPC buffer.

const std = @import("std");
pub const api = @import("api");

pub const Word = u64;
pub const CPtr = u64;

pub const Sys = api.syscall_t;
pub const Label = api.invocation_label_t;

// ---- initial caps (libsel4 bootinfo_types.h) ----
pub const CapNull = 0;
pub const CapInitThreadTCB = 1;
pub const CapInitThreadCNode = 2;
pub const CapInitThreadVSpace = 3;
pub const CapIRQControl = 4;
pub const CapASIDControl = 5;
pub const CapInitThreadASIDPool = 6;
pub const CapIOPortControl = 7;
pub const CapIOSpace = 8;
pub const CapBootInfoFrame = 9;
pub const CapInitThreadIPCBuffer = 10;
pub const CapDomain = 11;
pub const NumInitialCaps = 16;

// ---- object types (x86_64, huge pages on) ----
pub const UntypedObject = 0;
pub const TCBObject = 1;
pub const EndpointObject = 2;
pub const NotificationObject = 3;
pub const CapTableObject = 4;
pub const X86_PDPTObject = 5;
pub const X64_PML4Object = 6;
pub const X64_HugePageObject = 7;
pub const X86_4K = 8;
pub const X86_LargePageObject = 9;
pub const X86_PageTableObject = 10;
pub const X86_PageDirectoryObject = 11;
pub const ObjectTypeCount = 12;

// ---- errors ----
pub const NoError = 0;
pub const InvalidArgument = 1;
pub const InvalidCapability = 2;
pub const IllegalOperation = 3;
pub const RangeError = 4;
pub const AlignmentError = 5;
pub const FailedLookup = 6;
pub const TruncatedMessage = 7;
pub const DeleteFirst = 8;
pub const RevokeFirst = 9;
pub const NotEnoughMemory = 10;

pub const AllRights: Word = 0xf; // grant reply, grant, read, write
pub const MsgMaxLength = 120;
pub const WordBits = 64;

pub const IPCBuffer = extern struct {
    tag: Word,
    msg: [120]Word,
    userData: Word,
    caps_or_badges: [3]Word,
    receiveCNode: CPtr,
    receiveIndex: CPtr,
    receiveDepth: Word,
};

pub const Tls = extern struct {
    ipc_buffer: *IPCBuffer,
};

pub fn ipcBuffer() *IPCBuffer {
    return asm volatile ("movq %%fs:0, %[r]"
        : [r] "=r" (-> *IPCBuffer),
    );
}

pub fn setTls(tls: *Tls) void {
    asm volatile ("wrfsbase %[p]"
        :
        : [p] "r" (tls),
        : .{ .memory = true });
}

pub const MessageInfo = packed struct(Word) {
    length: u7 = 0,
    extraCaps: u2 = 0,
    capsUnwrapped: u3 = 0,
    label: u52 = 0,
};

/// The registers the syscall ABI uses: rdx is the syscall number, rdi the
/// cap or badge, rsi the message info, r10/r8/r9/r15 message registers 0-3.
pub const Regs = extern struct {
    rdx: Word = 0,
    rdi: Word = 0,
    rsi: Word = 0,
    mr: [4]Word = .{ 0, 0, 0, 0 },
};

extern fn zel4_sys(r: *Regs) callconv(.c) void;

comptime {
    asm (
        \\.text
        \\.globl zel4_sys
        \\.type zel4_sys, @function
        \\zel4_sys:
        \\  pushq %rbx
        \\  pushq %r15
        \\  pushq %rdi
        \\  movq 0(%rdi), %rdx
        \\  movq 16(%rdi), %rsi
        \\  movq 24(%rdi), %r10
        \\  movq 32(%rdi), %r8
        \\  movq 40(%rdi), %r9
        \\  movq 48(%rdi), %r15
        \\  movq 8(%rdi), %rdi
        \\  movq %rsp, %rbx
        \\  syscall
        \\  movq %rbx, %rsp
        \\  movq %rdi, %rax
        \\  popq %rdi
        \\  movq %rax, 8(%rdi)
        \\  movq %rsi, 16(%rdi)
        \\  movq %r10, 24(%rdi)
        \\  movq %r8, 32(%rdi)
        \\  movq %r9, 40(%rdi)
        \\  movq %r15, 48(%rdi)
        \\  popq %r15
        \\  popq %rbx
        \\  ret
    );
}

pub fn sys(n: Sys, r: *Regs) void {
    r.rdx = @bitCast(@as(i64, @intFromEnum(n)));
    zel4_sys(r);
}

/// A syscall with whatever number is already in r.rdx.
pub fn rawSys(r: *Regs) void {
    zel4_sys(r);
}

// ---- debug syscalls ----

pub fn putChar(c: u8) void {
    var r: Regs = .{ .rdi = c };
    sys(.SysDebugPutChar, &r);
}

pub fn halt() noreturn {
    var r: Regs = .{};
    sys(.SysDebugHalt, &r);
    unreachable;
}

pub fn dumpScheduler() void {
    var r: Regs = .{};
    sys(.SysDebugDumpScheduler, &r);
}

pub fn capIdentify(cap: CPtr) Word {
    var r: Regs = .{ .rdi = cap };
    sys(.SysDebugCapIdentify, &r);
    return r.rdi;
}

pub fn nameThread(tcb: CPtr, name: []const u8) void {
    const buf: [*]u8 = @ptrCast(&ipcBuffer().msg);
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    var r: Regs = .{ .rdi = tcb };
    sys(.SysDebugNameThread, &r);
}

pub fn yield() void {
    var r: Regs = .{};
    sys(.SysYield, &r);
}

/// Set every lane of ymm7 to v, seL4_Yield, and return ymm7's lanes, all in
/// one asm block (compiled code may clear the upper halves of the ymm
/// registers around calls).
pub fn yieldKeepingYmm7(v: Word) [4]Word {
    var lanes: [4]Word align(32) = undefined;
    asm volatile (
        \\vmovq %[v], %%xmm7
        \\vpbroadcastq %%xmm7, %%ymm7
        \\movq $-7, %%rdx
        \\movq %%rsp, %%rbx
        \\syscall
        \\movq %%rbx, %%rsp
        \\vmovdqa %%ymm7, (%[p])
        :
        : [v] "r" (v),
          [p] "r" (&lanes),
        : .{ .rbx = true, .rcx = true, .rdx = true, .r11 = true, .xmm7 = true, .memory = true });
    return lanes;
}

// ---- messages ----

/// What came back from a syscall: badge (or sender), message info and the
/// message registers it says it carries (the first 4 from registers, the
/// rest from the IPC buffer).
pub const Msg = struct {
    badge: Word = 0,
    info: MessageInfo = .{},
    mr: [MsgMaxLength]Word = @splat(0),
    /// caps_or_badges from the IPC buffer, for received caps.
    caps: [3]Word = @splat(0),
};

fn load(r: *Regs, mrs: []const Word, caps: []const CPtr, label: Word) void {
    const buf = ipcBuffer();
    for (mrs, 0..) |m, i| {
        if (i < 4) r.mr[i] = m else buf.msg[i] = m;
    }
    for (caps, 0..) |c, i| buf.caps_or_badges[i] = c;
    r.rsi = @bitCast(MessageInfo{
        .label = @intCast(label),
        .length = @intCast(mrs.len),
        .extraCaps = @intCast(caps.len),
    });
}

fn store(r: *const Regs) Msg {
    var m: Msg = .{ .badge = r.rdi, .info = @bitCast(r.rsi) };
    const buf = ipcBuffer();
    const n = @min(m.info.length, MsgMaxLength);
    for (0..@max(n, 4)) |i| m.mr[i] = if (i < 4) r.mr[i] else buf.msg[i];
    m.caps = buf.caps_or_badges;
    return m;
}

/// seL4_Call with a label, message registers and extra caps.
pub fn call(cap: CPtr, label: Word, mrs: []const Word, caps: []const CPtr) Msg {
    var r: Regs = .{ .rdi = cap };
    load(&r, mrs, caps, label);
    sys(.SysCall, &r);
    return store(&r);
}

pub fn send(cap: CPtr, label: Word, mrs: []const Word, caps: []const CPtr) void {
    var r: Regs = .{ .rdi = cap };
    load(&r, mrs, caps, label);
    sys(.SysSend, &r);
}

pub fn nbSend(cap: CPtr, label: Word, mrs: []const Word, caps: []const CPtr) void {
    var r: Regs = .{ .rdi = cap };
    load(&r, mrs, caps, label);
    sys(.SysNBSend, &r);
}

pub fn recv(cap: CPtr) Msg {
    var r: Regs = .{ .rdi = cap };
    sys(.SysRecv, &r);
    return store(&r);
}

pub fn nbRecv(cap: CPtr) Msg {
    var r: Regs = .{ .rdi = cap };
    sys(.SysNBRecv, &r);
    return store(&r);
}

pub fn reply(label: Word, mrs: []const Word, caps: []const CPtr) void {
    var r: Regs = .{};
    load(&r, mrs, caps, label);
    sys(.SysReply, &r);
}

pub fn replyRecv(cap: CPtr, label: Word, mrs: []const Word, caps: []const CPtr) Msg {
    var r: Regs = .{ .rdi = cap };
    load(&r, mrs, caps, label);
    sys(.SysReplyRecv, &r);
    return store(&r);
}

pub fn signal(cap: CPtr) void {
    send(cap, 0, &.{}, &.{});
}

pub fn wait(cap: CPtr) Word {
    return recv(cap).badge;
}

pub fn poll(cap: CPtr) Word {
    return nbRecv(cap).badge;
}

/// Invoke a kernel object: seL4_Call on its cap with an invocation label.
pub fn invoke(cap: CPtr, label: Label, mrs: []const Word, caps: []const CPtr) Msg {
    return call(cap, @intFromEnum(label), mrs, caps);
}

// ---- object invocations (argument order as in sel4_client.h) ----

pub fn untypedRetype(ut: CPtr, ty: Word, size_bits: Word, root: CPtr, node_index: Word, node_depth: Word, node_offset: Word, num: Word) Msg {
    return invoke(ut, .UntypedRetype, &.{ ty, size_bits, node_index, node_depth, node_offset, num }, &.{root});
}

pub fn cnodeCopy(dest_root: CPtr, dest_index: Word, dest_depth: Word, src_root: CPtr, src_index: Word, src_depth: Word, rights: Word) Msg {
    return invoke(dest_root, .CNodeCopy, &.{ dest_index, dest_depth, src_index, src_depth, rights }, &.{src_root});
}

pub fn cnodeMint(dest_root: CPtr, dest_index: Word, dest_depth: Word, src_root: CPtr, src_index: Word, src_depth: Word, rights: Word, badge: Word) Msg {
    return invoke(dest_root, .CNodeMint, &.{ dest_index, dest_depth, src_index, src_depth, rights, badge }, &.{src_root});
}

pub fn cnodeMove(dest_root: CPtr, dest_index: Word, dest_depth: Word, src_root: CPtr, src_index: Word, src_depth: Word) Msg {
    return invoke(dest_root, .CNodeMove, &.{ dest_index, dest_depth, src_index, src_depth }, &.{src_root});
}

pub fn cnodeMutate(dest_root: CPtr, dest_index: Word, dest_depth: Word, src_root: CPtr, src_index: Word, src_depth: Word, badge: Word) Msg {
    return invoke(dest_root, .CNodeMutate, &.{ dest_index, dest_depth, src_index, src_depth, badge }, &.{src_root});
}

pub fn cnodeRotate(dest_root: CPtr, dest_index: Word, dest_depth: Word, dest_badge: Word, pivot_root: CPtr, pivot_index: Word, pivot_depth: Word, pivot_badge: Word, src_root: CPtr, src_index: Word, src_depth: Word) Msg {
    return invoke(dest_root, .CNodeRotate, &.{ dest_index, dest_depth, dest_badge, pivot_index, pivot_depth, pivot_badge, src_index, src_depth }, &.{ pivot_root, src_root });
}

pub fn cnodeDelete(root: CPtr, index: Word, depth: Word) Msg {
    return invoke(root, .CNodeDelete, &.{ index, depth }, &.{});
}

pub fn cnodeRevoke(root: CPtr, index: Word, depth: Word) Msg {
    return invoke(root, .CNodeRevoke, &.{ index, depth }, &.{});
}

pub fn cnodeSaveCaller(root: CPtr, index: Word, depth: Word) Msg {
    return invoke(root, .CNodeSaveCaller, &.{ index, depth }, &.{});
}

pub fn cnodeCancelBadgedSends(root: CPtr, index: Word, depth: Word) Msg {
    return invoke(root, .CNodeCancelBadgedSends, &.{ index, depth }, &.{});
}
