// SPDX-License-Identifier: BSD-2-Clause
//
// Section 5: I/O ports, IRQ handlers (with real interrupts from the RTC,
// delivered while the system is idle), and domains.

const std = @import("std");
const sel4 = @import("sel4.zig");
const c = @import("common.zig");
const w = @import("workers.zig");
const Word = sel4.Word;
const Msg = sel4.Msg;
const libsel4 = @import("sel4");
const print = c.print;
const expect = c.expect;
const expectEq = c.expectEq;
const root = c.root;
const depth = c.depth;
const slot = c.slot;

fn issue(first: Word, last: Word, dest: Word) Msg {
    return sel4.invoke(sel4.CapIOPortControl, .X86IOPortControlIssue, &.{ first, last, dest, depth }, &.{root});
}

fn out8(cap: Word, port: Word, v: Word) Msg {
    return sel4.invoke(cap, .X86IOPortOut8, &.{ port, v }, &.{});
}

fn in8(cap: Word, port: Word) Msg {
    return sel4.invoke(cap, .X86IOPortIn8, &.{port}, &.{});
}

fn ioapicHandler(dest: Word, ioapic: Word, pin: Word, level: Word, polarity: Word, vector: Word) Msg {
    return sel4.invoke(sel4.CapIRQControl, .X86IRQIssueIRQHandlerIOAPIC, &.{ dest, depth, ioapic, pin, level, polarity, vector }, &.{root});
}

fn msiHandler(dest: Word, bus: Word, dev: Word, func: Word, handle: Word, vector: Word) Msg {
    return sel4.invoke(sel4.CapIRQControl, .X86IRQIssueIRQHandlerMSI, &.{ dest, depth, bus, dev, func, handle, vector }, &.{root});
}

/// RTC periodic interrupt on or off (CMOS register B, PIE). The RTC holds
/// its interrupt line until register C is read. Its periodic interrupt is
/// off from boot, unlike the PIT, which both kernels leave running in
/// periodic mode after calibrating the TSC; an edge from it can be latched
/// while its IOAPIC pin is masked and delivered as soon as it is unmasked,
/// before user space can attach a notification.
/// 16 interrupts a second. With the usual 1024 each one can be there before somebody waits for it, and the
/// idle thread, whose IP the scheduler dump shows, has not run by then.
fn rtcRate(cmos: Word) void {
    c.check("select rtc a", out8(cmos, 0x70, 0x0a));
    c.check("write rtc a", out8(cmos, 0x71, 0x2c));
}

fn rtcPeriodic(cmos: Word, on: bool) void {
    c.check("select rtc b", out8(cmos, 0x70, 0x0b));
    const b = in8(cmos, 0x71).mr[0];
    c.check("select rtc b again", out8(cmos, 0x70, 0x0b));
    c.check("write rtc b", out8(cmos, 0x71, if (on) b | 0x40 else b & ~@as(Word, 0x40)));
    // Reading register C acknowledges the interrupt; its value depends on
    // the time, so it is not shown.
    c.check("select rtc c", out8(cmos, 0x70, 0x0c));
    _ = in8(cmos, 0x71);
}

