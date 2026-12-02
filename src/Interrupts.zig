const std = @import("std");
const Interrupts = @This();

written: Registers,
readable: Registers,
pending: bool,
requesting: bool,
seen_by_cpu: bool,

const Registers = struct {
    enabled: Sources,
    flags: Sources,
    master_enabled: bool,
};

// GBATEK, "GBA Interrupt Control".
pub const Sources = packed struct(u16) {
    vertical_blank: bool = false,
    horizontal_blank: bool = false,
    vertical_count_match: bool = false,
    timers: u4 = 0,
    serial: bool = false,
    dma: u4 = 0,
    keypad: bool = false,
    game_pak: bool = false,
    unused: u2 = 0,
};

pub fn powerOn() Interrupts {
    const registers: Registers = .{ .enabled = .{}, .flags = .{}, .master_enabled = false };
    return .{ .written = registers, .readable = registers, .pending = false, .requesting = false, .seen_by_cpu = false };
}

pub fn enabled(interrupts: *const Interrupts) u16 {
    return @backingInt(interrupts.readable.enabled);
}

pub fn flags(interrupts: *const Interrupts) u16 {
    return @backingInt(interrupts.readable.flags);
}

pub fn masterEnabled(interrupts: *const Interrupts) u16 {
    return @intFromBool(interrupts.readable.master_enabled);
}

pub fn writeEnabled(interrupts: *Interrupts, value: u16, mask: u16) void {
    const written = &interrupts.written;
    written.enabled = @fromBackingInt((@backingInt(written.enabled) & ~mask) | (value & mask));
    written.enabled.unused = 0;
}

pub fn acknowledge(interrupts: *Interrupts, value: u16, mask: u16) void {
    const written = &interrupts.written;
    written.flags = @fromBackingInt(@backingInt(written.flags) & ~(value & mask));
}

pub fn writeMasterEnabled(interrupts: *Interrupts, value: u16, mask: u16) void {
    if (mask & 1 != 0) interrupts.written.master_enabled = value & 1 != 0;
}

pub fn seenByCpu(interrupts: *const Interrupts) bool {
    return interrupts.seen_by_cpu;
}

// alyosha-tas, "Interactions/Internal_Cycle_DMA_IRQ" and "_IRQ_br": the CPU samples as each of its cycles begins, before any wait for DMA.
pub fn cpuCycleBegins(interrupts: *Interrupts) void {
    interrupts.seen_by_cpu = interrupts.requesting;
}

// NanoBoyAdvance hw-test, "haltcnt": an enabled flag wakes a halted CPU whatever the master enable, in the cycle before a running one would sample the request.
pub fn wakes(interrupts: *const Interrupts) bool {
    return interrupts.pending;
}

// alyosha-tas, "irq/IF" and "irq/BL_IRQ_3": a raise or a write is readable a cycle later and requests a cycle after that.
pub fn tick(interrupts: *Interrupts, raised: Sources) void {
    const readable = interrupts.readable;
    interrupts.pending = @backingInt(readable.enabled) & @backingInt(readable.flags) != 0;
    interrupts.requesting = readable.master_enabled and interrupts.pending;

    interrupts.readable = interrupts.written;

    const written = &interrupts.written;
    written.flags = @fromBackingInt(@backingInt(written.flags) | @backingInt(raised));
}

const expectEqual = std.testing.expectEqual;

const timer_0 = 0x0008;

const Observed = struct { u16, bool, bool };

fn observedAsCpuCycleBegins(interrupts: *Interrupts) Observed {
    interrupts.cpuCycleBegins();
    return .{ interrupts.flags(), interrupts.wakes(), interrupts.seenByCpu() };
}

fn expectEachCycle(interrupts: *Interrupts, states: []const Observed) !void {
    for (states) |state| {
        try expectEqual(state, observedAsCpuCycleBegins(interrupts));
        interrupts.tick(.{});
    }
}

fn tickTimes(interrupts: *Interrupts, count: usize) void {
    for (0..count) |_| interrupts.tick(.{});
}

fn withTimer0AndMasterEnabled() Interrupts {
    var interrupts: Interrupts = .powerOn();
    interrupts.writeEnabled(timer_0, 0xFFFF);
    interrupts.writeMasterEnabled(1, 0xFFFF);
    tickTimes(&interrupts, 2);
    return interrupts;
}

fn withTimer0Requesting() Interrupts {
    var interrupts = withTimer0AndMasterEnabled();
    interrupts.tick(.{ .timers = 0b0001 });
    tickTimes(&interrupts, 2);
    return interrupts;
}

