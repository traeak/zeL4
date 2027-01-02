// SPDX-License-Identifier: BSD-2-Clause
//
// Minimal runtime for zeL4 root tasks: entry point, thread-local storage,
// debug output, panic handler, and starting more threads in the same
// address space and CSpace.
//
// A root task's root source file declares
//
//     pub const panic = rt.panic;
//     pub fn main(bi: *const sel4.types.seL4_BootInfo) void { ... }
//
// and optionally `pub const rt_stack_size: usize` (default 64 KiB).
//
// A process started by user/proc (M10 step 3) declares instead
//
//     pub const rt_process = true;
//     pub fn main(arg: usize) void { ... }
//
// It starts with its IPC buffer's address and the argument its parent
// gave; its CSpace is laid out as `process` says. When main returns it
// sends its parent an exit message and suspends itself; a panic ends in
// ud2, a fault its parent receives (seL4_DebugHalt would stop the whole
// system).
//
// (the panic handler also pulls in `_start`). When main returns the
// runtime halts the system through seL4_DebugHalt.
//
// TLS follows the x86_64 ELF variant II layout: the thread pointer (FS
// base) points just past the thread's TLS block and holds its own address;
// thread-local variables sit below it. libsel4 keeps each thread's IPC
// buffer address in the thread-local `__sel4_ipc_buffer`.

const std = @import("std");
const root = @import("root");
const sel4 = @import("sel4");
const t = sel4.types;
const sys = sel4.sys;
const client = sel4.client;

// ---- linker-script symbols (user/user.ld) ----

extern const __image_start: u8;
extern const __tdata_start: u8;
extern const __tdata_end: u8;
extern const __tbss_end: u8;
extern const __tls_align: u8;
extern const __stack_guard: u8;

pub fn imageStart() usize {
    return @intFromPtr(&__image_start);
}

/// The page below the initial thread's stack (user.ld), where nothing is mapped.
pub fn stackGuard() usize {
    return @intFromPtr(&__stack_guard);
}

// ---- thread-local storage ----

/// The space a thread's TLS needs: its block, the self pointer at the
/// thread pointer, and slack to align the block.
pub fn tlsSize() usize {
    return tlsBlockSize() + 16 + tlsAlign();
}

fn tlsAlign() usize {
    return @max(@intFromPtr(&__tls_align), 16);
}

/// The TLS segment's size rounded up to its alignment: how far below the
/// thread pointer the block starts (what the linker assumes for variant II).
fn tlsBlockSize() usize {
    const memsz = @intFromPtr(&__tbss_end) - @intFromPtr(&__tdata_start);
    return std.mem.alignForward(usize, memsz, tlsAlign());
}

/// Lay out a TLS block in `mem` and return its thread pointer.
pub fn tlsInit(mem: []u8) usize {
    std.debug.assert(tlsSize() <= mem.len);
    const block = std.mem.alignForward(usize, @intFromPtr(mem.ptr), tlsAlign());
    const tp = block + tlsBlockSize();
    const tdata_len = @intFromPtr(&__tdata_end) - @intFromPtr(&__tdata_start);
    const dst: [*]u8 = @ptrFromInt(block);
    const src: [*]const u8 = @ptrCast(&__tdata_start);
    @memcpy(dst[0..tdata_len], src[0..tdata_len]);
    @memset(dst[tdata_len..tlsBlockSize()], 0);
    const self: *usize = @ptrFromInt(tp);
    self.* = tp;
    return tp;
}

pub fn setThreadPointer(tp: usize) void {
    asm volatile ("wrfsbase %[tp]"
        :
        : [tp] "r" (tp),
        : .{ .memory = true });
}

fn threadPointer() usize {
    return asm volatile ("rdfsbase %[tp]"
        : [tp] "=r" (-> usize),
    );
}

/// Where a thread-local variable of this thread lives in the thread whose
/// thread pointer is `tp` (the same offset from the thread pointer).
pub fn tlsVarIn(tp: usize, comptime T: type, this_threads: *T) *T {
    const offset = @intFromPtr(this_threads) -% threadPointer();
    return @ptrFromInt(tp +% offset);
}

// ---- processes ----

/// Whether this image is a process (user/proc) rather than the root task.
pub const is_process = @hasDecl(root, "rt_process") and root.rt_process;

