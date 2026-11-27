const std = @import("std");
const Access = @import("Cpu.zig").Access;
const Signal = @import("Ppu.zig").DmaSignal;
const Dma = @This();

channels: [4]Channel,
phase: Phase,
cycles_left: u8,
running: u2,
running_first_unit: bool,
capturing: bool,

const Channel = struct {
    source_written: u32,
    destination_written: u32,
    count_written: u16,
    control: Control,
    source: u32,
    destination: u32,
    units_left: u32,
    latch: u32,
    request_delay: ?u2,

    fn arm(channel: *Channel, start: Control.Start) void {
        const awaiting_signal = channel.control.enabled and channel.request_delay == null;
        if (awaiting_signal and channel.control.start == start) channel.request_delay = 2;
    }
};

const Phase = enum { idle, taking_bus, reading, writing, releasing };

// GBATEK, "GBA DMA Transfers".
const Control = packed struct(u16) {
    unused: u5,
    destination_step: Step,
    source_step: Step,
    repeat: bool,
    width: Width,
    game_pak_request: bool,
    start: Start,
    interrupt: bool,
    enabled: bool,

    const Step = enum(u2) { increment, decrement, fixed, increment_and_reload };
    const Start = enum(u2) { immediately, vertical_blank, horizontal_blank, special };
};

pub const Width = enum(u1) {
    halfword,
    word,

    fn bytes(width: Width) u32 {
        return switch (width) {
            .halfword => 2,
            .word => 4,
        };
    }
};

pub const Half = enum { low, high };

pub const Beginning = struct { width: Width, address: u32, access: Access };

pub const Ended = union(enum) {
    nothing,
    read: struct { width: Width, address: u32 },
    wrote: struct { width: Width, address: u32, data: u32 },
};

const first_readable_source = 0x0200_0000;

pub fn powerOn() Dma {
    return .{
        .channels = @splat(.{
            .source_written = 0,
            .destination_written = 0,
            .count_written = 0,
            .control = @fromBackingInt(0),
            .source = 0,
            .destination = 0,
            .units_left = 0,
            .latch = 0,
            .request_delay = null,
        }),
        .phase = .idle,
        .cycles_left = 0,
        .running = 0,
        .running_first_unit = false,
        .capturing = false,
    };
}

pub fn control(dma: *const Dma, number: u2) u16 {
    return @backingInt(dma.channels[number].control);
}

pub fn writeSource(dma: *Dma, number: u2, half: Half, value: u16, mask: u16) void {
    writeHalf(&dma.channels[number].source_written, half, value, mask);
}

pub fn writeDestination(dma: *Dma, number: u2, half: Half, value: u16, mask: u16) void {
    writeHalf(&dma.channels[number].destination_written, half, value, mask);
}

fn writeHalf(address: *u32, half: Half, value: u16, mask: u16) void {
    const shift: u5 = switch (half) {
        .low => 0,
        .high => 16,
    };
    address.* = (address.* & ~(@as(u32, mask) << shift)) | (@as(u32, value & mask) << shift);
}

pub fn writeCount(dma: *Dma, number: u2, value: u16, mask: u16) void {
    const channel = &dma.channels[number];
    channel.count_written = (channel.count_written & ~mask) | (value & mask);
}

// alyosha-tas gba-tests, DMA/DMA_Mode_Change, for a channel already enabled; NBA hw-test, dma/start-delay, for the delay.
pub fn writeControl(dma: *Dma, number: u2, value: u16, mask: u16) void {
    const channel = &dma.channels[number];
    const was_enabled = channel.control.enabled;
    const stored_bits: u16 = if (number == 3) 0xFFE0 else 0xF7E0;
    channel.control = @fromBackingInt(((@backingInt(channel.control) & ~mask) | (value & mask)) & stored_bits);

    if (!channel.control.enabled) {
        channel.request_delay = null;
        return;
    }
    if (was_enabled) return;

    channel.source = channel.source_written & @as(u32, if (number == 0) 0x07FF_FFFF else 0x0FFF_FFFF);
    channel.destination = dma.destinationWritten(number);
    channel.units_left = dma.unitsWritten(number);
    if (channel.control.start == .immediately) channel.request_delay = 2;
}

fn destinationWritten(dma: *const Dma, number: u2) u32 {
    return dma.channels[number].destination_written & @as(u32, if (number == 3) 0x0FFF_FFFF else 0x07FF_FFFF);
}

fn unitsWritten(dma: *const Dma, number: u2) u32 {
    const count_mask: u16 = if (number == 3) 0xFFFF else 0x3FFF;
    const count = dma.channels[number].count_written & count_mask;
    return if (count == 0) @as(u32, count_mask) + 1 else count;
}

pub fn holdsBus(dma: *const Dma) bool {
    return dma.phase != .idle or dma.readyChannel() != null;
}

fn readyChannel(dma: *const Dma) ?u2 {
    for (dma.channels, 0..) |channel, number| {
        if (channel.request_delay == 0) return @intCast(number);
    }
    return null;
}

pub fn tick(dma: *Dma, signal: ?Signal) u4 {
    for (&dma.channels) |*channel| {
        if (channel.request_delay) |delay| channel.request_delay = delay -| 1;
    }
    if (signal) |raised| dma.heed(raised);
    const channel = dma.channels[dma.running];
    const last_write_ends = dma.phase == .writing and dma.cycles_left == 1 and channel.units_left == 1;
    return if (last_write_ends and channel.control.interrupt) @as(u4, 1) << dma.running else 0;
}

