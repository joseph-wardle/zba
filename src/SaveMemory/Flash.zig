const std = @import("std");
const Flash = @This();

part: Part,
bytes: [size]u8,
awaiting: Awaiting,
identifying: bool,
cycles_until_ready: u32,
status_while_busy: u8,

pub const Part = enum { sst_39vf512 };

const size = 64 * 1024;
const sector_size = 4 * 1024;

const Awaiting = enum { first_unlock, second_unlock, command, erase_first_unlock, erase_second_unlock, erase_command, byte_to_program };

const Description = struct { manufacturer: u8, device: u8, byte_program_cycles: u32, sector_erase_cycles: u32, chip_erase_cycles: u32 };

// Silicon Storage Technology, S71150-14-000, "Product Identification" and the typical times under "Features".
fn description(part: Part) Description {
    return switch (part) {
        .sst_39vf512 => .{
            .manufacturer = 0xBF,
            .device = 0xD4,
            .byte_program_cycles = cyclesIn(14),
            .sector_erase_cycles = cyclesIn(18_000),
            .chip_erase_cycles = cyclesIn(70_000),
        },
    };
}

fn cyclesIn(comptime microseconds: comptime_int) u32 {
    const cycles_per_second = 16_777_216;
    return microseconds * cycles_per_second / std.time.us_per_s;
}

pub fn powerOn(part: Part) Flash {
    return .{ .part = part, .bytes = @splat(0xFF), .awaiting = .first_unlock, .identifying = false, .cycles_until_ready = 0, .status_while_busy = 0 };
}

pub fn tick(flash: *Flash) void {
    flash.cycles_until_ready -|= 1;
}

const complement_of_bit_7_written = 0x80;
const toggle = 0x40;

// S71150-14-000, "Toggle Bit (DQ6)".
pub fn read(flash: *Flash, address: u32) u8 {
    const value = flash.load(address);
    if (flash.cycles_until_ready != 0) flash.status_while_busy ^= toggle;
    return value;
}

// S71150-14-000, "Data# Polling (DQ7)" and "Product Identification".
pub fn load(flash: *const Flash, address: u32) u8 {
    const offset: u16 = @truncate(address);
    if (flash.cycles_until_ready != 0) return flash.status_while_busy;
    if (flash.identifying and offset == 0) return description(flash.part).manufacturer;
    if (flash.identifying and offset == 1) return description(flash.part).device;
    return flash.bytes[offset];
}

// S71150-14-000, table 4, "Software Command Sequence": a command address is compared on its low 15 bits.
pub fn write(flash: *Flash, address: u32, value: u8) void {
    if (flash.cycles_until_ready != 0) return;
    const offset: u16 = @truncate(address);
    const command_address: u15 = @truncate(address);
    const unlocks_first = command_address == 0x5555 and value == 0xAA;
    const unlocks_second = command_address == 0x2AAA and value == 0x55;
    const awaited = flash.awaiting;
    flash.awaiting = .first_unlock;
    switch (awaited) {
        .first_unlock => {
            if (unlocks_first) flash.awaiting = .second_unlock;
            if (value == 0xF0) flash.identifying = false;
        },
        .second_unlock => if (unlocks_second) {
            flash.awaiting = .command;
        },
        .command => if (command_address == 0x5555) switch (value) {
            0xA0 => flash.awaiting = .byte_to_program,
            0x80 => flash.awaiting = .erase_first_unlock,
            0x90 => flash.identifying = true,
            0xF0 => flash.identifying = false,
            else => {},
        },
        .erase_first_unlock => if (unlocks_first) {
            flash.awaiting = .erase_second_unlock;
        },
        .erase_second_unlock => if (unlocks_second) {
            flash.awaiting = .erase_command;
        },
        .erase_command => switch (value) {
            0x30 => flash.erase(std.mem.alignBackward(usize, offset, sector_size), sector_size, description(flash.part).sector_erase_cycles),
            0x10 => if (command_address == 0x5555) flash.erase(0, size, description(flash.part).chip_erase_cycles),
            else => {},
        },
        .byte_to_program => {
            flash.bytes[offset] &= value;
            flash.cycles_until_ready = description(flash.part).byte_program_cycles;
            flash.status_while_busy = ~value & complement_of_bit_7_written;
        },
    }
}

fn erase(flash: *Flash, start: usize, length: usize, cycles: u32) void {
    @memset(flash.bytes[start..][0..length], 0xFF);
    flash.cycles_until_ready = cycles;
    flash.status_while_busy = 0;
}

const expectEqual = std.testing.expectEqual;

fn sendCommand(flash: *Flash, command: u8) void {
    flash.write(0x0E00_5555, 0xAA);
    flash.write(0x0E00_2AAA, 0x55);
    flash.write(0x0E00_5555, command);
}

fn startProgram(flash: *Flash, address: u32, value: u8) void {
    sendCommand(flash, 0xA0);
    flash.write(address, value);
}

fn startSectorErase(flash: *Flash, address: u32) void {
    sendCommand(flash, 0x80);
    flash.write(0x0E00_5555, 0xAA);
    flash.write(0x0E00_2AAA, 0x55);
    flash.write(address, 0x30);
}

