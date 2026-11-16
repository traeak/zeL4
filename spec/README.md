# spec

Interface and layout specifications copied unchanged from upstream seL4
(`../seL4` at `c98d70adf`), at the same relative paths:

- `include/**.bf`, `libsel4/**.bf`: bitfield layouts, read by `tools/bfgen`.
- `libsel4/include/api/syscall.xml`, `libsel4/**/interfaces/*.xml`: syscall and
  invocation definitions, read by `tools/idlgen`.

Each file keeps its upstream licence header (GPL-2.0-only for kernel
structures, BSD-2-Clause for libsel4). Update them by copying from upstream,
never by editing here, so the reference kernel and zeL4 read identical inputs.