// NBA hw-test, ppu/status-irq-dma, for the delay and for video capture waiting for the next frame.
fn heed(dma: *Dma, signal: Signal) void {
    const capture = &dma.channels[3];
    switch (signal) {
        .vertical_blank => for (&dma.channels) |*channel| channel.arm(.vertical_blank),
        .horizontal_blank => for (&dma.channels) |*channel| channel.arm(.horizontal_blank),
        .capture_line => if (dma.capturing) capture.arm(.special),
        .capture_ended => {
            const set_to_capture = capture.control.enabled and capture.control.start == .special;
            if (dma.capturing) {
                dma.capturing = false;
                if (set_to_capture) {
                    capture.control.enabled = false;
                    capture.request_delay = null;
                }
            } else {
                dma.capturing = set_to_capture;
            }
        },
    }
}

// NBA hw-test, dma/start-delay and dma/force-nseq-access, for the idle cycle on each side of a transfer.
pub fn beginCycle(dma: *Dma) ?Beginning {
    if (dma.cycles_left > 0) return null;
    switch (dma.phase) {
        .idle => {
            dma.phase = .taking_bus;
            dma.cycles_left = 1;
            return null;
        },
        .taking_bus, .writing => {
            if (dma.phase == .writing) dma.finishUnit();
            const next = dma.readyChannel() orelse {
                dma.phase = .releasing;
                dma.cycles_left = 1;
                return null;
            };
            dma.running_first_unit = dma.phase == .taking_bus or next != dma.running;
            dma.running = next;
            dma.phase = .reading;
            return dma.beginning(dma.channels[next].source);
        },
        .reading => {
            dma.phase = .writing;
            return dma.beginning(dma.channels[dma.running].destination);
        },
        .releasing => unreachable,
    }
}

fn beginning(dma: *const Dma, address: u32) Beginning {
    const width = dma.channels[dma.running].control.width;
    return .{
        .width = width,
        .address = address & ~(width.bytes() - 1),
        .access = if (dma.running_first_unit) .nonsequential else .sequential,
    };
}

pub fn accessTakes(dma: *Dma, cycles: u8) void {
    dma.cycles_left = cycles;
}

// NBA hw-test, dma/latch.
pub fn endCycle(dma: *Dma) Ended {
    dma.cycles_left -= 1;
    if (dma.cycles_left > 0) return .nothing;

    const channel = &dma.channels[dma.running];
    const width = channel.control.width;
    switch (dma.phase) {
        .idle => unreachable,
        .taking_bus => return .nothing,
        .reading => {
            if (channel.source < first_readable_source) return .nothing;
            return .{ .read = .{ .width = width, .address = channel.source & ~(width.bytes() - 1) } };
        },
        .writing => {
            const address = channel.destination & ~(width.bytes() - 1);
            const data = switch (width) {
                .halfword => (channel.latch >> @intCast(8 * (address & 2))) & 0xFFFF,
                .word => channel.latch,
            };
            return .{ .wrote = .{ .width = width, .address = address, .data = data } };
        },
        .releasing => {
            dma.phase = .idle;
            return .nothing;
        },
    }
}

fn finishUnit(dma: *Dma) void {
    const channel = &dma.channels[dma.running];
    const width = channel.control.width;
    channel.source = stepped(channel.source, channel.control.source_step, width);
    channel.destination = stepped(channel.destination, channel.control.destination_step, width);
    channel.units_left -= 1;
    if (channel.units_left > 0) return;

    channel.request_delay = null;
    if (channel.control.repeat and channel.control.start != .immediately) {
        channel.units_left = dma.unitsWritten(dma.running);
        if (channel.control.destination_step == .increment_and_reload) channel.destination = dma.destinationWritten(dma.running);
    } else {
        channel.control.enabled = false;
    }
}

fn stepped(address: u32, step: Control.Step, width: Width) u32 {
    return switch (step) {
        .increment, .increment_and_reload => address +% width.bytes(),
        .decrement => address -% width.bytes(),
        .fixed => address,
    };
}

pub fn keep(dma: *Dma, data: u32) void {
    const channel = &dma.channels[dma.running];
    channel.latch = switch (channel.control.width) {
        .halfword => (data & 0xFFFF) * 0x0001_0001,
        .word => data,
    };
}

const expectEqual = std.testing.expectEqual;

const enabled = 0x8000;
const interrupt_enabled = 0x4000;
const at_vertical_blank = 0x1000;
const at_horizontal_blank = 0x2000;
const at_special = 0x3000;
const words = 0x0400;
const repeating = 0x0200;
const source_decrements = 0x0080;
const source_fixed = 0x0100;
const source_step_3 = 0x0180;
const destination_decrements = 0x0020;
const destination_fixed = 0x0040;
const destination_step_3 = 0x0060;

fn program(dma: *Dma, number: u2, source: u32, destination: u32, count: u16, control_bits: u16) void {
    dma.writeSource(number, .low, @truncate(source), 0xFFFF);
    dma.writeSource(number, .high, @truncate(source >> 16), 0xFFFF);
    dma.writeDestination(number, .low, @truncate(destination), 0xFFFF);
    dma.writeDestination(number, .high, @truncate(destination >> 16), 0xFFFF);
    dma.writeCount(number, count, 0xFFFF);
    dma.writeControl(number, control_bits, 0xFFFF);
}

fn afterTakingBus(number: u2, source: u32, destination: u32, count: u16, control_bits: u16) Dma {
    var dma: Dma = .powerOn();
    program(&dma, number, source, destination, count, control_bits);
    _ = dma.tick(null);
    _ = dma.tick(null);
    _ = transferCycle(&dma, 0);
    return dma;
}

const Cycle = struct { began: ?Beginning, interrupts: u4, ended: Ended };

fn transferCycle(dma: *Dma, access_cycles: u8) Cycle {
    const began = dma.beginCycle();
    if (began != null) dma.accessTakes(access_cycles);
    const interrupts = dma.tick(null);
    return .{ .began = began, .interrupts = interrupts, .ended = dma.endCycle() };
}

const Unit = struct { source: u32, destination: u32, access: Access, written: u32 };

