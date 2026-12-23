const std = @import("std");
const Envelope = @This();

control: Control,
volume: u4,
steps_left: u3,

// GBATEK, "GBA Sound Channel 1 - Tone & Sweep".
const Control = packed struct(u8) { period: u3, rising: bool, initial_volume: u4 };

pub fn powerOn() Envelope {
    return .{ .control = @fromBackingInt(0), .volume = 0, .steps_left = 0 };
}

pub fn register(envelope: *const Envelope) u8 {
    return @backingInt(envelope.control);
}

pub fn write(envelope: *Envelope, value: u8) void {
    envelope.control = @fromBackingInt(value);
}

pub fn silencesChannel(envelope: *const Envelope) bool {
    return envelope.control.initial_volume == 0 and !envelope.control.rising;
}

pub fn restart(envelope: *Envelope) void {
    envelope.volume = envelope.control.initial_volume;
    envelope.steps_left = envelope.control.period;
}

// NanoBoyAdvance, "hw/apu/channel/envelope.hh", for steps counted round eight from a period of zero.
pub fn step(envelope: *Envelope) void {
    envelope.steps_left -%= 1;
    if (envelope.steps_left != 0) return;
    envelope.steps_left = envelope.control.period;
    if (envelope.control.period == 0) return;
    if (envelope.control.rising) envelope.volume +|= 1 else envelope.volume -|= 1;
}

const expectEqual = std.testing.expectEqual;

fn restarted(control: u8) Envelope {
    var envelope: Envelope = .powerOn();
    envelope.write(control);
    envelope.restart();
    return envelope;
}

test "a restart takes the volume in bits 4 to 7" {
    try expectEqual(0xA, restarted(0xA0).volume);
}

test "the volume moves by one every period steps, up with bit 3 set and down without" {
    for ([_]struct { control: u8, volumes: [4]u4 }{
        .{ .control = 0x51, .volumes = .{ 4, 3, 2, 1 } },
        .{ .control = 0x59, .volumes = .{ 6, 7, 8, 9 } },
        .{ .control = 0x52, .volumes = .{ 5, 4, 4, 3 } },
    }) |row| {
        var envelope = restarted(row.control);

        for (row.volumes) |volume| {
            envelope.step();
            try expectEqual(volume, envelope.volume);
        }
    }
}

test "the volume stops at 0 and at 15" {
    for ([_]struct { control: u8, volume: u4 }{ .{ .control = 0x11, .volume = 0 }, .{ .control = 0xE9, .volume = 15 } }) |row| {
        var envelope = restarted(row.control);

        for (0..3) |_| envelope.step();

        try expectEqual(row.volume, envelope.volume);
    }
}

test "a period of zero never moves the volume" {
    var envelope = restarted(0x50);

    for (0..8) |_| envelope.step();

    try expectEqual(5, envelope.volume);
}

test "a period written after a restart with none first moves the volume after eight steps" {
    var envelope = restarted(0x50);

    envelope.write(0x51);
    for (0..7) |_| envelope.step();
    try expectEqual(5, envelope.volume);
    envelope.step();

    try expectEqual(4, envelope.volume);
}

test "a write changes the volume only at the next restart" {
    var envelope = restarted(0x50);

    envelope.write(0xA0);
    try expectEqual(5, envelope.volume);
    envelope.restart();

    try expectEqual(0xA, envelope.volume);
}

test "bits 3 to 7 all zero silence the channel" {
    for ([_]struct { control: u8, silences: bool }{
        .{ .control = 0x07, .silences = true },
        .{ .control = 0x08, .silences = false },
        .{ .control = 0x10, .silences = false },
    }) |row| try expectEqual(row.silences, restarted(row.control).silencesChannel());
}
