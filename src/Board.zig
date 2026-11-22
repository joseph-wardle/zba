const std = @import("std");
const Cpu = @import("Cpu.zig");
const Board = @This();

cycles: u64,
on_board_ram: [256 * 1024]u8,
on_chip_ram: [32 * 1024]u8,

pub fn powerOn() Board {
    return .{
        .cycles = 0,
        .on_board_ram = @splat(0),
        .on_chip_ram = @splat(0),
    };
}

pub fn fetch(board: *Board, comptime Word: type, address: u32, access: Cpu.Access) Word {
    return board.read(Word, address, access);
}

pub fn read(board: *Board, comptime Data: type, address: u32, _: Cpu.Access) Data {
    for (0..accessCycles(Data, address)) |_| board.tick();
    return board.load(Data, address);
}

pub fn write(board: *Board, comptime Data: type, address: u32, _: Cpu.Access, value: Data) void {
    for (0..accessCycles(Data, address)) |_| board.tick();
    board.store(Data, address, value);
}

pub fn internal(board: *Board) void {
    board.tick();
}

pub fn lock(_: *Board) void {}

pub fn unlock(_: *Board) void {}

pub fn interruptRequested(_: *const Board) bool {
    return false;
}

fn tick(board: *Board) void {
    board.cycles += 1;
}

const Region = enum {
    bios,
    on_board_ram,
    on_chip_ram,
    io,
    palette_ram,
    video_ram,
    object_attributes,
    rom,
    save_memory,
    unused,

    fn of(address: u32) Region {
        return switch (address >> 24) {
            0x00 => .bios,
            0x02 => .on_board_ram,
            0x03 => .on_chip_ram,
            0x04 => .io,
            0x05 => .palette_ram,
            0x06 => .video_ram,
            0x07 => .object_attributes,
            0x08...0x0D => .rom,
            0x0E, 0x0F => .save_memory,
            else => .unused,
        };
    }
};

fn accessCycles(comptime Data: type, address: u32) u32 {
    return switch (Region.of(address)) {
        .on_board_ram => if (Data == u32) 6 else 3,
        .on_chip_ram => 1,
        .bios, .io, .palette_ram, .video_ram, .object_attributes, .rom, .save_memory, .unused => 1,
    };
}

fn load(board: *const Board, comptime Data: type, address: u32) Data {
    const aligned = address & ~@as(u32, @sizeOf(Data) - 1);
    return switch (Region.of(address)) {
        .on_board_ram => std.mem.readInt(Data, board.on_board_ram[aligned % board.on_board_ram.len ..][0..@sizeOf(Data)], .little),
        .on_chip_ram => std.mem.readInt(Data, board.on_chip_ram[aligned % board.on_chip_ram.len ..][0..@sizeOf(Data)], .little),
        .bios, .io, .palette_ram, .video_ram, .object_attributes, .rom, .save_memory, .unused => 0,
    };
}

fn store(board: *Board, comptime Data: type, address: u32, value: Data) void {
    const aligned = address & ~@as(u32, @sizeOf(Data) - 1);
    switch (Region.of(address)) {
        .on_board_ram => std.mem.writeInt(Data, board.on_board_ram[aligned % board.on_board_ram.len ..][0..@sizeOf(Data)], value, .little),
        .on_chip_ram => std.mem.writeInt(Data, board.on_chip_ram[aligned % board.on_chip_ram.len ..][0..@sizeOf(Data)], value, .little),
        .bios, .io, .palette_ram, .video_ram, .object_attributes, .rom, .save_memory, .unused => {},
    }
}

const expectEqual = std.testing.expectEqual;

test "power-on leaves both work RAMs zeroed and no cycles counted" {
    const board: Board = .powerOn();

    try expectEqual(0, board.cycles);
    try expectEqual(0, board.load(u32, 0x0203_FFFC));
    try expectEqual(0, board.load(u32, 0x0300_7FFC));
}

test "an internal cycle takes one cycle" {
    var board: Board = .powerOn();

    board.internal();

    try expectEqual(1, board.cycles);
}

test "an on-board RAM access takes three cycles per 16-bit bus access" {
    var board: Board = .powerOn();

    _ = board.read(u8, 0x0200_0000, .nonsequential);
    try expectEqual(3, board.cycles);
    _ = board.read(u16, 0x0200_0000, .sequential);
    try expectEqual(6, board.cycles);
    _ = board.read(u32, 0x0200_0000, .sequential);
    try expectEqual(12, board.cycles);
    board.write(u8, 0x0200_0000, .nonsequential, 0);
    try expectEqual(15, board.cycles);
    board.write(u16, 0x0200_0000, .sequential, 0);
    try expectEqual(18, board.cycles);
    board.write(u32, 0x0200_0000, .sequential, 0);
    try expectEqual(24, board.cycles);
}

