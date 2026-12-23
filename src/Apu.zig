const std = @import("std");
const Apu = @This();
const Noise = @import("Apu/Noise.zig");
const Square = @import("Apu/Square.zig");
const Wave = @import("Apu/Wave.zig");

squares: [2]Square,
wave: Wave,
noise: Noise,
tone_mix: u16,
direct_sound_control: u16,
enabled: bool,
output_bias: u16,
fifos: [2]Fifo,
cycle: u18,
output: Sample,
recorded: [most_recorded]Sample,
recorded_count: usize,

pub const Sample = struct { left: u10, right: u10 };
const longest_output_period = 512;
pub const cycles_per_sample = longest_output_period >> 3;
const most_recorded = 8192;
const cycles_per_sequencer_step = 1 << 15;

// GBATEK, "GBA I/O Map".
pub const Register = enum(u10) {
    square_1_sweep = 0x60,
    square_1_duty_and_envelope = 0x62,
    square_1_control = 0x64,
    square_2_duty_and_envelope = 0x68,
    square_2_control = 0x6C,
    wave_selection = 0x70,
    wave_length_and_volume = 0x72,
    wave_control = 0x74,
    noise_length_and_envelope = 0x78,
    noise_control = 0x7C,
    tone_mix = 0x80,
    direct_sound_control = 0x82,
    status = 0x84,
    bias = 0x88,
    fifo_a_low = 0xA0,
    fifo_a_high = 0xA2,
    fifo_b_low = 0xA4,
    fifo_b_high = 0xA6,
    _,

    pub fn at(aligned: u32) ?Register {
        const offset: u10 = @truncate(aligned);
        return if (offset >= 0x60 and offset < 0xA8) @fromBackingInt(offset) else null;
    }

    fn waveRamWord(register: Register) ?u3 {
        const offset = @backingInt(register);
        return if (offset >= 0x90 and offset < 0xA0) @intCast((offset - 0x90) / 2) else null;
    }
};

const Fifo = struct {
    slots: [capacity]u32,
    write_position: u3,
    queued: u3,
    playing: u32,
    playing_bytes_left: u3,
    sample: i8,

    const capacity = 7;

    fn powerOn() Fifo {
        return .{ .slots = @splat(0), .write_position = 0, .queued = 0, .playing = 0, .playing_bytes_left = 0, .sample = 0 };
    }

    // ares, for a word queued by its top byte; alyosha-tas gba-tests, fifo_dma/fifo_5, for a write when full.
    fn write(fifo: *Fifo, value: u32, mask: u32) void {
        const slot = &fifo.slots[fifo.write_position];
        slot.* = (slot.* & ~mask) | (value & mask);
        if (mask & 0xFF00_0000 == 0) return;

        if (fifo.queued == capacity) return fifo.emptyQueue();
        fifo.queued += 1;
        fifo.write_position = (fifo.write_position + 1) % capacity;
    }

    fn emptyQueue(fifo: *Fifo) void {
        fifo.queued = 0;
    }

    // NanoBoyAdvance, "HW/Audio/APU.cc".
    fn play(fifo: *Fifo) void {
        if (fifo.playing_bytes_left == 0 and fifo.queued > 0) {
            const oldest = (@as(usize, fifo.write_position) + capacity - fifo.queued) % capacity;
            fifo.playing = fifo.slots[oldest];
            fifo.playing_bytes_left = 4;
            fifo.queued -= 1;
        }
        fifo.sample = @bitCast(@as(u8, @truncate(fifo.playing)));
        fifo.playing >>= 8;
        fifo.playing_bytes_left -|= 1;
    }
};

pub fn powerOn() Apu {
    return .{
        .squares = @splat(.powerOn()),
        .wave = .powerOn(),
        .noise = .powerOn(),
        .tone_mix = 0,
        .direct_sound_control = 0,
        .enabled = false,
        .output_bias = 0,
        .fifos = @splat(.powerOn()),
        .cycle = 0,
        .output = .{ .left = 0, .right = 0 },
        .recorded = @splat(.{ .left = 0, .right = 0 }),
        .recorded_count = 0,
    };
}

// mGBA suite, "io-read.c", for the bits that read back and the unused registers among them reading zero.
pub fn readRegister(apu: *const Apu, register: Register) ?u16 {
    if (register.waveRamWord()) |word| return apu.wave.readRam(word);
    return switch (register) {
        .square_1_sweep => apu.squares[0].sweepRegister(),
        .square_1_duty_and_envelope => apu.squares[0].dutyAndEnvelope(),
        .square_1_control => apu.squares[0].control(),
        .square_2_duty_and_envelope => apu.squares[1].dutyAndEnvelope(),
        .square_2_control => apu.squares[1].control(),
        .wave_selection => apu.wave.selectionRegister(),
        .wave_length_and_volume => apu.wave.lengthAndVolume(),
        .wave_control => apu.wave.control(),
        .noise_length_and_envelope => apu.noise.lengthAndEnvelope(),
        .noise_control => apu.noise.control(),
        .tone_mix => apu.tone_mix,
        .direct_sound_control => apu.direct_sound_control,
        .status => apu.status(),
        .bias => apu.output_bias,
        .fifo_a_low, .fifo_a_high, .fifo_b_low, .fifo_b_high => null,
        else => if (@backingInt(register) < 0x8C) 0 else null,
    };
}

