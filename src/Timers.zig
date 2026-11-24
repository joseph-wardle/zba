const std = @import("std");
const Timers = @This();

all: [4]Timer,

const Timer = struct {
    counter: u16,
    written: Settings,
    in_force: Settings,
    starting: bool,
};

const Settings = struct {
    reload: u16,
    control: Control,
};

// GBATEK, "GBA Timers".
const Control = packed struct(u16) {
    prescaler: u2,
    cascade: bool,
    unused_low: u3,
    interrupt_enabled: bool,
    enabled: bool,
    unused_high: u8,
};

pub fn powerOn() Timers {
    const settings: Settings = .{ .reload = 0, .control = @fromBackingInt(0) };
    return .{ .all = @splat(.{ .counter = 0, .written = settings, .in_force = settings, .starting = false }) };
}

pub fn counter(timers: *const Timers, number: u2) u16 {
    return timers.all[number].counter;
}

pub fn control(timers: *const Timers, number: u2) u16 {
    return @backingInt(timers.all[number].written.control);
}

pub fn writeReload(timers: *Timers, number: u2, value: u16, mask: u16) void {
    const written = &timers.all[number].written;
    written.reload = (written.reload & ~mask) | (value & mask);
}

pub fn writeControl(timers: *Timers, number: u2, value: u16, mask: u16) void {
    const written = &timers.all[number].written;
    written.control = @fromBackingInt((@backingInt(written.control) & ~mask) | (value & mask));
    written.control.unused_low = 0;
    written.control.unused_high = 0;
    if (number == 0) written.control.cascade = false;
}

const prescaler_masks = [4]u64{ 0, 63, 255, 1023 };

// NBA hw-test, "timer/start-stop" and "timer/reload": a write is obeyed from the second cycle after it lands.
pub fn tick(timers: *Timers, cycle: u64) u4 {
    var interrupt_requests: u4 = 0;
    var lower_overflowed = false;
    for (&timers.all, 0..) |*timer, number| {
        const in_force = timer.in_force;
        const clocked = if (in_force.control.cascade) lower_overflowed else cycle & prescaler_masks[in_force.control.prescaler] == 0;
        const counts = in_force.control.enabled and clocked;
        timer.counter +%= @intFromBool(counts);
        lower_overflowed = counts and timer.counter == 0;
        if (lower_overflowed and in_force.control.interrupt_enabled) interrupt_requests |= @as(u4, 1) << @intCast(number);
        if (lower_overflowed) timer.counter = in_force.reload;
        // NBA hw-test, "timer/tick-before-reload": a starting timer counts before it loads.
        if (timer.starting) timer.counter = in_force.reload;

        timer.starting = timer.written.control.enabled and !in_force.control.enabled;
        timer.in_force = timer.written;
    }
    return interrupt_requests;
}

const expectEqual = std.testing.expectEqual;

const enabled = 0x0080;
const interrupt_enabled = 0x0040;
const cascade = 0x0004;
const unaligned_cycle = 1;

fn tickTimes(timers: *Timers, count: usize) void {
    for (0..count) |_| _ = timers.tick(unaligned_cycle);
}

test "power-on leaves every counter and control register zero" {
    const timers: Timers = .powerOn();

    for (0..4) |number| {
        try expectEqual(0, timers.counter(@intCast(number)));
        try expectEqual(0, timers.control(@intCast(number)));
    }
}

test "a control register reads back its documented bits at once and its unused bits as zero" {
    var timers: Timers = .powerOn();

    timers.writeControl(1, 0xFFFF, 0xFFFF);

    try expectEqual(0x00C7, timers.control(1));
}

test "timer 0's cascade bit reads zero" {
    var timers: Timers = .powerOn();

    timers.writeControl(0, 0xFFFF, 0xFFFF);

    try expectEqual(0x00C3, timers.control(0));
}

test "a control write changes only the lanes in its mask" {
    var timers: Timers = .powerOn();
    timers.writeControl(2, 0x0043, 0xFFFF);

    timers.writeControl(2, 0xFFFF, 0xFF00);
    try expectEqual(0x0043, timers.control(2));
    timers.writeControl(2, 0x0080, 0x00FF);
    try expectEqual(0x0080, timers.control(2));
}

test "a control register belongs to one timer" {
    var timers: Timers = .powerOn();

    timers.writeControl(3, enabled, 0xFFFF);
    tickTimes(&timers, 3);

    try expectEqual(.{ 0, 0, 0, enabled }, .{ timers.control(0), timers.control(1), timers.control(2), timers.control(3) });
    try expectEqual(.{ 0, 0, 0, 1 }, .{ timers.counter(0), timers.counter(1), timers.counter(2), timers.counter(3) });
}

