// SPDX-License-Identifier: BSD-2-Clause
//
// zeL4's libsel4 for x86_64 (module `sel4`), the counterpart of libsel4's
// include/sel4/sel4.h:
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Namespaces only:
//   types   C types, constants, bootinfo and fault layouts (sel4_types)
//   sys     the IPC buffer, message registers and system calls (sel4_sys)
//   client  the object invocation stubs, sel4_client.h (sel4_client)
//   caps    the typed layer: capabilities with their invocations as
//           methods, and an error set (sel4_caps; libsel4/caps.zig)
//   as      numeric conversions by type name: as.u32(x) (sel4_as;
//           libsel4/as.zig)
//   api     syscall numbers and invocation labels (api)

pub const types = @import("sel4_types");
pub const sys = @import("sel4_sys");
pub const client = @import("sel4_client");
pub const caps = @import("sel4_caps");
pub const as = @import("sel4_as");
pub const api = @import("api");

pub const seL4_Word = types.seL4_Word;
pub const seL4_CPtr = types.seL4_CPtr;
pub const seL4_Error = types.seL4_Error;
pub const seL4_MessageInfo_t = types.seL4_MessageInfo_t;
pub const seL4_BootInfo = types.seL4_BootInfo;
pub const seL4_IPCBuffer = types.seL4_IPCBuffer;
