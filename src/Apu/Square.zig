const std = @import("std");
const Envelope = @import("Envelope.zig");
const Length = @import("Length.zig");
const Square = @This();

sweep: Sweep,
duty: u2,
frequency: u11,
length: Length,
envelope: Envelope,
playing: bool,
cycles_left: u16,
duty_step: u3,
swept_frequency: u11,
sweep_steps_left: u3,
sweeps: bool,
swept_down: bool,

// GBATEK, "GBA Sound Channel 1 - Tone & Sweep".
const Sweep = packed struct(u7) { shift: u3, falling: bool, period: u3 };

const longest_length = 64;
const high_duty_steps = [4]u4{ 1, 2, 4, 6 };

pub fn powerOn() Square {
    return .{
        .sweep = @fromBackingInt(0),
        .duty = 0,
        .frequency = 0,
        .length = .powerOn(),
        .envelope = .powerOn(),
        .playing = false,
        .cycles_left = periodOf(0),
        .duty_step = 0,
        .swept_frequency = 0,
        .sweep_steps_left = 0,
        .sweeps = false,
        .swept_down = false,
    };
}

pub fn sweepRegister(square: *const Square) u16 {
    return @backingInt(square.sweep);
}

// ares, "gba/apu/square1.cpp", and mGBA, "gb/audio.c", for a sweep that has fallen stopping the square when turned to rise.
pub fn writeSweep(square: *Square, value: u16, mask: u16) void {
    square.sweep = @fromBackingInt(@truncate(merged(square.sweepRegister(), value, mask)));
    if (square.swept_down and !square.sweep.falling) square.playing = false;
}

pub fn dutyAndEnvelope(square: *const Square) u16 {
    return @as(u16, square.envelope.register()) << 8 | @as(u16, square.duty) << 6;
}

pub fn writeDutyAndEnvelope(square: *Square, value: u16, mask: u16) void {
    if (mask & 0x00FF != 0) {
        square.duty = @truncate(value >> 6);
        square.length.write(longest_length, @as(u6, @truncate(value)));
    }
    if (mask & 0xFF00 != 0) {
        square.envelope.write(@truncate(value >> 8));
        if (square.envelope.silencesChannel()) square.playing = false;
    }
}

pub fn control(square: *const Square) u16 {
    return @as(u16, @intFromBool(square.length.counted)) << 14;
}

// ares, "gba/apu/square1.cpp", for a trigger restarting the period, keeping the duty step and settling whether the sweep runs.
pub fn writeControl(square: *Square, value: u16, mask: u16) void {
    square.frequency = @truncate(merged(square.frequency, value, mask));
    square.length.counted = merged(square.control(), value, mask) & 0x4000 != 0;
    if (value & mask & 0x8000 == 0) return;

    square.playing = !square.envelope.silencesChannel();
    square.length.restart(longest_length);
    square.envelope.restart();
    square.cycles_left = periodOf(square.frequency);
    square.swept_frequency = square.frequency;
    square.sweep_steps_left = square.sweep.period;
    square.sweeps = square.sweep.period != 0 or square.sweep.shift != 0;
    square.swept_down = square.sweep.shift != 0 and square.sweep.falling;
    if (square.sweep.shift != 0 and square.nextSweptFrequency() == null) square.playing = false;
}

pub fn tick(square: *Square) void {
    square.cycles_left -= 1;
    if (square.cycles_left != 0) return;
    square.cycles_left = periodOf(square.frequency);
    square.duty_step +%= 1;
}

pub fn stepLength(square: *Square) void {
    if (square.length.stepRunsOut()) square.playing = false;
}

pub fn stepEnvelope(square: *Square) void {
    square.envelope.step();
}

// ares, "gba/apu/square1.cpp", and mGBA, "gb/audio.c", for the frequency after a move checked again, steps counted round eight from a period of zero.
pub fn stepSweep(square: *Square) void {
    if (!square.sweeps) return;
    square.sweep_steps_left -%= 1;
    if (square.sweep_steps_left != 0) return;
    square.sweep_steps_left = square.sweep.period;
    if (square.sweep.period == 0) return;

    if (square.sweep.falling) square.swept_down = true;
    const next = square.nextSweptFrequency() orelse {
        square.playing = false;
        return;
    };
    if (square.sweep.shift == 0) return;
    square.frequency = next;
    square.swept_frequency = next;
    if (square.nextSweptFrequency() == null) square.playing = false;
}

pub fn digit(square: *const Square) u4 {
    const high = square.duty_step < high_duty_steps[square.duty];
    return if (square.playing and high) square.envelope.volume else 0;
}

