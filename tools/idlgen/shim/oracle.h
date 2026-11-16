/* SPDX-License-Identifier: BSD-2-Clause */
/* The reference build's generated syscall and invocation headers, under its
 * own config, for translate-c to read as the oracle in `zig build test-idlgen`.
 * Include paths: <ref>/gen_config and <ref>/gen_headers. */
#include <kernel/gen_config.h>
typedef unsigned long word_t;
#define UNUSED
#include <arch/api/syscall.h>
#include <arch/api/invocation.h>
