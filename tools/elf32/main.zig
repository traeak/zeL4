// SPDX-License-Identifier: BSD-2-Clause
//
// Convert an x86_64 kernel ELF into the ELF32 form that Multiboot 1 loaders
// (QEMU -kernel, GRUB `multiboot`) accept. Equivalent to the upstream seL4
// build's `objcopy -O elf32-i386` for what loaders use: the program headers.
//
// Each PT_LOAD keeps its physical address and file contents; the virtual
// address is truncated to 32 bits, as objcopy does (loaders use p_paddr).
// The entry point must be a physical address below 4 GiB.
//
// Usage: elf32 <in.elf> <out.elf>

const std = @import("std");

const Elf64Ehdr = extern struct {
    ident: [16]u8,
    type: u16,
    machine: u16,
    version: u32,
    entry: u64,
    phoff: u64,
    shoff: u64,
    flags: u32,
    ehsize: u16,
    phentsize: u16,
    phnum: u16,
    shentsize: u16,
    shnum: u16,
    shstrndx: u16,
};

const Elf64Phdr = extern struct {
    type: u32,
    flags: u32,
    offset: u64,
    vaddr: u64,
    paddr: u64,
    filesz: u64,
    memsz: u64,
    @"align": u64,
};

const Elf32Ehdr = extern struct {
    ident: [16]u8,
    type: u16,
    machine: u16,
    version: u32,
    entry: u32,
    phoff: u32,
    shoff: u32,
    flags: u32,
    ehsize: u16,
    phentsize: u16,
    phnum: u16,
    shentsize: u16,
    shnum: u16,
    shstrndx: u16,
};

const Elf32Phdr = extern struct {
    type: u32,
    offset: u32,
    vaddr: u32,
    paddr: u32,
    filesz: u32,
    memsz: u32,
    flags: u32,
    @"align": u32,
};

const PT_LOAD = 1;
const EM_386 = 3;
const EM_X86_64 = 62;
const ELFCLASS32 = 1;
const ELFCLASS64 = 2;

pub const Error = error{ NotElf64, NotX86_64, Truncated, AddressAbove4G, OutOfMemory };

/// Build the ELF32 image. Output layout: header, program headers, then each
/// loadable segment's bytes at 4 KiB-aligned file offsets.
pub fn convert(gpa: std.mem.Allocator, in: []const u8) Error![]u8 {
    if (in.len < @sizeOf(Elf64Ehdr)) return error.Truncated;
    const eh = std.mem.bytesToValue(Elf64Ehdr, in[0..@sizeOf(Elf64Ehdr)]);
    if (!std.mem.eql(u8, eh.ident[0..4], "\x7fELF") or eh.ident[4] != ELFCLASS64) return error.NotElf64;
    if (eh.machine != EM_X86_64) return error.NotX86_64;
    if (eh.entry > std.math.maxInt(u32)) return error.AddressAbove4G;

    var loads: std.ArrayList(Elf64Phdr) = .empty;
    defer loads.deinit(gpa);
    for (0..eh.phnum) |n| {
        const off = eh.phoff + n * eh.phentsize;
        if (off + @sizeOf(Elf64Phdr) > in.len) return error.Truncated;
        const ph = std.mem.bytesToValue(Elf64Phdr, in[off..][0..@sizeOf(Elf64Phdr)]);
        if (ph.type != PT_LOAD) continue;
        if (ph.offset + ph.filesz > in.len) return error.Truncated;
        if (ph.paddr + ph.memsz > std.math.maxInt(u32)) return error.AddressAbove4G;
        try loads.append(gpa, ph);
    }

    const page = 4096;
    const hdr_size = @sizeOf(Elf32Ehdr) + loads.items.len * @sizeOf(Elf32Phdr);
    var size = std.mem.alignForward(usize, hdr_size, page);
    var offsets = try gpa.alloc(u32, loads.items.len);
    defer gpa.free(offsets);
    for (loads.items, 0..) |ph, n| {
        offsets[n] = @intCast(size);
        size = std.mem.alignForward(usize, size + ph.filesz, page);
    }

    const out = try gpa.alloc(u8, size);
    @memset(out, 0);

    var ident = eh.ident;
    ident[4] = ELFCLASS32;
    const oh: Elf32Ehdr = .{
        .ident = ident,
        .type = eh.type,
        .machine = EM_386,
        .version = eh.version,
        .entry = @intCast(eh.entry),
        .phoff = @sizeOf(Elf32Ehdr),
        .shoff = 0,
        .flags = 0,
        .ehsize = @sizeOf(Elf32Ehdr),
        .phentsize = @sizeOf(Elf32Phdr),
        .phnum = @intCast(loads.items.len),
        .shentsize = 0,
        .shnum = 0,
        .shstrndx = 0,
    };
    @memcpy(out[0..@sizeOf(Elf32Ehdr)], std.mem.asBytes(&oh));

    for (loads.items, 0..) |ph, n| {
        const oph: Elf32Phdr = .{
            .type = PT_LOAD,
            .offset = offsets[n],
            .vaddr = @truncate(ph.vaddr),
            .paddr = @intCast(ph.paddr),
            .filesz = @intCast(ph.filesz),
            .memsz = @intCast(ph.memsz),
            .flags = ph.flags,
            .@"align" = @intCast(@min(ph.@"align", page)),
        };
        const at = @sizeOf(Elf32Ehdr) + n * @sizeOf(Elf32Phdr);
        @memcpy(out[at..][0..@sizeOf(Elf32Phdr)], std.mem.asBytes(&oph));
        @memcpy(out[offsets[n]..][0..ph.filesz], in[ph.offset..][0..ph.filesz]);
    }
    return out;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) {
        std.debug.print("usage: elf32 <in.elf> <out.elf>\n", .{});
        return 2;
    }
    const cwd = std.Io.Dir.cwd();
    const in = try cwd.readFileAlloc(io, args[1], init.gpa, .limited(256 << 20));
    defer init.gpa.free(in);
    const out = convert(init.gpa, in) catch |err| {
        std.debug.print("elf32: {s}: {s}\n", .{ args[1], @errorName(err) });
        return 1;
    };
    defer init.gpa.free(out);
    try cwd.writeFile(io, .{ .sub_path = args[2], .data = out });
    return 0;
}