pub fn writeRegister(apu: *Apu, register: Register, value: u16, mask: u16) void {
    if (register.waveRamWord()) |word| return apu.wave.writeRam(word, value, mask);
    switch (register) {
        .direct_sound_control => apu.writeDirectSoundControl(value, mask),
        .status => apu.writeStatus(value, mask),
        .bias => apu.output_bias = merged(apu.output_bias, value, mask) & 0xC3FE,
        else => if (apu.enabled) apu.writeWhileOn(register, value, mask),
    }
}

// GBATEK, "GBA Sound Control Registers"; alyosha-tas gba-tests, fifo_dma/fifo, tests 1 and 2.
fn writeWhileOn(apu: *Apu, register: Register, value: u16, mask: u16) void {
    switch (register) {
        .square_1_sweep => apu.squares[0].writeSweep(value, mask),
        .square_1_duty_and_envelope => apu.squares[0].writeDutyAndEnvelope(value, mask),
        .square_1_control => apu.squares[0].writeControl(value, mask),
        .square_2_duty_and_envelope => apu.squares[1].writeDutyAndEnvelope(value, mask),
        .square_2_control => apu.squares[1].writeControl(value, mask),
        .wave_selection => apu.wave.writeSelection(value, mask),
        .wave_length_and_volume => apu.wave.writeLengthAndVolume(value, mask),
        .wave_control => apu.wave.writeControl(value, mask),
        .noise_length_and_envelope => apu.noise.writeLengthAndEnvelope(value, mask),
        .noise_control => apu.noise.writeControl(value, mask),
        .tone_mix => apu.tone_mix = merged(apu.tone_mix, value, mask) & 0xFF77,
        .fifo_a_low => apu.fifos[0].write(value, mask),
        .fifo_a_high => apu.fifos[0].write(@as(u32, value) << 16, @as(u32, mask) << 16),
        .fifo_b_low => apu.fifos[1].write(value, mask),
        .fifo_b_high => apu.fifos[1].write(@as(u32, value) << 16, @as(u32, mask) << 16),
        else => {},
    }
}

// GBATEK, "GBA Sound Control Registers".
fn writeDirectSoundControl(apu: *Apu, value: u16, mask: u16) void {
    apu.direct_sound_control = merged(apu.direct_sound_control, value, mask) & 0x770F;
    if (value & mask & 0x0800 != 0) apu.fifos[0].emptyQueue();
    if (value & mask & 0x8000 != 0) apu.fifos[1].emptyQueue();
}

fn status(apu: *const Apu) u16 {
    var bits: u16 = @as(u16, @intFromBool(apu.enabled)) << 7;
    for ([_]bool{ apu.squares[0].playing, apu.squares[1].playing, apu.wave.playing, apu.noise.playing }, 0..) |playing, number| {
        bits |= @as(u16, @intFromBool(playing)) << @intCast(number);
    }
    return bits;
}

// GBATEK, "GBA Sound Control Registers", for the generators and their mix cleared by sound off.
fn writeStatus(apu: *Apu, value: u16, mask: u16) void {
    apu.enabled = merged(apu.status(), value, mask) & 0x0080 != 0;
    if (apu.enabled) return;
    apu.squares = @splat(.powerOn());
    apu.wave.clearAllButRam();
    apu.noise = .powerOn();
    apu.tone_mix = 0;
    for (&apu.fifos) |*fifo| fifo.emptyQueue();
}

pub fn fifoSample(apu: *const Apu, number: u1) i8 {
    return apu.fifos[number].sample;
}

pub fn samples(apu: *const Apu) []const Sample {
    return apu.recorded[0..apu.recorded_count];
}

pub fn discardSamples(apu: *Apu) void {
    apu.recorded_count = 0;
}

// GBATEK, "GBA Sound Control Registers", for an output period halved by each step of bias bits 14 and 15.
pub fn tick(apu: *Apu, timers_overflowed: u4) u2 {
    var refills_wanted: u2 = 0;
    if (apu.enabled) {
        refills_wanted = apu.playFifos(timers_overflowed);
        if (apu.cycle % cycles_per_sequencer_step == 0) apu.stepSequencer();
        for (&apu.squares) |*square| square.tick();
        apu.wave.tick();
        apu.noise.tick();
    }

    if (apu.cycle & (@as(u18, longest_output_period - 1) >> apu.outputPeriodHalvings()) == 0) {
        apu.output = .{ .left = apu.level(.left), .right = apu.level(.right) };
    }
    if (apu.cycle % cycles_per_sample == 0 and apu.recorded_count < most_recorded) {
        apu.recorded[apu.recorded_count] = apu.output;
        apu.recorded_count += 1;
    }
    apu.cycle +%= 1;
    return refills_wanted;
}

// ares, "gba/apu/sequencer.cpp", for what each step moves.
fn stepSequencer(apu: *Apu) void {
    const step: u3 = @intCast(apu.cycle / cycles_per_sequencer_step);
    if (step % 2 == 0) {
        for (&apu.squares) |*square| square.stepLength();
        apu.wave.stepLength();
        apu.noise.stepLength();
    }
    if (step % 4 == 2) apu.squares[0].stepSweep();
    if (step == 7) {
        for (&apu.squares) |*square| square.stepEnvelope();
        apu.noise.stepEnvelope();
    }
}

