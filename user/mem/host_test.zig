// SPDX-License-Identifier: BSD-2-Clause
//
// Host tests of the mem module's bookkeeping (zig build test): the parts
// that do not talk to the kernel.

test {
    _ = @import("slots.zig");
    _ = @import("place.zig");
    _ = @import("pages.zig");
    _ = @import("device.zig");
}