/// A process's CSpace, as user/proc makes it: a CNode with a guard that
/// makes 64-bit cptrs resolve to its slots, holding these caps.
pub const process = struct {
    /// The CNode itself, the process's TCB and its PML4.
    pub const slot_cnode: t.seL4_CPtr = 1;
    pub const slot_tcb: t.seL4_CPtr = 2;
    pub const slot_vspace: t.seL4_CPtr = 3;
    /// The parent's endpoint, badged for this process (send and
    /// grant-reply: calls).
    pub const slot_parent: t.seL4_CPtr = 4;
    /// The same endpoint with another badge: the process's fault endpoint.
    pub const slot_fault: t.seL4_CPtr = 5;
    /// The first slot the parent leaves empty.
    pub const first_free: t.seL4_CPtr = 8;
    /// The label of the message main's return sends (one word: the exit
    /// code). Fault messages' labels are the fault types, all below it.
    pub const exit_label: t.seL4_Word = 0xe817;
    /// Text to print (sayTo). Words: how many bytes, and then these, eight in a
    /// word, the first one lowest.
    pub const text_label: t.seL4_Word = 0xe818;
    /// What a service says to its parent, if that is user/init, no words: it can be
    /// asked; and it is well, when its parent has signalled it to know that. With the last
    /// may come a word: whether it waits for its device just now.
    pub const ready_label: t.seL4_Word = 0xe819;
    pub const alive_label: t.seL4_Word = 0xe81a;
    /// Instead of an answer, or from where a service would send: there is none any more.
    pub const gone_label: t.seL4_Word = 0xe81b;
    /// As many bytes as fit in a message.
    pub const most_text = (t.seL4_MsgMaxLength - 1) * 8;
};

/// End a process: tell the parent (process.exit_label, `code`) and
/// suspend.
pub fn exit(code: t.seL4_Word) noreturn {
    comptime std.debug.assert(is_process);
    sys.seL4_SetMR(0, code);
    sys.seL4_Send(process.slot_parent, t.seL4_MessageInfo_t.new(process.exit_label, 0, 0, 1));
    _ = client.seL4_TCB_Suspend(process.slot_tcb);
    while (true) {}
}

// ---- output ----

/// Who prints for us, or nobody: this does.
var printer: t.seL4_CPtr = 0;

/// From now on what is printed goes to this endpoint, in messages with
/// process.text_label that ask for no answer. Each overwrites the message
/// registers.
pub fn sayTo(endpoint: t.seL4_CPtr) void {
    printer = endpoint;
}

fn put(text: []const u8) void {
    if (printer == 0) {
        for (text) |c| sys.seL4_DebugPutChar(c);
        return;
    }
    var rest = text;
    while (rest.len != 0) {
        const n = @min(rest.len, process.most_text);
        var words: usize = 1;
        sys.seL4_SetMR(0, n);
        while ((words - 1) * 8 < n) : (words += 1) {
            var eight: [8]u8 = @splat(0);
            const from = rest[(words - 1) * 8 .. @min(words * 8, n)];
            @memcpy(eight[0..from.len], from);
            sys.seL4_SetMR(@intCast(words), std.mem.readInt(u64, &eight, .little));
        }
        sys.seL4_Send(printer, t.seL4_MessageInfo_t.new(process.text_label, 0, 0, words));
        rest = rest[n..];
    }
}

fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    put(w.buffer[0..w.end]);
    w.end = 0;
    var n: usize = 0;
    for (data[0 .. data.len - 1]) |chunk| {
        put(chunk);
        n += chunk.len;
    }
    const last = data[data.len - 1];
    for (0..splat) |_| put(last);
    return n + last.len * splat;
}

/// Debug output (seL4_DebugPutChar, or sayTo). One writer for all threads: print only
/// from one thread at a time.
var out_buf: [256]u8 = undefined;
var out: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &out_buf };

pub fn print(comptime fmt: []const u8, args: anytype) void {
    out.print(fmt, args) catch {};
    out.flush() catch {};
}

pub fn panic(msg: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    // Every root task installs this handler; referencing the entry point
    // here makes sure it is analysed and linked (an export in an imported
    // file is not otherwise guaranteed to be).
    _ = &_start;
    print("panic: {s}\n", .{msg});
    // A process faults instead: its parent decides what happens.
    if (is_process) while (true) asm volatile ("ud2");
    sys.seL4_DebugHalt();
    while (true) {}
}

// ---- entry ----

/// The initial thread's stack: 64 KiB, or `rt_stack_size` if the root
/// source file declares it. Running over its end is a fault (stackGuard).
const stack_size: usize = if (@hasDecl(root, "rt_stack_size")) root.rt_stack_size else 64 * 1024;
export var zel4_rt_initial_stack: [stack_size]u8 align(4096) linksection(".sbss.stack") = undefined;
var initial_tls: [4096]u8 align(64) = undefined;

