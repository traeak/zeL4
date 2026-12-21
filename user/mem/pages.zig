// SPDX-License-Identifier: BSD-2-Clause
//
// A page allocator over a window of virtual address space (M10 step 2), a
// std.mem.Allocator. Allocations are whole 4 KiB pages, mapped on demand
// from frames the backend provides. The window grows upward from its
// base; freed pages are unmapped and their frames kept for reuse, and a
// free at the top lowers the top again. Pages below the top that are freed
// leave a hole that later allocations do not fill: put a general-purpose
// allocator (std.heap.ArenaAllocator, ...) on top for small objects.
//
// The bookkeeping is generic over a backend, so it has host tests with a
// recording one. Single-threaded.
//
// A Backend is a pointer to a type with
//     fn newFrame(self) ?Frame            a frame never mapped, or null
//     fn map(self, Frame, vaddr) bool     map it at vaddr (paging
//                                         structures made as needed)
//     fn unmap(self, Frame) void
// where Frame is a word (a frame cap).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const page_size = 4096;

pub fn PageAllocator(comptime Backend: type) type {
    return struct {
        const Self = @This();
        pub const Frame = u64;

        backend: Backend,
        base: usize,
        /// The frame mapped at each page of the window, or 0.
        pages: []Frame,
        /// Pages below this index may be mapped; none above.
        top: usize = 0,
        /// Frames unmapped by free, for the next allocations.
        spare: []Frame,
        spare_n: usize = 0,
        /// Frames taken from the backend (not from spare).
        frames_new: usize = 0,

        /// `pages` decides the window's size (one entry per page);
        /// `spare` how many unmapped frames are kept.
        pub fn init(backend: Backend, base: usize, pages: []Frame, spare: []Frame) Self {
            std.debug.assert(base % page_size == 0);
            @memset(pages, 0);
            return .{ .backend = backend, .base = base, .pages = pages, .spare = spare };
        }

        pub fn allocator(self: *Self) Allocator {
            return .{ .ptr = self, .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            } };
        }

        fn pagesFor(len: usize) usize {
            return (len + page_size - 1) / page_size;
        }

        fn frame(self: *Self) ?Frame {
            if (0 < self.spare_n) {
                self.spare_n -= 1;
                return self.spare[self.spare_n];
            }
            const f = self.backend.newFrame() orelse return null;
            self.frames_new += 1;
            return f;
        }

        fn release(self: *Self, f: Frame) void {
            self.backend.unmap(f);
            if (self.spare_n < self.spare.len) {
                self.spare[self.spare_n] = f;
                self.spare_n += 1;
            }
            // Otherwise the frame is dropped: its memory stays retyped and
            // unused until its untyped is revoked.
        }

        /// Map pages [first, first + n); on failure, unmap what was mapped.
        fn mapRange(self: *Self, first: usize, n: usize) bool {
            for (0..n) |k| {
                const i = first + k;
                const f = self.frame() orelse {
                    self.unmapRange(first, k);
                    return false;
                };
                if (!self.backend.map(f, self.base + i * page_size)) {
                    // Never mapped: keep it for the next try.
                    if (self.spare_n < self.spare.len) {
                        self.spare[self.spare_n] = f;
                        self.spare_n += 1;
                    }
                    self.unmapRange(first, k);
                    return false;
                }
                self.pages[i] = f;
            }
            return true;
        }

        fn unmapRange(self: *Self, first: usize, n: usize) void {
            for (first..first + n) |i| {
                if (self.pages[i] != 0) {
                    self.release(self.pages[i]);
                    self.pages[i] = 0;
                }
            }
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const at = alignment.max(.fromByteUnits(page_size)).forward(self.base + self.top * page_size);
            const first = (at - self.base) / page_size;
            const n = pagesFor(len);
            if (self.pages.len < first or self.pages.len - first < n) return null;
            if (!self.mapRange(first, n)) return null;
            self.top = first + n;
            return @ptrFromInt(self.base + first * page_size);
        }

        fn index(self: *Self, memory: []u8) usize {
            return (@intFromPtr(memory.ptr) - self.base) / page_size;
        }

        fn resize(ctx: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const first = self.index(memory);
            const old_n = pagesFor(memory.len);
            const new_n = pagesFor(new_len);
            if (new_n <= old_n) {
                self.unmapRange(first + new_n, old_n - new_n);
                if (self.top == first + old_n) self.top = first + new_n;
                return true;
            }
            // Growing in place only at the top of the window.
            if (self.top != first + old_n) return false;
            if (self.pages.len - first < new_n) return false;
            if (!self.mapRange(first + old_n, new_n - old_n)) return false;
            self.top = first + new_n;
            return true;
        }

        fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret: usize) ?[*]u8 {
            return if (resize(ctx, memory, alignment, new_len, ret)) memory.ptr else null;
        }

        fn free(ctx: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const first = self.index(memory);
            const n = pagesFor(memory.len);
            self.unmapRange(first, n);
            if (self.top == first + n) {
                // Lower the top past this and any hole below it.
                var t = first;
                while (0 < t and self.pages[t - 1] == 0) t -= 1;
                self.top = t;
            }
        }
    };
}