fn moveUnit(dma: *Dma, data: u32) Unit {
    const read = transferCycle(dma, 1);
    if (read.ended == .read) dma.keep(data);
    const write = transferCycle(dma, 1);
    std.debug.assert(read.began.?.access == write.began.?.access);
    std.debug.assert(read.ended != .read or read.ended.read.address == read.began.?.address);
    return .{
        .source = read.began.?.address,
        .destination = write.ended.wrote.address,
        .access = read.began.?.access,
        .written = write.ended.wrote.data,
    };
}

test "power-on leaves every control register zero and the bus free" {
    const dma: Dma = .powerOn();

    for (0..4) |number| try expectEqual(0, dma.control(@intCast(number)));
    try expectEqual(false, dma.holdsBus());
}

test "a control register reads back its documented bits, the Game Pak request bit only on channel 3" {
    var dma: Dma = .powerOn();

    for (0..4) |number| dma.writeControl(@intCast(number), 0x7FFF, 0xFFFF);

    for (0..3) |number| try expectEqual(0x77E0, dma.control(@intCast(number)));
    try expectEqual(0x7FE0, dma.control(3));
}

test "a control write changes only the lanes in its mask" {
    var dma: Dma = .powerOn();

    dma.writeControl(1, 0x56E0, 0xFF00);
    try expectEqual(0x5600, dma.control(1));
    dma.writeControl(1, 0x00A0, 0x00FF);
    try expectEqual(0x56A0, dma.control(1));
}

// NBA hw-test, dma/start-delay.
test "an enabled immediate channel asks for the bus from the second cycle after its write" {
    var dma: Dma = .powerOn();

    program(&dma, 0, 0x0200_0000, 0x0300_0000, 1, enabled);
    try expectEqual(false, dma.holdsBus());
    _ = dma.tick(null);
    try expectEqual(false, dma.holdsBus());
    _ = dma.tick(null);
    try expectEqual(true, dma.holdsBus());
}

test "a channel waiting for the bus goes on waiting however many cycles pass" {
    var dma: Dma = .powerOn();
    program(&dma, 0, 0x0200_0000, 0x0300_0000, 1, enabled);

    for (0..5) |_| _ = dma.tick(null);

    try expectEqual(true, dma.holdsBus());
    try expectEqual(.idle, dma.phase);
}

// NBA hw-test, dma/start-delay and dma/force-nseq-access.
test "a transfer is an idle cycle, a read and a write for each unit, and an idle cycle" {
    var dma: Dma = .powerOn();
    program(&dma, 0, 0x0200_0000, 0x0300_0000, 2, enabled);
    _ = dma.tick(null);
    _ = dma.tick(null);

    try expectEqual(Cycle{ .began = null, .interrupts = 0, .ended = .nothing }, transferCycle(&dma, 0));

    try expectEqual(Cycle{
        .began = .{ .width = .halfword, .address = 0x0200_0000, .access = .nonsequential },
        .interrupts = 0,
        .ended = .{ .read = .{ .width = .halfword, .address = 0x0200_0000 } },
    }, transferCycle(&dma, 1));
    dma.keep(0x1234);
    try expectEqual(Cycle{
        .began = .{ .width = .halfword, .address = 0x0300_0000, .access = .nonsequential },
        .interrupts = 0,
        .ended = .{ .wrote = .{ .width = .halfword, .address = 0x0300_0000, .data = 0x1234 } },
    }, transferCycle(&dma, 1));

    try expectEqual(Cycle{
        .began = .{ .width = .halfword, .address = 0x0200_0002, .access = .sequential },
        .interrupts = 0,
        .ended = .{ .read = .{ .width = .halfword, .address = 0x0200_0002 } },
    }, transferCycle(&dma, 1));
    dma.keep(0x5678);
    try expectEqual(Cycle{
        .began = .{ .width = .halfword, .address = 0x0300_0002, .access = .sequential },
        .interrupts = 0,
        .ended = .{ .wrote = .{ .width = .halfword, .address = 0x0300_0002, .data = 0x5678 } },
    }, transferCycle(&dma, 1));

    try expectEqual(true, dma.holdsBus());
    try expectEqual(Cycle{ .began = null, .interrupts = 0, .ended = .nothing }, transferCycle(&dma, 0));
    try expectEqual(false, dma.holdsBus());
}

test "an access lasts the cycles the board gives it, and ends in the last" {
    var dma = afterTakingBus(1, 0x0800_0000, 0x0200_0000, 1, enabled);

    try expectEqual(0x0800_0000, transferCycle(&dma, 3).began.?.address);
    try expectEqual(Cycle{ .began = null, .interrupts = 0, .ended = .nothing }, transferCycle(&dma, 0));
    try expectEqual(Ended{ .read = .{ .width = .halfword, .address = 0x0800_0000 } }, transferCycle(&dma, 0).ended);

    try expectEqual(0x0200_0000, transferCycle(&dma, 2).began.?.address);
    try expectEqual(Ended{ .wrote = .{ .width = .halfword, .address = 0x0200_0000, .data = 0 } }, transferCycle(&dma, 0).ended);
}

// alyosha-tas gba-tests, timing/dma_long.
test "a count of zero moves 0x4000 units, or 0x10000 on channel 3" {
    for ([_]struct { number: u2, units: u32 }{
        .{ .number = 0, .units = 0x4000 },
        .{ .number = 3, .units = 0x10000 },
    }) |row| {
        var dma = afterTakingBus(row.number, 0x0200_0000, 0x0300_0000, 0, enabled | source_fixed | destination_fixed);

        for (0..row.units) |_| _ = moveUnit(&dma, 0);

        try expectEqual(.nothing, transferCycle(&dma, 0).ended);
        try expectEqual(false, dma.holdsBus());
    }
}

