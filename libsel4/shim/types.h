/* SPDX-License-Identifier: BSD-2-Clause */
/* The reference build's libsel4 type, constant, bootinfo and fault headers
 * (not the syscalls), for translate-c to read as the oracle in
 * `zig build test-libsel4` (libsel4/check.zig). The fault and mapping helpers
 * call seL4_GetMR, declared here as a plain function as sel4/functions.h
 * would (it is never called). */
#include <stdint.h>
#include <sel4/config.h>
#include <sel4/types.h>
#include <sel4/constants.h>
#include <sel4/sel4_arch/constants.h>
#include <sel4/arch/constants.h>
#include <sel4/plat/api/constants.h>
#include <sel4/bootinfo_types.h>
#include <sel4/arch/bootinfo_types.h>

seL4_Word seL4_GetMR(int i);

#include <sel4/faults.h>
#include <sel4/arch/mapping.h>

/* translate-c does not carry a typedef's alignment attribute into the
 * translated struct, so the C compiler states seL4_IPCBuffer's here. */
enum { zel4_alignof_seL4_IPCBuffer = _Alignof(seL4_IPCBuffer) };