test "a stopped timer holds its counter whatever is written to its reload" {
    var timers: Timers = .powerOn();

    timers.writeReload(0, 0x1234, 0xFFFF);
    tickTimes(&timers, 3);

    try expectEqual(0, timers.counter(0));
}

test "a started timer loads its reload in the second cycle and first counts in the third" {
    var timers: Timers = .powerOn();
    timers.all[0].counter = 0x0055;
    timers.writeReload(0, 0x1234, 0xFFFF);

    timers.writeControl(0, enabled, 0xFFFF);
    _ = timers.tick(unaligned_cycle);
    try expectEqual(0x0055, timers.counter(0));
    _ = timers.tick(unaligned_cycle);
    try expectEqual(0x1234, timers.counter(0));
    _ = timers.tick(unaligned_cycle);
    try expectEqual(0x1235, timers.counter(0));
}

test "a reload written in two byte lanes is loaded whole" {
    var timers: Timers = .powerOn();

    timers.writeReload(0, 0x0034, 0x00FF);
    timers.writeReload(0, 0x1200, 0xFF00);
    timers.writeControl(0, enabled, 0xFFFF);
    tickTimes(&timers, 2);

    try expectEqual(0x1234, timers.counter(0));
}

test "a stopped timer counts once more and then holds its counter" {
    var timers: Timers = .powerOn();
    timers.writeControl(0, enabled, 0xFFFF);
    tickTimes(&timers, 4);
    try expectEqual(2, timers.counter(0));

    timers.writeControl(0, 0, 0xFFFF);
    _ = timers.tick(unaligned_cycle);
    try expectEqual(3, timers.counter(0));
    tickTimes(&timers, 5);
    try expectEqual(3, timers.counter(0));
}

test "the counts of NBA's start-stop ROM are 3 and 8" {
    var timers: Timers = .powerOn();

    timers.writeControl(0, enabled, 0xFFFF);
    tickTimes(&timers, 5);
    try expectEqual(3, timers.counter(0));
    tickTimes(&timers, 4);
    timers.writeControl(0, 0, 0xFFFF);
    tickTimes(&timers, 5);
    try expectEqual(8, timers.counter(0));
}

test "a timer restarted after a stop loads its reload again" {
    var timers: Timers = .powerOn();
    timers.writeReload(0, 0x1234, 0xFFFF);
    timers.writeControl(0, enabled, 0xFFFF);
    tickTimes(&timers, 5);
    timers.writeControl(0, 0, 0xFFFF);
    tickTimes(&timers, 2);
    try expectEqual(0x1238, timers.counter(0));

    timers.writeControl(0, enabled, 0xFFFF);
    tickTimes(&timers, 2);

    try expectEqual(0x1234, timers.counter(0));
}

test "a timer stopped in its first starting cycle still loads its reload and never counts" {
    var timers: Timers = .powerOn();
    timers.writeReload(0, 0x1234, 0xFFFF);

    timers.writeControl(0, enabled, 0xFFFF);
    _ = timers.tick(unaligned_cycle);
    timers.writeControl(0, 0, 0xFFFF);
    tickTimes(&timers, 4);

    try expectEqual(0x1234, timers.counter(0));
}

test "enabling a running timer again does not reload it" {
    var timers: Timers = .powerOn();
    timers.writeReload(0, 0x1234, 0xFFFF);
    timers.writeControl(0, enabled, 0xFFFF);
    tickTimes(&timers, 4);

    timers.writeControl(0, enabled, 0xFFFF);
    tickTimes(&timers, 4);

    try expectEqual(0x123A, timers.counter(0));
}

test "an overflowing timer takes its reload in place of zero" {
    var timers: Timers = .powerOn();
    timers.writeReload(0, 0xFFF8, 0xFFFF);
    timers.writeControl(0, enabled, 0xFFFF);

    tickTimes(&timers, 9);
    try expectEqual(0xFFFF, timers.counter(0));
    _ = timers.tick(unaligned_cycle);
    try expectEqual(0xFFF8, timers.counter(0));
    _ = timers.tick(unaligned_cycle);
    try expectEqual(0xFFF9, timers.counter(0));
}