test "the count is 14 bits wide, or 16 on channel 3" {
    for ([_]struct { number: u2, units: u32 }{
        .{ .number = 2, .units = 1 },
        .{ .number = 3, .units = 0x4001 },
    }) |row| {
        const dma = afterTakingBus(row.number, 0x0200_0000, 0x0300_0000, 0x4001, enabled | source_fixed | destination_fixed);

        try expectEqual(row.units, dma.channels[row.number].units_left);
    }
}

test "a count whose 14 bits are zero moves 0x4000 units" {
    const dma = afterTakingBus(2, 0x0200_0000, 0x0300_0000, 0xC000, enabled);

    try expectEqual(0x4000, dma.channels[2].units_left);
}

test "a count written in two byte lanes is taken whole" {
    var dma: Dma = .powerOn();
    dma.writeCount(1, 0xFF34, 0x00FF);
    dma.writeCount(1, 0x12FF, 0xFF00);

    dma.writeControl(1, enabled, 0xFFFF);

    try expectEqual(0x1234, dma.channels[1].units_left);
}

test "each address steps up, down or not at all by the unit's size after the write" {
    for ([_]struct { control_bits: u16, source: u32, destination: u32 }{
        .{ .control_bits = 0, .source = 0x0200_0102, .destination = 0x0300_0102 },
        .{ .control_bits = source_decrements | destination_fixed, .source = 0x0200_00FE, .destination = 0x0300_0100 },
        .{ .control_bits = source_fixed | destination_decrements, .source = 0x0200_0100, .destination = 0x0300_00FE },
        .{ .control_bits = words, .source = 0x0200_0104, .destination = 0x0300_0104 },
        .{ .control_bits = words | source_decrements | destination_decrements, .source = 0x0200_00FC, .destination = 0x0300_00FC },
    }) |row| {
        var dma = afterTakingBus(1, 0x0200_0100, 0x0300_0100, 2, enabled | row.control_bits);

        const first = moveUnit(&dma, 0);
        try expectEqual(0x0200_0100, first.source);
        try expectEqual(0x0300_0100, first.destination);

        const second = moveUnit(&dma, 0);
        try expectEqual(row.source, second.source);
        try expectEqual(row.destination, second.destination);
    }
}

test "step setting 3 increments either address" {
    var dma = afterTakingBus(1, 0x0200_0100, 0x0300_0100, 2, enabled | source_step_3 | destination_step_3);
    _ = moveUnit(&dma, 0);

    const second = moveUnit(&dma, 0);

    try expectEqual(0x0200_0102, second.source);
    try expectEqual(0x0300_0102, second.destination);
}

test "an access is made at its address aligned to the unit, and the address steps from where it was" {
    var halfwords = afterTakingBus(1, 0x0200_0101, 0x0300_0103, 2, enabled);
    _ = moveUnit(&halfwords, 0);
    try expectEqual(Unit{ .source = 0x0200_0102, .destination = 0x0300_0104, .access = .sequential, .written = 0 }, moveUnit(&halfwords, 0));

    var whole_words = afterTakingBus(1, 0x0200_0103, 0x0300_0102, 2, enabled | words);
    try expectEqual(Unit{ .source = 0x0200_0100, .destination = 0x0300_0100, .access = .nonsequential, .written = 0 }, moveUnit(&whole_words, 0));
    try expectEqual(Unit{ .source = 0x0200_0104, .destination = 0x0300_0104, .access = .sequential, .written = 0 }, moveUnit(&whole_words, 0));
}

test "an address that steps past either end of its 32 bits wraps" {
    var down = afterTakingBus(1, 0x0000_0000, 0x0300_0000, 2, enabled | source_decrements);
    _ = moveUnit(&down, 0);
    try expectEqual(0xFFFF_FFFE, moveUnit(&down, 0).source);

    var up = afterTakingBus(1, 0x0000_0000, 0x0300_0000, 3, enabled | source_decrements);
    _ = moveUnit(&up, 0);
    _ = moveUnit(&up, 0);
    up.writeControl(1, enabled, 0xFFFF);
    try expectEqual(0x0000_0000, moveUnit(&up, 0).source);
}

test "a source is 27 bits on channel 0 and a destination 27 bits below channel 3; the rest are 28" {
    for ([_]struct { number: u2, source: u32, destination: u32 }{
        .{ .number = 0, .source = 0x07FF_FF00, .destination = 0x07FF_FF00 },
        .{ .number = 1, .source = 0x0FFF_FF00, .destination = 0x07FF_FF00 },
        .{ .number = 2, .source = 0x0FFF_FF00, .destination = 0x07FF_FF00 },
        .{ .number = 3, .source = 0x0FFF_FF00, .destination = 0x0FFF_FF00 },
    }) |row| {
        var dma = afterTakingBus(row.number, 0xFFFF_FF00, 0xFFFF_FF00, 1, enabled);

        const unit = moveUnit(&dma, 0);

        try expectEqual(row.source, unit.source);
        try expectEqual(row.destination, unit.destination);
    }
}

test "an address written in byte lanes is taken whole" {
    var dma: Dma = .powerOn();
    dma.writeSource(3, .low, 0xFF78, 0x00FF);
    dma.writeSource(3, .low, 0x56FF, 0xFF00);
    dma.writeSource(3, .high, 0xFF34, 0x00FF);
    dma.writeSource(3, .high, 0x02FF, 0xFF00);
    dma.writeDestination(3, .high, 0x0300, 0xFFFF);
    dma.writeDestination(3, .low, 0x9ABC, 0xFFFF);

    dma.writeControl(3, enabled, 0xFFFF);

    try expectEqual(0x0234_5678, dma.channels[3].source);
    try expectEqual(0x0300_9ABC, dma.channels[3].destination);
}

