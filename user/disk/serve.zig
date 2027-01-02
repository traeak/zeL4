// SPDX-License-Identifier: BSD-2-Clause
//
// What the disk drivers of user/disk have in common (M14): a process with a
// disk's registers but for the MSI-X table, its interrupt, the memory of its
// queues, and the buffer it shares with its client. It has no caps of any
// memory, and can't let the disk be a bus master.
//
// It does one request after the other. What the client says is checked, once,
// on the words the kernel copied.

const sel4 = @import("sel4");
const rt = @import("rt");
const msgs = @import("protocol.zig");
const caps = sel4.caps;
const Word = caps.Word;

comptime {
    if (msgs.slot_interrupt < rt.process.first_free) @compileError("the slot is taken");
}

const parent: caps.Endpoint = .from(rt.process.slot_parent);
const service: caps.Endpoint = .from(msgs.slot_service);
const interrupt: caps.Notification = .from(msgs.slot_interrupt);

pub fn slice(at: usize, len: usize) []volatile u8 {
    return @as([*]volatile u8, @ptrFromInt(at))[0..len];
}

/// Whether user/init is the parent (msgs.arg_service).
var is_service = false;

fn tell(label: Word) void {
    parent.send(caps.message(label, 0, 0));
}

/// We are well. Whether we wait for the disk, and a client for us, is to be known too:
/// it is not the client's fault then if that one doesn't answer.
fn tellAlive(busy: bool) void {
    caps.setMR(0, @intFromBool(busy));
    parent.send(caps.message(rt.process.alive_label, 1, 0));
}

/// What the parent has to say, once the disk was given to us.
pub fn start(arg: usize) msgs.Start {
    is_service = arg & msgs.arg_service != 0;
    if (is_service) rt.sayTo(rt.process.slot_parent);
    _ = parent.call(caps.message(msgs.label_start, 0, 0));
    var s: msgs.Start = undefined;
    inline for (@typeInfo(msgs.Start).@"struct".field_names, 0..) |name, i| @field(s, name) = caps.getMR(i);
    return s;
}

/// The parent asks once a second. A disk that takes so long for one request has failed.
const most_asked = 10;

/// Sleep until the disk has done it.
fn finish(d: anytype, token: u16) !msgs.Status {
    // An interrupt is a hint, and one may be left from before.
    var asked: usize = 0;
    const a = while (true) {
        if (try d.take()) |a| break a;
        if (interrupt.wait() & msgs.badge_asked == 0) continue;
        // We are well, but the disk may not be. Who comes after us resets it.
        asked += 1;
        if (asked == most_asked) return error.DiskDoesNotAnswer;
        tellAlive(true);
    };
    if (a.token != token) return error.Broken;
    return switch (a.status) {
        .ok => .ok,
        .unsupported => .unsupported,
        else => .io_error,
    };
}

/// Where in the buffer a request's data is, if it is in it.
fn place(count: u64, offset: u64) ?u64 {
    if (msgs.data_len / msgs.sector < count) return null;
    const len = count * msgs.sector;
    return if (msgs.data_len - len < offset) null else offset;
}

fn serve(d: anytype, s: *const msgs.Start, badge: Word, op: msgs.Op, words: [3]Word, crash: ?usize) !msgs.Status {
    const first, const count, const offset = words;
    if (badge & msgs.badge_reads_only != 0 and (op == .write or op == .flush)) return .not_allowed;
    const token = switch (op) {
        .size => return .ok,
        .read, .write => blk: {
            const at = s.data + (place(count, offset) orelse return .outside_buffer);
            if (crash != null) _ = try d.ask(.read, 0, msgs.sector, s.target);
            const n: u32 = @intCast(count);
            break :blk if (op == .read) d.read(first, n, at) else d.write(first, n, at);
        },
        .flush => d.flush(),
        _ => return .unsupported,
    } catch |e| return switch (e) {
        error.OutsideDisk => .outside_disk,
        error.Unsupported => .unsupported,
        else => e,
    };
    // As a bug would: nobody waits for the disk any more.
    if (crash) |address| _ = @as(*volatile u32, @ptrFromInt(address)).*;
    return finish(d, token);
}

/// Answer requests to this disk. `behind` is the first address behind its
/// registers, for the driver that has to crash.
pub fn serveAll(d: anytype, s: *const msgs.Start, behind: usize) noreturn {
    var requests: u64 = 0;
    var transfers: u64 = 0;
    if (is_service) tell(rt.process.ready_label);
    var m = service.recv();
    while (true) {
        // A signal changes the badge only. An interrupt may be left from before.
        if (msgs.badge_interrupt <= m.badge) {
            if (m.badge & msgs.badge_asked != 0) tellAlive(false);
            m = service.recv();
            continue;
        }
        requests += 1;
        const words = [3]Word{ caps.getMR(0), caps.getMR(1), caps.getMR(2) };
        // The words that were not sent are not the client's.
        const op: msgs.Op = if (m.info.get_length() < 3) @fromBackingInt(@intCast(0)) else @fromBackingInt(@intCast(m.info.get_label()));
        transfers += @intFromBool(op != .size);
        const status = serve(d, s, m.badge, op, words, if (requests == s.crash_at) behind else null) catch |e| @panic(@errorName(e));
        caps.setMR(0, d.capacity);
        caps.setMR(1, transfers);
        m = service.replyRecv(caps.message(@backingInt(status), 2, 0));
    }
}