fn counterElevenCyclesAfterStart(reload: u16, cycles_before_new_reload: usize) u16 {
    var timers: Timers = .powerOn();
    timers.writeReload(0, reload, 0xFFFF);
    timers.writeControl(0, enabled, 0xFFFF);
    tickTimes(&timers, cycles_before_new_reload);
    timers.writeReload(0, 0xDEAD, 0xFFFF);
    tickTimes(&timers, 11 - cycles_before_new_reload);
    return timers.counter(0);
}

test "an overflow takes a new reload from the second cycle after its write, as NBA's reload ROM measures" {
    try expectEqual(0xDEAE, counterElevenCyclesAfterStart(0xFFF8, 2));
    try expectEqual(0xDEAE, counterElevenCyclesAfterStart(0xFFF8, 8));
    try expectEqual(0xFFF9, counterElevenCyclesAfterStart(0xFFF8, 9));
    try expectEqual(0xDEB4, counterElevenCyclesAfterStart(0xFFFF, 2));
}

test "a prescaled timer counts on every 64th, 256th or 1024th cycle" {
    for ([_]u64{ 64, 256, 1024 }, 1..) |period, prescaler| {
        var timers: Timers = .powerOn();
        timers.writeControl(0, enabled | @as(u16, @intCast(prescaler)), 0xFFFF);

        for (0..period) |cycle| _ = timers.tick(cycle);
        try expectEqual(0, timers.counter(0));
        _ = timers.tick(period);
        try expectEqual(1, timers.counter(0));
        for (period + 1..2 * period) |cycle| _ = timers.tick(cycle);
        try expectEqual(1, timers.counter(0));
        _ = timers.tick(2 * period);
        try expectEqual(2, timers.counter(0));
    }
}

test "a prescaled timer counts on the shared divider's cycle however recently it started" {
    var timers: Timers = .powerOn();

    timers.writeControl(0, enabled | 1, 0xFFFF);
    _ = timers.tick(61);
    _ = timers.tick(62);
    _ = timers.tick(63);
    try expectEqual(0, timers.counter(0));
    _ = timers.tick(64);
    try expectEqual(1, timers.counter(0));
}

test "a new prescaler is obeyed from the second cycle after its write" {
    var timers: Timers = .powerOn();
    timers.writeControl(0, enabled, 0xFFFF);
    tickTimes(&timers, 4);
    try expectEqual(2, timers.counter(0));

    timers.writeControl(0, enabled | 1, 0xFFFF);
    _ = timers.tick(unaligned_cycle);
    try expectEqual(3, timers.counter(0));
    _ = timers.tick(unaligned_cycle);
    try expectEqual(3, timers.counter(0));
    _ = timers.tick(64);
    try expectEqual(4, timers.counter(0));
}

test "a cascade timer counts in the cycle the timer below overflows, whatever its prescaler" {
    var timers: Timers = .powerOn();
    timers.writeReload(0, 0xFFFE, 0xFFFF);
    timers.writeControl(0, enabled, 0xFFFF);
    timers.writeControl(1, enabled | cascade | 3, 0xFFFF);
    tickTimes(&timers, 2);

    _ = timers.tick(unaligned_cycle);
    try expectEqual(.{ 0xFFFF, 0 }, .{ timers.counter(0), timers.counter(1) });
    _ = timers.tick(unaligned_cycle);
    try expectEqual(.{ 0xFFFE, 1 }, .{ timers.counter(0), timers.counter(1) });
    _ = timers.tick(1024);
    try expectEqual(.{ 0xFFFF, 1 }, .{ timers.counter(0), timers.counter(1) });
    _ = timers.tick(unaligned_cycle);
    try expectEqual(.{ 0xFFFE, 2 }, .{ timers.counter(0), timers.counter(1) });
}

test "an overflow carries through every cascade timer above in one cycle" {
    var timers: Timers = .powerOn();
    timers.writeControl(0, enabled, 0xFFFF);
    timers.writeControl(1, enabled | cascade, 0xFFFF);
    timers.writeControl(2, enabled | cascade, 0xFFFF);
    timers.writeControl(3, enabled | cascade, 0xFFFF);
    for (0..3) |number| timers.writeReload(@intCast(number), 0xFFFF, 0xFFFF);
    tickTimes(&timers, 2);
    try expectEqual(0, timers.counter(3));

    _ = timers.tick(unaligned_cycle);

    try expectEqual(1, timers.counter(3));
}

