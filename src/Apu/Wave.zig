const std = @import("std");
const Length = @import("Length.zig");
const Wave = @This();

banks: [2]u128,
selection: Selection,
volume: Volume,
frequency: u11,
length: Length,
playing: bool,
cycles_left: u15,
played: u4,

// GBATEK, "GBA Sound Channel 3 - Wave Output".
const Selection = packed struct(u3) { two_banks: bool, bank: u1, on: bool };
const Volume = packed struct(u3) { share: enum(u2) { none, whole, half, quarter }, three_quarters: bool };

const longest_length = 256;

pub fn powerOn() Wave {
    return .{
        .banks = @splat(0),
        .selection = @fromBackingInt(0),
        .volume = @fromBackingInt(0),
        .frequency = 0,
        .length = .powerOn(),
        .playing = false,
        .cycles_left = periodOf(0),
        .played = 0,
    };
}

pub fn clearAllButRam(wave: *Wave) void {
    const banks = wave.banks;
    wave.* = .powerOn();
    wave.banks = banks;
}

pub fn selectionRegister(wave: *const Wave) u16 {
    return @as(u16, @backingInt(wave.selection)) << 5;
}

// ares, "gba/apu/wave.cpp", and mGBA, "gb/audio.c", for the wave stopped by bit 7 cleared.
pub fn writeSelection(wave: *Wave, value: u16, mask: u16) void {
    wave.selection = @fromBackingInt(@truncate(merged(wave.selectionRegister(), value, mask) >> 5));
    if (!wave.selection.on) wave.playing = false;
}

pub fn lengthAndVolume(wave: *const Wave) u16 {
    return @as(u16, @backingInt(wave.volume)) << 13;
}

pub fn writeLengthAndVolume(wave: *Wave, value: u16, mask: u16) void {
    if (mask & 0x00FF != 0) wave.length.write(longest_length, @truncate(value));
    wave.volume = @fromBackingInt(@truncate(merged(wave.lengthAndVolume(), value, mask) >> 13));
}

pub fn control(wave: *const Wave) u16 {
    return @as(u16, @intFromBool(wave.length.counted)) << 14;
}

// ares, "gba/apu/wave.cpp", and mGBA, "gb/audio.c", for a trigger leaving the digit played until the period ends.
pub fn writeControl(wave: *Wave, value: u16, mask: u16) void {
    wave.frequency = @truncate(merged(wave.frequency, value, mask));
    wave.length.counted = merged(wave.control(), value, mask) & 0x4000 != 0;
    if (value & mask & 0x8000 == 0) return;

    wave.playing = wave.selection.on;
    wave.length.restart(longest_length);
    wave.cycles_left = periodOf(wave.frequency);
}

// GBATEK, "GBA Sound Channel 3 - Wave Output", for the CPU reaching the bank not selected, a byte's high digit played first.
pub fn readRam(wave: *const Wave, word: u3) u16 {
    return @byteSwap(@as(u16, @truncate(wave.banks[~wave.selection.bank] >> ramShift(word))));
}

pub fn writeRam(wave: *Wave, word: u3, value: u16, mask: u16) void {
    const bank = &wave.banks[~wave.selection.bank];
    const lanes = @as(u128, @byteSwap(mask)) << ramShift(word);
    bank.* = (bank.* & ~lanes) | (@as(u128, @byteSwap(value)) << ramShift(word) & lanes);
}

fn ramShift(word: u3) u7 {
    return 112 - 16 * @as(u7, word);
}

// GBATEK, "GBA Sound Channel 3 - Wave Output", for wave RAM as a shift register with no position, two banks as one from the selected.
pub fn tick(wave: *Wave) void {
    wave.cycles_left -= 1;
    if (wave.cycles_left != 0) return;
    wave.cycles_left = periodOf(wave.frequency);
    if (!wave.playing) return;

    const selected = &wave.banks[wave.selection.bank];
    const other = &wave.banks[~wave.selection.bank];
    wave.played = @intCast(selected.* >> 124);
    if (wave.selection.two_banks) {
        selected.* = selected.* << 4 | other.* >> 124;
        other.* = other.* << 4 | wave.played;
    } else {
        selected.* = std.math.rotl(u128, selected.*, 4);
    }
}

pub fn stepLength(wave: *Wave) void {
    if (wave.length.stepRunsOut()) wave.playing = false;
}

