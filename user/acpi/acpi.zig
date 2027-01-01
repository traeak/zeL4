// SPDX-License-Identifier: BSD-2-Clause
//
// ACPI tables (M11 step 2), written from the ACPI specification and, for
// MCFG, the PCI Firmware Specification: the RSDP, the root table it points
// at, the other tables by signature, and what MCFG and MADT say.
//
// The tables are the firmware's: every length and address in them is
// checked before use, and whatever they hold, the answer is a value or an
// error. Fields are read byte by byte, since nothing in ACPI is aligned.
// AML (DSDT, SSDT) is not interpreted.
//
// The parser works on bytes. Tables reaches memory through a Mapper, a
// type with
//     const Error
//     fn map(self, paddr: u64, len: u64) Error![]const u8
// which returns exactly len bytes that stay readable. Has host tests.

const std = @import("std");

pub const Error = error{
    /// The bytes end before the structure does.
    Truncated,
    BadSignature,
    BadChecksum,
    /// A length smaller than the structure, or absurdly large.
    BadLength,
    /// A field with a value the specification does not allow.
    BadValue,
};

fn int(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

fn sum(bytes: []const u8) u8 {
    var s: u8 = 0;
    for (bytes) |b| s +%= b;
    return s;
}

/// Where the root table is, and which kind.
pub const Root = struct {
    paddr: u64,
    /// Bytes per entry: 4 in an RSDT, 8 in an XSDT.
    entry_size: u8,

    pub fn signature(r: Root) *const [4]u8 {
        return if (r.entry_size == 8) "XSDT" else "RSDT";
    }
};

/// Read an RSDP. From revision 2 on it has a length and an XSDT address,
/// which is preferred; bytes after a revision 0 one (20 bytes) are ignored.
pub fn parseRsdp(bytes: []const u8) Error!Root {
    if (bytes.len < 20) return error.Truncated;
    if (!std.mem.eql(u8, bytes[0..8], "RSD PTR ")) return error.BadSignature;
    if (sum(bytes[0..20]) != 0) return error.BadChecksum;
    if (2 <= bytes[15]) {
        if (bytes.len < 36) return error.Truncated;
        const len = int(u32, bytes, 20);
        if (len < 36) return error.BadLength;
        if (bytes.len < len) return error.Truncated;
        if (sum(bytes[0..len]) != 0) return error.BadChecksum;
        const xsdt = int(u64, bytes, 24);
        if (xsdt != 0) return .{ .paddr = xsdt, .entry_size = 8 };
    }
    const rsdt = int(u32, bytes, 16);
    if (rsdt == 0) return error.BadValue;
    return .{ .paddr = rsdt, .entry_size = 4 };
}

pub const header_len = 36;
/// More than any real table; a length above it is a broken one.
pub const max_len = 16 << 20;

pub const Header = struct {
    signature: [4]u8,
    len: u32,
    revision: u8,
};

/// Read a table's header. Says nothing of the checksum, which is the whole
/// table's.
pub fn parseHeader(bytes: []const u8) Error!Header {
    if (bytes.len < header_len) return error.Truncated;
    const len = int(u32, bytes, 4);
    if (len < header_len or max_len < len) return error.BadLength;
    return .{ .signature = bytes[0..4].*, .len = len, .revision = bytes[8] };
}

/// Check a whole table: its signature, length and checksum. Returns it
/// without what may follow it in `bytes`.
pub fn checkTable(bytes: []const u8, signature: *const [4]u8) Error![]const u8 {
    const h = try parseHeader(bytes);
    if (!std.mem.eql(u8, &h.signature, signature)) return error.BadSignature;
    if (bytes.len < h.len) return error.Truncated;
    if (sum(bytes[0..h.len]) != 0) return error.BadChecksum;
    return bytes[0..h.len];
}

/// The tables a machine has.
pub fn Tables(comptime Mapper: type) type {
    return struct {
        const Self = @This();
        pub const AnyError = Error || Mapper.Error;

        mapper: Mapper,
        /// The checked RSDT or XSDT.
        root: []const u8,
        entry_size: u8,

        pub fn init(mapper: Mapper, rsdp: []const u8) AnyError!Self {
            const r = try parseRsdp(rsdp);
            return .{ .mapper = mapper, .root = try loadAt(mapper, r.paddr, r.signature()), .entry_size = r.entry_size };
        }

        /// How many tables the root table lists. A rest too short for an
        /// address is ignored.
        pub fn count(self: *const Self) usize {
            return (self.root.len - header_len) / self.entry_size;
        }

        pub fn address(self: *const Self, i: usize) u64 {
            const at = header_len + i * self.entry_size;
            return if (self.entry_size == 8) int(u64, self.root, at) else int(u32, self.root, at);
        }

        pub fn header(self: *const Self, i: usize) AnyError!Header {
            return headerAt(self.mapper, self.address(i));
        }

        /// The whole table, checked.
        pub fn load(self: *const Self, i: usize) AnyError![]const u8 {
            const h = try self.header(i);
            return loadAt(self.mapper, self.address(i), &h.signature);
        }

        fn headerAt(mapper: Mapper, paddr: u64) AnyError!Header {
            return parseHeader(try mapper.map(paddr, header_len));
        }

        fn loadAt(mapper: Mapper, paddr: u64, signature: *const [4]u8) AnyError![]const u8 {
            const h = try headerAt(mapper, paddr);
            // Before mapping all of it: a wrong address can give any length.
            if (!std.mem.eql(u8, &h.signature, signature)) return error.BadSignature;
            return checkTable(try mapper.map(paddr, h.len), signature);
        }

        /// The first table with the signature, checked, or null. Entries
        /// whose header cannot be read are passed over: a broken table must
        /// not hide the others.
        pub fn find(self: *const Self, signature: *const [4]u8) AnyError!?[]const u8 {
            for (0..self.count()) |i| {
                const h = self.header(i) catch continue;
                if (std.mem.eql(u8, &h.signature, signature)) return try loadAt(self.mapper, self.address(i), signature);
            }
            return null;
        }
    };
}

// ---- MCFG: PCI configuration space in memory (ECAM) ----

pub const Ecam = struct {
    /// Where bus 0's would be, also if first_bus is not 0.
    base: u64,
    segment: u16,
    first_bus: u8,
    last_bus: u8,

    /// The registers of a bus: 1 MiB, 4 KiB for each function.
    pub fn busAddress(e: Ecam, bus: u8) u64 {
        std.debug.assert(e.first_bus <= bus and bus <= e.last_bus);
        return e.base + (@as(u64, bus) << 20);
    }
};

pub const Mcfg = struct {
    entries: []const u8,

    const entry_len = 16;

    /// `table` is a checked MCFG.
    pub fn parse(table: []const u8) Error!Mcfg {
        const first = header_len + 8;
        if (table.len < first or (table.len - first) % entry_len != 0) return error.BadLength;
        return .{ .entries = table[first..] };
    }

    pub fn count(m: Mcfg) usize {
        return m.entries.len / entry_len;
    }

    pub fn get(m: Mcfg, i: usize) Error!Ecam {
        const b = m.entries[i * entry_len ..][0..entry_len];
        const e: Ecam = .{ .base = int(u64, b, 0), .segment = int(u16, b, 8), .first_bus = b[10], .last_bus = b[11] };
        if (e.last_bus < e.first_bus) return error.BadValue;
        // A bus's registers are a naturally aligned 1 MiB, and physical
        // addresses have at most 52 bits.
        if (e.base & 0xfffff != 0 or 1 << 52 <= e.base) return error.BadValue;
        return e;
    }
};

// ---- MADT: interrupt controllers ----

pub const Madt = struct {
    /// The local APICs' registers, unless an entry overrides it.
    local_apic: u32,
    /// The machine also has a pair of 8259s.
    pcat_compat: bool,
    entries: []const u8,

    pub const Entry = union(enum) {
        local_apic: struct { uid: u8, id: u8, flags: u32 },
        io_apic: struct { id: u8, address: u32, gsi_base: u32 },
        /// An ISA interrupt that is not the global one of its number.
        isa_override: struct { source: u8, gsi: u32, flags: u16 },
        local_apic_address: u64,
        local_x2apic: struct { id: u32, flags: u32, uid: u32 },
        /// Any other type.
        other: u8,
    };

    /// `table` is a checked MADT (signature "APIC").
    pub fn parse(table: []const u8) Error!Madt {
        if (table.len < header_len + 8) return error.BadLength;
        return .{ .local_apic = int(u32, table, 36), .pcat_compat = int(u32, table, 40) & 1 != 0, .entries = table[header_len + 8 ..] };
    }

    pub const Iterator = struct {
        rest: []const u8,

        /// The next entry, or null at the end. After an error there is no
        /// telling where the next one starts: the iteration is over.
        pub fn next(it: *Iterator) Error!?Entry {
            const b = it.rest;
            if (b.len == 0) return null;
            it.rest = &.{};
            if (b.len < 2) return error.Truncated;
            const len = b[1];
            if (b.len < len) return error.Truncated;
            const min: u8 = switch (b[0]) {
                0 => 8,
                1, 5 => 12,
                2 => 10,
                9 => 16,
                else => 2,
            };
            if (len < min) return error.BadLength;
            it.rest = b[len..];
            return switch (b[0]) {
                0 => .{ .local_apic = .{ .uid = b[2], .id = b[3], .flags = int(u32, b, 4) } },
                1 => .{ .io_apic = .{ .id = b[2], .address = int(u32, b, 4), .gsi_base = int(u32, b, 8) } },
                2 => .{ .isa_override = .{ .source = b[3], .gsi = int(u32, b, 4), .flags = int(u16, b, 8) } },
                5 => .{ .local_apic_address = int(u64, b, 4) },
                9 => .{ .local_x2apic = .{ .id = int(u32, b, 4), .flags = int(u32, b, 8), .uid = int(u32, b, 12) } },
                else => .{ .other = b[0] },
            };
        }
    };

    pub fn iterator(m: Madt) Iterator {
        return .{ .rest = m.entries };
    }

    /// Where an interrupt arrives: the I/O APIC by its place in the table, which is
    /// how the kernel counts them, and its pin.
    pub const Pin = struct { io_apic: u8, pin: u8, level: bool = false, low: bool = false };

    /// An ISA interrupt's pin, or null: no I/O APIC has it. Without an override it
    /// has the global number it has on the bus, on an edge, and active high.
    pub fn isa(m: Madt, source: u8) Error!?Pin {
        var gsi: u32 = source;
        var pin: Pin = .{ .io_apic = 0, .pin = 0 };
        var it = m.iterator();
        while (try it.next()) |e| switch (e) {
            .isa_override => |o| if (o.source == source) {
                gsi = o.gsi;
                // 0 is as the bus has it, and 1 what ISA has.
                pin.low = o.flags & 3 == 3;
                pin.level = o.flags >> 2 & 3 == 3;
            },
            else => {},
        };
        var best: ?u32 = null;
        var n: u8 = 0;
        it = m.iterator();
        while (try it.next()) |e| switch (e) {
            .io_apic => |a| {
                if (a.gsi_base <= gsi and gsi - a.gsi_base < 24 and (best == null or best.? < a.gsi_base)) {
                    best = a.gsi_base;
                    pin.io_apic = n;
                    pin.pin = @intCast(gsi - a.gsi_base);
                }
                n += 1;
            },
            else => {},
        };
        return if (best == null) null else pin;
    }
};

// ---- host tests ----

const testing = std.testing;

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    @setEvalBranchQuota(10000);
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

// QEMU's tables (q35, two processors), as its firmware leaves them.
const qemu_rsdp = hex("525344205054522072424f4348532000a023fe1f000000000000000000000000" ++
    "5f534d5f");
const qemu_rsdt = hex(
    "52534454380000000116424f4348532042585043202020200100000042585043" ++
        "010000009021fe1f8422fe1f0423fe1f3c23fe1f7823fe1f",
);
const qemu_madt = hex(
    "41504943800000000375424f4348532042585043202020200100000042585043" ++
        "010000000000e0fe0100000000080000010000000008010101000000010c0000" ++
        "0000c0fe00000000020a0000020000000000020a0005050000000d00020a0009" ++
        "090000000d00020a000a0a0000000d00020a000b0b0000000d000406ff000001",
);
const qemu_mcfg = hex(
    "4d4346473c000000018c424f4348532042585043202020200100000042585043" ++
        "010000000000000000000000000000b000000000000000ff00000000",
);

test "the pin of an ISA interrupt" {
    const m: Madt = try .parse(&qemu_madt);
    // The timer's is another one, number 5 is on a level, and 4 has no entry.
    try testing.expectEqual(Madt.Pin{ .io_apic = 0, .pin = 2 }, (try m.isa(0)).?);
    try testing.expectEqual(Madt.Pin{ .io_apic = 0, .pin = 5, .level = true }, (try m.isa(5)).?);
    try testing.expectEqual(Madt.Pin{ .io_apic = 0, .pin = 4 }, (try m.isa(4)).?);
    // Two I/O APICs, the second one's pins from 24 on, and an override to there.
    const two = hex("010c000000000000" ++ "00000000" ++ "010c010000000000" ++ "18000000" ++ "020a00001a0000000f00" ++ "020a0001500000000000");
    const other: Madt = .{ .local_apic = 0, .pcat_compat = true, .entries = &two };
    try testing.expectEqual(Madt.Pin{ .io_apic = 1, .pin = 2, .level = true, .low = true }, (try other.isa(0)).?);
    try testing.expectEqual(null, try other.isa(1));
    try testing.expectEqual(Madt.Pin{ .io_apic = 0, .pin = 8 }, (try other.isa(8)).?);
    // Cut short, and nothing there.
    try testing.expectError(error.Truncated, (Madt{ .local_apic = 0, .pcat_compat = true, .entries = two[0..20] }).isa(0));
    try testing.expectEqual(null, try (Madt{ .local_apic = 0, .pcat_compat = true, .entries = &.{} }).isa(0));
}

/// Make the bytes' sum 0 by changing the one at `at`.
fn seal(bytes: []u8, at: usize) void {
    bytes[at] -%= sum(bytes);
}

/// A table with this body, sealed.
fn made(comptime signature: *const [4]u8, comptime body: []const u8) [header_len + body.len]u8 {
    var t: [header_len + body.len]u8 = @splat(0);
    t[0..4].* = signature.*;
    std.mem.writeInt(u32, t[4..8], t.len, .little);
    @memcpy(t[header_len..], body);
    seal(&t, 9);
    return t;
}

const TestMapper = struct {
    regions: []const Region,
    const Region = struct { at: u64, bytes: []const u8 };
    pub const Error = error{NoMemory};
    pub fn map(m: TestMapper, paddr: u64, len: u64) TestMapper.Error![]const u8 {
        for (m.regions) |r| {
            if (paddr < r.at or r.bytes.len < paddr - r.at) continue;
            const b = r.bytes[paddr - r.at ..];
            if (len <= b.len) return b[0..len];
        }
        return error.NoMemory;
    }
};

test "acpi: QEMU's tables" {
    const r = try parseRsdp(&qemu_rsdp);
    try testing.expectEqual(Root{ .paddr = 0x1ffe23a0, .entry_size = 4 }, r);
    // Only two of the five tables are there: the others are passed over.
    const tables: Tables(TestMapper) = try .init(.{ .regions = &.{
        .{ .at = 0x1ffe23a0, .bytes = &qemu_rsdt },
        .{ .at = 0x1ffe2284, .bytes = &qemu_madt },
        .{ .at = 0x1ffe233c, .bytes = &qemu_mcfg },
    } }, &qemu_rsdp);
    try testing.expectEqual(@as(usize, 5), tables.count());
    try testing.expectError(error.NoMemory, tables.header(0));
    try testing.expectEqualStrings("APIC", &(try tables.header(1)).signature);
    try testing.expectEqual(@as(?[]const u8, null), try tables.find("HPET"));

    const mcfg: Mcfg = try .parse((try tables.find("MCFG")).?);
    try testing.expectEqual(@as(usize, 1), mcfg.count());
    const e = try mcfg.get(0);
    try testing.expectEqual(Ecam{ .base = 0xb000_0000, .segment = 0, .first_bus = 0, .last_bus = 255 }, e);
    try testing.expectEqual(@as(u64, 0xbff0_0000), e.busAddress(255));

    const madt: Madt = try .parse((try tables.find("APIC")).?);
    try testing.expectEqual(@as(u32, 0xfee0_0000), madt.local_apic);
    try testing.expect(madt.pcat_compat);
    const want = [_]Madt.Entry{
        .{ .local_apic = .{ .uid = 0, .id = 0, .flags = 1 } },
        .{ .local_apic = .{ .uid = 1, .id = 1, .flags = 1 } },
        .{ .io_apic = .{ .id = 0, .address = 0xfec0_0000, .gsi_base = 0 } },
        .{ .isa_override = .{ .source = 0, .gsi = 2, .flags = 0 } },
        .{ .isa_override = .{ .source = 5, .gsi = 5, .flags = 13 } },
        .{ .isa_override = .{ .source = 9, .gsi = 9, .flags = 13 } },
        .{ .isa_override = .{ .source = 10, .gsi = 10, .flags = 13 } },
        .{ .isa_override = .{ .source = 11, .gsi = 11, .flags = 13 } },
        .{ .other = 4 },
    };
    var it = madt.iterator();
    for (want) |w| try testing.expectEqual(@as(?Madt.Entry, w), try it.next());
    try testing.expectEqual(@as(?Madt.Entry, null), try it.next());
}

test "acpi: the RSDP" {
    var p: [40]u8 = @splat(0);
    p[0..8].* = "RSD PTR ".*;
    p[15] = 2;
    std.mem.writeInt(u32, p[16..20], 0x1000, .little);
    std.mem.writeInt(u32, p[20..24], 36, .little);
    std.mem.writeInt(u64, p[24..32], 0x1_0000_2000, .little);
    seal(p[0..20], 8);
    seal(p[0..36], 32);
    try testing.expectEqual(Root{ .paddr = 0x1_0000_2000, .entry_size = 8 }, try parseRsdp(&p));
    try testing.expectError(error.Truncated, parseRsdp(p[0..35]));
    try testing.expectError(error.Truncated, parseRsdp(p[0..19]));
    // The second checksum covers what the first does not.
    p[25] ^= 1;
    try testing.expectError(error.BadChecksum, parseRsdp(&p));
    // No XSDT: the RSDT.
    @memset(p[24..36], 0);
    seal(p[0..36], 32);
    try testing.expectEqual(Root{ .paddr = 0x1000, .entry_size = 4 }, try parseRsdp(&p));
    std.mem.writeInt(u32, p[20..24], 35, .little);
    try testing.expectError(error.BadLength, parseRsdp(&p));
    std.mem.writeInt(u32, p[20..24], 41, .little);
    try testing.expectError(error.Truncated, parseRsdp(&p));
    // Revision 0: 20 bytes are enough, and what follows does not count.
    p[15] = 0;
    seal(p[0..20], 8);
    try testing.expectEqual(Root{ .paddr = 0x1000, .entry_size = 4 }, try parseRsdp(p[0..20]));
    try testing.expectEqual(Root{ .paddr = 0x1000, .entry_size = 4 }, try parseRsdp(&p));
    p[8] ^= 1;
    try testing.expectError(error.BadChecksum, parseRsdp(&p));
    p[0] = 'r';
    try testing.expectError(error.BadSignature, parseRsdp(&p));
    @memset(p[16..20], 0);
    p[0] = 'R';
    seal(p[0..20], 8);
    try testing.expectError(error.BadValue, parseRsdp(&p));
}

test "acpi: a table's header, length and checksum" {
    var t = made("TEST", "body");
    try testing.expectEqualStrings("body", (try checkTable(&t, "TEST"))[header_len..]);
    try testing.expectError(error.BadSignature, checkTable(&t, "TESS"));
    try testing.expectError(error.Truncated, checkTable(t[0 .. t.len - 1], "TEST"));
    try testing.expectError(error.Truncated, checkTable(t[0..35], "TEST"));
    // What follows a table is not part of it.
    try testing.expectEqual(t.len, (try checkTable(&(t ++ [_]u8{7}), "TEST")).len);
    t[t.len - 1] ^= 1;
    try testing.expectError(error.BadChecksum, checkTable(&t, "TEST"));
    std.mem.writeInt(u32, t[4..8], 35, .little);
    try testing.expectError(error.BadLength, checkTable(&t, "TEST"));
    std.mem.writeInt(u32, t[4..8], max_len + 1, .little);
    try testing.expectError(error.BadLength, checkTable(&t, "TEST"));
}

test "acpi: an XSDT, and a broken table beside a good one" {
    var p: [36]u8 = @splat(0);
    p[0..8].* = "RSD PTR ".*;
    p[15] = 2;
    p[20] = 36;
    std.mem.writeInt(u64, p[24..32], 0x5_0000_0000, .little);
    seal(p[0..20], 8);
    seal(&p, 32);
    var good = made("GOOD", "x");
    var bad = made("BADS", "x");
    bad[36] ^= 1;
    // Addresses above 4 GiB, a null one, and three bytes too many.
    const xsdt = made("XSDT", &(hex("0010000005000000" ++ "0000000000000000" ++ "0020000005000000") ++ [_]u8{ 1, 2, 3 }));
    const m: TestMapper = .{ .regions = &.{
        .{ .at = 0x5_0000_0000, .bytes = &xsdt },
        .{ .at = 0x5_0000_1000, .bytes = &bad },
        .{ .at = 0x5_0000_2000, .bytes = &good },
    } };
    const tables: Tables(TestMapper) = try .init(m, &p);
    try testing.expectEqual(@as(usize, 3), tables.count());
    try testing.expectEqual(@as(u64, 0x5_0000_2000), tables.address(2));
    try testing.expect(try tables.find("GOOD") != null);
    try testing.expectError(error.BadChecksum, tables.find("BADS"));
    try testing.expectError(error.BadChecksum, tables.load(0));
    try testing.expectError(error.NoMemory, tables.load(1));
    try testing.expectEqual(@as(usize, 37), (try tables.load(2)).len);
    // An RSDT where the XSDT should be.
    const rsdt = made("RSDT", "");
    try testing.expectError(error.BadSignature, Tables(TestMapper).init(.{ .regions = &.{.{ .at = 0x5_0000_0000, .bytes = &rsdt }} }, &p));
}

test "acpi: MCFG refusals" {
    try testing.expectError(error.BadLength, Mcfg.parse(&made("MCFG", "1234567")));
    try testing.expectError(error.BadLength, Mcfg.parse(&made("MCFG", "12345678" ++ "short")));
    try testing.expectEqual(@as(usize, 0), (try Mcfg.parse(&made("MCFG", "12345678"))).count());
    const m: Mcfg = try .parse(&made("MCFG", &hex("0000000000000000" ++
        "000000e000000000" ++ "0100" ++ "10" ++ "1f" ++ "00000000" ++ // buses 0x10 to 0x1f
        "000000e000000000" ++ "0000" ++ "10" ++ "0f" ++ "00000000" ++ // the last before the first
        "000008e000000000" ++ "0000" ++ "00" ++ "ff" ++ "00000000" ++ // not on a MiB
        "000000000000f0ff" ++ "0000" ++ "00" ++ "ff" ++ "00000000"))); // no such address
    try testing.expectEqual(@as(usize, 4), m.count());
    const e = try m.get(0);
    try testing.expectEqual(Ecam{ .base = 0xe000_0000, .segment = 1, .first_bus = 0x10, .last_bus = 0x1f }, e);
    try testing.expectEqual(@as(u64, 0xe100_0000), e.busAddress(0x10));
    for (1..4) |i| try testing.expectError(error.BadValue, m.get(i));
}

test "acpi: MADT entries" {
    try testing.expectError(error.BadLength, Madt.parse(&made("APIC", "1234567")));
    const Case = struct { entries: []const u8, err: Error };
    for ([_]Case{
        .{ .entries = &.{9}, .err = error.Truncated },
        .{ .entries = &.{ 77, 0 }, .err = error.BadLength },
        .{ .entries = &.{ 77, 1 }, .err = error.BadLength },
        .{ .entries = &.{ 77, 3 }, .err = error.Truncated },
        .{ .entries = &.{ 0, 7, 0, 0, 0, 0, 0 }, .err = error.BadLength },
        .{ .entries = &.{ 1, 8, 0, 0, 0, 0, 0, 0 }, .err = error.BadLength },
        .{ .entries = &.{ 2, 8, 0, 0, 0, 0, 0, 0 }, .err = error.BadLength },
        .{ .entries = &.{ 5, 8, 0, 0, 0, 0, 0, 0 }, .err = error.BadLength },
        .{ .entries = &.{ 9, 8, 0, 0, 0, 0, 0, 0 }, .err = error.BadLength },
    }) |c| {
        var it: Madt.Iterator = .{ .rest = c.entries };
        try testing.expectError(c.err, it.next());
        try testing.expectEqual(@as(?Madt.Entry, null), try it.next());
    }
    var it: Madt.Iterator = .{ .rest = &hex("050c0000" ++ "0000e0fe01000000" ++ "0910000034120000" ++ "0100000007000000" ++ "7f02") };
    try testing.expectEqual(@as(?Madt.Entry, .{ .local_apic_address = 0x1_fee0_0000 }), try it.next());
    try testing.expectEqual(@as(?Madt.Entry, .{ .local_x2apic = .{ .id = 0x1234, .flags = 1, .uid = 7 } }), try it.next());
    try testing.expectEqual(@as(?Madt.Entry, .{ .other = 0x7f }), try it.next());
    try testing.expectEqual(@as(?Madt.Entry, null), try it.next());
}

test "acpi: no bytes make it panic" {
    var prng: std.Random.DefaultPrng = .init(11);
    const rand = prng.random();
    for (0..20000) |round| {
        var rsdp = qemu_rsdp;
        var rsdt = qemu_rsdt;
        var madt = qemu_madt;
        var mcfg = qemu_mcfg;
        const all = [_][]u8{ &rsdp, &rsdt, &madt, &mcfg };
        for (0..1 + round % 4) |_| {
            const b = all[rand.uintLessThan(usize, all.len)];
            b[rand.uintLessThan(usize, b.len)] = rand.int(u8);
        }
        // Mostly with good checksums, to get past them.
        if (round % 8 != 0) {
            seal(rsdp[0..20], 8);
            for (all[1..]) |b| seal(b, 9);
        }
        const m: TestMapper = .{ .regions = &.{
            .{ .at = 0x1ffe23a0, .bytes = &rsdt },
            .{ .at = 0x1ffe2284, .bytes = &madt },
            .{ .at = 0x1ffe233c, .bytes = &mcfg },
        } };
        const tables = Tables(TestMapper).init(m, &rsdp) catch continue;
        if (tables.find("MCFG") catch null) |t| if (Mcfg.parse(t) catch null) |x| {
            for (0..x.count()) |i| if (x.get(i) catch null) |e| {
                _ = e.busAddress(e.last_bus);
            };
        };
        if (tables.find("APIC") catch null) |t| if (Madt.parse(t) catch null) |x| {
            var it = x.iterator();
            while (it.next() catch null) |_| {}
        };
    }
}
