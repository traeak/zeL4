// SPDX-License-Identifier: BSD-2-Clause
//
// PCI configuration space (M11 step 3), written from the PCI Local Bus, PCI
// Express Base and PCI-to-PCI Bridge specifications: the functions a machine
// has, found through its bridges, their BARs with sizes, their capability
// lists, and message signalled interrupts (M12).
//
// What the registers hold is the devices' and the firmware's: bus numbers
// and list pointers are checked, and no loop can go on for ever.
//
// Everything reaches the registers through a Config, a type with
//     const Error
//     fn read(self: *Config, comptime T: type, a: Address, reg: u12) Error!T
//     fn write(self: *Config, comptime T: type, a: Address, reg: u12, v: T) Error!void
// for T u8, u16 and u32, reg a multiple of T's size. Ecam is one, for the
// memory-mapped registers. Has host tests.

const std = @import("std");

pub const Address = struct {
    bus: u8,
    dev: u5,
    func: u3,

    /// Where the function's registers are, from those of bus 0.
    pub fn offset(a: Address) u64 {
        return @as(u64, a.bus) << 20 | @as(u64, a.dev) << 15 | @as(u64, a.func) << 12;
    }
};

/// Registers of the common header.
pub const reg = struct {
    pub const id = 0x00;
    pub const command = 0x04;
    pub const status = 0x06;
    pub const class = 0x08; // and the revision, in the low byte
    pub const header_type = 0x0e;
    pub const bar0 = 0x10;
    pub const secondary_bus = 0x19;
    pub const subordinate_bus = 0x1a;
    pub const capabilities = 0x34;
    pub const extended_capabilities = 0x100;
};

pub const command = struct {
    pub const io: u16 = 1 << 0;
    pub const memory: u16 = 1 << 1;
    pub const bus_master: u16 = 1 << 2;
    /// No interrupts by a pin.
    pub const no_pin: u16 = 1 << 10;
};

pub const cap = struct {
    pub const msi = 0x05;
    pub const pci_express = 0x10;
    pub const msix = 0x11;
};

/// Of the extended ones.
pub const extended = struct {
    pub const resizable_bar = 0x15;
};

/// Configuration space in memory. Mapper is a type with
///     const Error
///     fn map(self, paddr: u64, len: u64) Error![*]volatile u8
/// which maps registers, uncached and writable, for good.
///
/// Buses are mapped when they are first looked at, two at a time where the
/// window has both: that is 2 MiB, one large frame, where one bus takes 256
/// small ones.
pub fn Ecam(comptime Mapper: type) type {
    return struct {
        const Self = @This();
        pub const Error = Mapper.Error || error{
            /// The window does not have this bus.
            NoSuchBus,
        };

        mapper: Mapper,
        /// Where bus 0's registers are or would be.
        base: u64,
        first_bus: u8,
        last_bus: u8,
        pairs: [128]?[*]volatile u8 = @splat(null),

        fn registers(self: *Self, a: Address) Self.Error![*]volatile u8 {
            if (a.bus < self.first_bus or self.last_bus < a.bus) return error.NoSuchBus;
            const first = @max(a.bus & ~@as(u8, 1), self.first_bus);
            const last = @min(a.bus | 1, self.last_bus);
            const p = &self.pairs[a.bus >> 1];
            const at = Address{ .bus = first, .dev = 0, .func = 0 };
            if (p.* == null) p.* = try self.mapper.map(self.base + at.offset(), (@as(u64, last - first) + 1) << 20);
            return p.*.? + (a.offset() - at.offset());
        }

        // AMD requires of these accesses that they are a mov to or from al,
        // ax or eax, on uncacheable memory, within an aligned doubleword
        // ("MMIO Configuration Coding Requirements", 2.1.4.1 in the
        // Open-Source Register Reference for family 17h, 56255).

        pub fn read(self: *Self, comptime T: type, a: Address, r: u12) Self.Error!T {
            std.debug.assert(r % @sizeOf(T) == 0);
            const p = try self.registers(a) + r;
            return switch (T) {
                u8 => asm volatile ("movb (%%rdx), %%al"
                    : [v] "={al}" (-> u8),
                    : [p] "{rdx}" (p),
                    : .{ .memory = true }),
                u16 => asm volatile ("movw (%%rdx), %%ax"
                    : [v] "={ax}" (-> u16),
                    : [p] "{rdx}" (p),
                    : .{ .memory = true }),
                u32 => asm volatile ("movl (%%rdx), %%eax"
                    : [v] "={eax}" (-> u32),
                    : [p] "{rdx}" (p),
                    : .{ .memory = true }),
                else => comptime unreachable,
            };
        }

        pub fn write(self: *Self, comptime T: type, a: Address, r: u12, v: T) Self.Error!void {
            std.debug.assert(r % @sizeOf(T) == 0);
            const p = try self.registers(a) + r;
            switch (T) {
                u8 => asm volatile ("movb %%al, (%%rdx)"
                    :
                    : [v] "{al}" (v),
                      [p] "{rdx}" (p),
                    : .{ .memory = true }),
                u16 => asm volatile ("movw %%ax, (%%rdx)"
                    :
                    : [v] "{ax}" (v),
                      [p] "{rdx}" (p),
                    : .{ .memory = true }),
                u32 => asm volatile ("movl %%eax, (%%rdx)"
                    :
                    : [v] "{eax}" (v),
                      [p] "{rdx}" (p),
                    : .{ .memory = true }),
                else => comptime unreachable,
            }
        }
    };
}

