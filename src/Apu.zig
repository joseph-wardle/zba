const std = @import("std");
const Apu = @This();

tone_mix: u16,
direct_sound_control: u16,
enabled: bool,
output_bias: u16,
fifos: [2]Fifo,
output_cycle: u9,
output: Sample,
recorded: [most_recorded]Sample,
recorded_count: usize,

pub const Sample = struct { left: u10, right: u10 };
const longest_output_period = 512;
pub const cycles_per_sample = longest_output_period >> 3;
const most_recorded = 8192;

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
        .tone_mix = 0,
        .direct_sound_control = 0,
        .enabled = false,
        .output_bias = 0,
        .fifos = @splat(.powerOn()),
        .output_cycle = 0,
        .output = .{ .left = 0, .right = 0 },
        .recorded = @splat(.{ .left = 0, .right = 0 }),
        .recorded_count = 0,
    };
}

pub fn toneMix(apu: *const Apu) u16 {
    return apu.tone_mix;
}

// alyosha-tas gba-tests, fifo_dma/fifo, test 1.
pub fn writeToneMix(apu: *Apu, value: u16, mask: u16) void {
    if (apu.enabled) apu.tone_mix = merged(apu.tone_mix, value, mask) & 0xFF77;
}

pub fn directSoundControl(apu: *const Apu) u16 {
    return apu.direct_sound_control;
}

// GBATEK, "GBA Sound Control Registers".
pub fn writeDirectSoundControl(apu: *Apu, value: u16, mask: u16) void {
    apu.direct_sound_control = merged(apu.direct_sound_control, value, mask) & 0x770F;
    if (value & mask & 0x0800 != 0) apu.fifos[0].emptyQueue();
    if (value & mask & 0x8000 != 0) apu.fifos[1].emptyQueue();
}

pub fn status(apu: *const Apu) u16 {
    return @as(u16, @intFromBool(apu.enabled)) << 7;
}

pub fn writeStatus(apu: *Apu, value: u16, mask: u16) void {
    apu.enabled = merged(apu.status(), value, mask) & 0x0080 != 0;
    if (apu.enabled) return;
    apu.tone_mix = 0;
    for (&apu.fifos) |*fifo| fifo.emptyQueue();
}

pub fn bias(apu: *const Apu) u16 {
    return apu.output_bias;
}

pub fn writeBias(apu: *Apu, value: u16, mask: u16) void {
    apu.output_bias = merged(apu.output_bias, value, mask) & 0xC3FE;
}