// NBA hw-test, dma/latch.
test "a halfword read fills both halves of the channel's latch, and a halfword write sends the half its address selects" {
    var dma = afterTakingBus(1, 0x0200_0000, 0x0300_0000, 1, enabled);
    try expectEqual(0xBEEF, moveUnit(&dma, 0xBEEF).written);
    try expectEqual(0xBEEF_BEEF, dma.channels[1].latch);
    _ = transferCycle(&dma, 0);

    dma.channels[1].latch = 0x1111_2222;
    for ([_]struct { destination: u32, written: u32 }{
        .{ .destination = 0x0300_0000, .written = 0x2222 },
        .{ .destination = 0x0300_0002, .written = 0x1111 },
    }) |row| {
        var sending = dma;
        program(&sending, 1, 0x0000_0000, row.destination, 1, enabled);
        _ = sending.tick(null);
        _ = sending.tick(null);
        _ = transferCycle(&sending, 0);

        try expectEqual(row.written, moveUnit(&sending, 0).written);
    }
}

// NBA hw-test, dma/latch.
test "a word read fills the latch and a word write sends all of it" {
    var dma = afterTakingBus(1, 0x0200_0000, 0x0300_0000, 1, enabled | words);

    try expectEqual(0xCAFE_BEEF, moveUnit(&dma, 0xCAFE_BEEF).written);
}

// NBA hw-test, dma/latch.
test "a source below 0x02000000 takes its cycles but is not read, so the write sends what the latch held" {
    var dma = afterTakingBus(1, 0x0200_0000, 0x0300_0000, 1, enabled | words);
    _ = moveUnit(&dma, 0xCAFE_BEEF);
    _ = transferCycle(&dma, 0);

    program(&dma, 1, 0x01FF_FFFC, 0x0300_0000, 2, enabled | words);
    _ = dma.tick(null);
    _ = dma.tick(null);
    _ = transferCycle(&dma, 0);

    const below = transferCycle(&dma, 1);
    try expectEqual(0x01FF_FFFC, below.began.?.address);
    try expectEqual(.nothing, below.ended);
    try expectEqual(0xCAFE_BEEF, transferCycle(&dma, 1).ended.wrote.data);

    try expectEqual(Ended{ .read = .{ .width = .word, .address = 0x0200_0000 } }, transferCycle(&dma, 1).ended);
}

test "each channel has a latch of its own" {
    var dma = afterTakingBus(1, 0x0200_0000, 0x0300_0000, 1, enabled | words);
    _ = moveUnit(&dma, 0xCAFE_BEEF);
    _ = transferCycle(&dma, 0);

    program(&dma, 2, 0x0000_0000, 0x0300_0000, 1, enabled | words);
    _ = dma.tick(null);
    _ = dma.tick(null);
    _ = transferCycle(&dma, 0);

    try expectEqual(0, moveUnit(&dma, 0).written);
}

test "an immediate transfer clears its enable bit when it finishes, repeat set or not, and can be started again" {
    var dma = afterTakingBus(2, 0x0200_0000, 0x0300_0000, 1, enabled | repeating);
    try expectEqual(enabled | repeating, dma.control(2));

    _ = moveUnit(&dma, 0);
    _ = transferCycle(&dma, 0);
    try expectEqual(repeating, dma.control(2));
    for (0..4) |_| _ = dma.tick(null);
    try expectEqual(false, dma.holdsBus());

    dma.writeControl(2, enabled, 0xFFFF);
    _ = dma.tick(null);
    _ = dma.tick(null);
    _ = transferCycle(&dma, 0);
    try expectEqual(0x0200_0000, moveUnit(&dma, 0).source);
}

// alyosha-tas gba-tests, DMA/DMA_Mode_Change.
test "a channel enabled for a later start does not ask for the bus without its signal, even when rewritten to start immediately" {
    var dma: Dma = .powerOn();
    program(&dma, 0, 0x0200_0000, 0x0300_0000, 1, enabled | at_vertical_blank);
    for (0..4) |_| _ = dma.tick(null);
    try expectEqual(false, dma.holdsBus());

    dma.writeControl(0, enabled, 0xFFFF);
    for (0..4) |_| _ = dma.tick(null);

    try expectEqual(false, dma.holdsBus());
    try expectEqual(enabled, dma.control(0));
}

test "a channel waiting to start immediately still runs when it is rewritten to start later" {
    var dma: Dma = .powerOn();
    program(&dma, 0, 0x0200_0000, 0x0300_0000, 1, enabled);
    _ = dma.tick(null);

    dma.writeControl(0, enabled | at_vertical_blank, 0xFFFF);
    _ = dma.tick(null);

    try expectEqual(true, dma.holdsBus());
}

test "addresses and count are taken when the enable bit rises, and writes after that wait for the next rise" {
    var dma: Dma = .powerOn();
    program(&dma, 1, 0x0200_0000, 0x0300_0000, 1, enabled);

    dma.writeSource(1, .low, 0x0100, 0xFFFF);
    dma.writeDestination(1, .low, 0x0100, 0xFFFF);
    dma.writeCount(1, 2, 0xFFFF);
    dma.writeControl(1, enabled, 0xFFFF);
    _ = dma.tick(null);
    _ = dma.tick(null);
    _ = transferCycle(&dma, 0);

    try expectEqual(Unit{ .source = 0x0200_0000, .destination = 0x0300_0000, .access = .nonsequential, .written = 0 }, moveUnit(&dma, 0));
    try expectEqual(.nothing, transferCycle(&dma, 0).ended);
    try expectEqual(false, dma.holdsBus());
}

test "width and steps are read from the control register as each unit runs" {
    var dma: Dma = .powerOn();
    program(&dma, 1, 0x0200_0100, 0x0300_0100, 2, enabled);

    dma.writeControl(1, enabled | words | source_decrements, 0xFFFF);
    _ = dma.tick(null);
    _ = dma.tick(null);
    _ = transferCycle(&dma, 0);

    try expectEqual(0xCAFE_BEEF, moveUnit(&dma, 0xCAFE_BEEF).written);
    try expectEqual(Unit{ .source = 0x0200_00FC, .destination = 0x0300_0104, .access = .sequential, .written = 0 }, moveUnit(&dma, 0));
}