// alyosha-tas gba-tests, fifo_dma/fifo_4, for a refill wanted before the word is taken.
fn playFifos(apu: *Apu, timers_overflowed: u4) u2 {
    var refills_wanted: u2 = 0;
    for (&apu.fifos, 0..) |*fifo, number| {
        const timer: u1 = @truncate(apu.direct_sound_control >> @intCast(10 + 4 * number));
        if (timers_overflowed >> timer & 1 == 0) continue;
        if (fifo.queued <= 3) refills_wanted |= @as(u2, 1) << @intCast(number);
        fifo.play();
    }
    return refills_wanted;
}

fn outputPeriodHalvings(apu: *const Apu) u2 {
    return @truncate(apu.output_bias >> 14);
}

const Side = enum(u1) { right, left };

// GBATEK, "GBA Sound Control Registers", for a bit of depth lost by each step of bias bits 14 and 15; mGBA, "gba/audio.c", for a digit's share of the level.
fn level(apu: *const Apu, side: Side) u10 {
    const side_number: u4 = @backingInt(side);
    const generators_sent = apu.tone_mix >> (8 + 4 * side_number);
    const generators_volume = apu.tone_mix >> (4 * side_number) & 7;
    const generators_ratio: u2 = @truncate(apu.direct_sound_control);
    const fifo_a_sent_bit = 8 + side_number;

    var sum: i16 = @intCast(apu.output_bias & 0x03FE);
    if (apu.enabled) {
        var digits: u16 = 0;
        for ([_]u4{ apu.squares[0].digit(), apu.squares[1].digit(), apu.wave.digit(), apu.noise.digit() }, 0..) |digit, number| {
            if (generators_sent >> @intCast(number) & 1 != 0) digits += digit;
        }
        sum += @intCast(digits * 8 * (generators_volume + 1) >> (4 - @as(u3, generators_ratio)));

        for (apu.fifos, 0..) |fifo, number| {
            const sent = apu.direct_sound_control >> @intCast(fifo_a_sent_bit + 4 * number) & 1 != 0;
            const at_full_volume = apu.direct_sound_control >> @intCast(2 + number) & 1 != 0;
            if (sent) sum += @as(i16, fifo.sample) * @as(i16, if (at_full_volume) 4 else 2);
        }
    }
    const clipped: u10 = @intCast(std.math.clamp(sum, 0, 0x03FF));
    const bits_dropped = 1 + @as(u4, apu.outputPeriodHalvings());
    return clipped >> bits_dropped << bits_dropped;
}

fn merged(old: u16, value: u16, mask: u16) u16 {
    return (old & ~mask) | (value & mask);
}

const expectEqual = std.testing.expectEqual;

const sound_on = 0x0080;
const timer_0_overflowed = 0b0001;
const timer_1_overflowed = 0b0010;

fn switchedOn() Apu {
    var apu: Apu = .powerOn();
    apu.writeRegister(.status, sound_on, 0xFFFF);
    return apu;
}

fn writeFifo(apu: *Apu, number: u1, value: u32, mask: u32) void {
    const low: Register = if (number == 0) .fifo_a_low else .fifo_b_low;
    const high: Register = if (number == 0) .fifo_a_high else .fifo_b_high;
    apu.writeRegister(low, @truncate(value), @truncate(mask));
    apu.writeRegister(high, @truncate(value >> 16), @truncate(mask >> 16));
}

fn played(apu: *Apu, number: u1) i8 {
    _ = apu.tick(timer_0_overflowed);
    return apu.fifoSample(number);
}

fn latestSample(apu: *Apu) Sample {
    for (0..512) |_| _ = apu.tick(0);
    return apu.samples()[apu.samples().len - 1];
}

test "a sample is recorded on the first cycle and on every 64th after it" {
    var apu: Apu = .powerOn();

    for (0..64) |_| _ = apu.tick(0);
    try expectEqual(1, apu.samples().len);
    _ = apu.tick(0);

    try expectEqual(2, apu.samples().len);
}

test "each side's level is the bias level plus, for each FIFO sent to it, four times its sample, or twice at half volume" {
    for ([_]struct { control: u16, left: u10, right: u10 }{
        .{ .control = 0x0000, .left = 0x200, .right = 0x200 },
        .{ .control = 0x0200, .left = 0x200 + 2 * 16, .right = 0x200 },
        .{ .control = 0x0104, .left = 0x200, .right = 0x200 + 4 * 16 },
        .{ .control = 0x2000, .left = 0x200 - 2 * 3, .right = 0x200 },
        .{ .control = 0x1008, .left = 0x200, .right = 0x200 - 4 * 3 },
        .{ .control = 0x330C, .left = 0x200 + 4 * 16 - 4 * 3, .right = 0x200 + 4 * 16 - 4 * 3 },
    }) |row| {
        var apu = switchedOn();
        apu.writeRegister(.bias, 0x0200, 0xFFFF);
        writeFifo(&apu, 0, 16, 0xFFFF_FFFF);
        writeFifo(&apu, 1, @as(u8, @bitCast(@as(i8, -3))), 0xFFFF_FFFF);
        _ = apu.tick(timer_0_overflowed);

        apu.writeRegister(.direct_sound_control, row.control, 0xFFFF);

        try expectEqual(Sample{ .left = row.left, .right = row.right }, latestSample(&apu));
    }
}