// alyosha-tas gba-tests, fifo_dma/fifo, test 2.
pub fn writeFifo(apu: *Apu, number: u1, value: u32, mask: u32) void {
    if (apu.enabled) apu.fifos[number].write(value, mask);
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

// GBATEK, "GBA Sound Control Registers", for an output period halved, and a bit of depth lost, by each step of bias bits 14 and 15.
pub fn tick(apu: *Apu, timers_overflowed: u4) u2 {
    const refills_wanted = if (apu.enabled) apu.playFifos(timers_overflowed) else 0;

    if (apu.output_cycle & (@as(u9, longest_output_period - 1) >> apu.outputPeriodHalvings()) == 0) {
        apu.output = .{ .left = apu.level(fifo_a_to_left_bit), .right = apu.level(fifo_a_to_right_bit) };
    }
    if (apu.output_cycle % cycles_per_sample == 0 and apu.recorded_count < most_recorded) {
        apu.recorded[apu.recorded_count] = apu.output;
        apu.recorded_count += 1;
    }
    apu.output_cycle +%= 1;
    return refills_wanted;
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

const fifo_a_to_right_bit = 8;
const fifo_a_to_left_bit = 9;

// GBATEK, "GBA Sound Control Registers".
fn level(apu: *const Apu, fifo_a_to_side_bit: u4) u10 {
    var sum: i16 = @intCast(apu.output_bias & 0x03FE);
    if (apu.enabled) {
        for (apu.fifos, 0..) |fifo, number| {
            const sent = apu.direct_sound_control >> @intCast(fifo_a_to_side_bit + 4 * number) & 1 != 0;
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
    apu.writeStatus(sound_on, 0xFFFF);
    return apu;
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
        apu.writeBias(0x0200, 0xFFFF);
        apu.writeFifo(0, 16, 0xFFFF_FFFF);
        apu.writeFifo(1, @as(u8, @bitCast(@as(i8, -3))), 0xFFFF_FFFF);
        _ = apu.tick(timer_0_overflowed);

        apu.writeDirectSoundControl(row.control, 0xFFFF);

        try expectEqual(Sample{ .left = row.left, .right = row.right }, latestSample(&apu));
    }
}

test "a level is clipped to ten bits, then loses its low bit" {
    for ([_]struct { fifo_word: u32, level: u10 }{ .{ .fifo_word = 0x7F, .level = 0x3FE }, .{ .fifo_word = 0x80, .level = 0 } }) |row| {
        var apu = switchedOn();
        apu.writeBias(0x0200, 0xFFFF);
        apu.writeDirectSoundControl(0x330C, 0xFFFF);
        for (0..2) |number| apu.writeFifo(@intCast(number), row.fifo_word, 0xFFFF_FFFF);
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

        apu.writeBias(row.bias, 0xFFFF);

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

        apu.writeBias(row.bias, 0xFFFF);
        for (0..512) |_| _ = apu.tick(0);

        const samples_held = row.period / cycles_per_sample;
        try expectEqual(.{ 0, 0x200 }, .{ apu.samples()[samples_held - 1].left, apu.samples()[samples_held].left });
    }
}

test "with sound off a FIFO sent to a side adds nothing to its level" {
    var apu = switchedOn();
    apu.writeBias(0x0200, 0xFFFF);
    apu.writeDirectSoundControl(0x0304, 0xFFFF);
    apu.writeFifo(0, 16, 0xFFFF_FFFF);
    _ = apu.tick(timer_0_overflowed);

    apu.writeStatus(0x0000, 0xFFFF);

    try expectEqual(Sample{ .left = 0x200, .right = 0x200 }, latestSample(&apu));
}

test "once 8192 samples are recorded the next are lost until they are discarded" {
    var apu: Apu = .powerOn();
    for (0..8192 * cycles_per_sample) |_| _ = apu.tick(0);

    apu.writeBias(0x0200, 0xFFFF);
    for (0..512) |_| _ = apu.tick(0);
    try expectEqual(.{ 8192, 0 }, .{ apu.samples().len, apu.samples()[8191].left });
    apu.discardSamples();

    try expectEqual(0x200, latestSample(&apu).left);
}

test "power-on leaves every register zero and both FIFOs playing zero" {
    const apu: Apu = .powerOn();

    try expectEqual(.{ 0, 0, 0, 0 }, .{ apu.toneMix(), apu.directSoundControl(), apu.status(), apu.bias() });
    try expectEqual(.{ 0, 0 }, .{ apu.fifoSample(0), apu.fifoSample(1) });
}

test "the status register stores bit 7 alone" {
    var apu: Apu = .powerOn();

    apu.writeStatus(0xFFFF, 0xFFFF);

    try expectEqual(0x0080, apu.status());
}

test "a status write changes only the lanes in its mask" {
    var apu = switchedOn();

    apu.writeStatus(0x0000, 0xFF00);

    try expectEqual(sound_on, apu.status());
}

test "the tone mix register reads back all but bits 3 and 7" {
    var apu = switchedOn();

    apu.writeToneMix(0xFFFF, 0xFFFF);

    try expectEqual(0xFF77, apu.toneMix());
}

test "a tone mix write changes only the lanes in its mask" {
    var apu = switchedOn();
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
    var apu = switchedOn();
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

test "each overflow of a FIFO's timer plays the next byte of its oldest word, low byte first" {
    var apu = switchedOn();
    apu.writeFifo(0, 0x80FF_7F01, 0xFFFF_FFFF);
    apu.writeFifo(0, 0x0000_0002, 0xFFFF_FFFF);

    for ([_]i8{ 1, 127, -1, -128, 2 }) |sample_played| try expectEqual(sample_played, played(&apu, 0));
}

test "a FIFO run dry plays zero" {
    var apu = switchedOn();
    apu.writeFifo(0, 0x0101_0101, 0xFFFF_FFFF);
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
            apu.writeDirectSoundControl(row.control, 0xFFFF);
            apu.writeFifo(number, 0x0000_0001, 0xFFFF_FFFF);

            _ = apu.tick(~followed);
            try expectEqual(0, apu.fifoSample(number));
            _ = apu.tick(followed);
            try expectEqual(1, apu.fifoSample(number));
        }
    }
}

test "a FIFO write lands in the lanes of its mask, and its word is queued by the top byte" {
    var apu = switchedOn();

    apu.writeFifo(0, 0xFFFF_0201, 0x0000_FFFF);
    apu.writeFifo(0, 0xFF03_FFFF, 0x00FF_0000);
    try expectEqual(0, played(&apu, 0));
    apu.writeFifo(0, 0x04FF_FFFF, 0xFF00_0000);

    for ([_]i8{ 1, 2, 3, 4 }) |sample_played| try expectEqual(sample_played, played(&apu, 0));
}

// alyosha-tas gba-tests, fifo_dma/fifo_4.
test "a FIFO wants a refill when its timer overflows with three words or fewer queued" {
    var apu = switchedOn();
    for (0..4) |_| apu.writeFifo(0, 0, 0xFFFF_FFFF);
    apu.writeDirectSoundControl(0x4000, 0xFFFF);

    try expectEqual(0b00, apu.tick(timer_0_overflowed));
    try expectEqual(0b01, apu.tick(timer_0_overflowed));
}

test "each FIFO wants its refill with its own bit, and neither without an overflow" {
    var apu = switchedOn();

    try expectEqual(0b11, apu.tick(timer_0_overflowed));
    apu.writeDirectSoundControl(0x4000, 0xFFFF);
    try expectEqual(0b01, apu.tick(timer_0_overflowed));
    try expectEqual(0b10, apu.tick(timer_1_overflowed));
    try expectEqual(0b00, apu.tick(0));
}

// alyosha-tas gba-tests, fifo_dma/fifo_5.
test "a write to a FIFO holding seven words empties it and is lost" {
    var apu = switchedOn();
    for (0..7) |_| apu.writeFifo(0, 0x0101_0101, 0xFFFF_FFFF);

    apu.writeFifo(0, 0x0202_0202, 0xFFFF_FFFF);

    try expectEqual(0, played(&apu, 0));
}

test "a word written once the first of seven is being played is played after the other six" {
    var apu = switchedOn();
    for (1..8) |word| apu.writeFifo(0, @intCast(word), 0xFFFF_FFFF);
    _ = played(&apu, 0);

    apu.writeFifo(0, 0x0000_0008, 0xFFFF_FFFF);
    for (0..3 + 4 * 6) |_| _ = played(&apu, 0);

    try expectEqual(8, played(&apu, 0));
}

test "bit 11 of a direct sound control write empties FIFO A's queue and bit 15 FIFO B's, leaving the word being played" {
    for ([_]struct { reset: u16, emptied: u1 }{ .{ .reset = 0x0800, .emptied = 0 }, .{ .reset = 0x8000, .emptied = 1 } }) |row| {
        var apu = switchedOn();
        for (0..2) |number| {
            apu.writeFifo(@intCast(number), 0x0000_0201, 0xFFFF_FFFF);
            apu.writeFifo(@intCast(number), 0x0303_0303, 0xFFFF_FFFF);
        }
        _ = apu.tick(timer_0_overflowed);

        apu.writeDirectSoundControl(row.reset, 0xFFFF);
        _ = apu.tick(timer_0_overflowed);
        try expectEqual(.{ 2, 2 }, .{ apu.fifoSample(0), apu.fifoSample(1) });
        for (0..3) |_| _ = apu.tick(timer_0_overflowed);

        try expectEqual(0, apu.fifoSample(row.emptied));
        try expectEqual(3, apu.fifoSample(~row.emptied));
    }
}

test "a reset bit outside a write's mask empties nothing" {
    var apu = switchedOn();
    apu.writeFifo(0, 0x0000_0001, 0xFFFF_FFFF);

    apu.writeDirectSoundControl(0x0800, 0x00FF);

    try expectEqual(1, played(&apu, 0));
}

// alyosha-tas gba-tests, fifo_dma/fifo, test 3.
test "switching sound off empties both FIFOs' queues" {
    var apu = switchedOn();
    apu.writeFifo(0, 0x0000_0001, 0xFFFF_FFFF);
    apu.writeFifo(1, 0x0000_0001, 0xFFFF_FFFF);

    apu.writeStatus(0x0000, 0xFFFF);
    apu.writeStatus(sound_on, 0xFFFF);
    _ = apu.tick(timer_0_overflowed);

    try expectEqual(.{ 0, 0 }, .{ apu.fifoSample(0), apu.fifoSample(1) });
}

// alyosha-tas gba-tests, fifo_dma/fifo, test 2.
test "a FIFO write while sound is off is dropped" {
    var apu: Apu = .powerOn();

    apu.writeFifo(0, 0x0000_0001, 0xFFFF_FFFF);
    apu.writeStatus(sound_on, 0xFFFF);

    try expectEqual(0, played(&apu, 0));
}

test "with sound off an overflow neither plays nor wants a refill" {
    var apu = switchedOn();
    apu.writeFifo(0, 0x0000_0201, 0xFFFF_FFFF);
    _ = apu.tick(timer_0_overflowed);
    apu.writeStatus(0x0000, 0xFFFF);

    try expectEqual(0b00, apu.tick(timer_0_overflowed));
    try expectEqual(1, apu.fifoSample(0));
    apu.writeStatus(sound_on, 0xFFFF);
    try expectEqual(2, played(&apu, 0));
}