test "converts a minimal ELF64 with one load segment" {
    const gpa = std.testing.allocator;
    const payload = "hello";
    var img: [@sizeOf(Elf64Ehdr) + @sizeOf(Elf64Phdr) + payload.len]u8 = undefined;
    var ident: [16]u8 = @splat(0);
    @memcpy(ident[0..4], "\x7fELF");
    ident[4] = ELFCLASS64;
    ident[5] = 1;
    ident[6] = 1;
    const eh: Elf64Ehdr = .{
        .ident = ident,
        .type = 2,
        .machine = EM_X86_64,
        .version = 1,
        .entry = 0x100010,
        .phoff = @sizeOf(Elf64Ehdr),
        .shoff = 0,
        .flags = 0,
        .ehsize = @sizeOf(Elf64Ehdr),
        .phentsize = @sizeOf(Elf64Phdr),
        .phnum = 1,
        .shentsize = 0,
        .shnum = 0,
        .shstrndx = 0,
    };
    const ph: Elf64Phdr = .{
        .type = PT_LOAD,
        .flags = 5,
        .offset = @sizeOf(Elf64Ehdr) + @sizeOf(Elf64Phdr),
        .vaddr = 0xffffffff80100000,
        .paddr = 0x100000,
        .filesz = payload.len,
        .memsz = 0x2000,
        .@"align" = 0x200000,
    };
    @memcpy(img[0..@sizeOf(Elf64Ehdr)], std.mem.asBytes(&eh));
    @memcpy(img[@sizeOf(Elf64Ehdr)..][0..@sizeOf(Elf64Phdr)], std.mem.asBytes(&ph));
    @memcpy(img[@sizeOf(Elf64Ehdr) + @sizeOf(Elf64Phdr) ..], payload);

    const out = try convert(gpa, &img);
    defer gpa.free(out);
    const oh = std.mem.bytesToValue(Elf32Ehdr, out[0..@sizeOf(Elf32Ehdr)]);
    try std.testing.expectEqual(ELFCLASS32, oh.ident[4]);
    try std.testing.expectEqual(EM_386, oh.machine);
    try std.testing.expectEqual(0x100010, oh.entry);
    const oph = std.mem.bytesToValue(Elf32Phdr, out[oh.phoff..][0..@sizeOf(Elf32Phdr)]);
    try std.testing.expectEqual(0x80100000, oph.vaddr);
    try std.testing.expectEqual(0x100000, oph.paddr);
    try std.testing.expectEqual(0x2000, oph.memsz);
    try std.testing.expectEqualStrings(payload, out[oph.offset..][0..oph.filesz]);
}

test "rejects segments above 4 GiB" {
    var buf: [@sizeOf(Elf64Ehdr)]u8 = undefined;
    @memset(&buf, 0);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = ELFCLASS64;
    buf[18] = EM_X86_64;
    buf[24] = 0;
    // entry above 4 GiB
    std.mem.writeInt(u64, buf[24..32], 0x1_0000_0000, .little);
    try std.testing.expectError(error.AddressAbove4G, convert(std.testing.allocator, &buf));
}