test "a stopped cascade timer neither counts an overflow nor passes it on" {
    var timers: Timers = .powerOn();
    timers.all[1].counter = 0xFFFF;
    timers.writeReload(0, 0xFFFF, 0xFFFF);
    timers.writeControl(0, enabled, 0xFFFF);
    timers.writeControl(1, cascade, 0xFFFF);
    timers.writeControl(2, enabled | cascade, 0xFFFF);

    tickTimes(&timers, 4);

    try expectEqual(.{ 0xFFFF, 0 }, .{ timers.counter(1), timers.counter(2) });
}

test "an overflow reaches only the timer directly above" {
    var timers: Timers = .powerOn();
    timers.writeReload(0, 0xFFFF, 0xFFFF);
    timers.writeControl(0, enabled, 0xFFFF);
    timers.writeControl(1, enabled | 3, 0xFFFF);
    timers.writeControl(2, enabled | cascade, 0xFFFF);

    tickTimes(&timers, 4);

    try expectEqual(.{ 0, 0 }, .{ timers.counter(1), timers.counter(2) });
}

test "a starting timer counts in its second cycle before it loads, so a stale 0xFFFF overflows into a cascade timer" {
    var timers: Timers = .powerOn();
    timers.all[0].counter = 0xFFFF;
    timers.writeReload(0, 0x1234, 0xFFFF);
    timers.writeControl(1, enabled | cascade, 0xFFFF);
    tickTimes(&timers, 2);

    timers.writeControl(0, enabled, 0xFFFF);
    _ = timers.tick(unaligned_cycle);
    try expectEqual(.{ 0xFFFF, 0 }, .{ timers.counter(0), timers.counter(1) });
    _ = timers.tick(unaligned_cycle);
    try expectEqual(.{ 0x1234, 1 }, .{ timers.counter(0), timers.counter(1) });
}

test "a starting cascade timer counts an overflow from below in its second cycle before it loads" {
    var timers: Timers = .powerOn();
    timers.all[0].counter = 0xFFFF;
    timers.all[1].counter = 0xFFFF;
    timers.writeReload(1, 0x1234, 0xFFFF);
    timers.writeControl(2, enabled | cascade, 0xFFFF);
    tickTimes(&timers, 2);

    timers.writeControl(0, enabled, 0xFFFF);
    timers.writeControl(1, enabled | cascade, 0xFFFF);
    tickTimes(&timers, 2);

    try expectEqual(.{ 0x1234, 1 }, .{ timers.counter(1), timers.counter(2) });
}

test "a reload written in a timer's first starting cycle is not the one it loads" {
    var timers: Timers = .powerOn();
    timers.writeReload(0, 0x1234, 0xFFFF);

    timers.writeControl(0, enabled, 0xFFFF);
    _ = timers.tick(unaligned_cycle);
    timers.writeReload(0, 0x5678, 0xFFFF);
    _ = timers.tick(unaligned_cycle);

    try expectEqual(0x1234, timers.counter(0));
}

test "timer 0 counts every cycle though its cascade bit is written" {
    var timers: Timers = .powerOn();

    timers.writeControl(0, enabled | cascade, 0xFFFF);
    tickTimes(&timers, 3);

    try expectEqual(1, timers.counter(0));
}

test "a cascade bit is obeyed from the second cycle after its write" {
    var timers: Timers = .powerOn();
    timers.writeControl(1, enabled, 0xFFFF);
    tickTimes(&timers, 4);
    try expectEqual(2, timers.counter(1));

    timers.writeControl(1, enabled | cascade, 0xFFFF);
    _ = timers.tick(unaligned_cycle);
    try expectEqual(3, timers.counter(1));
    tickTimes(&timers, 3);
    try expectEqual(3, timers.counter(1));

    timers.writeControl(1, enabled, 0xFFFF);
    _ = timers.tick(unaligned_cycle);
    try expectEqual(3, timers.counter(1));
    _ = timers.tick(unaligned_cycle);
    try expectEqual(4, timers.counter(1));
}

test "an overflowing cascade timer takes its reload in place of zero" {
    var timers: Timers = .powerOn();
    timers.writeReload(0, 0xFFFF, 0xFFFF);
    timers.writeReload(1, 0xFFFE, 0xFFFF);
    timers.writeControl(0, enabled, 0xFFFF);
    timers.writeControl(1, enabled | cascade, 0xFFFF);

    tickTimes(&timers, 3);
    try expectEqual(0xFFFF, timers.counter(1));
    _ = timers.tick(unaligned_cycle);
    try expectEqual(0xFFFE, timers.counter(1));
}