fn startChipErase(flash: *Flash) void {
    sendCommand(flash, 0x80);
    sendCommand(flash, 0x10);
}

const longer_than_any_operation = 2_000_000;

fn waitUntilReady(flash: *Flash) void {
    for (0..longer_than_any_operation) |_| flash.tick();
}

fn program(flash: *Flash, address: u32, value: u8) void {
    startProgram(flash, address, value);
    waitUntilReady(flash);
}

fn filledWith(value: u8) Flash {
    var flash: Flash = .powerOn(.sst_39vf512);
    @memset(&flash.bytes, value);
    return flash;
}

test "flash holds 0xFF in every byte at power-on" {
    const flash: Flash = .powerOn(.sst_39vf512);

    try expectEqual(true, std.mem.allEqual(u8, &flash.bytes, 0xFF));
}

test "a programmed byte reads back once the program has finished, and its neighbours keep theirs" {
    var flash: Flash = .powerOn(.sst_39vf512);

    program(&flash, 0x0E00_0021, 0x5A);

    try expectEqual(.{ 0xFF, 0x5A, 0xFF }, .{ flash.load(0x0E00_0020), flash.load(0x0E00_0021), flash.load(0x0E00_0022) });
}

// jsmolka gba-tests, "save/flash64".
test "the chip repeats every 64 KB, through both halves of the save region" {
    var flash: Flash = .powerOn(.sst_39vf512);

    program(&flash, 0x0E00_0021, 0x5A);

    try expectEqual(.{ 0x5A, 0x5A }, .{ flash.load(0x0E01_0021), flash.load(0x0F00_0021) });
}

test "programming clears bits and sets none" {
    var flash: Flash = .powerOn(.sst_39vf512);

    program(&flash, 0x0E00_0000, 0xF0);
    program(&flash, 0x0E00_0000, 0x3C);

    try expectEqual(0x30, flash.load(0x0E00_0000));
}

test "a write that is not the next of its sequence starts no operation, and the sequence starts again" {
    const wrong_steps = [_][2]struct { u32, u8 }{
        .{ .{ 0x0E00_5555, 0xAB }, .{ 0x0E00_2AAA, 0x55 } },
        .{ .{ 0x0E00_5555, 0xAA }, .{ 0x0E00_2AAB, 0x55 } },
        .{ .{ 0x0E00_5555, 0xAA }, .{ 0x0E00_2AAA, 0x54 } },
    };
    for (wrong_steps) |steps| {
        var flash: Flash = .powerOn(.sst_39vf512);

        for (steps) |step| flash.write(step[0], step[1]);
        flash.write(0x0E00_5555, 0xA0);
        flash.write(0x0E00_0000, 0x00);
        try expectEqual(0xFF, flash.load(0x0E00_0000));

        program(&flash, 0x0E00_0000, 0x5A);
        try expectEqual(0x5A, flash.load(0x0E00_0000));
    }
}

test "a command written anywhere but the command address is dropped" {
    var flash: Flash = .powerOn(.sst_39vf512);

    flash.write(0x0E00_5555, 0xAA);
    flash.write(0x0E00_2AAA, 0x55);
    flash.write(0x0E00_5556, 0xA0);
    flash.write(0x0E00_0000, 0x00);

    try expectEqual(0xFF, flash.load(0x0E00_0000));
}

test "a command address is recognised by its low 15 bits" {
    var flash: Flash = .powerOn(.sst_39vf512);

    flash.write(0x0E00_D555, 0xAA);
    flash.write(0x0E00_AAAA, 0x55);
    flash.write(0x0E00_D555, 0xA0);
    flash.write(0x0E00_0000, 0x5A);
    waitUntilReady(&flash);

    try expectEqual(0x5A, flash.load(0x0E00_0000));
}

test "a sector erase fills the 4 KB sector holding its address with 0xFF, and no other" {
    var flash = filledWith(0x00);

    startSectorErase(&flash, 0x0E00_2ABC);
    waitUntilReady(&flash);

    try expectEqual(.{ 0x00, 0xFF, 0xFF, 0x00 }, .{ flash.load(0x0E00_1FFF), flash.load(0x0E00_2000), flash.load(0x0E00_2FFF), flash.load(0x0E00_3000) });
}

test "a chip erase fills every byte with 0xFF" {
    var flash = filledWith(0x00);

    startChipErase(&flash);
    waitUntilReady(&flash);

    try expectEqual(true, std.mem.allEqual(u8, &flash.bytes, 0xFF));
}

test "an erase needs both of its unlocks, and a chip erase the command address" {
    var without_the_second_unlock = filledWith(0x00);
    sendCommand(&without_the_second_unlock, 0x80);
    without_the_second_unlock.write(0x0E00_0000, 0x30);

    var chip_erase_at_another_address = filledWith(0x00);
    sendCommand(&chip_erase_at_another_address, 0x80);
    chip_erase_at_another_address.write(0x0E00_5555, 0xAA);
    chip_erase_at_another_address.write(0x0E00_2AAA, 0x55);
    chip_erase_at_another_address.write(0x0E00_0000, 0x10);

    try expectEqual(.{ 0x00, 0x00 }, .{ without_the_second_unlock.load(0x0E00_0000), chip_erase_at_another_address.load(0x0E00_0000) });
}

