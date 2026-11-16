Minimal stand-ins for the kernel and libsel4 headers that bitfield_gen.py's
output includes, so `zig translate-c` can turn the upstream C into the Zig
reference used by `zig build test-bfgen`. Argument checks become no-ops on the
reference side; the generated tests only pass valid arguments.