test "an on-chip RAM access takes one cycle at any width" {
    var board: Board = .powerOn();

    _ = board.read(u8, 0x0300_0000, .nonsequential);
    _ = board.read(u16, 0x0300_0000, .sequential);
    _ = board.read(u32, 0x0300_0000, .sequential);
    board.write(u8, 0x0300_0000, .nonsequential, 0);
    board.write(u16, 0x0300_0000, .sequential, 0);
    board.write(u32, 0x0300_0000, .sequential, 0);

    try expectEqual(6, board.cycles);
}

test "work RAM holds data little-endian" {
    var board: Board = .powerOn();

    board.write(u32, 0x0200_0010, .nonsequential, 0x4433_2211);
    board.write(u32, 0x0300_0010, .nonsequential, 0x8877_6655);

    try expectEqual(0x11, board.read(u8, 0x0200_0010, .nonsequential));
    try expectEqual(0x4433, board.read(u16, 0x0200_0012, .nonsequential));
    try expectEqual(0x66, board.read(u8, 0x0300_0011, .nonsequential));
    try expectEqual(0x6655, board.read(u16, 0x0300_0010, .nonsequential));
}

test "a narrow write leaves the neighbouring bytes alone" {
    var board: Board = .powerOn();
    board.write(u32, 0x0200_0000, .nonsequential, 0xFFFF_FFFF);
    board.write(u32, 0x0300_0000, .nonsequential, 0xFFFF_FFFF);

    board.write(u8, 0x0200_0001, .nonsequential, 0x00);
    board.write(u16, 0x0300_0002, .nonsequential, 0x0000);

    try expectEqual(0xFFFF_00FF, board.read(u32, 0x0200_0000, .nonsequential));
    try expectEqual(0x0000_FFFF, board.read(u32, 0x0300_0000, .nonsequential));
}

test "on-board RAM repeats every 256 KB through its whole region" {
    var board: Board = .powerOn();

    board.write(u32, 0x0200_0000, .nonsequential, 0x1234_5678);
    board.write(u32, 0x02FF_FFFC, .nonsequential, 0x9ABC_DEF0);

    try expectEqual(0x1234_5678, board.read(u32, 0x0204_0000, .nonsequential));
    try expectEqual(0x9ABC_DEF0, board.read(u32, 0x0203_FFFC, .nonsequential));
}

test "on-chip RAM repeats every 32 KB through its whole region" {
    var board: Board = .powerOn();

    board.write(u32, 0x0300_0000, .nonsequential, 0x1234_5678);
    board.write(u32, 0x03FF_FFFC, .nonsequential, 0x9ABC_DEF0);

    try expectEqual(0x1234_5678, board.read(u32, 0x0300_8000, .nonsequential));
    try expectEqual(0x9ABC_DEF0, board.read(u32, 0x0300_7FFC, .nonsequential));
}

test "the two work RAMs are separate memories" {
    var board: Board = .powerOn();

    board.write(u32, 0x0200_0000, .nonsequential, 0x1234_5678);

    try expectEqual(0, board.read(u32, 0x0300_0000, .nonsequential));
}

test "a 32-bit access ignores the low two address bits" {
    var board: Board = .powerOn();

    board.write(u32, 0x0200_0007, .nonsequential, 0x1234_5678);
    board.write(u32, 0x0300_0007, .nonsequential, 0x9ABC_DEF0);

    try expectEqual(0x1234_5678, board.read(u32, 0x0200_0004, .nonsequential));
    try expectEqual(0x1234_5678, board.read(u32, 0x0200_0005, .nonsequential));
    try expectEqual(0x9ABC_DEF0, board.read(u32, 0x0300_0006, .nonsequential));
}

test "a 16-bit access ignores the low address bit" {
    var board: Board = .powerOn();

    board.write(u16, 0x0200_0003, .nonsequential, 0x1234);
    board.write(u16, 0x0300_0003, .nonsequential, 0x5678);

    try expectEqual(0x1234_0000, board.read(u32, 0x0200_0000, .nonsequential));
    try expectEqual(0x5678, board.read(u16, 0x0300_0003, .nonsequential));
}

test "the CPU runs a program in on-board RAM that stores to on-chip RAM" {
    const mov_r0_0x03000000: u32 = 0xE3A0_0403;
    const str_r0_at_r0: u32 = 0xE580_0000;
    var board: Board = .powerOn();
    board.store(u32, 0x0200_0000, mov_r0_0x03000000);
    board.store(u32, 0x0200_0004, str_r0_at_r0);
    var cpu: Cpu = .powerOn(&board);

    const before_jump = board.cycles;
    cpu.jump(&board, 0x0200_0000);
    try expectEqual(12, board.cycles - before_jump);

    cpu.step(&board);
    try expectEqual(18, board.cycles - before_jump);

    cpu.step(&board);
    try expectEqual(25, board.cycles - before_jump);
    try expectEqual(0x0300_0000, board.load(u32, 0x0300_0000));
}