pub const Function = struct {
    address: Address,
    /// Where an IOMMU takes the function's DMA to come from. Behind a bridge
    /// to conventional PCI that is not its own address, and all functions
    /// there have the same: what one of them may reach, all may.
    requester: Address,
    vendor: u16,
    device: u16,
    revision: u8,
    /// Class, subclass and programming interface.
    class: u24,
    /// Without the multifunction bit: 0 a device, 1 a PCI bridge, 2 CardBus.
    header_type: u7,
    bridge: ?Bridge,

    pub const Bridge = struct {
        secondary: u8,
        subordinate: u8,
        /// The bus behind it is part of the walk: its number is above the
        /// bridge's own, within the parent bridge's, and not another's.
        followed: bool,
    };

    /// Whether its BARs may be sized, for which it must stop answering at
    /// them for a moment. Not host bridges, nor interrupt controllers: what
    /// they answer for is the machine's, and the kernel's.
    pub fn sizeable(f: Function) bool {
        return switch (f.class >> 8) {
            0x0600, 0x0800 => false,
            else => true,
        };
    }
};

pub const BarError = error{
    /// A BAR of a reserved type, a 64-bit one without room for its upper
    /// half, or a size that is not a power of two.
    BadBar,
};

pub const Bar = struct {
    index: u3,
    kind: enum { io, mem32, mem64 },
    prefetchable: bool = false,
    /// 0 if the firmware gave it none.
    address: u64,
    size: u64,

    /// Whether these registers can be handed to someone by the page: they are
    /// memory, have an address, and share no page with another BAR's, which
    /// those smaller than a page may (a BAR is aligned to its size).
    pub fn hasOwnPages(b: Bar) bool {
        return b.kind != .io and b.address != 0 and 4096 <= b.size and b.address % b.size == 0;
    }

    /// Where a part of these registers is that can be handed to someone who
    /// is not to have the function's MSI-X table: whole pages, with nothing
    /// of the table or its pending bits in them. What else shares a page
    /// with those cannot be handed over. `msix` is what Bus.msix returned.
    pub fn grant(b: Bar, offset: u64, len: u64, msix: ?Msix) GrantError!u64 {
        if (!b.hasOwnPages()) return error.NoOwnPages;
        if (len == 0 or (offset | len) % 4096 != 0) return error.NotWholePages;
        if (b.size < len or b.size - len < offset) return error.OutsideBar;
        if (msix) |m| {
            for ([_]Msix.Place{ m.table, m.pending }, [_]u64{ m.tableLen(), m.pendingLen() }) |p, n| {
                if (p.bar == b.index and p.offset < offset + len and offset < p.offset + n) return error.HoldsMsixTable;
            }
        }
        return b.address + offset;
    }
};