test "a level is clipped to ten bits, then loses its low bit" {
    for ([_]struct { fifo_word: u32, level: u10 }{ .{ .fifo_word = 0x7F, .level = 0x3FE }, .{ .fifo_word = 0x80, .level = 0 } }) |row| {
        var apu = switchedOn();
        apu.writeRegister(.bias, 0x0200, 0xFFFF);
        apu.writeRegister(.direct_sound_control, 0x330C, 0xFFFF);
        for (0..2) |number| writeFifo(&apu, @intCast(number), row.fifo_word, 0xFFFF_FFFF);
        _ = apu.tick(timer_0_overflowed);

        try expectEqual(Sample{ .left = row.level, .right = row.level }, latestSample(&apu));
    }
}

test "a level keeps its top nine, eight, seven or six bits by bits 14 and 15 of the bias register" {
    for ([_]struct { bias: u16, level: u10 }{
        .{ .bias = 0x03FE, .level = 0x3FE },
        .{ .bias = 0x43FE, .level = 0x3FC },
        .{ .bias = 0x83FE, .level = 0x3F8 },
        .{ .bias = 0xC3FE, .level = 0x3F0 },
    }) |row| {
        var apu: Apu = .powerOn();

        apu.writeRegister(.bias, row.bias, 0xFFFF);

        try expectEqual(Sample{ .left = row.level, .right = row.level }, latestSample(&apu));
    }
}

test "the output takes a new level every 512, 256, 128 or 64 cycles by bits 14 and 15 of the bias register" {
    for ([_]struct { bias: u16, period: usize }{
        .{ .bias = 0x0200, .period = 512 },
        .{ .bias = 0x4200, .period = 256 },
        .{ .bias = 0x8200, .period = 128 },
        .{ .bias = 0xC200, .period = 64 },
    }) |row| {
        var apu: Apu = .powerOn();
        _ = apu.tick(0);

        apu.writeRegister(.bias, row.bias, 0xFFFF);
        for (0..512) |_| _ = apu.tick(0);

        const samples_held = row.period / cycles_per_sample;
        try expectEqual(.{ 0, 0x200 }, .{ apu.samples()[samples_held - 1].left, apu.samples()[samples_held].left });
    }
}

test "with sound off a FIFO sent to a side adds nothing to its level" {
    var apu = switchedOn();
    apu.writeRegister(.bias, 0x0200, 0xFFFF);
    apu.writeRegister(.direct_sound_control, 0x0304, 0xFFFF);
    writeFifo(&apu, 0, 16, 0xFFFF_FFFF);
    _ = apu.tick(timer_0_overflowed);

    apu.writeRegister(.status, 0x0000, 0xFFFF);

    try expectEqual(Sample{ .left = 0x200, .right = 0x200 }, latestSample(&apu));
}

test "once 8192 samples are recorded the next are lost until they are discarded" {
    var apu: Apu = .powerOn();
    for (0..8192 * cycles_per_sample) |_| _ = apu.tick(0);

    apu.writeRegister(.bias, 0x0200, 0xFFFF);
    for (0..512) |_| _ = apu.tick(0);
    try expectEqual(.{ 8192, 0 }, .{ apu.samples().len, apu.samples()[8191].left });
    apu.discardSamples();

    try expectEqual(0x200, latestSample(&apu).left);
}

test "power-on leaves every register zero and both FIFOs playing zero" {
    const apu: Apu = .powerOn();

    try expectEqual(.{ 0, 0, 0, 0 }, .{ apu.readRegister(.tone_mix), apu.readRegister(.direct_sound_control), apu.readRegister(.status), apu.readRegister(.bias) });
    try expectEqual(.{ 0, 0 }, .{ apu.fifoSample(0), apu.fifoSample(1) });
}

test "the status register stores bit 7 alone" {
    var apu: Apu = .powerOn();

    apu.writeRegister(.status, 0xFFFF, 0xFFFF);

    try expectEqual(0x0080, apu.readRegister(.status));
}

test "a status write changes only the lanes in its mask" {
    var apu = switchedOn();

    apu.writeRegister(.status, 0x0000, 0xFF00);

    try expectEqual(sound_on, apu.readRegister(.status));
}

test "the tone mix register reads back all but bits 3 and 7" {
    var apu = switchedOn();

    apu.writeRegister(.tone_mix, 0xFFFF, 0xFFFF);

    try expectEqual(0xFF77, apu.readRegister(.tone_mix));
}

test "a tone mix write changes only the lanes in its mask" {
    var apu = switchedOn();
    apu.writeRegister(.tone_mix, 0x1203, 0xFFFF);

    apu.writeRegister(.tone_mix, 0xFFFF, 0xFF00);
    try expectEqual(0xFF03, apu.readRegister(.tone_mix));
    apu.writeRegister(.tone_mix, 0x0040, 0x00FF);
    try expectEqual(0xFF40, apu.readRegister(.tone_mix));
}

test "the tone mix register ignores a write while sound is off" {
    var apu: Apu = .powerOn();

    apu.writeRegister(.tone_mix, 0xFFFF, 0xFFFF);

    try expectEqual(0, apu.readRegister(.tone_mix));
}

test "switching sound off clears the tone mix register and leaves the other two" {
    var apu = switchedOn();
    apu.writeRegister(.tone_mix, 0xFFFF, 0xFFFF);
    apu.writeRegister(.direct_sound_control, 0xFFFF, 0xFFFF);
    apu.writeRegister(.bias, 0xFFFF, 0xFFFF);

    apu.writeRegister(.status, 0x0000, 0xFFFF);

    try expectEqual(.{ 0, 0x770F, 0xC3FE }, .{ apu.readRegister(.tone_mix), apu.readRegister(.direct_sound_control), apu.readRegister(.bias) });
}

