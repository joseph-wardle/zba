const std = @import("std");
const Interrupts = @This();

written: Registers,
readable: Registers,
request_delay: [2]bool,
pending: bool,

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
    return .{ .written = registers, .readable = registers, .request_delay = @splat(false), .pending = false };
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

pub fn requested(interrupts: *const Interrupts) bool {
    return interrupts.request_delay[1];
}

// NanoBoyAdvance hw-test, "haltcnt": an enabled flag wakes a halted CPU whatever the master enable, a cycle before a request would reach a running one.
pub fn wakes(interrupts: *const Interrupts) bool {
    return interrupts.pending;
}

// alyosha-tas, "irq/IF" and "irq/BL_IRQ_3": a raise or a write is readable a cycle later and reaches the CPU two cycles after that.
pub fn tick(interrupts: *Interrupts, raised: Sources) void {
    const readable = interrupts.readable;
    interrupts.pending = @backingInt(readable.enabled) & @backingInt(readable.flags) != 0;
    interrupts.request_delay[1] = interrupts.request_delay[0];
    interrupts.request_delay[0] = readable.master_enabled and interrupts.pending;

    interrupts.readable = interrupts.written;

    const written = &interrupts.written;
    written.flags = @fromBackingInt(@backingInt(written.flags) | @backingInt(raised));
}

const expectEqual = std.testing.expectEqual;

const timer_0 = 0x0008;

fn tickTimes(interrupts: *Interrupts, count: usize) void {
    for (0..count) |_| interrupts.tick(.{});
}

fn withTimer0AndMasterEnabled() Interrupts {
    var interrupts: Interrupts = .powerOn();
    interrupts.writeEnabled(timer_0, 0xFFFF);
    interrupts.writeMasterEnabled(1, 0xFFFF);
    tickTimes(&interrupts, 3);
    return interrupts;
}

fn requesting() Interrupts {
    var interrupts = withTimer0AndMasterEnabled();
    interrupts.tick(.{ .timers = 0b0001 });
    tickTimes(&interrupts, 3);
    return interrupts;
}

