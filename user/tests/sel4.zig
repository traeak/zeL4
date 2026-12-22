// SPDX-License-Identifier: BSD-2-Clause
//
// The tests' view of seL4: a generic message layer over libsel4's syscalls
// (so every call shows its whole reply, label, length and registers), named
// invocations through libsel4's generated stubs, and a raw syscall path
// (Regs, zel4_sys) for messages no stub can send.
//
// The stubs are a separate instance of the generated sel4_client.zig built
// over rec_sys.zig, which records the reply each one receives so the tests
// can print it in full.

const std = @import("std");
pub const api = @import("api");
const libsel4 = @import("sel4");
const cast = libsel4.cast;
const t = libsel4.types;
const lsys = libsel4.sys;
const client = @import("client_rec");
const rec = @import("rec_sys");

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
/// Only in the IOMMU configuration.
pub const X86_IOPageTableObject = t.seL4_X86_IOPageTableObject;
/// 12, or 13 in the IOMMU configuration, whose type 12 is the I/O page table.
pub const ObjectTypeCount = t.seL4_ObjectTypeCount;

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

pub const IPCBuffer = t.seL4_IPCBuffer;

pub fn ipcBuffer() *IPCBuffer {
    return lsys.seL4_GetIPCBuffer();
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
    r.rdx = @bitCast(@as(i64, @backingInt(n)));
    zel4_sys(r);
}

/// A syscall with whatever number is already in r.rdx.
pub fn rawSys(r: *Regs) void {
    zel4_sys(r);
}

// ---- debug syscalls ----

pub fn putChar(c: u8) void {
    lsys.seL4_DebugPutChar(c);
}

pub fn halt() noreturn {
    lsys.seL4_DebugHalt();
    unreachable;
}

pub fn dumpScheduler() void {
    lsys.seL4_DebugDumpScheduler();
}

pub fn capIdentify(cap: CPtr) Word {
    return lsys.seL4_DebugCapIdentify(cap);
}

pub fn nameThread(tcb: CPtr, name: []const u8) void {
    var buf: [64:0]u8 = @splat(0);
    @memcpy(buf[0..name.len], name);
    lsys.seL4_DebugNameThread(tcb, &buf);
}