test "the direct sound control register reads back all but bits 4 to 7, 11 and 15, even with sound off" {
    var apu: Apu = .powerOn();

    apu.writeRegister(.direct_sound_control, 0xFFFF, 0xFFFF);

    try expectEqual(0x770F, apu.readRegister(.direct_sound_control));
}

test "a direct sound control write changes only the lanes in its mask" {
    var apu: Apu = .powerOn();
    apu.writeRegister(.direct_sound_control, 0x1203, 0xFFFF);

    apu.writeRegister(.direct_sound_control, 0xFFFF, 0xFF00);
    try expectEqual(0x7703, apu.readRegister(.direct_sound_control));
    apu.writeRegister(.direct_sound_control, 0x0004, 0x00FF);
    try expectEqual(0x7704, apu.readRegister(.direct_sound_control));
}

test "the bias register reads back bits 1 to 9, 14 and 15" {
    var apu: Apu = .powerOn();

    apu.writeRegister(.bias, 0xFFFF, 0xFFFF);

    try expectEqual(0xC3FE, apu.readRegister(.bias));
}

test "a bias write changes only the lanes in its mask" {
    var apu: Apu = .powerOn();
    apu.writeRegister(.bias, 0x4200, 0xFFFF);

    apu.writeRegister(.bias, 0xFFFF, 0xFF00);
    try expectEqual(0xC300, apu.readRegister(.bias));
    apu.writeRegister(.bias, 0x0080, 0x00FF);
    try expectEqual(0xC380, apu.readRegister(.bias));
}

test "each overflow of a FIFO's timer plays the next byte of its oldest word, low byte first" {
    var apu = switchedOn();
    writeFifo(&apu, 0, 0x80FF_7F01, 0xFFFF_FFFF);
    writeFifo(&apu, 0, 0x0000_0002, 0xFFFF_FFFF);

    for ([_]i8{ 1, 127, -1, -128, 2 }) |sample_played| try expectEqual(sample_played, played(&apu, 0));
}

test "a FIFO run dry plays zero" {
    var apu = switchedOn();
    writeFifo(&apu, 0, 0x0101_0101, 0xFFFF_FFFF);
    for (0..4) |_| _ = played(&apu, 0);

    try expectEqual(0, played(&apu, 0));
}

test "FIFO A follows timer 0 or 1 by bit 10 of direct sound control, FIFO B by bit 14" {
    for ([_]struct { control: u16, timers_followed: [2]u4 }{
        .{ .control = 0x0000, .timers_followed = .{ timer_0_overflowed, timer_0_overflowed } },
        .{ .control = 0x0400, .timers_followed = .{ timer_1_overflowed, timer_0_overflowed } },
        .{ .control = 0x4000, .timers_followed = .{ timer_0_overflowed, timer_1_overflowed } },
    }) |row| {
        for (row.timers_followed, 0..) |followed, index| {
            const number: u1 = @intCast(index);
            var apu = switchedOn();
            apu.writeRegister(.direct_sound_control, row.control, 0xFFFF);
            writeFifo(&apu, number, 0x0000_0001, 0xFFFF_FFFF);

            _ = apu.tick(~followed);
            try expectEqual(0, apu.fifoSample(number));
            _ = apu.tick(followed);
            try expectEqual(1, apu.fifoSample(number));
        }
    }
}

test "a FIFO write lands in the lanes of its mask, and its word is queued by the top byte" {
    var apu = switchedOn();

    writeFifo(&apu, 0, 0xFFFF_0201, 0x0000_FFFF);
    writeFifo(&apu, 0, 0xFF03_FFFF, 0x00FF_0000);
    try expectEqual(0, played(&apu, 0));
    writeFifo(&apu, 0, 0x04FF_FFFF, 0xFF00_0000);

    for ([_]i8{ 1, 2, 3, 4 }) |sample_played| try expectEqual(sample_played, played(&apu, 0));
}

// alyosha-tas gba-tests, fifo_dma/fifo_4.
test "a FIFO wants a refill when its timer overflows with three words or fewer queued" {
    var apu = switchedOn();
    for (0..4) |_| writeFifo(&apu, 0, 0, 0xFFFF_FFFF);
    apu.writeRegister(.direct_sound_control, 0x4000, 0xFFFF);

    try expectEqual(0b00, apu.tick(timer_0_overflowed));
    try expectEqual(0b01, apu.tick(timer_0_overflowed));
}

test "each FIFO wants its refill with its own bit, and neither without an overflow" {
    var apu = switchedOn();

    try expectEqual(0b11, apu.tick(timer_0_overflowed));
    apu.writeRegister(.direct_sound_control, 0x4000, 0xFFFF);
    try expectEqual(0b01, apu.tick(timer_0_overflowed));
    try expectEqual(0b10, apu.tick(timer_1_overflowed));
    try expectEqual(0b00, apu.tick(0));
}

// alyosha-tas gba-tests, fifo_dma/fifo_5.
test "a write to a FIFO holding seven words empties it and is lost" {
    var apu = switchedOn();
    for (0..7) |_| writeFifo(&apu, 0, 0x0101_0101, 0xFFFF_FFFF);

    writeFifo(&apu, 0, 0x0202_0202, 0xFFFF_FFFF);

    try expectEqual(0, played(&apu, 0));
}

