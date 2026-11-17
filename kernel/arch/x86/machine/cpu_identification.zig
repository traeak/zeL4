// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/arch/x86/machine/cpu_identification.c:
//   Copyright 2014, General Dynamics C4 Systems

const std = @import("std");
const s = @import("structures");
const m = @import("../machine.zig");

pub const Vendor = enum { intel, amd, other };

pub const x86_cpu_identity_t = struct {
    family: u8 = 0,
    model: u8 = 0,
    stepping: u8 = 0,
    extended_family: u8 = 0,
    extended_model: u8 = 0,
    brand: u8 = 0,
};

pub const cpu_identity_t = struct {
    vendor: Vendor = .other,
    vendor_string: [12]u8 = @splat(0),
    display: x86_cpu_identity_t = .{},
};

var cpu_identity: cpu_identity_t = .{};

pub fn x86_cpuid_get_identity() *cpu_identity_t {
    return &cpu_identity;
}

pub fn x86_cpuid_get_model_info() *x86_cpu_identity_t {
    return &cpu_identity.display;
}

/// Fill in vendor, family and model. False for vendors other than Intel/AMD.
pub fn x86_cpuid_initialize() bool {
    const ci = &cpu_identity;
    ci.* = .{};
    const r0 = m.x86_cpuid(0, 0);
    std.mem.writeInt(u32, ci.vendor_string[0..4], r0.ebx, .little);
    std.mem.writeInt(u32, ci.vendor_string[4..8], r0.edx, .little);
    std.mem.writeInt(u32, ci.vendor_string[8..12], r0.ecx, .little);

    const eax: s.cpuid_001h_eax_t = .{ .words = .{m.x86_cpuid_eax(1, 0)} };
    const ebx: s.cpuid_001h_ebx_t = .{ .words = .{m.x86_cpuid_ebx(1, 0)} };
    const original_family: u8 = @intCast(eax.get_family());
    const original_model: u8 = @intCast(eax.get_model());
    ci.display.stepping = @intCast(eax.get_stepping());
    ci.display.extended_family = @intCast(eax.get_extended_family());
    ci.display.extended_model = @intCast(eax.get_extended_model());
    ci.display.brand = @intCast(ebx.get_brand());

    if (std.mem.eql(u8, &ci.vendor_string, "GenuineIntel")) {
        ci.vendor = .intel;
        ci.display.family = if (original_family != 0x0F) original_family else ci.display.extended_family +% original_family;
        ci.display.model = if (ci.display.family == 0x06 or ci.display.family == 0x0F)
            (ci.display.extended_model << 4) +% original_model
        else
            original_model;
        return true;
    } else if (std.mem.eql(u8, &ci.vendor_string, "AMDisbetter!") or std.mem.eql(u8, &ci.vendor_string, "AuthenticAMD")) {
        ci.vendor = .amd;
        if (original_family < 0xF) {
            ci.display.family = original_family;
            ci.display.model = original_model;
        } else {
            ci.display.family = original_family +% ci.display.extended_family;
            ci.display.model = (ci.display.extended_model << 4) +% original_model;
        }
        return true;
    }
    ci.vendor = .other;
    return false;
}