pub fn yield() void {
    lsys.seL4_Yield();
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
/// message registers it says it carries.
pub const Msg = struct {
    badge: Word = 0,
    info: MessageInfo = .{},
    mr: [MsgMaxLength]Word = @splat(0),
    /// caps_or_badges from the IPC buffer, for received caps.
    caps: [3]Word = @splat(0),
};

/// Put a message in the IPC buffer (libsel4 moves the first four words to
/// registers) and return its tag.
fn load(label: Word, mrs: []const Word, caps: []const CPtr) t.seL4_MessageInfo_t {
    for (mrs, 0..) |m, i| lsys.seL4_SetMR(cast(c_int, i), m);
    for (caps, 0..) |c, i| lsys.seL4_SetCap(cast(c_int, i), c);
    return t.seL4_MessageInfo_t.new(label, 0, caps.len, mrs.len);
}

/// A received message: libsel4 has put all its words in the IPC buffer.
fn store(info: t.seL4_MessageInfo_t, badge: Word) Msg {
    var m: Msg = .{ .badge = badge, .info = @bitCast(info.words[0]) };
    const n = @min(m.info.length, MsgMaxLength);
    for (0..@max(n, 4)) |i| m.mr[i] = lsys.seL4_GetMR(cast(c_int, i));
    m.caps = ipcBuffer().caps_or_badges;
    return m;
}

/// seL4_Call with a label, message registers and extra caps.
pub fn call(cap: CPtr, label: Word, mrs: []const Word, caps: []const CPtr) Msg {
    return store(lsys.seL4_Call(cap, load(label, mrs, caps)), 0);
}

pub fn send(cap: CPtr, label: Word, mrs: []const Word, caps: []const CPtr) void {
    lsys.seL4_Send(cap, load(label, mrs, caps));
}

pub fn nbSend(cap: CPtr, label: Word, mrs: []const Word, caps: []const CPtr) void {
    lsys.seL4_NBSend(cap, load(label, mrs, caps));
}

pub fn recv(cap: CPtr) Msg {
    var badge: Word = 0;
    const info = lsys.seL4_Recv(cap, &badge);
    return store(info, badge);
}

pub fn nbRecv(cap: CPtr) Msg {
    var badge: Word = 0;
    const info = lsys.seL4_NBRecv(cap, &badge);
    return store(info, badge);
}

pub fn reply(label: Word, mrs: []const Word, caps: []const CPtr) void {
    lsys.seL4_Reply(load(label, mrs, caps));
}

pub fn replyRecv(cap: CPtr, label: Word, mrs: []const Word, caps: []const CPtr) Msg {
    var badge: Word = 0;
    const info = lsys.seL4_ReplyRecv(cap, load(label, mrs, caps), &badge);
    return store(info, badge);
}

pub fn signal(cap: CPtr) void {
    lsys.seL4_Signal(cap);
}

pub fn wait(cap: CPtr) Word {
    var badge: Word = 0;
    lsys.seL4_Wait(cap, &badge);
    return badge;
}

pub fn poll(cap: CPtr) Word {
    var badge: Word = 0;
    _ = lsys.seL4_Poll(cap, &badge);
    return badge;
}

/// Invoke a kernel object: seL4_Call on its cap with an invocation label.
pub fn invoke(cap: CPtr, label: Label, mrs: []const Word, caps: []const CPtr) Msg {
    return call(cap, @backingInt(label), mrs, caps);
}

// ---- object invocations through the generated stubs ----

/// The reply the last stub received, as the stub left it: its tag, the four
/// registers from the reply, the rest in the IPC buffer.
fn stubReply() Msg {
    var m: Msg = .{ .info = @bitCast(rec.last_info.words[0]) };
    const n = @min(m.info.length, MsgMaxLength);
    for (0..@max(n, 4)) |i| m.mr[i] = if (i < 4) rec.last_mrs[i] else lsys.seL4_GetMR(cast(c_int, i));
    return m;
}

fn rights(r: Word) t.seL4_CapRights_t {
    return .{ .words = .{r} };
}

fn d8(depth: Word) t.seL4_Uint8 {
    return @truncate(depth);
}

pub fn untypedRetype(ut: CPtr, ty: Word, size_bits: Word, root: CPtr, node_index: Word, node_depth: Word, node_offset: Word, num: Word) Msg {
    _ = client.seL4_Untyped_Retype(ut, ty, size_bits, root, node_index, node_depth, node_offset, num);
    return stubReply();
}

pub fn cnodeCopy(dest_root: CPtr, dest_index: Word, dest_depth: Word, src_root: CPtr, src_index: Word, src_depth: Word, r: Word) Msg {
    _ = client.seL4_CNode_Copy(dest_root, dest_index, d8(dest_depth), src_root, src_index, d8(src_depth), rights(r));
    return stubReply();
}

pub fn cnodeMint(dest_root: CPtr, dest_index: Word, dest_depth: Word, src_root: CPtr, src_index: Word, src_depth: Word, r: Word, badge: Word) Msg {
    _ = client.seL4_CNode_Mint(dest_root, dest_index, d8(dest_depth), src_root, src_index, d8(src_depth), rights(r), badge);
    return stubReply();
}

pub fn cnodeMove(dest_root: CPtr, dest_index: Word, dest_depth: Word, src_root: CPtr, src_index: Word, src_depth: Word) Msg {
    _ = client.seL4_CNode_Move(dest_root, dest_index, d8(dest_depth), src_root, src_index, d8(src_depth));
    return stubReply();
}

pub fn cnodeMutate(dest_root: CPtr, dest_index: Word, dest_depth: Word, src_root: CPtr, src_index: Word, src_depth: Word, badge: Word) Msg {
    _ = client.seL4_CNode_Mutate(dest_root, dest_index, d8(dest_depth), src_root, src_index, d8(src_depth), badge);
    return stubReply();
}

pub fn cnodeRotate(dest_root: CPtr, dest_index: Word, dest_depth: Word, dest_badge: Word, pivot_root: CPtr, pivot_index: Word, pivot_depth: Word, pivot_badge: Word, src_root: CPtr, src_index: Word, src_depth: Word) Msg {
    _ = client.seL4_CNode_Rotate(dest_root, dest_index, d8(dest_depth), dest_badge, pivot_root, pivot_index, d8(pivot_depth), pivot_badge, src_root, src_index, d8(src_depth));
    return stubReply();
}

pub fn cnodeDelete(root: CPtr, index: Word, depth: Word) Msg {
    _ = client.seL4_CNode_Delete(root, index, d8(depth));
    return stubReply();
}

pub fn cnodeRevoke(root: CPtr, index: Word, depth: Word) Msg {
    _ = client.seL4_CNode_Revoke(root, index, d8(depth));
    return stubReply();
}

pub fn cnodeSaveCaller(root: CPtr, index: Word, depth: Word) Msg {
    _ = client.seL4_CNode_SaveCaller(root, index, d8(depth));
    return stubReply();
}

pub fn cnodeCancelBadgedSends(root: CPtr, index: Word, depth: Word) Msg {
    _ = client.seL4_CNode_CancelBadgedSends(root, index, d8(depth));
    return stubReply();
}

pub fn tcbConfigure(tcb: CPtr, fault_ep: Word, cspace: CPtr, vspace: CPtr, buffer: Word, buffer_frame: CPtr) Msg {
    _ = client.seL4_TCB_Configure(tcb, fault_ep, cspace, 0, vspace, 0, buffer, buffer_frame);
    return stubReply();
}

pub fn tcbSetPriority(tcb: CPtr, authority: CPtr, prio: Word) Msg {
    _ = client.seL4_TCB_SetPriority(tcb, authority, prio);
    return stubReply();
}

/// seL4_TCB_WriteRegisters of the first `regs.len` registers.
pub fn tcbWriteRegisters(tcb: CPtr, resume_target: bool, regs: []const Word) Msg {
    var ctx = std.mem.zeroes(t.seL4_UserContext);
    const words: *[20]Word = @ptrCast(&ctx);
    @memcpy(words[0..regs.len], regs);
    _ = client.seL4_TCB_WriteRegisters(tcb, @intFromBool(resume_target), 0, regs.len, &ctx);
    return stubReply();
}

/// seL4_TCB_ReadRegisters; the reply shows what the kernel sent.
pub fn tcbReadRegisters(tcb: CPtr, suspend_source: bool, count: Word) Msg {
    var ctx: t.seL4_UserContext = undefined;
    _ = client.seL4_TCB_ReadRegisters(tcb, @intFromBool(suspend_source), 0, count, &ctx);
    return stubReply();
}