test "a word written once the first of seven is being played is played after the other six" {
    var apu = switchedOn();
    for (1..8) |word| writeFifo(&apu, 0, @intCast(word), 0xFFFF_FFFF);
    _ = played(&apu, 0);

    writeFifo(&apu, 0, 0x0000_0008, 0xFFFF_FFFF);
    for (0..3 + 4 * 6) |_| _ = played(&apu, 0);

    try expectEqual(8, played(&apu, 0));
}

test "bit 11 of a direct sound control write empties FIFO A's queue and bit 15 FIFO B's, leaving the word being played" {
    for ([_]struct { reset: u16, emptied: u1 }{ .{ .reset = 0x0800, .emptied = 0 }, .{ .reset = 0x8000, .emptied = 1 } }) |row| {
        var apu = switchedOn();
        for (0..2) |number| {
            writeFifo(&apu, @intCast(number), 0x0000_0201, 0xFFFF_FFFF);
            writeFifo(&apu, @intCast(number), 0x0303_0303, 0xFFFF_FFFF);
        }
        _ = apu.tick(timer_0_overflowed);

        apu.writeRegister(.direct_sound_control, row.reset, 0xFFFF);
        _ = apu.tick(timer_0_overflowed);
        try expectEqual(.{ 2, 2 }, .{ apu.fifoSample(0), apu.fifoSample(1) });
        for (0..3) |_| _ = apu.tick(timer_0_overflowed);

        try expectEqual(0, apu.fifoSample(row.emptied));
        try expectEqual(3, apu.fifoSample(~row.emptied));
    }
}

test "a reset bit outside a write's mask empties nothing" {
    var apu = switchedOn();
    writeFifo(&apu, 0, 0x0000_0001, 0xFFFF_FFFF);

    apu.writeRegister(.direct_sound_control, 0x0800, 0x00FF);

    try expectEqual(1, played(&apu, 0));
}

// alyosha-tas gba-tests, fifo_dma/fifo, test 3.
test "switching sound off empties both FIFOs' queues" {
    var apu = switchedOn();
    writeFifo(&apu, 0, 0x0000_0001, 0xFFFF_FFFF);
    writeFifo(&apu, 1, 0x0000_0001, 0xFFFF_FFFF);

    apu.writeRegister(.status, 0x0000, 0xFFFF);
    apu.writeRegister(.status, sound_on, 0xFFFF);
    _ = apu.tick(timer_0_overflowed);

    try expectEqual(.{ 0, 0 }, .{ apu.fifoSample(0), apu.fifoSample(1) });
}

// alyosha-tas gba-tests, fifo_dma/fifo, test 2.
test "a FIFO write while sound is off is dropped" {
    var apu: Apu = .powerOn();

    writeFifo(&apu, 0, 0x0000_0001, 0xFFFF_FFFF);
    apu.writeRegister(.status, sound_on, 0xFFFF);

    try expectEqual(0, played(&apu, 0));
}

test "with sound off an overflow neither plays nor wants a refill" {
    var apu = switchedOn();
    writeFifo(&apu, 0, 0x0000_0201, 0xFFFF_FFFF);
    _ = apu.tick(timer_0_overflowed);
    apu.writeRegister(.status, 0x0000, 0xFFFF);

    try expectEqual(0b00, apu.tick(timer_0_overflowed));
    try expectEqual(1, apu.fifoSample(0));
    apu.writeRegister(.status, sound_on, 0xFFFF);
    try expectEqual(2, played(&apu, 0));
}

const trigger = 0x8000;
const length_counted = 0x4000;
const wave_ram_first: Register = @fromBackingInt(0x90);
const wave_ram_last: Register = @fromBackingInt(0x9E);
const wave_period_at_frequency_0 = 8 * 2048;

fn tickTimes(apu: *Apu, count: usize) void {
    for (0..count) |_| _ = apu.tick(0);
}

fn cycleStopped(apu: *Apu, started_after: usize) !usize {
    for (started_after..8 * 32768) |cycle| {
        if (apu.readRegister(.status).? & 0x0001 == 0) return cycle - 1;
        _ = apu.tick(0);
    }
    return error.StillPlaying;
}

fn loudest(apu: *Apu) Sample {
    apu.discardSamples();
    tickTimes(apu, 16 * 512);
    var peak: Sample = .{ .left = 0, .right = 0 };
    for (apu.samples()) |sample| peak = .{ .left = @max(peak.left, sample.left), .right = @max(peak.right, sample.right) };
    return peak;
}

test "a length steps on every other sequencer step, each step 32768 cycles" {
    for ([_]struct { started_after: usize, cycle_stopped: usize }{
        .{ .started_after = 1, .cycle_stopped = 2 * 32768 },
        .{ .started_after = 2 * 32768 + 1, .cycle_stopped = 4 * 32768 },
    }) |row| {
        var apu = switchedOn();
        tickTimes(&apu, row.started_after);

        apu.writeRegister(.square_1_duty_and_envelope, 0xF000 | 63, 0xFFFF);
        apu.writeRegister(.square_1_control, trigger | length_counted, 0xFFFF);

        try expectEqual(row.cycle_stopped, try cycleStopped(&apu, row.started_after));
    }
}

