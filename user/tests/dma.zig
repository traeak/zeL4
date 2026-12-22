// SPDX-License-Identifier: BSD-2-Clause
//
// The root task of the DMA checks (IOMMU configuration only): drives two of
// QEMU's "edu" PCI devices, written from its description (QEMU's
// specs/edu), and shows which of their DMA reaches memory.
//
// Each device has a 4 KiB buffer that only its DMA can reach. A page that is
// always mapped for the device, the stage, is used to load and read it.
//
// The kernel reports a refused DMA from the IOMMU's interrupt, so nothing
// may be printed between starting a transfer and seeing it end. The lines
// printed here say nothing of the kind of IOMMU or its number of table
// levels.
//
// Nothing here depends on what an I/O page table holds when it is mapped
// again, where zeL4 and the reference differ: see dma_clear.zig, which uses
// this file.

const sel4 = @import("sel4.zig");
const cast = @import("sel4").cast;
const c = @import("common.zig");
const rt = @import("rt");
const Word = sel4.Word;
const Msg = sel4.Msg;
const print = c.print;
const check = c.check;
const root = c.root;
const depth = c.depth;
const slot = c.slot;

pub const panic = rt.panic;

comptime {
    _ = rt; // links in rt's _start
}

/// As main.zig's.
pub const rt_stack_size: usize = 1024 * 1024;

const vs = sel4.CapInitThreadVSpace;
const w_only: Word = 1;
pub const r_only: Word = 2;
pub const rw: Word = 3;

/// I/O addresses. The stage is in another last-level table than base.
pub const stage_addr: Word = 0x4000000;
pub const base: Word = 0x8000000;
/// Needs tables of its own, and the edu option dma_mask.
const high: Word = 0x5040000000;

/// Where the CPU sees the registers and the pages.
const vaddr: Word = 0x8000000000;

// ---- PCI configuration space ----

const pci_ports = slot(0);

fn configAddress(dev: Word, reg: Word) void {
    check("config address", sel4.invoke(pci_ports, .X86IOPortOut32, &.{ 0xcf8, 0x80000000 | dev << 11 | reg }, &.{}));
}

/// `dev` is bus << 5 | device, `reg` function << 8 | register.
pub fn configRead(dev: Word, reg: Word) Word {
    configAddress(dev, reg);
    return sel4.invoke(pci_ports, .X86IOPortIn32, &.{0xcfc}, &.{}).mr[0];
}

pub fn configWrite(dev: Word, reg: Word, v: Word) void {
    configAddress(dev, reg);
    check("config write", sel4.invoke(pci_ports, .X86IOPortOut32, &.{ 0xcfc, v }, &.{}));
}

// ---- pages ----

pub const Page = struct {
    /// The cap to map for a device; the CPU's mapping has its own copy.
    io: Word,
    mem: [*]volatile Word,
};

var pages: Word = 0;

/// Map a frame cap for the CPU, at the next address.
pub fn mapCPU(frame: Word, attr: Word) [*]volatile Word {
    const at = vaddr + pages * 0x1000;
    pages += 1;
    check("map for the cpu", sel4.invoke(frame, .X86PageMap, &.{ at, rw, attr }, &.{vs}));
    return @ptrFromInt(at);
}

pub fn pageFrom(ut: Word) Page {
    return pageWith(ut, 0);
}

/// `attr` is how the CPU maps it: 3 for uncached.
pub fn pageWith(ut: Word, attr: Word) Page {
    const io = slot(200 + 2 * pages);
    check("retype page", sel4.untypedRetype(ut, sel4.X86_4K, 0, root, 0, 0, io, 1));
    check("copy page", sel4.cnodeCopy(root, io + 1, depth, root, io, depth, sel4.AllRights));
    return .{ .io = io, .mem = mapCPU(io + 1, attr) };
}

pub fn newPage() Page {
    return pageFrom(c.ut);
}

/// Device untypeds that deviceFrame has split off and not used.
const Piece = struct { cap: Word, paddr: Word, bits: u6 };
var pieces: [256]Piece = undefined;
var n_pieces: usize = 0;
/// Splitting takes two slots for each bit of the untyped's size above 12.
var next_piece: Word = slot(720);

fn within(paddr: Word, start: Word, bits: u6) bool {
    return start <= paddr and paddr - start < @as(Word, 1) << bits;
}

/// The device untyped paddr is in, taken off the list if it is a piece.
fn deviceUntyped(paddr: Word) Piece {
    for (pieces[0..n_pieces]) |*p| {
        if (!within(paddr, p.paddr, p.bits)) continue;
        const piece = p.*;
        n_pieces -= 1;
        p.* = pieces[n_pieces];
        return piece;
    }
    const n = c.bi.untyped.end - c.bi.untyped.start;
    for (c.bi.untypedList[0..n], 0..) |u, i| {
        if (u.isDevice != 0 and within(paddr, u.paddr, cast(u6, u.sizeBits)))
            return .{ .cap = c.bi.untyped.start + i, .paddr = u.paddr, .bits = cast(u6, u.sizeBits) };
    }
    @panic("no device untyped for the registers");
}