// GBATEK, "GBA Sound Channel 1 - Tone & Sweep".
fn periodOf(frequency: u11) u16 {
    return 16 * (@as(u16, 2048) - frequency);
}

fn nextSweptFrequency(square: *const Square) ?u11 {
    const change = square.swept_frequency >> square.sweep.shift;
    if (square.sweep.falling) return square.swept_frequency - change;
    return std.math.add(u11, square.swept_frequency, change) catch null;
}

fn merged(old: u16, value: u16, mask: u16) u16 {
    return (old & ~mask) | (value & mask);
}

const expectEqual = std.testing.expectEqual;

const trigger = 0x8000;
const length_counted = 0x4000;
const full_volume = 0xF000;
const half_duty = 0x0080;

fn triggered(sweep: u16, duty_and_envelope: u16, frequency: u16) Square {
    var square: Square = .powerOn();
    square.writeSweep(sweep, 0xFFFF);
    square.writeDutyAndEnvelope(duty_and_envelope, 0xFFFF);
    square.writeControl(trigger | frequency, 0xFFFF);
    return square;
}

fn cyclesHigh(square: *Square, cycles: usize) usize {
    var high: usize = 0;
    for (0..cycles) |_| {
        if (square.digit() != 0) high += 1;
        square.tick();
    }
    return high;
}

fn frequencyPlayed(square: *Square) !usize {
    const longest_period = 8 * @as(usize, periodOf(0));
    var cycles_high: usize = 0;
    for ([_]bool{ true, false, true }) |high| {
        cycles_high = 0;
        while ((square.digit() != 0) == high) : (cycles_high += 1) {
            if (cycles_high == longest_period) return error.NotPlayingAtHalfDuty;
            square.tick();
        }
    }
    return 2048 - cycles_high / 4 / 16;
}

test "the duty step advances every 16 × (2048 − frequency) cycles, and the digit is the volume on the first of eight at duty 0" {
    var square = triggered(0, full_volume, 2046);

    try expectEqual(32, cyclesHigh(&square, 32));
    try expectEqual(0, cyclesHigh(&square, 7 * 32));
    try expectEqual(32, cyclesHigh(&square, 32));
}

test "the digit is the volume on 1, 2, 4 or 6 of the eight duty steps by bits 6 and 7" {
    for ([_]struct { duty: u16, steps_high: usize }{
        .{ .duty = 0x0000, .steps_high = 1 },
        .{ .duty = 0x0040, .steps_high = 2 },
        .{ .duty = 0x0080, .steps_high = 4 },
        .{ .duty = 0x00C0, .steps_high = 6 },
    }) |row| {
        var square = triggered(0, full_volume | row.duty, 2047);

        try expectEqual(row.steps_high * 16, cyclesHigh(&square, 8 * 16));
    }
}

test "a trigger restarts the period and keeps the duty step" {
    var square = triggered(0, full_volume, 2046);
    _ = cyclesHigh(&square, 32 + 16);

    square.writeControl(trigger | 2046, 0xFFFF);

    try expectEqual(0, cyclesHigh(&square, 7 * 32));
    try expectEqual(32, cyclesHigh(&square, 32));
}

test "a square is silent until triggered" {
    var square: Square = .powerOn();
    square.writeDutyAndEnvelope(full_volume, 0xFFFF);
    square.writeControl(2047, 0xFFFF);

    try expectEqual(.{ false, 0 }, .{ square.playing, cyclesHigh(&square, 8 * 16) });
}

test "a counted length written as n stops the square after 64 − n length steps" {
    var square: Square = .powerOn();
    square.writeDutyAndEnvelope(full_volume | 62, 0xFFFF);
    square.writeControl(trigger | length_counted, 0xFFFF);

    square.stepLength();
    try expectEqual(.{ true, 15 }, .{ square.playing, square.digit() });
    square.stepLength();

    try expectEqual(.{ false, 0 }, .{ square.playing, square.digit() });
}

test "an envelope that silences stops the square, and a trigger then starts nothing" {
    var square = triggered(0, full_volume, 0);

    square.writeDutyAndEnvelope(0x0700, 0xFF00);
    try expectEqual(false, square.playing);
    square.writeControl(trigger, 0xFFFF);

    try expectEqual(false, square.playing);
}

test "the digit follows the envelope's steps" {
    var square = triggered(0, 0x5100 | half_duty, 2047);

    square.stepEnvelope();

    try expectEqual(4, square.digit());
}