// ---- host tests ----

/// Records mappings; frames are numbered from 1, so 0 means none.
const TestBackend = struct {
    next: u64 = 1,
    limit: u64 = 1000,
    mapped: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    maps: usize = 0,
    unmaps: usize = 0,
    fail_map_at: ?usize = null,

    fn newFrame(b: *TestBackend) ?u64 {
        if (b.limit < b.next) return null;
        b.next += 1;
        return b.next - 1;
    }
    fn map(b: *TestBackend, f: u64, vaddr: usize) bool {
        if (b.fail_map_at) |v| if (v == vaddr) return false;
        std.debug.assert(!b.mapped.contains(f));
        b.mapped.put(std.testing.allocator, f, vaddr) catch return false;
        b.maps += 1;
        return true;
    }
    fn unmap(b: *TestBackend, f: u64) void {
        std.debug.assert(b.mapped.remove(f));
        b.unmaps += 1;
    }
};

const TestPA = PageAllocator(*TestBackend);
/// The window is real memory on the host (Allocator writes to what it
/// returns in safe builds); the backend only records.
/// Aligned to 16 pages, so that the tests know where aligned blocks go.
fn window(n: usize) ![]align(16 * page_size) u8 {
    return std.testing.allocator.alignedAlloc(u8, .fromByteUnits(16 * page_size), n * page_size);
}

test "pages: alloc, grow at the top, free, reuse frames" {
    var be: TestBackend = .{};
    defer be.mapped.deinit(std.testing.allocator);
    var pages: [64]u64 = undefined;
    var spare: [64]u64 = undefined;
    const win = try window(pages.len);
    defer std.testing.allocator.free(win);
    const test_base = @intFromPtr(win.ptr);
    var pa: TestPA = .init(&be, test_base, &pages, &spare);
    const a = pa.allocator();

    const x = try a.alloc(u8, 5000); // 2 pages
    try std.testing.expectEqual(@as(usize, test_base), @intFromPtr(x.ptr));
    try std.testing.expectEqual(@as(usize, 2), be.maps);
    const y = try a.alloc(u8, 1); // 1 page, after x
    try std.testing.expectEqual(@as(usize, test_base + 2 * page_size), @intFromPtr(y.ptr));
    // x is not at the top: it cannot grow in place.
    try std.testing.expect(!a.resize(x, 3 * page_size));
    // y can.
    try std.testing.expect(a.resize(y, 3 * page_size));
    try std.testing.expectEqual(@as(usize, 5), be.mapped.count());
    a.free(y.ptr[0 .. 3 * page_size]);
    try std.testing.expectEqual(@as(usize, 2), pa.top);
    a.free(x);
    try std.testing.expectEqual(@as(usize, 0), pa.top);
    try std.testing.expectEqual(@as(usize, 0), be.mapped.count());
    // The five frames come back before any new one.
    const z = try a.alloc(u8, 5 * page_size);
    try std.testing.expectEqual(@as(usize, 5), pa.frames_new);
    a.free(z);
}

test "pages: alignment, the window's end, and a failed map" {
    var be: TestBackend = .{};
    defer be.mapped.deinit(std.testing.allocator);
    var pages: [8]u64 = undefined;
    var spare: [8]u64 = undefined;
    const win = try window(pages.len);
    defer std.testing.allocator.free(win);
    const test_base = @intFromPtr(win.ptr);
    var pa: TestPA = .init(&be, test_base, &pages, &spare);
    const a = pa.allocator();
    const one = try a.alloc(u8, 1);
    const big = try a.alignedAlloc(u8, .fromByteUnits(4 * page_size), page_size);
    try std.testing.expectEqual(test_base + 4 * page_size, @intFromPtr(big.ptr));
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, pages.len * page_size));
    // A map failing half-way leaves nothing mapped.
    be.fail_map_at = test_base + 6 * page_size;
    const before = be.mapped.count();
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 3 * page_size));
    try std.testing.expectEqual(before, be.mapped.count());
    a.free(big);
    a.free(one);
    try std.testing.expectEqual(@as(usize, 0), be.mapped.count());
}

test "pages: as an ArrayList's allocator" {
    var be: TestBackend = .{};
    defer be.mapped.deinit(std.testing.allocator);
    var pages: [64]u64 = undefined;
    var spare: [64]u64 = undefined;
    const win = try window(pages.len);
    defer std.testing.allocator.free(win);
    const test_base = @intFromPtr(win.ptr);
    var pa: TestPA = .init(&be, test_base, &pages, &spare);
    const a = pa.allocator();
    var mem = try a.alloc(u8, page_size);
    var len: usize = page_size;
    while (len < 40 * page_size) : (len *= 2) {
        mem = a.remap(mem, len * 2) orelse return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(usize, test_base), @intFromPtr(mem.ptr));
    a.free(mem);
    try std.testing.expectEqual(@as(usize, 0), be.mapped.count());
}
