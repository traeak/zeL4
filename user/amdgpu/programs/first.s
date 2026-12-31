// SPDX-License-Identifier: BSD-2-Clause
//
// M19 step 3: the first program that the card runs, a few instructions by hand. Each thread writes a
// number of its own, 0x51de0000 and the thread's number in the group, to its word of a buffer.
//
// It is given the buffer's address in s0 and s1, by the driver, and the thread's number in v0, by the card.
// It reads no memory, so that little can go wrong before the write. program.zig has its words as a list, made by hand.

	.amdgcn_target "amdgcn-amd-amdhsa-unknown-gfx1034"
	.text
	.globl	first
	.p2align	8
	.type	first,@function
first:
	v_lshlrev_b32_e32 v1, 2, v0
	v_or_b32_e32 v0, 0x51de0000, v0
	global_store_dword v1, v0, s[0:1]
	s_endpgm
	.size	first, .-first

	.section	.rodata,"a",@progbits
	.p2align	6, 0x0
	.amdhsa_kernel first
		.amdhsa_user_sgpr_count 2
		.amdhsa_next_free_vgpr 2
		.amdhsa_next_free_sgpr 2
		.amdhsa_reserve_vcc 0
		.amdhsa_reserve_flat_scratch 0
		.amdhsa_system_sgpr_workgroup_id_x 0
		.amdhsa_wavefront_size32 1
	.end_amdhsa_kernel