test "a write lands only in the lanes of its mask, and triggers only by a bit 15 inside it" {
    var square: Square = .powerOn();
    square.writeDutyAndEnvelope(full_volume, 0xFFFF);

    square.writeDutyAndEnvelope(0x0780, 0x00FF);
    square.writeControl(trigger | length_counted | 0x07F0, 0x00FF);
    try expectEqual(.{ full_volume | half_duty, 0, false }, .{ square.dutyAndEnvelope(), square.control(), square.playing });
    square.writeControl(trigger | 0x0700, 0xFF00);

    try expectEqual(2032, try frequencyPlayed(&square));
}

test "a length is written only by a write reaching the low byte" {
    var square: Square = .powerOn();
    square.writeDutyAndEnvelope(full_volume | 63, 0xFFFF);

    square.writeDutyAndEnvelope(full_volume, 0xFF00);
    square.writeControl(trigger | length_counted, 0xFFFF);
    square.stepLength();

    try expectEqual(false, square.playing);
}

test "every sweep period of steps the frequency moves by itself shifted right, up or down by bit 3" {
    for ([_]struct { sweep: u16, frequencies: [3]usize }{
        .{ .sweep = 0x12, .frequencies = .{ 640, 800, 1000 } },
        .{ .sweep = 0x1A, .frequencies = .{ 384, 288, 216 } },
        .{ .sweep = 0x22, .frequencies = .{ 512, 640, 640 } },
    }) |row| {
        var square = triggered(row.sweep, full_volume | half_duty, 512);

        for (row.frequencies) |frequency| {
            square.stepSweep();
            try expectEqual(frequency, try frequencyPlayed(&square));
        }
    }
}

test "a sweep period of zero never moves the frequency" {
    var square = triggered(0x02, full_volume | half_duty, 1024);

    for (0..8) |_| square.stepSweep();

    try expectEqual(1024, try frequencyPlayed(&square));
}

test "a sweep that would next pass 2047 stops the square, at a trigger with a shift or at a step" {
    for ([_]struct { sweep: u16, frequency: u16, playing: [2]bool }{
        .{ .sweep = 0x11, .frequency = 1400, .playing = .{ false, false } },
        .{ .sweep = 0x11, .frequency = 1024, .playing = .{ true, false } },
        .{ .sweep = 0x10, .frequency = 1024, .playing = .{ true, false } },
    }) |row| {
        var square = triggered(row.sweep, full_volume, row.frequency);
        const after_trigger = square.playing;

        square.stepSweep();

        try expectEqual(row.playing, .{ after_trigger, square.playing });
    }
}

test "a sweep with a shift of zero keeps the frequency" {
    var square = triggered(0x10, full_volume | half_duty, 1023);

    square.stepSweep();

    try expectEqual(1023, try frequencyPlayed(&square));
}

test "a sweep written after a trigger with a period of zero first moves the frequency after eight steps" {
    var square = triggered(0x02, full_volume | half_duty, 512);

    square.writeSweep(0x12, 0xFFFF);
    for (0..7) |_| square.stepSweep();
    try expectEqual(512, try frequencyPlayed(&square));
    square.stepSweep();

    try expectEqual(640, try frequencyPlayed(&square));
}

test "a sweep written after a trigger with neither period nor shift never moves the frequency" {
    var square = triggered(0x00, full_volume | half_duty, 512);

    square.writeSweep(0x12, 0xFFFF);
    for (0..16) |_| square.stepSweep();

    try expectEqual(512, try frequencyPlayed(&square));
}

test "a sweep turned to rise after it has fallen, at a trigger's check or a step, stops the square" {
    for ([_]struct { sweep: u16, steps: usize, playing: bool }{
        .{ .sweep = 0x18, .steps = 0, .playing = true },
        .{ .sweep = 0x18, .steps = 1, .playing = false },
        .{ .sweep = 0x19, .steps = 0, .playing = false },
    }) |row| {
        var square = triggered(row.sweep, full_volume, 1024);
        for (0..row.steps) |_| square.stepSweep();

        square.writeSweep(0x10, 0xFFFF);

        try expectEqual(row.playing, square.playing);
    }
}

test "a trigger forgets that the sweep has fallen" {
    var square = triggered(0x18, full_volume, 1024);
    square.stepSweep();

    square.writeControl(trigger, 0xFFFF);
    square.writeSweep(0x10, 0xFFFF);

    try expectEqual(true, square.playing);
}

test "a frequency written during a sweep is replaced at the sweep's next move" {
    var square = triggered(0x12, full_volume | half_duty, 1024);

    square.writeControl(100, 0xFFFF);
    square.stepSweep();

    try expectEqual(1280, try frequencyPlayed(&square));
}
