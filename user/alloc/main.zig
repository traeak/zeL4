// SPDX-License-Identifier: BSD-2-Clause
//
// M10 step 2: the `mem` module on both kernels. It gives Objects the RAM
// untypeds at or above 16 MiB (the same on both kernels), makes objects
// of each kind, fills a small untyped exactly and checks the kernel agrees
// it is full, maps a heap window across a 1 GiB boundary so that every
// paging level has to be made, grows an ArrayList on the Heap allocator,
// frees it and checks the frames are reused, and runs an ArenaAllocator
// on top. It prints counts and results, never slots or addresses that
// depend on the kernel. Marker ZEL4-ALLOC-OK.

const std = @import("std");
const sel4 = @import("sel4");
const cast = sel4.cast;
const rt = @import("rt");
const mem = @import("mem");
const caps = sel4.caps;
const t = sel4.types;

pub const panic = rt.panic;
const print = rt.print;

comptime {
    _ = rt;
}

var failures: u32 = 0;

fn expectEq(what: []const u8, got: u64, want: u64) void {
    print("{s}: {d}\n", .{ what, got });
    if (got != want) {
        print("  FAIL: expected {d}\n", .{want});
        failures += 1;
    }
}

fn expectErr(what: []const u8, got: anyerror!u64, want: anyerror) void {
    if (got) |_| {
        print("{s}: ok\n  FAIL: expected error.{s}\n", .{ what, @errorName(want) });
        failures += 1;
    } else |e| {
        print("{s}: error.{s}\n", .{ what, @errorName(e) });
        if (e != want) {
            print("  FAIL: expected error.{s}\n", .{@errorName(want)});
            failures += 1;
        }
    }
}

fn must(what: []const u8, x: anyerror!u64) u64 {
    return x catch |e| {
        print("{s}: error.{s}\n  FAIL\n", .{ what, @errorName(e) });
        failures += 1;
        print("ZEL4-ALLOC-END failures={d}\n", .{failures});
        sel4.sys.seL4_DebugHalt();
        unreachable;
    };
}

const root: caps.CNode = .from(t.seL4_CapInitThreadCNode);

var slot_bits: [64]u64 = undefined; // 4096 slots from 0x1000
var entries: [64]mem.Objects.Entry = undefined;
var heap_pages: [1024]u64 = undefined; // a 4 MiB window
var heap_spare: [1024]u64 = undefined;