test "power-on leaves every register zero, nothing requested and nothing waking" {
    const interrupts: Interrupts = .powerOn();

    try expectEqual(.{ 0, 0, 0 }, .{ interrupts.enabled(), interrupts.flags(), interrupts.masterEnabled() });
    try expectEqual(.{ false, false }, .{ interrupts.seenByCpu(), interrupts.wakes() });
}

test "each source has the bit GBATEK gives it" {
    try expectEqual(0x0001, @backingInt(Sources{ .vertical_blank = true }));
    try expectEqual(0x0002, @backingInt(Sources{ .horizontal_blank = true }));
    try expectEqual(0x0004, @backingInt(Sources{ .vertical_count_match = true }));
    try expectEqual(0x0078, @backingInt(Sources{ .timers = 0b1111 }));
    try expectEqual(0x0080, @backingInt(Sources{ .serial = true }));
    try expectEqual(0x0F00, @backingInt(Sources{ .dma = 0b1111 }));
    try expectEqual(0x1000, @backingInt(Sources{ .keypad = true }));
    try expectEqual(0x2000, @backingInt(Sources{ .game_pak = true }));
}

// alyosha-tas, "irq/IF" and "irq/BL_IRQ_3".
test "a raised flag is readable after one cycle, and after two it wakes and the next CPU cycle sees the request" {
    var interrupts = withTimer0AndMasterEnabled();

    interrupts.tick(.{ .timers = 0b0001 });
    try expectEachCycle(&interrupts, &.{
        .{ 0, false, false },
        .{ timer_0, false, false },
        .{ timer_0, true, true },
    });
}

test "the request the CPU sees changes only as one of its cycles begins" {
    var interrupts = withTimer0AndMasterEnabled();

    interrupts.tick(.{ .timers = 0b0001 });
    tickTimes(&interrupts, 5);
    try expectEqual(false, interrupts.seenByCpu());
    interrupts.cpuCycleBegins();
    try expectEqual(true, interrupts.seenByCpu());

    interrupts.acknowledge(timer_0, 0xFFFF);
    tickTimes(&interrupts, 5);
    try expectEqual(true, interrupts.seenByCpu());
    interrupts.cpuCycleBegins();
    try expectEqual(false, interrupts.seenByCpu());
}

test "a flag whose source is not enabled is set but neither wakes nor is requested" {
    var interrupts = withTimer0AndMasterEnabled();

    interrupts.tick(.{ .timers = 0b0010 });
    tickTimes(&interrupts, 2);

    try expectEqual(.{ 0x0010, false, false }, observedAsCpuCycleBegins(&interrupts));
}

// NanoBoyAdvance hw-test, "haltcnt".
test "an enabled flag wakes but is not requested while the master enable is clear" {
    var interrupts: Interrupts = .powerOn();
    interrupts.writeEnabled(timer_0, 0xFFFF);

    interrupts.tick(.{ .timers = 0b0001 });
    tickTimes(&interrupts, 2);

    try expectEqual(.{ timer_0, true, false }, observedAsCpuCycleBegins(&interrupts));
}

test "a written enable register reads back in the next cycle, its two unused bits as zero" {
    var interrupts: Interrupts = .powerOn();

    interrupts.writeEnabled(0xFFFF, 0xFFFF);
    try expectEqual(0, interrupts.enabled());
    interrupts.tick(.{});
    try expectEqual(0x3FFF, interrupts.enabled());
}

test "an enable write changes only the lanes in its mask" {
    var interrupts: Interrupts = .powerOn();
    interrupts.writeEnabled(0x1234, 0xFFFF);

    interrupts.writeEnabled(0xFFFF, 0xFF00);
    interrupts.tick(.{});
    try expectEqual(0x3F34, interrupts.enabled());
    interrupts.writeEnabled(0x0000, 0x00FF);
    interrupts.tick(.{});
    try expectEqual(0x3F00, interrupts.enabled());
}

test "an enable written over a set flag wakes and is requested after two cycles" {
    var interrupts: Interrupts = .powerOn();
    interrupts.writeMasterEnabled(1, 0xFFFF);
    interrupts.tick(.{ .timers = 0b0001 });
    tickTimes(&interrupts, 3);

    interrupts.writeEnabled(timer_0, 0xFFFF);
    try expectEachCycle(&interrupts, &.{
        .{ timer_0, false, false },
        .{ timer_0, false, false },
        .{ timer_0, true, true },
    });
}

test "a master enable written over an enabled set flag is requested in the second cycle after" {
    var interrupts: Interrupts = .powerOn();
    interrupts.writeEnabled(timer_0, 0xFFFF);
    interrupts.tick(.{ .timers = 0b0001 });
    tickTimes(&interrupts, 3);

    interrupts.writeMasterEnabled(1, 0xFFFF);
    try expectEqual(0, interrupts.masterEnabled());
    interrupts.tick(.{});
    interrupts.cpuCycleBegins();
    try expectEqual(.{ 1, false }, .{ interrupts.masterEnabled(), interrupts.seenByCpu() });
    interrupts.tick(.{});
    interrupts.cpuCycleBegins();
    try expectEqual(true, interrupts.seenByCpu());
}