pub fn digit(wave: *const Wave) u4 {
    if (!wave.playing) return 0;
    if (wave.volume.three_quarters) return @intCast(@as(u6, wave.played) * 3 / 4);
    return switch (wave.volume.share) {
        .none => 0,
        .whole => wave.played,
        .half => wave.played >> 1,
        .quarter => wave.played >> 2,
    };
}

// GBATEK, "GBA Sound Channel 3 - Wave Output".
fn periodOf(frequency: u11) u15 {
    return 8 * (@as(u15, 2048) - frequency);
}

fn merged(old: u16, value: u16, mask: u16) u16 {
    return (old & ~mask) | (value & mask);
}

const expectEqual = std.testing.expectEqual;

const trigger = 0x8000;
const length_counted = 0x4000;
const on = 0x0080;
const bank_1 = 0x0040;
const two_banks = 0x0020;
const whole_volume = 0x2000;
const up_then_down = [8]u16{ 0x2301, 0x6745, 0xAB89, 0xEFCD, 0xDCFE, 0x98BA, 0x5476, 0x1032 };

fn holding(bank_1_words: [8]u16) Wave {
    var wave: Wave = .powerOn();
    for (bank_1_words, 0..) |word, index| wave.writeRam(@intCast(index), word, 0xFFFF);
    wave.writeLengthAndVolume(whole_volume, 0xFFFF);
    return wave;
}

fn playingBank1(bank_1_words: [8]u16, frequency: u16) Wave {
    var wave = holding(bank_1_words);
    wave.writeSelection(on | bank_1, 0xFFFF);
    wave.writeControl(trigger | frequency, 0xFFFF);
    return wave;
}

fn tickTimes(wave: *Wave, count: usize) void {
    for (0..count) |_| wave.tick();
}

fn digitsPlayed(wave: *Wave, comptime count: usize) [count]u4 {
    var digits: [count]u4 = undefined;
    for (&digits) |*played| {
        tickTimes(wave, 8);
        played.* = wave.digit();
    }
    return digits;
}

test "the selected bank plays from its first byte's high digit, a digit every 8 × (2048 − frequency) cycles" {
    var wave = playingBank1(up_then_down, 2046);

    tickTimes(&wave, 16 + 15);
    try expectEqual(0, wave.digit());
    tickTimes(&wave, 1);
    try expectEqual(1, wave.digit());
    tickTimes(&wave, 16);

    try expectEqual(2, wave.digit());
}

test "a bank of 32 digits plays round" {
    var wave = playingBank1(up_then_down, 2047);

    tickTimes(&wave, 32 * 8);
    try expectEqual(0, wave.digit());
    tickTimes(&wave, 8);
    try expectEqual(0, wave.digit());
    tickTimes(&wave, 8);

    try expectEqual(1, wave.digit());
}

test "a wave is silent and still until triggered with bit 7 set" {
    for ([_]struct { selection: u16, control: u16 }{ .{ .selection = on | bank_1, .control = 2047 }, .{ .selection = bank_1, .control = trigger | 2047 } }) |row| {
        var wave = holding(up_then_down);
        wave.writeSelection(row.selection, 0xFFFF);

        wave.writeControl(row.control, 0xFFFF);

        try expectEqual(.{ false, [2]u4{ 0, 0 } }, .{ wave.playing, digitsPlayed(&wave, 2) });
        wave.writeSelection(0, 0xFFFF);
        try expectEqual(0x2301, wave.readRam(0));
    }
}

test "clearing bit 7 stops the wave until the next trigger" {
    var wave = playingBank1(up_then_down, 2047);

    wave.writeSelection(bank_1, 0xFFFF);
    wave.writeSelection(on | bank_1, 0xFFFF);
    try expectEqual(false, wave.playing);
    wave.writeControl(trigger, 0xFFFF);

    try expectEqual(true, wave.playing);
}

test "the CPU reaches the bank not selected" {
    var wave = holding(up_then_down);

    wave.writeSelection(bank_1, 0xFFFF);
    try expectEqual(0, wave.readRam(0));
    wave.writeRam(0, 0xBEEF, 0xFFFF);
    wave.writeSelection(0, 0xFFFF);

    try expectEqual(0x2301, wave.readRam(0));
}

test "a wave RAM write lands only in the lanes of its mask" {
    var wave = holding(up_then_down);

    wave.writeRam(7, 0xAAFF, 0xFF00);

    try expectEqual(.{ 0x5476, 0xAA32 }, .{ wave.readRam(6), wave.readRam(7) });
}