test "a byte program takes 14 µs, a sector erase 18 ms and a chip erase 70 ms" {
    const Operation = enum { byte_program, sector_erase, chip_erase };
    const cases = [_]struct { Operation, u32, u8 }{ .{ .byte_program, 234, 0x7F }, .{ .sector_erase, 301_989, 0xFF }, .{ .chip_erase, 1_174_405, 0xFF } };
    for (cases) |case| {
        const operation, const cycles, const stored = case;
        var flash = filledWith(0x7F);
        switch (operation) {
            .byte_program => startProgram(&flash, 0x0E00_0000, 0x7F),
            .sector_erase => startSectorErase(&flash, 0x0E00_0000),
            .chip_erase => startChipErase(&flash),
        }

        for (0..cycles - 1) |_| flash.tick();
        const before = flash.load(0x0E00_0000);
        flash.tick();

        try expectEqual(.{ false, true }, .{ before == stored, flash.load(0x0E00_0000) == stored });
    }
}

test "during a program bit 7 reads as the complement of the bit written, bit 6 alternates and the rest read 0" {
    const cases = [_]struct { written: u8, reads: [3]u8 }{
        .{ .written = 0x7F, .reads = .{ 0x80, 0xC0, 0x80 } },
        .{ .written = 0x80, .reads = .{ 0x00, 0x40, 0x00 } },
    };
    for (cases) |case| {
        var flash: Flash = .powerOn(.sst_39vf512);

        startProgram(&flash, 0x0E00_0000, case.written);

        try expectEqual(case.reads, .{ flash.read(0x0E00_0000), flash.read(0x0E00_0000), flash.read(0x0E00_0000) });
    }
}

test "during an erase bit 7 reads 0, bit 6 alternates and the rest read 0" {
    var sector_erase = filledWith(0x00);
    var chip_erase = filledWith(0x00);

    startSectorErase(&sector_erase, 0x0E00_0000);
    startChipErase(&chip_erase);

    try expectEqual(.{ 0x00, 0x40, 0x00 }, .{ sector_erase.read(0x0E00_0000), sector_erase.read(0x0E00_0000), sector_erase.read(0x0E00_0000) });
    try expectEqual(.{ 0x00, 0x40, 0x00 }, .{ chip_erase.read(0x0E00_0000), chip_erase.read(0x0E00_0000), chip_erase.read(0x0E00_0000) });
}

test "the status reads at every address while the chip is busy" {
    var flash: Flash = .powerOn(.sst_39vf512);

    startProgram(&flash, 0x0E00_0000, 0x7F);

    try expectEqual(.{ 0x80, 0xC0 }, .{ flash.read(0x0E00_1234), flash.read(0x0E00_FFFF) });
}

test "loading from a busy chip shows what the next read would, and leaves bit 6 as it was" {
    var flash: Flash = .powerOn(.sst_39vf512);
    startProgram(&flash, 0x0E00_0000, 0x7F);

    const loaded = .{ flash.load(0x0E00_0000), flash.load(0x0E00_0000) };

    try expectEqual(.{ 0x80, 0x80 }, loaded);
    try expectEqual(0x80, flash.read(0x0E00_0000));
}

test "reads of a chip that is not busy leave bit 6 of the next status alone" {
    var flash: Flash = .powerOn(.sst_39vf512);

    _ = flash.read(0x0E00_0000);
    startProgram(&flash, 0x0E00_0000, 0x7F);

    try expectEqual(0x80, flash.read(0x0E00_0000));
}

test "a write to a busy chip is ignored" {
    var flash = filledWith(0x00);
    startSectorErase(&flash, 0x0E00_0000);

    startChipErase(&flash);
    waitUntilReady(&flash);

    try expectEqual(.{ 0xFF, 0x00 }, .{ flash.load(0x0E00_0000), flash.load(0x0E00_1000) });
}

test "in identity mode the first two addresses read the manufacturer and the device, and the rest read memory" {
    var flash = filledWith(0x11);

    sendCommand(&flash, 0x90);

    try expectEqual(.{ 0xBF, 0xD4, 0x11 }, .{ flash.load(0x0E00_0000), flash.load(0x0E00_0001), flash.load(0x0E00_0002) });
}

test "identity mode ends at an exit command, with its unlocks or alone at any address" {
    var left_with_unlocks = filledWith(0x11);
    sendCommand(&left_with_unlocks, 0x90);
    sendCommand(&left_with_unlocks, 0xF0);

    var left_alone = filledWith(0x11);
    sendCommand(&left_alone, 0x90);
    left_alone.write(0x0E00_1234, 0xF0);

    try expectEqual(.{ 0x11, 0x11 }, .{ left_with_unlocks.load(0x0E00_0000), left_alone.load(0x0E00_0000) });
}