export fn _start() callconv(.naked) noreturn {
    // seL4 starts the root task with no stack; rdi holds the bootinfo
    // frame's address. user/proc starts a process the same way, with its
    // IPC buffer's address in rdi and its argument in rsi.
    asm volatile (std.fmt.comptimePrint(
            \\leaq zel4_rt_initial_stack+{d}(%%rip), %%rsp
            \\call %[start:P]
            \\ud2
        , .{stack_size})
        :
        : [start] "X" (&start),
    );
}

fn start(a0: usize, a1: usize) callconv(.c) noreturn {
    if (initial_tls.len < tlsSize()) {
        // No TLS yet, so no IPC buffer: print and halt only.
        for ("rt: TLS image too large\n") |c| sys.seL4_DebugPutChar(c);
        sys.seL4_DebugHalt();
    }
    setThreadPointer(tlsInit(&initial_tls));
    if (is_process) {
        sys.seL4_SetIPCBuffer(@ptrFromInt(a0));
        root.main(a1);
        exit(0);
    } else {
        const bi: *const t.seL4_BootInfo = @ptrFromInt(a0);
        sys.seL4_SetIPCBuffer(bi.ipcBuffer);
        // The kernel maps all of the image, from its first page to its last.
        if (client.seL4_X86_Page_Unmap(imageFrameCap(bi, stackGuard())) != t.seL4_NoError) @panic("rt: the page below the stack");
        root.main(bi);
        sys.seL4_DebugHalt();
        while (true) {}
    }
}

// ---- threads ----

/// A thread sharing the root task's address space and CSpace.
pub const Thread = struct {
    tcb: t.seL4_CPtr,
    tp: usize,

    pub const Config = struct {
        /// An unconfigured TCB.
        tcb: t.seL4_CPtr,
        /// Where its faults go (a cap in the root CNode), or 0.
        fault_ep: t.seL4_CPtr = 0,
        priority: t.seL4_Word,
        /// Its IPC buffer: 1 KiB-aligned memory in the root task image, and
        /// the cap to the frame holding it.
        ipc_buffer: *t.seL4_IPCBuffer,
        ipc_buffer_frame: t.seL4_CPtr,
        stack: []align(16) u8,
        /// At least tlsSize() bytes.
        tls: []u8,
        entry: *const fn (arg: usize) callconv(.c) noreturn,
        arg: usize = 0,
        name: ?[*:0]const u8 = null,
    };

    /// Configure the TCB and start it running `entry(arg)`.
    pub fn start(c: Config) t.seL4_Error {
        var err = client.seL4_TCB_Configure(c.tcb, c.fault_ep, t.seL4_CapInitThreadCNode, 0, t.seL4_CapInitThreadVSpace, 0, @intFromPtr(c.ipc_buffer), c.ipc_buffer_frame);
        if (err != .seL4_NoError) return err;
        err = client.seL4_TCB_SetPriority(c.tcb, t.seL4_CapInitThreadTCB, c.priority);
        if (err != .seL4_NoError) return err;
        if (c.name) |n| sys.seL4_DebugNameThread(c.tcb, n);
        const tp = tlsInit(c.tls);
        // The new thread's __sel4_ipc_buffer, at the same offset from its
        // thread pointer as ours.
        tlsVarIn(tp, *t.seL4_IPCBuffer, &sys.__sel4_ipc_buffer).* = c.ipc_buffer;
        var regs = std.mem.zeroes(t.seL4_UserContext);
        regs.rip = @intFromPtr(c.entry);
        // As if called: the return address slot below a 16-byte aligned top.
        regs.rsp = std.mem.alignBackward(usize, @intFromPtr(c.stack.ptr) + c.stack.len, 16) - 8;
        regs.rdi = c.arg;
        regs.fs_base = tp;
        return client.seL4_TCB_WriteRegisters(c.tcb, 1, 0, @sizeOf(t.seL4_UserContext) / @sizeOf(t.seL4_Word), &regs);
    }
};

/// The cap to the root task image frame holding `vaddr`: the kernel hands
/// out the image's frames in address order from the image's start.
pub fn imageFrameCap(bi: *const t.seL4_BootInfo, vaddr: usize) t.seL4_CPtr {
    return bi.userImageFrames.start + (vaddr - imageStart()) / 4096;
}