pub const GrantError = error{
    /// The BAR may share a page with another.
    NoOwnPages,
    NotWholePages,
    OutsideBar,
    /// Part of the MSI-X table, or of its pending bits, is there.
    HoldsMsixTable,
};

pub const CapError = error{
    /// A pointer into the header.
    BadPointer,
    /// More entries than fit: the list goes in a circle.
    Endless,
};

/// What a device writes, and where, to interrupt: to a processor's local
/// APIC, which takes 16 bits.
pub const Message = struct { address: u64, data: u16 };

pub const MsiError = error{
    /// The capability goes past the end of its 256 bytes.
    BadMsi,
    /// The function has 32 bits for an address that needs more.
    AddressTooHigh,
};

/// A function's MSI capability.
pub const Msi = struct {
    at: u8,
    /// The address has 64 bits, and what follows is 4 bytes further on.
    wide: bool,
    /// It has a mask register.
    maskable: bool,
    /// How many messages it can have. Only one is ever used.
    messages: u8 = 1,

    pub const enable: u16 = 1 << 0;
    /// How many messages are in use, as a power of two.
    pub const in_use: u16 = 7 << 4;

    fn control(m: Msi) u12 {
        return @as(u12, m.at) + 2;
    }
    fn address(m: Msi) u12 {
        return @as(u12, m.at) + 4;
    }
    fn data(m: Msi) u12 {
        return @as(u12, m.at) + @as(u12, if (m.wide) 12 else 8);
    }
    fn mask(m: Msi) u12 {
        return m.data() + 4;
    }
    /// The first byte behind it (behind the mask are the pending bits).
    fn end(m: Msi) u12 {
        return if (m.maskable) m.mask() + 8 else m.data() + 2;
    }
};

pub const MsixError = error{
    /// The capability goes past the end of its 256 bytes, or a table is not
    /// inside one of the function's memory BARs.
    BadMsix,
};

/// A function's MSI-X capability.
pub const Msix = struct {
    at: u8,
    /// Entries in the table, 1 to 2048.
    entries: u16,
    table: Place,
    /// A bit for each entry that waits to be unmasked.
    pending: Place,

    pub const Place = struct {
        /// The index of a BAR.
        bar: u3,
        offset: u32,
    };

    pub const State = enum(u16) {
        off = 0,
        /// On, and every entry masked, whatever its own mask.
        masked = 3 << 14,
        on = 2 << 14,
    };

    fn control(m: Msix) u12 {
        return @as(u12, m.at) + 2;
    }

    /// The table's bytes.
    pub fn tableLen(m: Msix) u64 {
        return 16 * @as(u64, m.entries);
    }

    /// The pending bits' bytes: whole 64-bit words of them.
    pub fn pendingLen(m: Msix) u64 {
        return 8 * ((@as(u64, m.entries) + 63) / 64);
    }

    fn place(v: u32) Place {
        return .{ .bar = @intCast(v & 7), .offset = v & ~@as(u32, 7) };
    }

    fn fits(p: Place, bars: []const Bar, len: u64) bool {
        for (bars) |b| if (b.index == p.bar)
            return b.kind != .io and b.address != 0 and p.offset + len <= b.size;
        return false;
    }
};

/// An MSI-X table that is mapped, uncached. Whoever writes to it has the
/// device write anything anywhere. The function's memory decoding is on.
pub const MsixTable = struct {
    entries: u16,
    /// 4 words each: address, its upper half, data, and control.
    table: [*]volatile u32,
    pending: [*]const volatile u32,

    const masked: u32 = 1;

    /// Mask every entry.
    pub fn maskAll(t: MsixTable) void {
        for (0..t.entries) |i| t.mask(@intCast(i), true);
    }

    pub fn mask(t: MsixTable, entry: u16, on: bool) void {
        std.debug.assert(entry < t.entries);
        const c = &t.table[4 * @as(usize, entry) + 3];
        // The other bits are reserved.
        const old = c.*;
        c.* = if (on) old | masked else old & ~masked;
    }

    /// The entry's message. It is masked afterwards.
    pub fn set(t: MsixTable, entry: u16, message: Message) void {
        // An entry may change only while it is masked.
        t.mask(entry, true);
        const e = t.table + 4 * @as(usize, entry);
        e[0] = @truncate(message.address);
        e[1] = @intCast(message.address >> 32);
        e[2] = message.data;
    }

    /// Have every pending message sent, and leave every entry masked. For a
    /// function with MSI-X on that is not a bus master: the messages are
    /// lost. Neither turning MSI-X off nor resetting the device need do that.
    fn losePending(t: MsixTable) void {
        t.maskAll();
        for (0..t.entries) |i| {
            const entry: u16 = @intCast(i);
            if (!t.isPending(entry)) continue;
            t.mask(entry, false);
            t.mask(entry, true);
        }
    }

    /// Whether the entry was raised while masked. It is sent once unmasked.
    pub fn isPending(t: MsixTable, entry: u16) bool {
        std.debug.assert(entry < t.entries);
        return t.pending[entry / 32] >> @intCast(entry % 32) & 1 != 0;
    }
};