test "a starting prescaled timer counts before it loads only on the shared divider's cycle" {
    for ([_]u64{ 63, 64 }, [_]u16{ 0, 1 }) |loading_cycle, carried| {
        var timers: Timers = .powerOn();
        timers.all[0].counter = 0xFFFF;
        timers.writeReload(0, 0x1234, 0xFFFF);
        timers.writeControl(1, enabled | cascade, 0xFFFF);
        tickTimes(&timers, 2);

        timers.writeControl(0, enabled | 1, 0xFFFF);
        _ = timers.tick(loading_cycle - 1);
        _ = timers.tick(loading_cycle);

        try expectEqual(0x1234, timers.counter(0));
        try expectEqual(carried, timers.counter(1));
    }
}

test "a timer overflowing with its interrupt enabled requests one in that cycle and in no other" {
    var timers: Timers = .powerOn();
    timers.writeReload(0, 0xFFFE, 0xFFFF);
    timers.writeControl(0, enabled | interrupt_enabled, 0xFFFF);
    tickTimes(&timers, 2);

    try expectEqual(0b0000, timers.tick(unaligned_cycle));
    try expectEqual(0b0001, timers.tick(unaligned_cycle));
    try expectEqual(0b0000, timers.tick(unaligned_cycle));
    try expectEqual(0b0001, timers.tick(unaligned_cycle));
}

test "a timer overflowing with its interrupt disabled requests none" {
    var timers: Timers = .powerOn();
    timers.writeReload(0, 0xFFFF, 0xFFFF);
    timers.writeControl(0, enabled, 0xFFFF);
    tickTimes(&timers, 2);

    try expectEqual(0b0000, timers.tick(unaligned_cycle));
}

test "only the timer whose interrupt is enabled requests one, on its own bit" {
    for (0..4) |requesting| {
        var timers: Timers = .powerOn();
        for (0..4) |number| {
            timers.writeReload(@intCast(number), 0xFFFF, 0xFFFF);
            timers.writeControl(@intCast(number), if (number == requesting) enabled | interrupt_enabled else enabled, 0xFFFF);
        }
        tickTimes(&timers, 2);

        try expectEqual(@as(u4, 1) << @intCast(requesting), timers.tick(unaligned_cycle));
    }
}

test "a cascade timer requests its interrupt in the cycle the timer below overflows it" {
    var timers: Timers = .powerOn();
    timers.writeReload(0, 0xFFFE, 0xFFFF);
    timers.writeReload(1, 0xFFFF, 0xFFFF);
    timers.writeControl(0, enabled, 0xFFFF);
    timers.writeControl(1, enabled | cascade | interrupt_enabled, 0xFFFF);
    tickTimes(&timers, 2);

    try expectEqual(0b0000, timers.tick(unaligned_cycle));
    try expectEqual(0b0010, timers.tick(unaligned_cycle));
}

test "a cascade timer that counts without overflowing requests no interrupt" {
    var timers: Timers = .powerOn();
    timers.writeReload(0, 0xFFFF, 0xFFFF);
    timers.writeControl(0, enabled, 0xFFFF);
    timers.writeControl(1, enabled | cascade | interrupt_enabled, 0xFFFF);
    tickTimes(&timers, 2);

    try expectEqual(0b0000, timers.tick(unaligned_cycle));
    try expectEqual(1, timers.counter(1));
}

test "an interrupt enable bit is obeyed from the second cycle after its write" {
    var timers: Timers = .powerOn();
    timers.writeReload(0, 0xFFFF, 0xFFFF);
    timers.writeControl(0, enabled, 0xFFFF);
    tickTimes(&timers, 2);

    timers.writeControl(0, enabled | interrupt_enabled, 0xFFFF);
    try expectEqual(0b0000, timers.tick(unaligned_cycle));
    try expectEqual(0b0001, timers.tick(unaligned_cycle));

    timers.writeControl(0, enabled, 0xFFFF);
    try expectEqual(0b0001, timers.tick(unaligned_cycle));
    try expectEqual(0b0000, timers.tick(unaligned_cycle));
}

// alyosha-tas, "timer/timer_disable"; NBA hw-test, "timer/tick-before-reload".
test "a starting timer whose stale 0xFFFF overflows before it loads requests its interrupt" {
    var timers: Timers = .powerOn();
    timers.all[0].counter = 0xFFFF;
    timers.writeReload(0, 0x1234, 0xFFFF);

    timers.writeControl(0, enabled | interrupt_enabled, 0xFFFF);
    try expectEqual(0b0000, timers.tick(unaligned_cycle));
    try expectEqual(0b0001, timers.tick(unaligned_cycle));
    try expectEqual(0x1234, timers.counter(0));
}