test "a channel disabled while it waits never runs" {
    var dma: Dma = .powerOn();
    program(&dma, 0, 0x0200_0000, 0x0300_0000, 1, enabled);
    _ = dma.tick(null);

    dma.writeControl(0, 0, 0xFFFF);
    for (0..4) |_| _ = dma.tick(null);

    try expectEqual(false, dma.holdsBus());
}

test "a channel disabled by its own unit's write gives up the bus after that unit" {
    var dma = afterTakingBus(0, 0x0200_0000, 0x0400_00BA, 4, enabled);

    _ = moveUnit(&dma, 0);
    dma.writeControl(0, 0, 0xFFFF);

    try expectEqual(Cycle{ .began = null, .interrupts = 0, .ended = .nothing }, transferCycle(&dma, 0));
    try expectEqual(false, dma.holdsBus());
}

test "a channel whose last unit writes its own enable bit finishes all the same" {
    var dma = afterTakingBus(0, 0x0200_0000, 0x0400_00BA, 1, enabled);

    _ = moveUnit(&dma, 0);
    dma.writeControl(0, enabled, 0xFFFF);

    try expectEqual(Cycle{ .began = null, .interrupts = 0, .ended = .nothing }, transferCycle(&dma, 0));
    try expectEqual(.{ false, 0 }, .{ dma.holdsBus(), dma.control(0) });
}

test "a transfer with its interrupt enabled requests it in the last cycle of its last write" {
    var dma = afterTakingBus(2, 0x0200_0000, 0x0800_0000, 2, enabled | interrupt_enabled);

    try expectEqual(0, transferCycle(&dma, 1).interrupts);
    try expectEqual(0, transferCycle(&dma, 2).interrupts);
    try expectEqual(0, transferCycle(&dma, 0).interrupts);

    try expectEqual(0, transferCycle(&dma, 1).interrupts);
    try expectEqual(0, transferCycle(&dma, 2).interrupts);
    try expectEqual(0b0100, transferCycle(&dma, 0).interrupts);

    try expectEqual(0, transferCycle(&dma, 0).interrupts);
    try expectEqual(0, dma.tick(null));
}

test "a transfer with its interrupt disabled requests none" {
    var dma = afterTakingBus(2, 0x0200_0000, 0x0300_0000, 1, enabled);

    try expectEqual(0, transferCycle(&dma, 1).interrupts);
    try expectEqual(0, transferCycle(&dma, 1).interrupts);
    try expectEqual(0, transferCycle(&dma, 0).interrupts);
}

test "a lower-numbered channel that becomes ready takes the next unit with no idle cycle, and each change of channel opens nonsequentially" {
    var dma = afterTakingBus(2, 0x0200_0000, 0x0300_0000, 3, enabled);
    try expectEqual(Unit{ .source = 0x0200_0000, .destination = 0x0300_0000, .access = .nonsequential, .written = 0 }, moveUnit(&dma, 0));

    program(&dma, 1, 0x0200_1000, 0x0300_1000, 2, enabled);
    try expectEqual(Unit{ .source = 0x0200_0002, .destination = 0x0300_0002, .access = .sequential, .written = 0 }, moveUnit(&dma, 0));

    try expectEqual(Unit{ .source = 0x0200_1000, .destination = 0x0300_1000, .access = .nonsequential, .written = 0 }, moveUnit(&dma, 0));
    try expectEqual(Unit{ .source = 0x0200_1002, .destination = 0x0300_1002, .access = .sequential, .written = 0 }, moveUnit(&dma, 0));

    try expectEqual(Unit{ .source = 0x0200_0004, .destination = 0x0300_0004, .access = .nonsequential, .written = 0 }, moveUnit(&dma, 0));
    try expectEqual(Cycle{ .began = null, .interrupts = 0, .ended = .nothing }, transferCycle(&dma, 0));
    try expectEqual(false, dma.holdsBus());
}

test "a channel that becomes ready as the bus is given up waits an idle cycle of its own" {
    var dma = afterTakingBus(1, 0x0200_0000, 0x0300_0000, 1, enabled);
    _ = moveUnit(&dma, 0);
    program(&dma, 0, 0x0200_1000, 0x0300_1000, 1, enabled);
    _ = dma.tick(null);

    try expectEqual(Cycle{ .began = null, .interrupts = 0, .ended = .nothing }, transferCycle(&dma, 0));
    try expectEqual(true, dma.holdsBus());
    try expectEqual(Cycle{ .began = null, .interrupts = 0, .ended = .nothing }, transferCycle(&dma, 0));

    try expectEqual(Unit{ .source = 0x0200_1000, .destination = 0x0300_1000, .access = .nonsequential, .written = 0 }, moveUnit(&dma, 0));
}

fn asksForBusAfter(dma: *Dma, signal: Signal) bool {
    _ = dma.tick(signal);
    _ = dma.tick(null);
    _ = dma.tick(null);
    return dma.holdsBus();
}

// NBA hw-test, ppu/status-irq-dma.
test "a signalled channel asks for the bus from the second cycle after its signal" {
    var dma: Dma = .powerOn();
    program(&dma, 0, 0x0200_0000, 0x0300_0000, 1, enabled | at_horizontal_blank);

    _ = dma.tick(.horizontal_blank);
    try expectEqual(false, dma.holdsBus());
    _ = dma.tick(null);
    try expectEqual(false, dma.holdsBus());
    _ = dma.tick(null);
    try expectEqual(true, dma.holdsBus());
}