/// The walk, sizes and lists, over one Config.
pub fn Bus(comptime Config: type) type {
    return struct {
        pub const Capabilities = struct {
            config: *Config,
            address: Address,
            at: u8,
            // 192 bytes behind the header, 4 at least for each.
            left: u8 = 48,

            pub const Entry = struct { id: u8, at: u8 };

            /// The next entry, or null at the end. After an error the list
            /// is over.
            pub fn next(it: *Capabilities) (Config.Error || CapError)!?Entry {
                const at = it.at;
                if (at == 0) return null;
                it.at = 0;
                if (at < 0x40) return error.BadPointer;
                if (it.left == 0) return error.Endless;
                it.left -= 1;
                const h = try it.config.read(u16, it.address, at);
                // The low two bits are reserved.
                it.at = @intCast(h >> 8 & 0xfc);
                return .{ .id = @truncate(h), .at = at };
            }
        };

        /// The function's capability list; empty if it says it has none, or
        /// has a header we do not know.
        pub fn capabilities(config: *Config, f: Function) Config.Error!Capabilities {
            const has = try config.read(u16, f.address, reg.status) & 1 << 4 != 0 and f.header_type < 2;
            return .{
                .config = config,
                .address = f.address,
                .at = if (has) try config.read(u8, f.address, reg.capabilities) & 0xfc else 0,
            };
        }

        /// Where the first capability with this ID is, or null.
        pub fn findCapability(config: *Config, f: Function, id: u8) (Config.Error || CapError)!?u8 {
            var it = try capabilities(config, f);
            while (try it.next()) |c| if (c.id == id) return c.at;
            return null;
        }

        pub const ExtendedCapabilities = struct {
            config: *Config,
            address: Address,
            at: u12 = reg.extended_capabilities,
            // 3840 bytes, 8 at least for each.
            left: u16 = 480,

            pub const Entry = struct { id: u16, version: u4, at: u12 };

            pub fn next(it: *ExtendedCapabilities) (Config.Error || CapError)!?Entry {
                const at = it.at;
                if (at == 0) return null;
                it.at = 0;
                if (at < reg.extended_capabilities) return error.BadPointer;
                if (it.left == 0) return error.Endless;
                it.left -= 1;
                const h = try it.config.read(u32, it.address, at);
                // None: zeros, or ones where nothing answers.
                if (h == 0 or h == 0xffff_ffff) return null;
                it.at = @intCast(h >> 20 & 0xffc);
                return .{ .id = @truncate(h), .version = @truncate(h >> 16), .at = at };
            }
        };

        /// Only for a function with the PCI Express capability: others have
        /// no registers there.
        pub fn extendedCapabilities(config: *Config, f: Function) ExtendedCapabilities {
            return .{ .config = config, .address = f.address };
        }

        /// The size of a memory BAR by the Resizable BAR capability, null if that does not
        /// have it. Unlike `bars` this writes nothing.
        pub fn resizableSize(config: *Config, f: Function, bar: u3) (Config.Error || CapError || BarError)!?u64 {
            var it = extendedCapabilities(config, f);
            while (try it.next()) |e| {
                if (e.id != extended.resizable_bar) continue;
                // Two registers for each BAR that has several sizes; the first control
                // register says how many there are.
                if (0xff4 < e.at) return error.BadBar;
                const n: u12 = @intCast(try config.read(u32, f.address, e.at + 8) >> 5 & 7);
                if (n == 0 or 6 < n or 4096 < @as(u32, e.at) + 4 + 8 * @as(u32, n)) return error.BadBar;
                for (0..n) |i| {
                    const control = try config.read(u32, f.address, e.at + 8 + 8 * @as(u12, @intCast(i)));
                    if (control & 7 != bar) continue;
                    const mib_log2 = control >> 8 & 0x3f;
                    // 8 EiB is the most: 2^43 MiB.
                    if (43 < mib_log2) return error.BadBar;
                    return @as(u64, 1 << 20) << @intCast(mib_log2);
                }
                return null;
            }
            return null;
        }

        /// Set and clear bits of the command register; returns what it then
        /// holds (a device need not have every bit).
        pub fn setCommand(config: *Config, f: Function, set: u16, clear: u16) Config.Error!u16 {
            const old = try config.read(u16, f.address, reg.command);
            // 16 bits, as in bars.
            try config.write(u16, f.address, reg.command, (old & ~clear) | set);
            return config.read(u16, f.address, reg.command);
        }

        /// Let the function be a bus master, which its interrupts need, for
        /// someone else who has its registers. **That gives them all of
        /// memory:** they can have the device read and write any of it, or
        /// what an IOMMU leaves it, and raise any interrupt either way.
        /// Returns the command register as it is then.
        pub fn allowAllMemory(config: *Config, f: Function) Config.Error!u16 {
            return setCommand(config, f, command.memory | command.bus_master, 0);
        }

        /// Stop the function, when whoever had its registers has them no
        /// longer or can't use them: it writes no more memory and interrupts
        /// nobody, and no interrupt waits for whoever has it next. If it has
        /// MSI-X in use, its table is needed for that. Once this returns, what
        /// it wrote before has arrived, and its interrupts and memory can be
        /// given to others.
        ///
        /// The device itself goes on with what it was told to do: it has to be
        /// reset, here or by its next driver, before it may be a bus master
        /// again.
        pub fn stop(config: *Config, f: Function, x: ?struct { Msix, MsixTable }) (Config.Error || CapError || MsiError)!void {
            // First of all, so that whatever it raises from now on is lost and
            // does not wait behind a mask.
            // This reads the register back, and the answer can't overtake
            // what the function wrote before.
            _ = try setCommand(config, f, command.no_pin, command.bus_master);
            if (x) |v| {
                const m, const table = v;
                try setMsix(config, f, m, .on);
                table.losePending();
                try setMsix(config, f, m, .off);
            }
            if (try msi(config, f)) |m| try disableMsi(config, f, m);
        }

        /// Reset the function by itself (a function level reset), so that it
        /// forgets what it was told, addresses in memory too. False if it
        /// can't do that, and then nothing was done. Nobody may be using it.
        /// `wait` has fn ms(n), which returns after n milliseconds; this
        /// takes 100 or more.
        ///
        /// Afterwards it is where it was (its BARs and what the firmware set
        /// for its link), but no bus master, and MSI and MSI-X are off. What
        /// was set in the extended capabilities is lost.
        pub fn reset(config: *Config, f: Function, wait: anytype) (Config.Error || CapError || error{ BadExpress, NotBack })!bool {
            if (f.header_type != 0) return false;
            const at: u12 = try findCapability(config, f, cap.pci_express) orelse return false;
            const wide = 2 <= try config.read(u16, f.address, at + 2) & 0xf;
            if (reg.extended_capabilities < at + @as(u12, if (wide) 0x2c else 0x14)) return error.BadExpress;
            if (try config.read(u32, f.address, at + 4) & 1 << 28 == 0) return false;

            const old = try setCommand(config, f, command.no_pin, command.bus_master);
            // Reads of its own that were not answered yet: an answer that
            // comes after the reset could be taken for another's. One that
            // never comes must not keep us.
            for (0..100) |_| {
                if (try config.read(u16, f.address, at + 0xa) & 1 << 5 == 0) break;
                wait.ms(1);
            }
            // The cache line size and the latency timer, the BARs, the
            // ROM's, and the interrupt line. The byte after those two is not
            // to be written, and the next can start a self-test.
            var saved: [7]u32 = undefined;
            for (&saved, saved_words) |*s, r| s.* = try config.read(u32, f.address, r);
            const sizes = try config.read(u16, f.address, 0x0c);
            const line = try config.read(u8, f.address, 0x3c);
            const control = try config.read(u16, f.address, at + 8);
            const link = try config.read(u16, f.address, at + 0x10);
            const control_2 = if (wide) try config.read(u16, f.address, at + 0x28) else 0;

            try config.write(u16, f.address, at + 8, control | 1 << 15);
            wait.ms(100);
            // It may take longer, and then does not answer, or as vendor 1.
            for (0..1000) |_| {
                const vendor = try config.read(u16, f.address, reg.id);
                if (vendor != 0xffff and vendor != 1) break;
                wait.ms(1);
            } else return error.NotBack;

            for (saved, saved_words) |s, r| try config.write(u32, f.address, r, s);
            try config.write(u16, f.address, 0x0c, sizes);
            try config.write(u8, f.address, 0x3c, line);
            try config.write(u16, f.address, at + 8, control);
            try config.write(u16, f.address, at + 0x10, link);
            if (wide) try config.write(u16, f.address, at + 0x28, control_2);
            // Last: from here on it answers at its BARs.
            try config.write(u16, f.address, reg.command, old);
            return true;
        }

        const saved_words = [7]u12{ 0x10, 0x14, 0x18, 0x1c, 0x20, 0x24, 0x30 };

        /// The function's MSI capability, or null.
        pub fn msi(config: *Config, f: Function) (Config.Error || CapError || MsiError)!?Msi {
            const at = try findCapability(config, f, cap.msi) orelse return null;
            const control = try config.read(u16, f.address, @as(u12, at) + 2);
            const m: Msi = .{ .at = at, .wide = control & 1 << 7 != 0, .maskable = control & 1 << 8 != 0, .messages = @as(u8, 1) << @intCast(control >> 1 & 7) };
            return if (m.end() <= reg.extended_capabilities) m else error.BadMsi;
        }

        /// Have the function interrupt with this message, and no other. It
        /// is a write to memory, so the function must be a bus master.
        pub fn enableMsi(config: *Config, f: Function, m: Msi, message: Message) (Config.Error || MsiError)!void {
            const high: u32 = @intCast(message.address >> 32);
            if (!m.wide and high != 0) return error.AddressTooHigh;
            // Off while the message changes.
            try disableMsi(config, f, m);
            try config.write(u32, f.address, m.address(), @truncate(message.address));
            if (m.wide) try config.write(u32, f.address, m.address() + 4, high);
            try config.write(u16, f.address, m.data(), message.data);
            // A set bit is a masked message, and the first is ours.
            if (m.maskable) try config.write(u32, f.address, m.mask(), try config.read(u32, f.address, m.mask()) & ~@as(u32, 1));
            const control = try config.read(u16, f.address, m.control());
            try config.write(u16, f.address, m.control(), (control & ~Msi.in_use) | Msi.enable);
        }

        pub fn disableMsi(config: *Config, f: Function, m: Msi) Config.Error!void {
            const control = try config.read(u16, f.address, m.control());
            try config.write(u16, f.address, m.control(), control & ~Msi.enable);
        }

        /// The function's MSI-X capability, or null. Both tables are inside
        /// these BARs, which are the function's.
        pub fn msix(config: *Config, f: Function, list: []const Bar) (Config.Error || CapError || MsixError)!?Msix {
            const at = try findCapability(config, f, cap.msix) orelse return null;
            if (reg.extended_capabilities < @as(u12, at) + 12) return error.BadMsix;
            const m: Msix = .{
                .at = at,
                .entries = (try config.read(u16, f.address, @as(u12, at) + 2) & 0x7ff) + 1,
                .table = Msix.place(try config.read(u32, f.address, @as(u12, at) + 4)),
                .pending = Msix.place(try config.read(u32, f.address, @as(u12, at) + 8)),
            };
            if (!Msix.fits(m.table, list, m.tableLen())) return error.BadMsix;
            if (!Msix.fits(m.pending, list, m.pendingLen())) return error.BadMsix;
            return m;
        }

        /// MSI must be off if this is not to be.
        pub fn setMsix(config: *Config, f: Function, m: Msix, state: Msix.State) Config.Error!void {
            const old = try config.read(u16, f.address, m.control());
            try config.write(u16, f.address, m.control(), (old & 0x3fff) | @backingInt(state));
        }

        /// The BARs the function has, with their sizes. A BAR is sized by
        /// writing ones to it: meanwhile the function answers at no address.
        /// If it is the display the kernel prints on, or a serial port, then
        /// nothing may be printed until this returns, and nobody else may be
        /// using the device. None for a function that is not sizeable.
        pub fn bars(config: *Config, f: Function, out: *[6]Bar) (Config.Error || BarError)![]Bar {
            const count: u8 = switch (f.header_type) {
                0 => 6,
                1 => 2,
                else => 0,
            };
            if (!f.sizeable()) return out[0..0];
            // 16 bits: the status register beside it clears bits written as 1.
            const old = try config.read(u16, f.address, reg.command);
            try config.write(u16, f.address, reg.command, old & ~(command.io | command.memory));
            const n = size(config, f, count, out);
            try config.write(u16, f.address, reg.command, old);
            return out[0..try n];
        }

        fn size(config: *Config, f: Function, count: u8, out: *[6]Bar) (Config.Error || BarError)!usize {
            var n: usize = 0;
            var i: u8 = 0;
            while (i < count) : (i += 1) {
                const low = try probe(config, f, i);
                // No bit can be set: not there.
                if (low.mask == 0) continue;
                var bar: Bar = .{ .index = @intCast(i), .kind = .io, .address = 0, .size = 0 };
                if (low.mask & 1 != 0) {
                    bar.address = low.value & ~@as(u32, 3);
                    // The upper half may be fixed at 0, ports having 16 bits.
                    const upper: u32 = if (low.mask >> 16 == 0) 0xffff_0000 else 0;
                    bar.size = ~(low.mask & ~@as(u32, 3) | upper) +% 1;
                } else {
                    bar.prefetchable = low.mask & 1 << 3 != 0;
                    const value = low.value & ~@as(u32, 0xf);
                    const mask = low.mask & ~@as(u32, 0xf);
                    switch (low.mask >> 1 & 3) {
                        // 1 was "below 1 MiB", 32 bits as well.
                        0, 1 => {
                            bar.kind = .mem32;
                            bar.address = value;
                            bar.size = ~mask +% 1;
                        },
                        2 => {
                            i += 1;
                            if (i == count) return error.BadBar;
                            const high = try probe(config, f, i);
                            bar.kind = .mem64;
                            bar.address = @as(u64, high.value) << 32 | value;
                            bar.size = ~(@as(u64, high.mask) << 32 | mask) +% 1;
                        },
                        else => return error.BadBar,
                    }
                }
                // 0 is a 64-bit BAR with only its type bits.
                if (bar.size == 0 or !std.math.isPowerOfTwo(bar.size)) return error.BadBar;
                out[n] = bar;
                n += 1;
            }
            return n;
        }

        /// What a BAR register holds, and what it holds after ones are
        /// written: its fixed bits, and ones where an address can be set.
        fn probe(config: *Config, f: Function, i: u8) Config.Error!struct { value: u32, mask: u32 } {
            const r = reg.bar0 + 4 * @as(u12, i);
            const value = try config.read(u32, f.address, r);
            try config.write(u32, f.address, r, 0xffff_ffff);
            const mask = try config.read(u32, f.address, r);
            try config.write(u32, f.address, r, value);
            return .{ .value = value, .mask = mask };
        }

        /// The functions, bus by bus from bus 0. Buses are found through the
        /// bridges; those of a second host bridge, which only AML tells of,
        /// are not.
        pub const Walk = struct {
            config: *Config,
            bus: ?u8 = null,
            dev: u6 = 0,
            func: u3 = 0,
            multifunction: bool = false,
            /// Buses to go to yet, and all there have been.
            pending: std.StaticBitSet(256),
            seen: std.StaticBitSet(256),
            /// Buses that are a link, with nothing but device 0 on it.
            links: std.StaticBitSet(256) = .empty,
            /// The last bus behind the bridge that a bus is behind.
            limit: [256]u8 = @splat(255),
            /// Who DMA from a bus seems to come from, if not from each
            /// function itself.
            requester: [256]?Address = @splat(null),

            pub fn init(config: *Config) Walk {
                var first: std.StaticBitSet(256) = .empty;
                first.set(0);
                return .{ .config = config, .pending = first, .seen = first };
            }

            /// The next function, or null at the end. After an error the
            /// walk goes on, with the next bus.
            pub fn next(w: *Walk) Config.Error!?Function {
                while (true) {
                    const bus = w.bus orelse {
                        w.bus = @intCast(w.pending.findFirstSet() orelse return null);
                        w.pending.unset(w.bus.?);
                        w.dev = 0;
                        w.func = 0;
                        continue;
                    };
                    if (w.dev == @as(u6, if (w.links.isSet(bus)) 1 else 32)) {
                        w.bus = null;
                        continue;
                    }
                    const a: Address = .{ .bus = bus, .dev = @intCast(w.dev), .func = w.func };
                    errdefer w.bus = null;
                    const id = try w.config.read(u32, a, reg.id);
                    const there = id & 0xffff != 0xffff;
                    const header: u8 = if (there) try w.config.read(u8, a, reg.header_type) else 0;
                    // Function 0 says whether there are others.
                    if (a.func == 0) w.multifunction = there and header & 0x80 != 0;
                    if (w.multifunction and a.func != 7) {
                        w.func += 1;
                    } else {
                        w.func = 0;
                        w.dev += 1;
                    }
                    if (!there) continue;
                    return try w.function(a, id, @truncate(header));
                }
            }

            fn function(w: *Walk, a: Address, id: u32, header_type: u7) Config.Error!Function {
                const class = try w.config.read(u32, a, reg.class);
                var f: Function = .{
                    .address = a,
                    .requester = w.requester[a.bus] orelse a,
                    .vendor = @truncate(id),
                    .device = @intCast(id >> 16),
                    .revision = @truncate(class),
                    .class = @intCast(class >> 8),
                    .header_type = header_type,
                    .bridge = null,
                };
                if (header_type != 1) return f;
                const secondary = try w.config.read(u8, a, reg.secondary_bus);
                const subordinate = try w.config.read(u8, a, reg.subordinate_bus);
                const good = a.bus < secondary and secondary <= subordinate and
                    subordinate <= w.limit[a.bus] and !w.seen.isSet(secondary);
                f.bridge = .{ .secondary = secondary, .subordinate = subordinate, .followed = good };
                if (good) {
                    w.seen.set(secondary);
                    w.pending.set(secondary);
                    w.limit[secondary] = subordinate;
                    const kind = try expressKind(w.config, f);
                    // The other end of a root or downstream port's link is
                    // device 0, and some answer as every device.
                    if (kind == .root_port or kind == .downstream_port) w.links.set(secondary);
                    w.requester[secondary] = w.requester[a.bus] orelse switch (kind) {
                        // Express carries the function's own address on.
                        .root_port, .upstream_port, .downstream_port => null,
                        // Conventional PCI has none to carry on: this bridge
                        // puts in the bus behind it, device 0.
                        .to_pci => .{ .bus = secondary, .dev = 0, .func = 0 },
                        // And others put in themselves.
                        else => a,
                    };
                }
                return f;
            }

            /// The device/port type of a PCI Express bridge.
            const Kind = enum(u5) { root_port = 4, upstream_port = 5, downstream_port = 6, to_pci = 7, from_pci = 8, none = 16, _ };

            fn expressKind(config: *Config, f: Function) Config.Error!Kind {
                const at = findCapability(config, f, cap.pci_express) catch |e| switch (e) {
                    error.BadPointer, error.Endless => return .none,
                    else => |x| return x,
                } orelse return .none;
                return @fromBackingInt(@intCast(try config.read(u16, f.address, @as(u12, at) + 2) >> 4 & 0xf));
            }
        };
    };
}

test {
    _ = @import("host_test.zig");
}
