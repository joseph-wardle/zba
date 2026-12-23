const std = @import("std");
const Envelope = @import("Envelope.zig");
const Length = @import("Length.zig");
const Noise = @This();

length: Length,
envelope: Envelope,
rate: Rate,
shift_register: u15,
high: bool,
playing: bool,
cycles_left: u24,

// GBATEK, "GBA Sound Channel 4 - Noise".
const Rate = packed struct(u8) { divider: u3, seven_bits: bool, doublings: u4 };

const longest_length = 64;

pub fn powerOn() Noise {
    const silent: Rate = @fromBackingInt(0);
    return .{
        .length = .powerOn(),
        .envelope = .powerOn(),
        .rate = silent,
        .shift_register = 0,
        .high = false,
        .playing = false,
        .cycles_left = periodOf(silent),
    };
}

pub fn lengthAndEnvelope(noise: *const Noise) u16 {
    return @as(u16, noise.envelope.register()) << 8;
}

pub fn writeLengthAndEnvelope(noise: *Noise, value: u16, mask: u16) void {
    if (mask & 0x00FF != 0) noise.length.write(longest_length, @as(u6, @truncate(value)));
    if (mask & 0xFF00 != 0) {
        noise.envelope.write(@truncate(value >> 8));
        if (noise.envelope.silencesChannel()) noise.playing = false;
    }
}

pub fn control(noise: *const Noise) u16 {
    return @as(u16, @intFromBool(noise.length.counted)) << 14 | @backingInt(noise.rate);
}

// GBATEK, "GBA Sound Channel 4 - Noise", for the value shifting begins from.
pub fn writeControl(noise: *Noise, value: u16, mask: u16) void {
    const written = merged(noise.control(), value, mask);
    noise.rate = @fromBackingInt(@truncate(written));
    noise.length.counted = written & 0x4000 != 0;
    if (value & mask & 0x8000 == 0) return;

    noise.playing = !noise.envelope.silencesChannel();
    noise.length.restart(longest_length);
    noise.envelope.restart();
    noise.cycles_left = periodOf(noise.rate);
    noise.shift_register = if (noise.rate.seven_bits) 0x40 else 0x4000;
    noise.high = false;
}

// GBATEK, "GBA Sound Channel 4 - Noise".
pub fn tick(noise: *Noise) void {
    noise.cycles_left -= 1;
    if (noise.cycles_left != 0) return;
    noise.cycles_left = periodOf(noise.rate);

    noise.high = noise.shift_register & 1 != 0;
    noise.shift_register >>= 1;
    if (noise.high) noise.shift_register ^= if (noise.rate.seven_bits) 0x60 else 0x6000;
}

pub fn stepLength(noise: *Noise) void {
    if (noise.length.stepRunsOut()) noise.playing = false;
}

pub fn stepEnvelope(noise: *Noise) void {
    noise.envelope.step();
}

pub fn digit(noise: *const Noise) u4 {
    return if (noise.playing and noise.high) noise.envelope.volume else 0;
}

// GBATEK, "GBA Sound Channel 4 - Noise".
fn periodOf(rate: Rate) u24 {
    const undoubled: u24 = if (rate.divider == 0) 32 else 64 * @as(u24, rate.divider);
    return undoubled << rate.doublings;
}

fn merged(old: u16, value: u16, mask: u16) u16 {
    return (old & ~mask) | (value & mask);
}

const expectEqual = std.testing.expectEqual;

const trigger = 0x8000;
const length_counted = 0x4000;
const seven_bits = 0x0008;
const full_volume = 0xF000;

fn triggered(length_and_envelope: u16, rate: u16) Noise {
    var noise: Noise = .powerOn();
    noise.writeLengthAndEnvelope(length_and_envelope, 0xFFFF);
    noise.writeControl(trigger | rate, 0xFFFF);
    return noise;
}

fn tickTimes(noise: *Noise, count: usize) void {
    for (0..count) |_| noise.tick();
}

fn shiftsHigh(noise: *Noise, shifts: u5) u32 {
    var high: u32 = 0;
    for (0..shifts) |shift| {
        tickTimes(noise, 32);
        if (noise.digit() != 0) high |= @as(u32, 1) << @intCast(shift);
    }
    return high;
}

