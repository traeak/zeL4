/* SPDX-License-Identifier: BSD-2-Clause */
/* The reference build's generated libsel4 client stubs (sel4_client.h), for
 * translate-c to read as the oracle in `zig build test-stubs`. The syscall
 * primitives the stubs call are declared here as plain functions, which the
 * test implements as recording mocks; sel4/types.h does not pull in the real
 * ones (sel4/sel4.h would). */
#include <sel4/config.h>
#include <sel4/types.h>
#include <sel4/invocation.h>
#include <sel4/sel4_arch/invocation.h>
#include <sel4/arch/invocation.h>

seL4_MessageInfo_t seL4_CallWithMRs(seL4_CPtr dest, seL4_MessageInfo_t msgInfo,
                                    seL4_Word *mr0, seL4_Word *mr1, seL4_Word *mr2, seL4_Word *mr3);
void seL4_SetMR(int i, seL4_Word mr);
seL4_Word seL4_GetMR(int i);
void seL4_SetCap(int i, seL4_CPtr cptr);

#include <interfaces/sel4_client.h>