test "power-on leaves every register zero, nothing requested and nothing waking" {
    const interrupts: Interrupts = .powerOn();

    try expectEqual(.{ 0, 0, 0 }, .{ interrupts.enabled(), interrupts.flags(), interrupts.masterEnabled() });
    try expectEqual(.{ false, false }, .{ interrupts.requested(), interrupts.wakes() });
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
test "a raised flag is readable in the next cycle and requested two cycles after that" {
    var interrupts = withTimer0AndMasterEnabled();

    interrupts.tick(.{ .timers = 0b0001 });
    try expectEqual(.{ 0, false }, .{ interrupts.flags(), interrupts.requested() });
    interrupts.tick(.{});
    try expectEqual(.{ timer_0, false }, .{ interrupts.flags(), interrupts.requested() });
    interrupts.tick(.{});
    try expectEqual(false, interrupts.requested());
    interrupts.tick(.{});
    try expectEqual(true, interrupts.requested());
}

test "a flag stays set and requested until it is acknowledged" {
    var interrupts = requesting();

    tickTimes(&interrupts, 10);

    try expectEqual(.{ timer_0, true }, .{ interrupts.flags(), interrupts.requested() });
}

test "a flag whose source is not enabled is set but requests nothing" {
    var interrupts = withTimer0AndMasterEnabled();

    interrupts.tick(.{ .timers = 0b0010 });
    tickTimes(&interrupts, 3);

    try expectEqual(.{ 0x0010, false }, .{ interrupts.flags(), interrupts.requested() });
}

test "an enabled flag requests nothing while the master enable is clear" {
    var interrupts: Interrupts = .powerOn();
    interrupts.writeEnabled(timer_0, 0xFFFF);

    interrupts.tick(.{ .timers = 0b0001 });
    tickTimes(&interrupts, 3);

    try expectEqual(.{ timer_0, false }, .{ interrupts.flags(), interrupts.requested() });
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

test "an enable written over a set flag is requested in the third cycle after" {
    var interrupts: Interrupts = .powerOn();
    interrupts.writeMasterEnabled(1, 0xFFFF);
    interrupts.tick(.{ .timers = 0b0001 });
    tickTimes(&interrupts, 3);

    interrupts.writeEnabled(timer_0, 0xFFFF);
    tickTimes(&interrupts, 2);
    try expectEqual(false, interrupts.requested());
    interrupts.tick(.{});
    try expectEqual(true, interrupts.requested());
}

test "a master enable written over an enabled set flag is requested in the third cycle after" {
    var interrupts: Interrupts = .powerOn();
    interrupts.writeEnabled(timer_0, 0xFFFF);
    interrupts.tick(.{ .timers = 0b0001 });
    tickTimes(&interrupts, 3);

    interrupts.writeMasterEnabled(1, 0xFFFF);
    try expectEqual(0, interrupts.masterEnabled());
    interrupts.tick(.{});
    try expectEqual(.{ 1, false }, .{ interrupts.masterEnabled(), interrupts.requested() });
    interrupts.tick(.{});
    try expectEqual(false, interrupts.requested());
    interrupts.tick(.{});
    try expectEqual(true, interrupts.requested());
}

test "a cleared master enable withdraws the request in the third cycle after" {
    var interrupts = requesting();

    interrupts.writeMasterEnabled(0, 0xFFFF);
    tickTimes(&interrupts, 2);
    try expectEqual(true, interrupts.requested());
    interrupts.tick(.{});
    try expectEqual(false, interrupts.requested());
}

// alyosha-tas, "irq/IE".
test "a cleared enable withdraws the request in the third cycle after" {
    var interrupts = requesting();

    interrupts.writeEnabled(0, 0xFFFF);
    tickTimes(&interrupts, 2);
    try expectEqual(true, interrupts.requested());
    interrupts.tick(.{});
    try expectEqual(false, interrupts.requested());
}

test "every source is requested through its own enable bit" {
    for (0..14) |bit| {
        const source = @as(u16, 1) << @intCast(bit);
        var interrupts: Interrupts = .powerOn();
        interrupts.writeEnabled(source, 0xFFFF);
        interrupts.writeMasterEnabled(1, 0xFFFF);

        interrupts.tick(@fromBackingInt(source));
        tickTimes(&interrupts, 3);

        try expectEqual(.{ source, true }, .{ interrupts.flags(), interrupts.requested() });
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
test "an acknowledged flag still reads set until the next cycle, and its request falls two cycles after that" {
    var interrupts = requesting();

    interrupts.acknowledge(timer_0, 0xFFFF);
    try expectEqual(.{ timer_0, true }, .{ interrupts.flags(), interrupts.requested() });
    interrupts.tick(.{});
    try expectEqual(.{ 0, true }, .{ interrupts.flags(), interrupts.requested() });
    interrupts.tick(.{});
    try expectEqual(true, interrupts.requested());
    interrupts.tick(.{});
    try expectEqual(false, interrupts.requested());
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

    for (0..4) |_| {
        interrupts.tick(.{});
        try expectEqual(.{ 0, false }, .{ interrupts.flags(), interrupts.requested() });
    }
}

test "a flag raised in the tick after its acknowledge is set again" {
    var interrupts = requesting();

    interrupts.acknowledge(timer_0, 0xFFFF);
    interrupts.tick(.{ .timers = 0b0001 });
    tickTimes(&interrupts, 3);

    try expectEqual(.{ timer_0, true }, .{ interrupts.flags(), interrupts.requested() });
}

test "a flag acknowledged and raised again one cycle later drops its request for two cycles" {
    var interrupts = requesting();

    interrupts.acknowledge(timer_0, 0xFFFF);
    interrupts.tick(.{});
    interrupts.tick(.{ .timers = 0b0001 });
    try expectEqual(true, interrupts.requested());
    interrupts.tick(.{});
    try expectEqual(false, interrupts.requested());
    interrupts.tick(.{});
    try expectEqual(false, interrupts.requested());
    interrupts.tick(.{});
    try expectEqual(true, interrupts.requested());
}

test "an enabled flag wakes in the second cycle after it is raised, a cycle before it is requested" {
    var interrupts = withTimer0AndMasterEnabled();

    interrupts.tick(.{ .timers = 0b0001 });
    interrupts.tick(.{});
    try expectEqual(false, interrupts.wakes());
    interrupts.tick(.{});
    try expectEqual(.{ true, false }, .{ interrupts.wakes(), interrupts.requested() });
    interrupts.tick(.{});
    try expectEqual(.{ true, true }, .{ interrupts.wakes(), interrupts.requested() });
}

// NanoBoyAdvance hw-test, "haltcnt".
test "an enabled flag wakes while the master enable is clear" {
    var interrupts: Interrupts = .powerOn();
    interrupts.writeEnabled(timer_0, 0xFFFF);

    interrupts.tick(.{ .timers = 0b0001 });
    tickTimes(&interrupts, 2);

    try expectEqual(.{ true, false }, .{ interrupts.wakes(), interrupts.requested() });
}

test "a flag whose source is not enabled does not wake" {
    var interrupts = withTimer0AndMasterEnabled();

    interrupts.tick(.{ .timers = 0b0010 });
    tickTimes(&interrupts, 3);

    try expectEqual(false, interrupts.wakes());
}

test "an acknowledged flag stops waking in the second cycle after" {
    var interrupts = requesting();

    interrupts.acknowledge(timer_0, 0xFFFF);
    interrupts.tick(.{});
    try expectEqual(true, interrupts.wakes());
    interrupts.tick(.{});
    try expectEqual(false, interrupts.wakes());
}

test "every source wakes through its own enable bit" {
    for (0..14) |bit| {
        const source = @as(u16, 1) << @intCast(bit);
        var interrupts: Interrupts = .powerOn();
        interrupts.writeEnabled(source, 0xFFFF);

        interrupts.tick(@fromBackingInt(source));
        tickTimes(&interrupts, 2);

        try expectEqual(true, interrupts.wakes());
    }
}

test "an enable written over a set flag wakes in the second cycle after" {
    var interrupts: Interrupts = .powerOn();
    interrupts.tick(.{ .timers = 0b0001 });
    tickTimes(&interrupts, 3);

    interrupts.writeEnabled(timer_0, 0xFFFF);
    interrupts.tick(.{});
    try expectEqual(false, interrupts.wakes());
    interrupts.tick(.{});
    try expectEqual(true, interrupts.wakes());
}

test "a cleared enable stops waking in the second cycle after" {
    var interrupts = requesting();

    interrupts.writeEnabled(0, 0xFFFF);
    interrupts.tick(.{});
    try expectEqual(true, interrupts.wakes());
    interrupts.tick(.{});
    try expectEqual(false, interrupts.wakes());
}