test "the first square's sweep steps on sequencer steps 2 and 6" {
    for ([_]struct { started_after: usize, cycle_stopped: usize }{
        .{ .started_after = 1, .cycle_stopped = 2 * 32768 },
        .{ .started_after = 2 * 32768 + 1, .cycle_stopped = 6 * 32768 },
    }) |row| {
        var apu = switchedOn();
        tickTimes(&apu, row.started_after);

        apu.writeRegister(.square_1_sweep, 0x0011, 0xFFFF);
        apu.writeRegister(.square_1_duty_and_envelope, 0xF000, 0xFFFF);
        apu.writeRegister(.square_1_control, trigger | 1024, 0xFFFF);

        try expectEqual(row.cycle_stopped, try cycleStopped(&apu, row.started_after));
    }
}

test "the squares' and the noise's envelopes step on sequencer step 7" {
    for ([_]struct { started_after: usize, loudest: u10 }{
        .{ .started_after = 7 * 32768, .loudest = 14 * 16 },
        .{ .started_after = 7 * 32768 + 1, .loudest = 15 * 16 },
    }) |row| {
        var apu = switchedOn();
        apu.writeRegister(.direct_sound_control, 0x0002, 0xFFFF);
        tickTimes(&apu, row.started_after);

        apu.writeRegister(.square_2_duty_and_envelope, 0xF180, 0xFFFF);
        apu.writeRegister(.square_2_control, trigger | 2045, 0xFFFF);
        apu.writeRegister(.noise_length_and_envelope, 0xF100, 0xFFFF);
        apu.writeRegister(.noise_control, trigger | 0x0008, 0xFFFF);
        tickTimes(&apu, 1);

        apu.writeRegister(.tone_mix, 0x0207, 0xFFFF);
        try expectEqual(row.loudest, loudest(&apu).right);
        apu.writeRegister(.tone_mix, 0x0807, 0xFFFF);
        try expectEqual(row.loudest, loudest(&apu).right);
    }
}

// mGBA, "gba/audio.c".
test "each side's level adds, for the generators sent to it, their digits times eight and its volume plus one, shifted right by four less the ratio" {
    for ([_]struct { tone_mix: u16, ratio: u16, left: u10, right: u10 }{
        .{ .tone_mix = 0x0077, .ratio = 2, .left = 0, .right = 0 },
        .{ .tone_mix = 0x1177, .ratio = 2, .left = 15 * 8 * 8 >> 2, .right = 15 * 8 * 8 >> 2 },
        .{ .tone_mix = 0x2173, .ratio = 2, .left = 5 * 8 * 8 >> 2, .right = 15 * 8 * 4 >> 2 },
        .{ .tone_mix = 0x1170, .ratio = 2, .left = 15 * 8 * 8 >> 2, .right = 15 * 8 * 1 >> 2 },
        .{ .tone_mix = 0x3070, .ratio = 2, .left = 20 * 8 * 8 >> 2, .right = 0 },
        .{ .tone_mix = 0x4477, .ratio = 2, .left = 9 * 8 * 8 >> 2, .right = 9 * 8 * 8 >> 2 },
        .{ .tone_mix = 0x1177, .ratio = 0, .left = 15 * 8 * 8 >> 4, .right = 15 * 8 * 8 >> 4 },
        .{ .tone_mix = 0x1177, .ratio = 1, .left = 15 * 8 * 8 >> 3, .right = 15 * 8 * 8 >> 3 },
        .{ .tone_mix = 0x1177, .ratio = 3, .left = 15 * 8 * 8 >> 1, .right = 15 * 8 * 8 >> 1 },
    }) |row| {
        var apu = switchedOn();
        apu.writeRegister(.square_1_duty_and_envelope, 0xF000, 0xFFFF);
        apu.writeRegister(.square_1_control, trigger, 0xFFFF);
        apu.writeRegister(.square_2_duty_and_envelope, 0x5000, 0xFFFF);
        apu.writeRegister(.square_2_control, trigger, 0xFFFF);
        apu.writeRegister(wave_ram_first, 0x0090, 0xFFFF);
        apu.writeRegister(.wave_selection, 0x00C0, 0xFFFF);
        apu.writeRegister(.wave_length_and_volume, 0x2000, 0xFFFF);
        apu.writeRegister(.wave_control, trigger, 0xFFFF);
        tickTimes(&apu, wave_period_at_frequency_0);

        apu.writeRegister(.tone_mix, row.tone_mix, 0xFFFF);
        apu.writeRegister(.direct_sound_control, row.ratio, 0xFFFF);

        try expectEqual(Sample{ .left = row.left, .right = row.right }, latestSample(&apu));
    }
}

test "status bits 0 and 1 report the squares playing and bit 2 the wave" {
    var apu = switchedOn();
    apu.writeRegister(.square_2_duty_and_envelope, 0xF000, 0xFFFF);

    apu.writeRegister(.square_2_control, trigger, 0xFFFF);
    try expectEqual(sound_on | 0b10, apu.readRegister(.status));
    apu.writeRegister(.wave_selection, 0x0080, 0xFFFF);
    apu.writeRegister(.wave_control, trigger, 0xFFFF);
    try expectEqual(sound_on | 0b110, apu.readRegister(.status));
    apu.writeRegister(.square_2_duty_and_envelope, 0x0000, 0xFFFF);
    apu.writeRegister(.square_1_duty_and_envelope, 0xF000, 0xFFFF);
    apu.writeRegister(.square_1_control, trigger, 0xFFFF);

    try expectEqual(sound_on | 0b101, apu.readRegister(.status));
}