/// A frame of device memory: split the untyped it is in until it is a page.
pub fn deviceFrame(paddr: Word) Word {
    var p = deviceUntyped(paddr);
    while (12 < p.bits) {
        const bits = p.bits - 1;
        check("split device untyped", sel4.untypedRetype(p.cap, sel4.UntypedObject, bits, root, 0, 0, next_piece, 2));
        const upper = paddr >> bits & 1;
        pieces[n_pieces] = .{ .cap = next_piece + (1 - upper), .paddr = p.paddr + ((1 - upper) << bits), .bits = bits };
        n_pieces += 1;
        p = .{ .cap = next_piece + upper, .paddr = p.paddr + (upper << bits), .bits = bits };
        next_piece += 2;
    }
    check("retype device frame", sel4.untypedRetype(p.cap, sel4.X86_4K, 0, root, 0, 0, next_piece, 1));
    next_piece += 1;
    return next_piece - 1;
}

// ---- the device ----

const buffer: Word = 0x40000;
const filler: Word = 0x1111111111111111;
/// A different word for each transfer.
var last_value: Word = 0xabcd000000000000;

fn newValue() Word {
    last_value += 1;
    return last_value;
}

pub const Edu = struct {
    regs: [*]volatile u8,
    /// Bus << 5 | device.
    dev: Word,
    fun: Word = 0,
    space: Word,
    /// This device's first slot for I/O page tables.
    tables: Word,
    stage: Page = undefined,
    loaded: Word = 0,
    secret: Word = 0,

    fn reg32(d: *Edu, at: Word) *volatile u32 {
        return @ptrCast(@alignCast(&d.regs[at]));
    }

    fn reg64(d: *Edu, at: Word) *volatile u64 {
        return @ptrCast(@alignCast(&d.regs[at]));
    }

    /// One transfer, start to end.
    fn transfer(d: *Edu, src: Word, dst: Word, len: Word, command: u32) void {
        d.reg64(0x80).* = src;
        d.reg64(0x88).* = dst;
        d.reg64(0x90).* = len;
        d.reg32(0x98).* = command;
        while (d.reg32(0x98).* & 1 != 0) {}
    }

    fn toDevice(d: *Edu, addr: Word, len: Word) void {
        d.transfer(addr, buffer, len, 1);
    }

    pub fn fromDevice(d: *Edu, addr: Word, len: Word) void {
        d.transfer(buffer, addr, len, 3);
    }

    /// Put a new word in the device's buffer.
    pub fn load(d: *Edu) void {
        d.loadWord(newValue());
    }

    pub fn loadWord(d: *Edu, v: Word) void {
        d.loaded = v;
        d.stage.mem[0] = v;
        d.toDevice(stage_addr, 8);
    }

    /// The device writes what was loaded to addr, which is (or was) page.
    pub fn write(d: *Edu, name: []const u8, addr: Word, page: Page, want: bool) void {
        page.mem[0] = filler;
        d.fromDevice(addr, 8);
        result(name, "write", page.mem[0], d.loaded, filler, want);
    }

    /// The device reads page at addr.
    pub fn read(d: *Edu, addr: Word, page: Page) void {
        d.secret = newValue();
        page.mem[0] = d.secret;
        d.toDevice(addr, 8);
    }

    /// Whether the last read got the page's word.
    pub fn got(d: *Edu, name: []const u8, want: bool) void {
        d.stage.mem[0] = filler;
        d.fromDevice(stage_addr, 8);
        const v = d.stage.mem[0];
        if (v == filler) {
            print("{s}: the stage was not written\n  FAIL\n", .{name});
            c.failures += 1;
            return;
        }
        arrived(name, "read", v == d.secret, want);
    }

    /// Both directions.
    pub fn both(d: *Edu, name: []const u8, addr: Word, page: Page, write_ok: bool, read_ok: bool) void {
        d.load();
        d.write(name, addr, page, write_ok);
        d.read(addr, page);
        d.got(name, read_ok);
    }
};

fn arrived(name: []const u8, way: []const u8, did: bool, want: bool) void {
    print("{s}: {s} {s}\n", .{ name, way, if (did) "arrived" else "blocked" });
    if (did != want) {
        print("  FAIL\n", .{});
        c.failures += 1;
    }
}

fn result(name: []const u8, way: []const u8, now: Word, value: Word, before: Word, want: bool) void {
    if (now != value and now != before) {
        print("{s}: {s} left {x}\n  FAIL\n", .{ name, way, now });
        c.failures += 1;
    } else arrived(name, way, now == value, want);
}

