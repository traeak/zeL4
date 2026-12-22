// SPDX-License-Identifier: BSD-2-Clause
//
// A root task for real machines with an IOMMU (PLAN.md, M9 step 6): has every
// HD Audio controller do DMA, and shows which of it reaches memory. Written
// from Intel's High Definition Audio Specification. No sound is made.
//
// A controller reads commands for its codecs from a ring in memory (CORB) and
// writes their replies to another (RIRB). Each check sends one command, the
// question for the codec's vendor and device ID, with the rings' pages mapped
// for the controller in a different way.
//
// As in dma.zig, nothing is printed between starting the DMA and seeing it
// end, or giving up on it.

const sel4 = @import("sel4.zig");
const cast = @import("sel4").cast;
const c = @import("common.zig");
const dma = @import("dma.zig");
const rt = @import("rt");
const Word = sel4.Word;
const print = c.print;
const slot = c.slot;

pub const panic = rt.panic;

comptime {
    _ = rt; // links in rt's _start
}

/// As main.zig's.
pub const rt_stack_size: usize = 1024 * 1024;

// Registers
const GCTL = 0x08;
const STATESTS = 0x0e;
const CORBLBASE = 0x40;
const CORBUBASE = 0x44;
const CORBWP = 0x48;
const CORBCTL = 0x4c;
const CORBSIZE = 0x4e;
const RIRBLBASE = 0x50;
const RIRBUBASE = 0x54;
const RIRBWP = 0x58;
const RINTCNT = 0x5a;
const RIRBCTL = 0x5c;
const RIRBSIZE = 0x5e;

/// Get parameter 0 (vendor and device ID) of the codec's root node.
const get_id: u32 = 0xf0000;
const filler: Word = 0x1111111111111111;

const corb_addr = dma.base;
const rirb_addr = dma.base + 0x200000;

fn rdtsc() u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("rdtsc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
    );
    return @as(u64, hi) << 32 | lo;
}

/// Cycles: 25 ms or more below 4 GHz.
const patience = 100_000_000;

const Audio = struct {
    /// Only the fields for I/O mappings are used.
    d: dma.Edu,
    corb: dma.Page,
    rirb: dma.Page,
    codec: u4 = 0,
    /// The codec's ID, once it has answered.
    id: u32 = 0,

    fn reg(a: *Audio, comptime T: type, at: usize) *volatile T {
        return @ptrCast(@alignCast(&a.d.regs[at]));
    }

    fn waitReset(a: *Audio, value: u32) bool {
        const start = rdtsc();
        while (a.reg(u32, GCTL).* & 1 != value) if (patience < rdtsc() - start) return false;
        return true;
    }

    /// Stop everything and start again. Returns the codecs found, a bit for
    /// each: 0 also if the controller does not restart.
    fn reset(a: *Audio) u16 {
        a.reg(u8, CORBCTL).* = 0;
        a.reg(u8, RIRBCTL).* = 0;
        a.reg(u32, GCTL).* = a.reg(u32, GCTL).* & ~@as(u32, 1);
        if (!a.waitReset(0)) return 0;
        a.reg(u32, GCTL).* = a.reg(u32, GCTL).* | 1;
        if (!a.waitReset(1)) return 0;
        // Codecs should report within 521 us. Wait longer for the first, then
        // give the others their time.
        var start = rdtsc();
        while (a.reg(u16, STATESTS).* & 0x7fff == 0 and rdtsc() - start < patience) {}
        start = rdtsc();
        while (rdtsc() - start < 10_000_000) {}
        return a.reg(u16, STATESTS).* & 0x7fff;
    }

    /// Send the command with the rings at these I/O addresses. Returns the
    /// word the reply goes to, or null if the command could not be sent,
    /// which must not count as blocked.
    fn ask(a: *Audio, corb: Word, rirb: Word) ?Word {
        for (0..512) |i| a.rirb.mem[i] = filler;
        // After a reset both rings start at entry 1. Commands have 32 bits,
        // replies 64.
        a.corb.mem[0] = @as(Word, @as(u32, a.codec) << 28 | get_id) << 32;
        if (a.reset() >> a.codec & 1 == 0) return null;
        a.reg(u32, CORBLBASE).* = @truncate(corb);
        a.reg(u32, CORBUBASE).* = @truncate(corb >> 32);
        a.reg(u32, RIRBLBASE).* = @truncate(rirb);
        a.reg(u32, RIRBUBASE).* = @truncate(rirb >> 32);
        // 256 entries, where there is a choice.
        for ([_]usize{ CORBSIZE, RIRBSIZE }) |size| {
            const v = a.reg(u8, size).*;
            if (v & 0x40 != 0) a.reg(u8, size).* = v & 0xfc | 2;
        }
        a.reg(u16, RIRBWP).* = 0x8000;
        a.reg(u16, RINTCNT).* = 0xff;
        a.reg(u8, RIRBCTL).* = 2;
        a.reg(u8, CORBCTL).* = 2;
        a.reg(u16, CORBWP).* = 1;
        const start = rdtsc();
        while (a.rirb.mem[1] == filler and rdtsc() - start < patience) {}
        const got = a.rirb.mem[1];
        a.reg(u8, CORBCTL).* = 0;
        a.reg(u8, RIRBCTL).* = 0;
        return got;
    }

    /// `untouched`: not only must the answer not come, nothing may.
    fn blocked(a: *Audio, name: []const u8, corb: Word, rirb: Word, untouched: bool) void {
        const got = a.ask(corb, rirb) orelse return notSent(name);
        const ok = got == filler or (!untouched and @as(u32, @truncate(got)) != a.id);
        print("{s}: {s}\n", .{ name, if (ok) "blocked" else "arrived" });
        if (!ok) fail();
    }

    fn answered(a: *Audio, name: []const u8) void {
        const id: u32 = @truncate(a.ask(corb_addr, rirb_addr) orelse return notSent(name));
        const ok = id != 0 and id != 0xffffffff and id != @as(u32, @truncate(filler)) and (a.id == 0 or id == a.id);
        print("{s}: {s}\n", .{ name, if (ok) "arrived" else "blocked" });
        if (!ok) return fail();
        a.id = id;
    }
};