pub fn main(bi: *const t.seL4_BootInfo) void {
    print("ZEL4-ALLOC-BEGIN\n", .{});
    var slots: mem.Slots = .init(0x1000, &slot_bits);
    var n: usize = 0;
    const count = bi.untyped.end - bi.untyped.start;
    for (bi.untypedList[0..count], 0..) |u, i| {
        if (u.isDevice != 0 or u.paddr < 0x1000000 or n == entries.len) continue;
        entries[n] = .{ .cap = .from(bi.untyped.start + i), .ut = .{ .paddr = u.paddr, .size_bits = cast(u6, u.sizeBits) } };
        n += 1;
    }
    var objects: mem.Objects = .{ .cnode = root, .slots = &slots, .untypeds = entries[0..n] };

    // ---- objects of each kind ----
    const kinds = [_]struct { name: []const u8, ty: u64, size: u64 }{
        .{ .name = "endpoints", .ty = t.seL4_EndpointObject, .size = 0 },
        .{ .name = "notifications", .ty = t.seL4_NotificationObject, .size = 0 },
        .{ .name = "tcbs", .ty = t.seL4_TCBObject, .size = 0 },
        .{ .name = "cnodes", .ty = t.seL4_CapTableObject, .size = 4 },
        .{ .name = "frames", .ty = t.seL4_X86_4K, .size = 0 },
    };
    for (kinds) |k| {
        var made: u64 = 0;
        for (0..20) |_| {
            const s = must(k.name, objects.alloc(k.ty, k.size));
            // The kernel's own name for the object in the slot.
            if (sel4.sys.seL4_DebugCapIdentify(s) == 0) {
                print("  FAIL: {s}: empty slot\n", .{k.name});
                failures += 1;
            }
            made += 1;
        }
        expectEq(k.name, made, 20);
    }
    expectErr("an unknown type", objects.alloc(999, 0), error.InvalidArgument);

    // ---- a small untyped, filled exactly ----
    const small_slot = must("small untyped", objects.alloc(t.seL4_UntypedObject, 14));
    var small_entry = [_]mem.Objects.Entry{.{ .cap = .from(small_slot), .ut = .{ .paddr = 0, .size_bits = 14 } }};
    var small: mem.Objects = .{ .cnode = root, .slots = &slots, .untypeds = &small_entry };
    _ = must("endpoint in the small untyped", small.alloc(t.seL4_EndpointObject, 0));
    var frames: u64 = 0;
    while (small.alloc(t.seL4_X86_4K, 0)) |_| frames += 1 else |e| {
        expectErr("then a frame", e, error.OutOfUntyped);
    }
    // After a 16-byte endpoint, frames start at 4 KiB: three fit, and
    // they reach the end, so not even an endpoint is left room: the
    // allocator says so without asking the kernel (a mirror that missed
    // the alignment would think 4080 bytes were free, and ask).
    expectEq("frames in the small untyped", frames, 3);
    expectErr("then an endpoint", small.alloc(t.seL4_EndpointObject, 0), error.OutOfUntyped);
    // The kernel agrees nothing more fits.
    const spare_slot = slots.alloc().?;
    const raw = caps.Untyped.from(small_slot).retype(t.seL4_EndpointObject, 0, root, 0, 0, spare_slot, 1);
    expectErr("the kernel, one more endpoint", if (raw) |_| @as(u64, 0) else |e| e, error.NotEnoughMemory);
    slots.free(spare_slot);
    expectErr("slots exhausted", blk: {
        var tmp_bits = [_]u64{0};
        var tmp: mem.Slots = .init(0x1e00, &tmp_bits);
        for (0..64) |_| _ = tmp.alloc();
        var o: mem.Objects = .{ .cnode = root, .slots = &tmp, .untypeds = entries[0..n] };
        break :blk o.alloc(t.seL4_EndpointObject, 0);
    }, error.OutOfSlots);

    // ---- a heap window across a 1 GiB boundary ----
    var vspace: mem.VSpace = .{ .root = .from(t.seL4_CapInitThreadVSpace), .objects = &objects };
    var backend: mem.FrameBackend = .{ .objects = &objects, .vspace = &vspace };
    // 1 MiB below 0x600040000000: 2 MiB from it need two page tables, two
    // page directories and one PDPT.
    const base: usize = 0x6000_4000_0000 - (1 << 20);
    var heap: mem.Heap = .init(&backend, base, &heap_pages, &heap_spare);
    const a = heap.allocator();
    {
        var list: std.ArrayList(u64) = .empty;
        // Exactly 2 MiB, so the frame and paging-structure counts are known.
        list.ensureTotalCapacityPrecise(a, (2 << 20) / 8) catch {
            print("reserve: out of memory\n  FAIL\n", .{});
            failures += 1;
        };
        for (0..(2 << 20) / 8) |i| list.appendBounded(i *% 0x9e3779b97f4a7c15) catch {
            print("append {d}: out of memory\n  FAIL\n", .{i});
            failures += 1;
            break;
        };
        var ok: u64 = 1;
        for (list.items, 0..) |v, i| {
            if (v != i *% 0x9e3779b97f4a7c15) ok = 0;
        }
        expectEq("list length", list.items.len, (2 << 20) / 8);
        expectEq("list contents intact", ok, 1);
        list.deinit(a);
    }
    expectEq("pdpts made", vspace.pdpts, 1);
    expectEq("page directories made", vspace.pds, 2);
    expectEq("page tables made", vspace.pts, 2);
    expectEq("heap pages mapped after free", heap.top, 0);
    const frames_first = heap.frames_new;
    expectEq("frames taken for 2 MiB", frames_first, 512);
    {
        const again = a.alloc(u8, 1 << 20) catch null;
        if (again) |m| {
            @memset(m, 0x5a);
            expectEq("last byte", m[m.len - 1], 0x5a);
            a.free(m);
        } else {
            print("second allocation failed\n  FAIL\n", .{});
            failures += 1;
        }
    }
    expectEq("new frames for the second allocation", heap.frames_new - frames_first, 0);

    // ---- growing by appends: the list stays at the window's base ----
    {
        var list: std.ArrayList(u32) = .empty;
        for (0..100_000) |i| list.append(a, cast(u32, i)) catch {
            failures += 1;
            break;
        };
        expectEq("grown list at the base", @intFromBool(@intFromPtr(list.items.ptr) == base), 1);
        var sum: u64 = 0;
        for (list.items) |v| sum += v;
        expectEq("grown list sum", sum, 99_999 * 100_000 / 2);
        list.deinit(a);
    }

    // ---- an arena on the heap ----
    {
        var arena: std.heap.ArenaAllocator = .init(a);
        const aa = arena.allocator();
        var total: u64 = 0;
        for (0..1000) |i| {
            const s = std.fmt.allocPrint(aa, "item {d}", .{i}) catch {
                failures += 1;
                break;
            };
            total += s.len;
        }
        expectEq("arena bytes", total, 6 * 10 + 7 * 90 + 8 * 900);
        arena.deinit();
    }
    expectEq("heap pages mapped at the end", heap.top, 0);

    print("ZEL4-ALLOC-END failures={d}\n", .{failures});
    if (failures == 0) print("ZEL4-ALLOC-OK\n", .{});
}