// ---- I/O mappings ----

pub fn mint(d: *Edu, domain: Word) void {
    check("mint iospace", sel4.cnodeMint(root, d.space, depth, root, sel4.CapIOSpace, depth, sel4.AllRights, domain << 16 | d.dev << 3 | d.fun));
}

pub fn delete(s: Word) void {
    check("delete", sel4.cnodeDelete(root, s, depth));
}

pub fn mapPT(table: Word, d: *Edu, addr: Word) void {
    check("map io page table", sel4.invoke(table, .X86IOPageTableMap, &.{addr}, &.{d.space}));
}

pub fn unmapPT(table: Word) void {
    check("unmap io page table", sel4.invoke(table, .X86IOPageTableUnmap, &.{}, &.{}));
}

fn tryMap(d: *Edu, page: Page, rights: Word, addr: Word) Msg {
    return sel4.invoke(page.io, .X86PageMapIO, &.{ rights, addr }, &.{d.space});
}

pub fn unmap(page: Page) void {
    check("unmap page", sel4.invoke(page.io, .X86PageUnmap, &.{}, &.{}));
}

/// Map page for the device, with the tables that takes. Returns the last
/// table it made (0: none).
pub fn map(d: *Edu, page: Page, rights: Word, addr: Word) Word {
    var last: Word = 0;
    for (0..6) |_| {
        const m = tryMap(d, page, rights, addr);
        if (m.info.label != sel4.FailedLookup) {
            check("map io", m);
            return last;
        }
        last = newTable(d);
        mapPT(last, d, addr);
    }
    @panic("too many table levels");
}

pub fn newTable(d: *Edu) Word {
    const table = d.tables;
    d.tables += 1;
    check("retype io page table", c.retypeAt(sel4.X86_IOPageTableObject, 0, table));
    return table;
}

// ---- the checks ----

pub fn main(bi: *const c.BootInfo) void {
    print("ZEL4-DMA-BEGIN\n", .{});
    const devices = setUp(bi) orelse return;
    const a = &devices[0];
    const b = &devices[1];
    nothingMapped(a);
    rightsAndUnmap(a);
    tables(a);
    twoDevices(a, b);

    print("ZEL4-DMA-END failures={d}\n", .{c.failures});
    if (c.failures == 0) print("ZEL4-DMA-OK\n", .{});
}

var edus: [2]Edu = undefined;

/// Find the devices and map their registers.
pub fn setUp(bi: *const c.BootInfo) ?*[2]Edu {
    if (!setUpCpu(bi)) return null;
    var found: usize = 0;
    for (0..32) |dev| {
        if (found == edus.len or configRead(dev, 0) != 0x11e81234) continue;
        // Memory space and bus master.
        configWrite(dev, 4, configRead(dev, 4) & 0xffff | 6);
        const bar = configRead(dev, 0x10) & ~@as(Word, 0xf);
        const regs = mapCPU(deviceFrame(bar), 3);
        edus[found] = .{ .regs = @volatileCast(@as([*]volatile u8, @ptrCast(regs))), .dev = dev, .space = slot(10 + found), .tables = slot(400 + 100 * found) };
        print("edu at 0:{x}.0, identification {x}\n", .{ dev, edus[found].reg32(0).* });
        found += 1;
    }
    if (found != edus.len) @panic("two edu devices needed");
    return &edus;
}

/// What any device needs: the test untyped, the PCI ports, and tables for the
/// CPU's mappings. False without an IOMMU.
pub fn setUpCpu(bi: *const c.BootInfo) bool {
    c.bi = bi;
    c.findUntyped();
    if (sel4.capIdentify(sel4.CapIOSpace) == 0) {
        // The devices would reach all of memory.
        print("no IOMMU\n", .{});
        return false;
    }

    check("pci ports", sel4.invoke(sel4.CapIOPortControl, .X86IOPortControlIssue, &.{ 0xcf8, 0xcff, pci_ports, depth }, &.{root}));
    inline for (.{ sel4.X86_PDPTObject, sel4.X86_PageDirectoryObject, sel4.X86_PageTableObject }, .{ .X86PDPTMap, .X86PageDirectoryMap, .X86PageTableMap }, 1..) |ty, label, i| {
        check("retype cpu table", c.retypeAt(ty, 0, slot(i)));
        check("map cpu table", sel4.invoke(slot(i), label, &.{ vaddr, 0 }, &.{vs}));
    }
    return true;
}

/// Before the device has any table, and then the stage. The address is the
/// page's physical one, which is where DMA would go without an IOMMU.
fn nothingMapped(d: *Edu) void {
    const page = newPage();
    const addr = physical(page);
    d.stage = newPage();
    mint(d, 5);
    page.mem[0] = filler;
    d.fromDevice(addr, 8);
    arrived("no tables", "write", page.mem[0] != filler, false);
    d.read(addr, page);
    _ = map(d, d.stage, rw, stage_addr);
    d.got("no tables", false);
    d.load();
    d.secret = d.loaded;
    d.got("stage", true);
}