fn notSent(name: []const u8) void {
    print("{s}: the codec did not come back from a reset\n", .{name});
    fail();
}

fn fail() void {
    print("  FAIL\n", .{});
    c.failures += 1;
}

/// A page the CPU and the controller agree on even if the controller's DMA
/// does not look in the CPU's caches.
fn sharedPage() dma.Page {
    const page = dma.pageWith(c.ut, 3);
    var at: usize = 0;
    while (at < 512) : (at += 8) asm volatile ("clflush (%[p])"
        :
        : [p] "r" (&page.mem[at]),
        : .{ .memory = true });
    asm volatile ("mfence" ::: .{ .memory = true });
    return page;
}

fn isDeviceMemory(paddr: Word) bool {
    const n = c.bi.untyped.end - c.bi.untyped.start;
    for (c.bi.untypedList[0..n]) |u| {
        if (u.isDevice != 0 and u.paddr <= paddr and paddr - u.paddr < @as(Word, 1) << cast(u6, u.sizeBits)) return true;
    }
    return false;
}

/// For the end: the first controllers' lines may have left the screen.
const Result = struct { dev: Word, fun: Word, id: u32, failures: u32 };
var results: [4]Result = undefined;
var tested: Word = 0;
var seen: Word = 0;

fn controller(dev: Word, fun: Word) void {
    const at = fun << 8;
    var bar = dma.configRead(dev, at | 0x10);
    if (bar & 6 == 4) bar |= dma.configRead(dev, at | 0x14) << 32;
    bar &= ~@as(Word, 0xf);
    print("audio at {x}:{x}.{x}\n", .{ dev >> 5, dev & 31, fun });
    if (bar == 0 or !isDeviceMemory(bar)) {
        print("no untyped for its registers at {x}: skipped\n", .{bar});
        return;
    }
    // Memory space and bus master, no interrupt.
    dma.configWrite(dev, at | 4, dma.configRead(dev, at | 4) & 0xffff | 0x406);

    const n = seen;
    seen += 1;
    var a: Audio = .{
        .d = .{
            .regs = @ptrCast(dma.mapCPU(dma.deviceFrame(bar), 3)),
            .dev = dev,
            .fun = fun,
            .space = slot(10 + n),
            .tables = slot(400 + 80 * n),
        },
        .corb = sharedPage(),
        .rirb = sharedPage(),
    };
    const codecs = a.reset();
    if (codecs == 0) {
        print("no codec: skipped\n", .{});
        return;
    }
    a.codec = cast(u4, @ctz(codecs));
    const failures = c.failures;
    dma.mint(&a.d, 5 + n);

    // The physical addresses are where the DMA would go without an IOMMU.
    a.blocked("no tables", dma.physical(a.corb), dma.physical(a.rirb), true);
    _ = dma.map(&a.d, a.corb, dma.rw, corb_addr);
    _ = dma.map(&a.d, a.rirb, dma.rw, rirb_addr);
    a.answered("both pages mapped");
    print("the codec's id is {x}\n", .{a.id});
    a.blocked("their physical addresses", dma.physical(a.corb), dma.physical(a.rirb), true);
    dma.unmap(a.rirb);
    a.blocked("reply page unmapped", corb_addr, rirb_addr, true);
    _ = dma.map(&a.d, a.rirb, dma.r_only, rirb_addr);
    a.blocked("reply page read-only", corb_addr, rirb_addr, true);
    dma.unmap(a.rirb);
    _ = dma.map(&a.d, a.rirb, dma.rw, rirb_addr);
    dma.unmap(a.corb);
    a.blocked("command page unmapped", corb_addr, rirb_addr, false);
    _ = dma.map(&a.d, a.corb, dma.r_only, corb_addr);
    a.answered("command page read-only");
    dma.delete(a.rirb.io);
    a.blocked("reply page's cap deleted", corb_addr, rirb_addr, true);
    _ = a.reset();
    results[tested] = .{ .dev = dev, .fun = fun, .id = a.id, .failures = c.failures - failures };
    tested += 1;
}

pub fn main(bi: *const c.BootInfo) void {
    print("ZEL4-HDA-BEGIN\n", .{});
    if (!dma.setUpCpu(bi)) return;
    for (0..256 * 32) |dev| {
        if (dma.configRead(dev, 0) & 0xffff == 0xffff) continue;
        const functions: Word = if (dma.configRead(dev, 0xc) >> 16 & 0x80 != 0) 8 else 1;
        for (0..functions) |fun| {
            if (dma.configRead(dev, fun << 8) & 0xffff == 0xffff) continue;
            if (dma.configRead(dev, fun << 8 | 8) >> 16 == 0x0403 and seen < 4) controller(dev, fun);
        }
    }
    for (results[0..tested]) |r| print("audio at {x}:{x}.{x}: codec {x}, failures={d}\n", .{ r.dev >> 5, r.dev & 31, r.fun, r.id, r.failures });
    print("ZEL4-HDA-END tested={d} failures={d}\n", .{ tested, c.failures });
    if (tested != 0 and c.failures == 0) print("ZEL4-HDA-OK\n", .{});
}