test "a channel starts on the signal of its start setting and on no other, and channels 0 to 2 set to special on none" {
    for ([_]struct { start: u16, started_by: ?Signal }{
        .{ .start = at_vertical_blank, .started_by = .vertical_blank },
        .{ .start = at_horizontal_blank, .started_by = .horizontal_blank },
        .{ .start = at_special, .started_by = null },
    }) |row| {
        for (0..3) |number| {
            for (std.enums.values(Signal)) |signal| {
                var dma: Dma = .powerOn();
                program(&dma, @intCast(number), 0x0200_0000, 0x0300_0000, 1, enabled | row.start);

                try expectEqual(signal == row.started_by, asksForBusAfter(&dma, signal));
            }
        }
    }
}

test "channel 3 starts at vertical blank and at horizontal blank as the others do" {
    for ([_]struct { start: u16, signal: Signal }{
        .{ .start = at_vertical_blank, .signal = .vertical_blank },
        .{ .start = at_horizontal_blank, .signal = .horizontal_blank },
    }) |row| {
        var dma: Dma = .powerOn();
        program(&dma, 3, 0x0200_0000, 0x0300_0000, 1, enabled | row.start);

        try expectEqual(true, asksForBusAfter(&dma, row.signal));
    }
}

test "a signal starts no channel that is disabled" {
    var dma: Dma = .powerOn();
    program(&dma, 0, 0x0200_0000, 0x0300_0000, 1, at_vertical_blank);

    try expectEqual(false, asksForBusAfter(&dma, .vertical_blank));
}

test "the start setting is read when a signal arrives, not when the channel was enabled" {
    var dma: Dma = .powerOn();
    program(&dma, 0, 0x0200_0000, 0x0300_0000, 1, enabled | at_vertical_blank);

    dma.writeControl(0, enabled | at_horizontal_blank, 0xFFFF);

    try expectEqual(false, asksForBusAfter(&dma, .vertical_blank));
    try expectEqual(true, asksForBusAfter(&dma, .horizontal_blank));
}

test "a second signal does not restart the delay of a channel the first has started" {
    var dma: Dma = .powerOn();
    program(&dma, 0, 0x0200_0000, 0x0300_0000, 1, enabled | at_horizontal_blank);

    _ = dma.tick(.horizontal_blank);
    _ = dma.tick(.horizontal_blank);
    _ = dma.tick(null);

    try expectEqual(true, dma.holdsBus());
}

test "a signal for the channel that is running changes nothing" {
    var dma: Dma = .powerOn();
    program(&dma, 0, 0x0200_0000, 0x0300_0000, 2, enabled | at_horizontal_blank);
    try expectEqual(true, asksForBusAfter(&dma, .horizontal_blank));
    _ = transferCycle(&dma, 0);
    _ = moveUnit(&dma, 0);

    _ = dma.tick(.horizontal_blank);

    try expectEqual(@as(?Beginning, .{ .width = .halfword, .address = 0x0200_0002, .access = .sequential }), transferCycle(&dma, 1).began);
}

// NBA hw-test, ppu/status-irq-dma.
test "a signalled transfer without repeat clears its enable bit when it finishes, and the next signal starts nothing" {
    var dma: Dma = .powerOn();
    program(&dma, 1, 0x0200_0000, 0x0300_0000, 1, enabled | at_vertical_blank);
    try expectEqual(true, asksForBusAfter(&dma, .vertical_blank));
    _ = transferCycle(&dma, 0);

    _ = moveUnit(&dma, 0);
    _ = transferCycle(&dma, 0);

    try expectEqual(at_vertical_blank, dma.control(1));
    try expectEqual(false, asksForBusAfter(&dma, .vertical_blank));
}

test "a repeating channel keeps its enable bit and runs again on each signal, its source going on from where it stopped" {
    var dma: Dma = .powerOn();
    program(&dma, 1, 0x0200_0000, 0x0300_0000, 2, enabled | repeating | at_horizontal_blank);

    for ([_]u32{ 0x0200_0000, 0x0200_0004, 0x0200_0008 }) |source| {
        try expectEqual(true, asksForBusAfter(&dma, .horizontal_blank));
        _ = transferCycle(&dma, 0);
        try expectEqual(source, moveUnit(&dma, 0).source);
        try expectEqual(source + 2, moveUnit(&dma, 0).source);
        _ = transferCycle(&dma, 0);

        try expectEqual(enabled | repeating | at_horizontal_blank, dma.control(1));
        try expectEqual(false, dma.holdsBus());
    }
}

test "a repeating channel takes its count again as its transfer finishes, from the register as written by then" {
    var dma: Dma = .powerOn();
    program(&dma, 1, 0x0200_0000, 0x0300_0000, 1, enabled | repeating | at_horizontal_blank);
    try expectEqual(true, asksForBusAfter(&dma, .horizontal_blank));
    _ = transferCycle(&dma, 0);

    dma.writeCount(1, 2, 0xFFFF);
    _ = moveUnit(&dma, 0);
    _ = transferCycle(&dma, 0);
    dma.writeCount(1, 5, 0xFFFF);

    try expectEqual(2, dma.channels[1].units_left);
}

test "a repeating channel whose count register is zero takes 0x4000 units again, or 0x10000 on channel 3" {
    for ([_]struct { number: u2, units: u32 }{
        .{ .number = 0, .units = 0x4000 },
        .{ .number = 3, .units = 0x10000 },
    }) |row| {
        var dma: Dma = .powerOn();
        program(&dma, row.number, 0x0200_0000, 0x0300_0000, 1, enabled | repeating | at_horizontal_blank);
        dma.writeCount(row.number, 0, 0xFFFF);
        try expectEqual(true, asksForBusAfter(&dma, .horizontal_blank));
        _ = transferCycle(&dma, 0);

        _ = moveUnit(&dma, 0);
        _ = transferCycle(&dma, 0);

        try expectEqual(row.units, dma.channels[row.number].units_left);
    }
}