pub fn run() void {
    print("== io ports, irqs, domains\n", .{});
    const cmos = slot(400);
    const cmos2 = slot(401);
    const pit = slot(402);
    const irq = slot(403);
    const irq2 = slot(404);
    const msi = slot(405);
    const ntfn = slot(406);
    c.check("retype ntfn", c.retypeAt(sel4.NotificationObject, 0, ntfn));

    // I/O port caps.
    expect("issue truncated", sel4.invoke(sel4.CapIOPortControl, .X86IOPortControlIssue, &.{ 0x70, 0x71, cmos }, &.{root}), sel4.TruncatedMessage);
    expect("issue last < first", issue(0x71, 0x70, cmos), sel4.InvalidArgument);
    expect("issue cmos", issue(0x70, 0x71, cmos), sel4.NoError);
    print("io port cap type: {d}\n", .{sel4.capIdentify(cmos)});
    expect("issue overlapping", issue(0x71, 0x72, cmos2), sel4.RevokeFirst);
    expect("issue into occupied", issue(0x80, 0x80, cmos), sel4.DeleteFirst);
    expect("in8 outside range", in8(cmos, 0x72), sel4.IllegalOperation);
    expect("in16 straddling end", sel4.invoke(cmos, .X86IOPortIn16, &.{0x71}, &.{}), sel4.IllegalOperation);
    expect("out8 truncated", sel4.invoke(cmos, .X86IOPortOut8, &.{0x70}, &.{}), sel4.TruncatedMessage);
    expect("io port bad label", sel4.invoke(cmos, .CNodeCopy, &.{}, &.{}), sel4.IllegalOperation);
    // CMOS RAM byte 0x38 holds what we write.
    expect("select cmos 0x38", out8(cmos, 0x70, 0x38), sel4.NoError);
    expect("write cmos", out8(cmos, 0x71, 0x5a), sel4.NoError);
    expect("select cmos 0x38 again", out8(cmos, 0x70, 0x38), sel4.NoError);
    c.show("read cmos", in8(cmos, 0x71));
    expect("copy io port cap", sel4.cnodeCopy(root, cmos2, depth, root, cmos, depth, sel4.AllRights), sel4.NoError);
    expect("delete io port cap", sel4.cnodeDelete(root, cmos, depth), sel4.NoError);
    expect("issue while copy exists", issue(0x70, 0x71, cmos), sel4.RevokeFirst);
    expect("delete copy", sel4.cnodeDelete(root, cmos2, depth), sel4.NoError);
    expect("issue after delete", issue(0x70, 0x71, cmos), sel4.NoError);
    expect("issue pit", issue(0x40, 0x43, pit), sel4.NoError);

    // IRQ handler caps.
    expect("generic irq issue", sel4.invoke(sel4.CapIRQControl, .IRQIssueIRQHandler, &.{ 2, irq, depth }, &.{root}), sel4.IllegalOperation);
    expect("ioapic truncated", sel4.invoke(sel4.CapIRQControl, .X86IRQIssueIRQHandlerIOAPIC, &.{ irq, depth, 0, 2, 0, 0 }, &.{root}), sel4.TruncatedMessage);
    expect("ioapic bad ioapic", ioapicHandler(irq, 1, 2, 0, 0, 0), sel4.RangeError);
    expect("ioapic bad pin", ioapicHandler(irq, 0, 24, 0, 0, 0), sel4.RangeError);
    expect("ioapic bad vector", ioapicHandler(irq, 0, 2, 0, 0, 200), sel4.RangeError);
    expect("ioapic bad level", ioapicHandler(irq, 0, 2, 2, 0, 0), sel4.RangeError);
    expect("ioapic timer vector", ioapicHandler(irq, 0, 2, 0, 0, 0xff), sel4.RangeError);
    expect("ioapic rtc pin", ioapicHandler(irq, 0, 8, 0, 0, 3), sel4.NoError);
    print("irq handler cap type: {d}\n", .{sel4.capIdentify(irq)});
    expect("ioapic same vector again", ioapicHandler(irq2, 0, 8, 0, 0, 3), sel4.RevokeFirst);
    expect("msi bad bus", msiHandler(msi, 256, 0, 0, 0, 4), sel4.RangeError);
    expect("msi bad dev", msiHandler(msi, 0, 32, 0, 0, 4), sel4.RangeError);
    expect("msi bad func", msiHandler(msi, 0, 0, 8, 0, 4), sel4.RangeError);
    expect("msi", msiHandler(msi, 0, 3, 0, 0, 4), sel4.NoError);
    expect("irq handler bad label", sel4.invoke(irq, .CNodeCopy, &.{}, &.{}), sel4.IllegalOperation);
    expect("set notification non-ntfn", sel4.invoke(irq, .IRQSetIRQHandler, &.{}, &.{root}), sel4.InvalidCapability);
    expect("set notification", sel4.invoke(irq, .IRQSetIRQHandler, &.{}, &.{ntfn}), sel4.NoError);

    // Real interrupts: the RTC interrupts while the root task waits, and
    // nothing else is runnable (the workers wait for commands), so the idle
    // thread runs until the interrupt arrives.
    rtcRate(cmos);
    rtcPeriodic(cmos, true);
    print("irq wait: {x}\n", .{sel4.wait(ntfn)});
    rtcPeriodic(cmos, false);
    expect("ack", sel4.invoke(irq, .IRQAckIRQ, &.{}, &.{}), sel4.NoError);
    rtcPeriodic(cmos, true);
    print("irq wait again: {x}\n", .{sel4.wait(ntfn)});
    rtcPeriodic(cmos, false);
    expect("ack again", sel4.invoke(irq, .IRQAckIRQ, &.{}, &.{}), sel4.NoError);
    // A worker waits instead, and reports.
    rtcPeriodic(cmos, true);
    c.show("worker irq wait", w.run(0, .wait, &.{ntfn}));
    rtcPeriodic(cmos, false);
    expect("ack for worker", sel4.invoke(irq, .IRQAckIRQ, &.{}, &.{}), sel4.NoError);
    expect("clear handler", sel4.invoke(irq, .IRQClearIRQHandler, &.{}, &.{}), sel4.NoError);
    expect("delete handler", sel4.cnodeDelete(root, irq, depth), sel4.NoError);
    expect("ioapic again after delete", ioapicHandler(irq, 0, 8, 0, 0, 3), sel4.NoError);
    expect("delete handler again", sel4.cnodeDelete(root, irq, depth), sel4.NoError);
    expect("delete msi", sel4.cnodeDelete(root, msi, depth), sel4.NoError);
    expect("delete pit ports", sel4.cnodeDelete(root, pit, depth), sel4.NoError);
    expect("delete cmos ports", sel4.cnodeDelete(root, cmos, depth), sel4.NoError);

    // Domains: 16 on one core; the SMP configuration has 1 (and 2 schedule
    // entries), so the values below come from the configuration and the
    // domain scheduler only runs with more than one domain.
    const domains = libsel4.types.CONFIG_NUM_DOMAINS;
    const schedules = libsel4.types.CONFIG_NUM_DOMAIN_SCHEDULES;
    const dom = sel4.CapDomain;
    expect("domain set truncated", sel4.invoke(dom, .DomainSetSet, &.{@min(1, domains - 1)}, &.{}), sel4.TruncatedMessage);
    expect(std.fmt.comptimePrint("domain set {d}", .{domains}), sel4.invoke(dom, .DomainSetSet, &.{domains}, &.{w.tcbSlot(1)}), sel4.InvalidArgument);
    expect("domain set non-tcb", sel4.invoke(dom, .DomainSetSet, &.{@min(1, domains - 1)}, &.{root}), sel4.InvalidArgument);
    expect("domain set worker1", sel4.invoke(dom, .DomainSetSet, &.{@min(3, domains - 1)}, &.{w.tcbSlot(1)}), sel4.NoError);
    sel4.dumpScheduler();
    expect("domain set back", sel4.invoke(dom, .DomainSetSet, &.{0}, &.{w.tcbSlot(1)}), sel4.NoError);
    expect("schedule configure truncated", sel4.invoke(dom, .DomainScheduleConfigure, &.{ 0, 0 }, &.{}), sel4.TruncatedMessage);
    expect("schedule configure out of range", sel4.invoke(dom, .DomainScheduleConfigure, &.{ 100, 0, 10 }, &.{}), sel4.RangeError);
    expect("schedule configure bad domain", sel4.invoke(dom, .DomainScheduleConfigure, &.{ 0, domains, 10 }, &.{}), sel4.RangeError);
    // An end marker (entry 5 on one core, 1 in the SMP configuration).
    expect("schedule set start beyond end", sel4.invoke(dom, .DomainScheduleSetStart, &.{@min(5, schedules - 1)}, &.{}), sel4.InvalidArgument);
    expect("domain bad label", sel4.invoke(dom, .CNodeCopy, &.{}, &.{}), sel4.IllegalOperation);

    if (domains < 2) {
        print("domain scheduler: one domain, not run\n", .{});
        return;
    }
    // Run the domain scheduler: two domains of 5 ticks each. worker0 moves
    // to domain 1 and can only run, and report, in domain 1's slot; the
    // root task can only take the report in domain 0's.
    expect("schedule 0: domain 0", sel4.invoke(dom, .DomainScheduleConfigure, &.{ 0, 0, 5 }, &.{}), sel4.NoError);
    expect("schedule 1: domain 1", sel4.invoke(dom, .DomainScheduleConfigure, &.{ 1, 1, 5 }, &.{}), sel4.NoError);
    expect("schedule 2: end", sel4.invoke(dom, .DomainScheduleConfigure, &.{ 2, 0, 0 }, &.{}), sel4.NoError);
    expect("schedule set start", sel4.invoke(dom, .DomainScheduleSetStart, &.{0}, &.{}), sel4.NoError);
    expect("worker0 to domain 1", sel4.invoke(dom, .DomainSetSet, &.{1}, &.{w.tcbSlot(0)}), sel4.NoError);
    c.show("worker0 in domain 1", w.run(0, .hello, &.{}));
    c.show("worker0 in domain 1 again", w.run(0, .echo, &.{ 1, 2 }));
    expect("worker0 back to domain 0", sel4.invoke(dom, .DomainSetSet, &.{0}, &.{w.tcbSlot(0)}), sel4.NoError);
    c.show("worker0 in domain 0", w.run(0, .hello, &.{}));
}
