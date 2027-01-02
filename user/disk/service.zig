// SPDX-License-Identifier: BSD-2-Clause
//
// A disk as a client of its driver sees it (M21 step 5). The data buffer is the
// driver's from a call to its answer. A call may be made twice, if the driver fails.

const sel4 = @import("sel4");
pub const msgs = @import("protocol.zig");
const caps = sel4.caps;

pub const Answer = struct {
    /// Not one of msgs.Status, such as rt.process.gone_label: there is no such disk any more.
    status: msgs.Status,
    /// In sectors.
    capacity: u64 = 0,
    /// How many this driver has had but for Op.size. Another one begins anew.
    transfers: u64 = 0,
};

pub const Client = struct {
    /// The cap has to allow calls.
    ep: caps.Endpoint,
    /// Where the data buffer is mapped.
    data: usize,

    pub fn buffer(c: Client) []volatile u8 {
        return @as([*]volatile u8, @ptrFromInt(c.data))[0..msgs.data_len];
    }

    /// So many sectors from `first` on, at that offset in the buffer.
    pub fn ask(c: Client, op: msgs.Op, first: u64, count: u64, offset: u64) Answer {
        caps.setMR(0, first);
        caps.setMR(1, count);
        caps.setMR(2, offset);
        const m = c.ep.call(caps.message(@backingInt(op), 3, 0));
        const status: msgs.Status = @fromBackingInt(m.get_label());
        if (m.get_length() < 2) return .{ .status = status };
        return .{ .status = status, .capacity = caps.getMR(0), .transfers = caps.getMR(1) };
    }
};