test "the register shifts every 64 cycles times the divider, a divider of zero as a half, doubled by each of bits 4 to 7" {
    for ([_]struct { rate: u16, period: usize }{
        .{ .rate = 0x00, .period = 32 },
        .{ .rate = 0x01, .period = 64 },
        .{ .rate = 0x07, .period = 448 },
        .{ .rate = 0x10, .period = 64 },
        .{ .rate = 0x32, .period = 1024 },
    }) |row| {
        var noise = triggered(full_volume, seven_bits | row.rate);

        tickTimes(&noise, 7 * row.period - 1);
        try expectEqual(0, noise.digit());
        tickTimes(&noise, 1);

        try expectEqual(15, noise.digit());
    }
}

test "a trigger starts 15 bits from 0x4000, and each bit shifted out as a one is played as the volume and flips bits 13 and 14" {
    var noise = triggered(full_volume, 0);

    try expectEqual(1 << 14 | 1 << 28 | 1 << 29, shiftsHigh(&noise, 31));
}

test "with bit 3 set a trigger starts 7 bits from 0x40, and a one shifted out flips bits 5 and 6" {
    var noise = triggered(full_volume, seven_bits);

    try expectEqual(1 << 6 | 1 << 12 | 1 << 13 | 1 << 18 | 1 << 20, shiftsHigh(&noise, 21));
}

test "a trigger starts the register again, low, with a whole period before its first shift" {
    var noise = triggered(full_volume, seven_bits);
    tickTimes(&noise, 7 * 32 + 16);

    noise.writeControl(trigger | seven_bits, 0xFFFF);

    try expectEqual(0, noise.digit());
    try expectEqual(1 << 6, shiftsHigh(&noise, 12));
}

test "a noise is silent until triggered" {
    var noise: Noise = .powerOn();
    noise.writeLengthAndEnvelope(full_volume, 0xFFFF);
    noise.writeControl(seven_bits, 0xFFFF);

    try expectEqual(.{ false, 0 }, .{ noise.playing, shiftsHigh(&noise, 31) });
}

test "a counted length written as n stops the noise after 64 − n length steps" {
    var noise: Noise = .powerOn();
    noise.writeLengthAndEnvelope(full_volume | 62, 0xFFFF);
    noise.writeControl(trigger | length_counted | seven_bits, 0xFFFF);
    tickTimes(&noise, 7 * 32);

    noise.stepLength();
    try expectEqual(.{ true, 15 }, .{ noise.playing, noise.digit() });
    noise.stepLength();

    try expectEqual(.{ false, 0 }, .{ noise.playing, noise.digit() });
}

test "a length is written only by a write reaching the low byte" {
    var noise: Noise = .powerOn();
    noise.writeLengthAndEnvelope(full_volume | 63, 0xFFFF);

    noise.writeLengthAndEnvelope(full_volume, 0xFF00);
    noise.writeControl(trigger | length_counted, 0xFFFF);
    noise.stepLength();

    try expectEqual(false, noise.playing);
}

test "an envelope that silences stops the noise, and a trigger then starts nothing" {
    var noise = triggered(full_volume, 0);

    noise.writeLengthAndEnvelope(0x0700, 0xFF00);
    try expectEqual(false, noise.playing);
    noise.writeControl(trigger, 0xFFFF);

    try expectEqual(false, noise.playing);
}

test "the digit follows the envelope's steps" {
    var noise = triggered(0x5100, seven_bits);
    tickTimes(&noise, 7 * 32);

    noise.stepEnvelope();

    try expectEqual(4, noise.digit());
}

test "a write lands only in the lanes of its mask, and triggers only by a bit 15 inside it" {
    var noise: Noise = .powerOn();
    noise.writeLengthAndEnvelope(full_volume, 0xFFFF);

    noise.writeLengthAndEnvelope(0x0700, 0x00FF);
    noise.writeControl(trigger | length_counted | 0x00A5, 0x00FF);

    try expectEqual(.{ full_volume, 0x00A5, false }, .{ noise.lengthAndEnvelope(), noise.control(), noise.playing });
}