test "a cleared master enable withdraws the request after two cycles, the flag still waking" {
    var interrupts = withTimer0Requesting();

    interrupts.writeMasterEnabled(0, 0xFFFF);
    try expectEachCycle(&interrupts, &.{
        .{ timer_0, true, true },
        .{ timer_0, true, true },
        .{ timer_0, true, false },
    });
}

// alyosha-tas, "irq/IE".
test "a cleared enable stops waking and withdraws the request after two cycles" {
    var interrupts = withTimer0Requesting();

    interrupts.writeEnabled(0, 0xFFFF);
    try expectEachCycle(&interrupts, &.{
        .{ timer_0, true, true },
        .{ timer_0, true, true },
        .{ timer_0, false, false },
    });
}

test "every source wakes and is requested through its own enable bit" {
    for (0..14) |bit| {
        const source = @as(u16, 1) << @intCast(bit);
        var interrupts: Interrupts = .powerOn();
        interrupts.writeEnabled(source, 0xFFFF);
        interrupts.writeMasterEnabled(1, 0xFFFF);

        interrupts.tick(@fromBackingInt(source));
        tickTimes(&interrupts, 2);

        try expectEqual(.{ source, true, true }, observedAsCpuCycleBegins(&interrupts));
    }
}

test "the master enable keeps bit 0 of its low lane and nothing else" {
    var interrupts: Interrupts = .powerOn();

    interrupts.writeMasterEnabled(0xFFFE, 0xFFFF);
    interrupts.tick(.{});
    try expectEqual(0, interrupts.masterEnabled());
    interrupts.writeMasterEnabled(0xFFFF, 0xFF00);
    interrupts.tick(.{});
    try expectEqual(0, interrupts.masterEnabled());
    interrupts.writeMasterEnabled(0xFFFF, 0x00FF);
    interrupts.tick(.{});
    try expectEqual(1, interrupts.masterEnabled());
    interrupts.writeMasterEnabled(0x0000, 0xFF00);
    interrupts.tick(.{});
    try expectEqual(1, interrupts.masterEnabled());
}

// alyosha-tas, "irq/IF".
test "an acknowledge clears the flag after a cycle, the wake and the request after two" {
    var interrupts = withTimer0Requesting();

    interrupts.acknowledge(timer_0, 0xFFFF);
    try expectEachCycle(&interrupts, &.{
        .{ timer_0, true, true },
        .{ 0, true, true },
        .{ 0, false, false },
    });
}

test "an acknowledge clears only the flags written as one in the lanes of its mask" {
    var interrupts: Interrupts = .powerOn();
    interrupts.tick(.{ .vertical_blank = true, .timers = 0b1111, .dma = 0b0011, .game_pak = true });

    interrupts.acknowledge(0x2118, 0xFFFF);
    interrupts.tick(.{});
    try expectEqual(0x0261, interrupts.flags());
    interrupts.acknowledge(0xFFFF, 0xFF00);
    interrupts.tick(.{});
    try expectEqual(0x0061, interrupts.flags());
    interrupts.acknowledge(0x0001, 0x00FF);
    interrupts.tick(.{});
    try expectEqual(0x0060, interrupts.flags());
}

// alyosha-tas, "irq/IF": the board stores after the ticks of an access, so the acknowledge follows the raise.
test "a flag acknowledged after the tick that raised it is never readable" {
    var interrupts = withTimer0AndMasterEnabled();

    interrupts.tick(.{ .timers = 0b0001 });
    interrupts.acknowledge(timer_0, 0xFFFF);
    const never: [5]Observed = @splat(.{ 0, false, false });
    try expectEachCycle(&interrupts, &never);
}

test "a flag raised in the tick after its acknowledge is set again" {
    var interrupts = withTimer0Requesting();

    interrupts.acknowledge(timer_0, 0xFFFF);
    interrupts.tick(.{ .timers = 0b0001 });
    tickTimes(&interrupts, 2);

    try expectEqual(.{ timer_0, true, true }, observedAsCpuCycleBegins(&interrupts));
}

test "a flag acknowledged and raised again one cycle later drops its request for two cycles" {
    var interrupts = withTimer0Requesting();

    interrupts.acknowledge(timer_0, 0xFFFF);
    interrupts.tick(.{});
    interrupts.tick(.{ .timers = 0b0001 });
    try expectEachCycle(&interrupts, &.{
        .{ 0, false, false },
        .{ timer_0, false, false },
        .{ timer_0, true, true },
    });
}