test "the wave's and the noise's lengths step with the squares', and status bit 3 reports the noise playing" {
    var apu = switchedOn();
    tickTimes(&apu, 1);
    apu.writeRegister(.wave_selection, 0x0080, 0xFFFF);
    apu.writeRegister(.wave_length_and_volume, 255, 0xFFFF);
    apu.writeRegister(.noise_length_and_envelope, 0xF000 | 63, 0xFFFF);

    apu.writeRegister(.wave_control, trigger | length_counted, 0xFFFF);
    apu.writeRegister(.noise_control, trigger | length_counted, 0xFFFF);
    tickTimes(&apu, 2 * 32768 - 1);
    try expectEqual(sound_on | 0b1100, apu.readRegister(.status));
    tickTimes(&apu, 1);

    try expectEqual(sound_on, apu.readRegister(.status));
}

test "each cycle with sound on ticks the squares and the wave" {
    var apu = switchedOn();
    apu.writeRegister(.tone_mix, 0x4177, 0xFFFF);
    apu.writeRegister(.direct_sound_control, 0x0002, 0xFFFF);
    apu.writeRegister(.square_1_duty_and_envelope, 0xF000, 0xFFFF);
    apu.writeRegister(.square_1_control, trigger, 0xFFFF);
    apu.writeRegister(wave_ram_first, 0x0059, 0xFFFF);
    apu.writeRegister(.wave_selection, 0x00C0, 0xFFFF);
    apu.writeRegister(.wave_length_and_volume, 0x2000, 0xFFFF);
    apu.writeRegister(.wave_control, trigger, 0xFFFF);
    try expectEqual(Sample{ .left = 0, .right = 15 * 16 }, latestSample(&apu));

    tickTimes(&apu, 32768 - 512);

    try expectEqual(Sample{ .left = 9 * 16, .right = 0 }, latestSample(&apu));
}

test "the noise is sent to a side by bits 11 and 15 of the tone mix" {
    for ([_]struct { tone_mix: u16, left: u10, right: u10 }{
        .{ .tone_mix = 0x0877, .left = 0, .right = 15 * 16 },
        .{ .tone_mix = 0x8077, .left = 15 * 16, .right = 0 },
    }) |row| {
        var apu = switchedOn();
        apu.writeRegister(.tone_mix, row.tone_mix, 0xFFFF);
        apu.writeRegister(.direct_sound_control, 0x0002, 0xFFFF);

        apu.writeRegister(.noise_length_and_envelope, 0xF000, 0xFFFF);
        apu.writeRegister(.noise_control, trigger | 0x0008, 0xFFFF);

        try expectEqual(Sample{ .left = row.left, .right = row.right }, loudest(&apu));
    }
}

test "switching sound off stops the noise and clears its registers" {
    var apu = switchedOn();
    apu.writeRegister(.noise_length_and_envelope, 0xFFFF, 0xFFFF);
    apu.writeRegister(.noise_control, 0xFFFF, 0xFFFF);

    apu.writeRegister(.status, 0x0000, 0xFFFF);
    apu.writeRegister(.status, sound_on, 0xFFFF);

    try expectEqual(.{ sound_on, 0, 0 }, .{ apu.readRegister(.status), apu.readRegister(.noise_length_and_envelope), apu.readRegister(.noise_control) });
}

// GBATEK, "GBA Sound Control Registers".
test "switching sound off clears the wave's registers and keeps wave RAM, which stays written and read" {
    var apu = switchedOn();
    apu.writeRegister(.wave_selection, 0x00C0, 0xFFFF);
    apu.writeRegister(.wave_length_and_volume, 0xE000, 0xFFFF);
    apu.writeRegister(.wave_control, trigger | length_counted, 0xFFFF);
    apu.writeRegister(wave_ram_first, 0x1234, 0xFFFF);

    apu.writeRegister(.status, 0x0000, 0xFFFF);
    try expectEqual(.{ 0, 0, 0, 0 }, .{ apu.readRegister(.wave_selection), apu.readRegister(.wave_length_and_volume), apu.readRegister(.wave_control), apu.readRegister(.status) });
    apu.writeRegister(wave_ram_last, 0x5678, 0xFFFF);
    try expectEqual(0x5678, apu.readRegister(wave_ram_last));
    apu.writeRegister(.status, sound_on, 0xFFFF);
    apu.writeRegister(.wave_selection, 0x0040, 0xFFFF);

    try expectEqual(0x1234, apu.readRegister(wave_ram_first));
}

test "switching sound off stops the squares and clears their registers" {
    var apu = switchedOn();
    apu.writeRegister(.square_1_sweep, 0xFFFF, 0xFFFF);
    apu.writeRegister(.square_1_duty_and_envelope, 0xFFFF, 0xFFFF);
    apu.writeRegister(.square_1_control, 0xFFFF, 0xFFFF);

    apu.writeRegister(.status, 0x0000, 0xFFFF);
    apu.writeRegister(.status, sound_on, 0xFFFF);

    try expectEqual(.{ sound_on, 0, 0, 0 }, .{
        apu.readRegister(.status),
        apu.readRegister(.square_1_sweep),
        apu.readRegister(.square_1_duty_and_envelope),
        apu.readRegister(.square_1_control),
    });
}

test "a square's register ignores a write while sound is off" {
    var apu: Apu = .powerOn();

    apu.writeRegister(.square_2_duty_and_envelope, 0xFFFF, 0xFFFF);

    try expectEqual(0, apu.readRegister(.square_2_duty_and_envelope));
}