test "a repeating channel takes its destination again only with step setting 3, from the register as written by then" {
    for ([_]struct { step: u16, second_destination: u32 }{
        .{ .step = 0, .second_destination = 0x0300_0002 },
        .{ .step = destination_decrements, .second_destination = 0x02FF_FFFE },
        .{ .step = destination_fixed, .second_destination = 0x0300_0000 },
        .{ .step = destination_step_3, .second_destination = 0x0300_0100 },
    }) |row| {
        var dma: Dma = .powerOn();
        program(&dma, 1, 0x0200_0000, 0x0300_0000, 1, enabled | repeating | at_horizontal_blank | row.step);
        dma.writeDestination(1, .low, 0x0100, 0xFFFF);

        for ([_]u32{ 0x0300_0000, row.second_destination }) |destination| {
            try expectEqual(true, asksForBusAfter(&dma, .horizontal_blank));
            _ = transferCycle(&dma, 0);
            try expectEqual(destination, moveUnit(&dma, 0).destination);
            _ = transferCycle(&dma, 0);
        }
    }
}

test "a destination taken again is 27 bits below channel 3 and 28 on it" {
    for ([_]struct { number: u2, destination: u32 }{
        .{ .number = 2, .destination = 0x07FF_FF00 },
        .{ .number = 3, .destination = 0x0FFF_FF00 },
    }) |row| {
        var dma: Dma = .powerOn();
        program(&dma, row.number, 0x0200_0000, 0xFFFF_FF00, 1, enabled | repeating | at_horizontal_blank | destination_step_3);
        try expectEqual(true, asksForBusAfter(&dma, .horizontal_blank));
        _ = transferCycle(&dma, 0);

        _ = moveUnit(&dma, 0);
        _ = transferCycle(&dma, 0);

        try expectEqual(row.destination, dma.channels[row.number].destination);
    }
}

// NBA hw-test, ppu/status-irq-dma.
test "channel 3 set to video capture starts on a capture line only once a capture range has ended with it enabled" {
    var dma: Dma = .powerOn();
    program(&dma, 3, 0x0200_0000, 0x0300_0000, 1, enabled | repeating | at_special);
    try expectEqual(false, asksForBusAfter(&dma, .capture_line));

    _ = dma.tick(.capture_ended);

    try expectEqual(true, asksForBusAfter(&dma, .capture_line));
}

test "video capture starts channel 3 alone" {
    var dma: Dma = .powerOn();
    for (0..4) |number| program(&dma, @intCast(number), 0x0200_0000, 0x0300_0000, 1, enabled | at_special);
    _ = dma.tick(.capture_ended);
    try expectEqual(true, asksForBusAfter(&dma, .capture_line));
    _ = transferCycle(&dma, 0);

    _ = moveUnit(&dma, 0);
    _ = transferCycle(&dma, 0);

    try expectEqual(false, dma.holdsBus());
    try expectEqual(.{ enabled | at_special, enabled | at_special, enabled | at_special, at_special }, .{ dma.control(0), dma.control(1), dma.control(2), dma.control(3) });
}

test "the end of a capture range disables a capturing channel 3, and one enabled again waits for the range to end once more" {
    var dma: Dma = .powerOn();
    program(&dma, 3, 0x0200_0000, 0x0300_0000, 1, enabled | repeating | at_special);
    _ = dma.tick(.capture_ended);

    _ = dma.tick(.capture_ended);
    try expectEqual(repeating | at_special, dma.control(3));

    dma.writeControl(3, enabled | repeating | at_special, 0xFFFF);
    try expectEqual(false, asksForBusAfter(&dma, .capture_line));
    _ = dma.tick(.capture_ended);
    try expectEqual(enabled | repeating | at_special, dma.control(3));
    try expectEqual(true, asksForBusAfter(&dma, .capture_line));
}

test "the end of a capture range takes the bus request from a capturing channel 3 that has not run" {
    var dma: Dma = .powerOn();
    program(&dma, 3, 0x0200_0000, 0x0300_0000, 1, enabled | repeating | at_special);
    _ = dma.tick(.capture_ended);
    try expectEqual(true, asksForBusAfter(&dma, .capture_line));

    _ = dma.tick(.capture_ended);

    try expectEqual(false, dma.holdsBus());
}

test "a capture range that ends with channel 3 disabled ends capturing, so one enabled after it waits for the next" {
    var dma: Dma = .powerOn();
    program(&dma, 3, 0x0200_0000, 0x0300_0000, 1, enabled | repeating | at_special);
    _ = dma.tick(.capture_ended);
    dma.writeControl(3, 0, 0xFFFF);

    _ = dma.tick(.capture_ended);
    dma.writeControl(3, enabled | repeating | at_special, 0xFFFF);

    try expectEqual(false, asksForBusAfter(&dma, .capture_line));
}

test "a capture range that ends with channel 3 disabled, or enabled for another start, does not begin capturing" {
    for ([_]u16{ repeating | at_special, enabled | repeating | at_horizontal_blank }) |control_at_end| {
        var dma: Dma = .powerOn();
        program(&dma, 3, 0x0200_0000, 0x0300_0000, 1, control_at_end);

        _ = dma.tick(.capture_ended);
        dma.writeControl(3, enabled | repeating | at_special, 0xFFFF);

        try expectEqual(false, asksForBusAfter(&dma, .capture_line));
    }
}

test "the end of a capture range leaves channel 3 enabled when it has been set to another start" {
    var dma: Dma = .powerOn();
    program(&dma, 3, 0x0200_0000, 0x0300_0000, 1, enabled | repeating | at_special);
    _ = dma.tick(.capture_ended);
    dma.writeControl(3, enabled | repeating | at_horizontal_blank, 0xFFFF);

    _ = dma.tick(.capture_ended);

    try expectEqual(enabled | repeating | at_horizontal_blank, dma.control(3));
}