test "a played bank reads back moved by the digits played, and a trigger does not move it" {
    var wave = playingBank1(up_then_down, 2047);
    tickTimes(&wave, 4 * 8);

    wave.writeControl(trigger | 2047, 0xFFFF);
    try expectEqual([2]u4{ 4, 5 }, digitsPlayed(&wave, 2));
    wave.writeSelection(0, 0xFFFF);

    try expectEqual(.{ 0x8967, 0x4523 }, .{ wave.readRam(0), wave.readRam(7) });
}

test "a trigger restarts the period, and the digit played stays until it ends" {
    var wave = playingBank1(up_then_down, 2046);
    tickTimes(&wave, 2 * 16 + 8);

    wave.writeControl(trigger | 2046, 0xFFFF);
    tickTimes(&wave, 15);
    try expectEqual(1, wave.digit());
    tickTimes(&wave, 1);

    try expectEqual(2, wave.digit());
}

test "with two banks the 64 digits play as one, from the selected bank" {
    var wave = holding(@splat(0x1111));
    wave.writeSelection(bank_1, 0xFFFF);
    for (0..8) |word| wave.writeRam(@intCast(word), 0x2222, 0xFFFF);

    wave.writeSelection(on | bank_1 | two_banks, 0xFFFF);
    wave.writeControl(trigger | 2047, 0xFFFF);
    tickTimes(&wave, 31 * 8);

    try expectEqual([4]u4{ 1, 2, 2, 2 }, digitsPlayed(&wave, 4));
    tickTimes(&wave, 28 * 8);
    try expectEqual([2]u4{ 2, 1 }, digitsPlayed(&wave, 2));
}

test "a digit is played whole, halved, quartered or not at all by bits 13 and 14, or at three quarters with bit 15" {
    for ([_]struct { volume: u16, digit: u4 }{
        .{ .volume = 0x0000, .digit = 0 },
        .{ .volume = 0x2000, .digit = 14 },
        .{ .volume = 0x4000, .digit = 7 },
        .{ .volume = 0x6000, .digit = 3 },
        .{ .volume = 0x8000, .digit = 10 },
        .{ .volume = 0xE000, .digit = 10 },
    }) |row| {
        var wave = playingBank1(@splat(0xEEEE), 2047);
        tickTimes(&wave, 8);

        wave.writeLengthAndVolume(row.volume, 0xFFFF);

        try expectEqual(.{ row.digit, row.volume }, .{ wave.digit(), wave.lengthAndVolume() });
    }
}

test "a counted length written as n stops the wave after 256 − n length steps" {
    var wave = holding(up_then_down);
    wave.writeSelection(on, 0xFFFF);
    wave.writeLengthAndVolume(whole_volume | 254, 0xFFFF);
    wave.writeControl(trigger | length_counted, 0xFFFF);

    wave.stepLength();
    try expectEqual(true, wave.playing);
    wave.stepLength();

    try expectEqual(false, wave.playing);
}

test "a length is written only by a write reaching the low byte" {
    var wave = holding(up_then_down);
    wave.writeSelection(on, 0xFFFF);
    wave.writeLengthAndVolume(whole_volume | 255, 0xFFFF);

    wave.writeLengthAndVolume(whole_volume, 0xFF00);
    wave.writeControl(trigger | length_counted, 0xFFFF);
    wave.stepLength();

    try expectEqual(false, wave.playing);
}

test "a register write lands only in the lanes of its mask, and triggers only by a bit 15 inside it" {
    var wave = holding(up_then_down);
    wave.writeSelection(on | bank_1, 0xFFFF);

    wave.writeSelection(0x0000, 0xFF00);
    wave.writeLengthAndVolume(0xE0FF, 0x00FF);
    wave.writeControl(trigger | length_counted, 0x00FF);

    try expectEqual(.{ on | bank_1, whole_volume, 0, false }, .{ wave.selectionRegister(), wave.lengthAndVolume(), wave.control(), wave.playing });
}

test "clearing all but RAM leaves both banks and returns the registers to zero" {
    var wave = playingBank1(up_then_down, 2047);

    wave.clearAllButRam();

    try expectEqual(.{ 0, 0, 0, false, 0x2301 }, .{ wave.selectionRegister(), wave.lengthAndVolume(), wave.control(), wave.playing, wave.readRam(0) });
}
