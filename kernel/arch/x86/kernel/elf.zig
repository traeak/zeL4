// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/arch/x86/kernel/elf.c and include/elf.h:
//   Copyright 2014, General Dynamics C4 Systems
//
// Loading the root task's ELF64 image from a boot module.

const std = @import("std");
const t = @import("../../../types.zig");

pub const Elf_Header_t = extern struct {
    e_ident: [16]u8,
    e_type: u16,
    e_machine: u16,
    e_version: u32,
    e_entry: u64,
    e_phoff: u64,
    e_shoff: u64,
    e_flags: u32,
    e_ehsize: u16,
    e_phentsize: u16,
    e_phnum: u16,
    e_shentsize: u16,
    e_shnum: u16,
    e_shstrndx: u16,
};

pub const Elf_Phdr_t = extern struct {
    p_type: u32,
    p_flags: u32,
    p_offset: u64,
    p_vaddr: u64,
    p_paddr: u64,
    p_filesz: u64,
    p_memsz: u64,
    p_align: u64,
};

comptime {
    std.debug.assert(@sizeOf(Elf_Header_t) == 64);
    std.debug.assert(@sizeOf(Elf_Phdr_t) == 56);
}

const PT_LOAD = 1;
const ET_EXEC = 2;
const ET_DYN = 3;
const ELF_EXPECTED_CLASS = 2; // ELFCLASS64
const ELF_EXPECTED_MACHINE = 62; // EM_X86_64

fn phdrs(elf: *const Elf_Header_t) []const Elf_Phdr_t {
    const base: [*]const Elf_Phdr_t = @ptrFromInt(@intFromPtr(elf) + elf.e_phoff);
    return base[0..elf.e_phnum];
}

pub fn elf_checkFile(elf: *const Elf_Header_t, max_length: t.word_t) bool {
    if (max_length < @sizeOf(Elf_Header_t) or
        !std.mem.eql(u8, elf.e_ident[0..4], "\x7fELF") or
        elf.e_ident[4] != ELF_EXPECTED_CLASS or
        elf.e_machine != ELF_EXPECTED_MACHINE or
        (elf.e_type != ET_EXEC and elf.e_type != ET_DYN) or
        elf.e_phentsize != @sizeOf(Elf_Phdr_t) or elf.e_phnum == 0)
    {
        return false;
    }
    // Overflow-safe check that the program table fits within the file.
    const table_size: t.word_t = @as(t.word_t, elf.e_phnum) * @sizeOf(Elf_Phdr_t);
    if (elf.e_phoff > max_length or table_size > max_length - elf.e_phoff) return false;
    // Overflow-safe checks that segments lie within the file and that
    // p_vaddr + p_memsz does not overflow.
    for (phdrs(elf)) |ph| {
        if (ph.p_type != PT_LOAD) continue;
        if (ph.p_offset > max_length or ph.p_filesz > ph.p_memsz or
            ph.p_filesz > max_length - ph.p_offset or
            ph.p_memsz > ~@as(u64, 0) - ph.p_vaddr) return false;
    }
    return true;
}

pub fn elf_getMemoryBounds(elf: *const Elf_Header_t) t.v_region_t {
    var reg: t.v_region_t = .{ .start = ~@as(u64, 0), .end = 0 };
    for (phdrs(elf)) |ph| {
        if (ph.p_type == PT_LOAD and ph.p_memsz > 0) {
            reg.start = @min(reg.start, ph.p_vaddr);
            reg.end = @max(reg.end, ph.p_vaddr + ph.p_memsz);
        }
    }
    return reg;
}

/// Copy loadable segments to p_vaddr + offset. The caller has zeroed the
/// destination, which covers bss.
pub fn elf_load(elf: *const Elf_Header_t, offset: t.word_t) void {
    for (phdrs(elf)) |ph| {
        if (ph.p_type != PT_LOAD or ph.p_memsz == 0) continue;
        const src: [*]const u8 = @ptrFromInt(@intFromPtr(elf) + ph.p_offset);
        const dst: [*]u8 = @ptrFromInt(ph.p_vaddr +% offset);
        @memcpy(dst[0..ph.p_filesz], src[0..ph.p_filesz]);
    }
}
