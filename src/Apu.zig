const std = @import("std");
const Apu = @This();

tone_mix: u16,
direct_sound: u16,
enabled: bool,
output_bias: u16,

pub fn powerOn() Apu {
    return .{ .tone_mix = 0, .direct_sound = 0, .enabled = false, .output_bias = 0 };
}

pub fn toneMix(apu: *const Apu) u16 {
    return apu.tone_mix;
}

// alyosha-tas gba-tests, fifo_dma/fifo, test 1.
pub fn writeToneMix(apu: *Apu, value: u16, mask: u16) void {
    if (apu.enabled) apu.tone_mix = merged(apu.tone_mix, value, mask) & 0xFF77;
}

pub fn directSoundControl(apu: *const Apu) u16 {
    return apu.direct_sound;
}

// GBATEK, "GBA Sound Control Registers".
pub fn writeDirectSoundControl(apu: *Apu, value: u16, mask: u16) void {
    apu.direct_sound = merged(apu.direct_sound, value, mask) & 0x770F;
}

pub fn status(apu: *const Apu) u16 {
    return @as(u16, @intFromBool(apu.enabled)) << 7;
}

pub fn writeStatus(apu: *Apu, value: u16, mask: u16) void {
    apu.enabled = merged(apu.status(), value, mask) & 0x0080 != 0;
    if (!apu.enabled) apu.tone_mix = 0;
}

pub fn bias(apu: *const Apu) u16 {
    return apu.output_bias;
}

pub fn writeBias(apu: *Apu, value: u16, mask: u16) void {
    apu.output_bias = merged(apu.output_bias, value, mask) & 0xC3FE;
}

fn merged(old: u16, value: u16, mask: u16) u16 {
    return (old & ~mask) | (value & mask);
}

const expectEqual = std.testing.expectEqual;

const sound_on = 0x0080;

test "power-on leaves every register zero" {
    const apu: Apu = .powerOn();

    try expectEqual(.{ 0, 0, 0, 0 }, .{ apu.toneMix(), apu.directSoundControl(), apu.status(), apu.bias() });
}

test "the status register stores bit 7 alone" {
    var apu: Apu = .powerOn();

    apu.writeStatus(0xFFFF, 0xFFFF);

    try expectEqual(0x0080, apu.status());
}

test "a status write changes only the lanes in its mask" {
    var apu: Apu = .powerOn();
    apu.writeStatus(sound_on, 0xFFFF);

    apu.writeStatus(0x0000, 0xFF00);

    try expectEqual(sound_on, apu.status());
}

test "the tone mix register reads back all but bits 3 and 7" {
    var apu: Apu = .powerOn();
    apu.writeStatus(sound_on, 0xFFFF);

    apu.writeToneMix(0xFFFF, 0xFFFF);

    try expectEqual(0xFF77, apu.toneMix());
}

test "a tone mix write changes only the lanes in its mask" {
    var apu: Apu = .powerOn();
    apu.writeStatus(sound_on, 0xFFFF);
    apu.writeToneMix(0x1203, 0xFFFF);

    apu.writeToneMix(0xFFFF, 0xFF00);
    try expectEqual(0xFF03, apu.toneMix());
    apu.writeToneMix(0x0040, 0x00FF);
    try expectEqual(0xFF40, apu.toneMix());
}

test "the tone mix register ignores a write while sound is off" {
    var apu: Apu = .powerOn();

    apu.writeToneMix(0xFFFF, 0xFFFF);

    try expectEqual(0, apu.toneMix());
}

test "switching sound off clears the tone mix register and leaves the other two" {
    var apu: Apu = .powerOn();
    apu.writeStatus(sound_on, 0xFFFF);
    apu.writeToneMix(0xFFFF, 0xFFFF);
    apu.writeDirectSoundControl(0xFFFF, 0xFFFF);
    apu.writeBias(0xFFFF, 0xFFFF);

    apu.writeStatus(0x0000, 0xFFFF);

    try expectEqual(.{ 0, 0x770F, 0xC3FE }, .{ apu.toneMix(), apu.directSoundControl(), apu.bias() });
}

test "the direct sound control register reads back all but bits 4 to 7, 11 and 15, even with sound off" {
    var apu: Apu = .powerOn();

    apu.writeDirectSoundControl(0xFFFF, 0xFFFF);

    try expectEqual(0x770F, apu.directSoundControl());
}

test "a direct sound control write changes only the lanes in its mask" {
    var apu: Apu = .powerOn();
    apu.writeDirectSoundControl(0x1203, 0xFFFF);

    apu.writeDirectSoundControl(0xFFFF, 0xFF00);
    try expectEqual(0x7703, apu.directSoundControl());
    apu.writeDirectSoundControl(0x0004, 0x00FF);
    try expectEqual(0x7704, apu.directSoundControl());
}

test "the bias register reads back bits 1 to 9, 14 and 15" {
    var apu: Apu = .powerOn();

    apu.writeBias(0xFFFF, 0xFFFF);

    try expectEqual(0xC3FE, apu.bias());
}

test "a bias write changes only the lanes in its mask" {
    var apu: Apu = .powerOn();
    apu.writeBias(0x4200, 0xFFFF);

    apu.writeBias(0xFFFF, 0xFF00);
    try expectEqual(0xC300, apu.bias());
    apu.writeBias(0x0080, 0x00FF);
    try expectEqual(0xC380, apu.bias());
}