fn rightsAndUnmap(d: *Edu) void {
    const page = newPage();
    const other = newPage();
    _ = map(d, page, rw, base);
    d.both("read-write page", base, page, true, true);
    d.both("the address after it", base + 0x1000, page, false, false);
    d.both("the page's physical address", physical(page), page, false, false);

    // All of a page, and a transfer into an unmapped page.
    for (0..512) |i| d.stage.mem[i] = newValue();
    for (0..512) |i| page.mem[i] = filler;
    d.toDevice(stage_addr, 4096);
    d.fromDevice(base, 4096);
    var same: usize = 0;
    for (0..512) |i| same += @intFromBool(page.mem[i] == d.stage.mem[i]);
    print("whole page: {d} words\n", .{same});
    if (same != 512) c.failures += 1;
    for (0..512) |i| page.mem[i] = filler;
    d.fromDevice(base + 0xff8, 16);
    same = 0;
    for (0..512) |i| same += @intFromBool(page.mem[i] != filler);
    print("over the page's end: {d} word\n", .{same});
    if (same != 1) c.failures += 1;

    unmap(page);
    d.both("unmapped", base, page, false, false);
    _ = map(d, other, rw, base);
    d.both("another page there", base, other, true, true);
    d.load();
    d.write("the first page", base, page, false);
    unmap(other);

    _ = map(d, page, r_only, base);
    d.both("read-only", base, page, false, true);
    unmap(page);
    _ = map(d, page, w_only, base);
    d.both("write-only", base, page, true, false);
    unmap(page);

    _ = map(d, page, rw, high);
    d.both("high address", high, page, true, true);
    unmap(page);
    d.both("high address unmapped", high, page, false, false);

    _ = map(d, page, rw, base);
    d.both("mapped again", base, page, true, true);
    delete(page.io);
    d.both("frame cap deleted", base, page, false, false);

    // Revoke the untyped: the frame goes, with the CPU's mapping; a new one
    // in the same memory shows whether the device still writes there.
    const ut = slot(20);
    check("retype untyped", c.retypeAt(sel4.UntypedObject, 12, ut));
    const revoked = pageFrom(ut);
    _ = map(d, revoked, rw, base);
    d.both("from an untyped", base, revoked, true, true);
    d.load();
    check("revoke", sel4.cnodeRevoke(root, ut, depth));
    const again = pageFrom(ut);
    d.write("untyped revoked", base, again, false);
}

pub fn physical(page: Page) Word {
    return sel4.invoke(page.io, .X86PageGetAddress, &.{}, &.{}).mr[0];
}

/// Tables and the IOSpace cap taken away and given back.
fn tables(d: *Edu) void {
    // The address has a last-level table of its own.
    const addr = base + 0x200000;
    const page = newPage();
    const table = map(d, page, rw, addr);
    d.both("under its own table", addr, page, true, true);
    unmapPT(table);
    d.both("table unmapped", addr, page, false, false);
    mapPT(table, d, addr);
    unmap(page);
    _ = map(d, page, rw, addr);
    d.both("table and page mapped again", addr, page, true, true);
    delete(table);
    d.both("table deleted", addr, page, false, false);
    unmap(page);
    _ = map(d, page, rw, addr);
    d.both("under a new table", addr, page, true, true);

    // Without the IOSpace cap the device has no tables at all.
    d.load();
    delete(d.space);
    d.write("iospace deleted", addr, page, false);
    d.read(addr, page);
    mint(d, 6);
    unmap(d.stage);
    _ = map(d, d.stage, rw, stage_addr);
    d.got("iospace deleted", false);
    d.both("new iospace", addr, page, false, false);
    unmap(page);
    _ = map(d, page, rw, addr);
    d.both("new iospace, mapped", addr, page, true, true);
    unmap(page);
}

/// The same address for two devices.
fn twoDevices(a: *Edu, b: *Edu) void {
    const pa = newPage();
    const pb = newPage();
    b.stage = newPage();
    mint(b, 7);
    _ = map(b, b.stage, rw, stage_addr);
    _ = map(a, pa, rw, base);
    a.both("first device", base, pa, true, true);
    b.both("second device, not mapped", base, pa, false, false);
    _ = map(b, pb, rw, base);
    b.both("second device", base, pb, true, true);
    b.load();
    b.write("second device to the first's page", base, pa, false);
    a.both("first device again", base, pa, true, true);
    unmap(pa);
    a.both("first device unmapped", base, pa, false, false);
    b.both("second device still", base, pb, true, true);
    unmap(pb);
}
