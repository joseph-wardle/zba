const std = @import("std");
const Cpu = @import("Cpu.zig");
const Board = @This();

cycles: u64,
bios: *const [bios_size]u8,
executing_bios: bool,
bios_latch: u32,
rom: []const u8,
cartridge_mid_burst: bool,
bus_latch: u32,
on_board_ram: [256 * 1024]u8,
on_chip_ram: [32 * 1024]u8,

pub fn powerOn(bios: *const [bios_size]u8, rom: []const u8) Board {
    return .{
        .cycles = 0,
        .bios = bios,
        .executing_bios = false,
        .bios_latch = 0,
        .rom = rom,
        .cartridge_mid_burst = false,
        .bus_latch = 0,
        .on_board_ram = @splat(0),
        .on_chip_ram = @splat(0),
    };
}

pub fn fetch(board: *Board, comptime Word: type, address: u32, access: Cpu.Access) Word {
    board.executing_bios = Region.of(address) == .bios;
    return board.read(Word, address, access);
}

pub fn read(board: *Board, comptime Data: type, address: u32, access: Cpu.Access) Data {
    const aligned = alignedFor(Data, address);
    board.spendAccessCycles(Data, aligned, access);
    const data = board.load(Data, aligned);
    if (Region.of(aligned) == .bios) board.bios_latch = board.biosOutput(aligned);
    board.bus_latch = board.busAfterRead(Data, aligned, data);
    return data;
}

pub fn write(board: *Board, comptime Data: type, address: u32, access: Cpu.Access, value: Data) void {
    const aligned = alignedFor(Data, address);
    board.spendAccessCycles(Data, aligned, access);
    board.store(Data, aligned, value);
    board.bus_latch = onEveryLane(Data, value);
}

pub fn internal(board: *Board) void {
    board.tick();
    board.cartridge_mid_burst = false;
}

pub fn lock(_: *Board) void {}

pub fn unlock(_: *Board) void {}

pub fn interruptRequested(_: *const Board) bool {
    return false;
}

fn tick(board: *Board) void {
    board.cycles += 1;
}

fn alignedFor(comptime Data: type, address: u32) u32 {
    return address & ~@as(u32, @sizeOf(Data) - 1);
}

fn spendAccessCycles(board: *Board, comptime Data: type, aligned: u32, access: Cpu.Access) void {
    for (0..board.accessCycles(Data, aligned, access)) |_| board.tick();
    board.cartridge_mid_burst = Region.of(aligned) == .rom;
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
            0x00 => if (address < bios_size) .bios else .unused,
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

const bios_size = 16 * 1024;
const rom_range_size = 32 * 1024 * 1024;
const rom_burst_size = 128 * 1024;
const rom_nonsequential_cycles = 5;
const rom_sequential_cycles = [3]u32{ 3, 5, 9 };
const save_memory_cycles = 5;

fn accessCycles(board: *const Board, comptime Data: type, aligned: u32, access: Cpu.Access) u32 {
    return switch (Region.of(aligned)) {
        .on_board_ram => if (Data == u32) 6 else 3,
        .palette_ram, .video_ram => if (Data == u32) 2 else 1,
        .save_memory => save_memory_cycles,
        .bios, .on_chip_ram, .io, .object_attributes, .unused => 1,
        .rom => {
            const continues_burst = access == .sequential and board.cartridge_mid_burst and aligned % rom_burst_size != 0;
            const sequential = rom_sequential_cycles[(aligned - 0x0800_0000) / rom_range_size];
            const first = if (continues_burst) sequential else rom_nonsequential_cycles;
            return if (Data == u32) first + sequential else first;
        },
    };
}

fn load(board: *const Board, comptime Data: type, aligned: u32) Data {
    return switch (Region.of(aligned)) {
        .on_board_ram => std.mem.readInt(Data, board.on_board_ram[aligned % board.on_board_ram.len ..][0..@sizeOf(Data)], .little),
        .on_chip_ram => std.mem.readInt(Data, board.on_chip_ram[aligned % board.on_chip_ram.len ..][0..@sizeOf(Data)], .little),
        .bios => @truncate(board.biosOutput(aligned) >> laneShift(aligned)),
        .rom => {
            var bytes: [@sizeOf(Data)]u8 = undefined;
            for (&bytes, aligned % rom_range_size..) |*byte, offset| byte.* = board.romByte(offset);
            return std.mem.readInt(Data, &bytes, .little);
        },
        .io, .palette_ram, .video_ram, .object_attributes, .save_memory, .unused => @truncate(board.bus_latch >> laneShift(aligned)),
    };
}

fn biosOutput(board: *const Board, aligned: u32) u32 {
    if (!board.executing_bios) return board.bios_latch;
    return std.mem.readInt(u32, board.bios[alignedFor(u32, aligned)..][0..4], .little);
}

fn romByte(board: *const Board, offset: usize) u8 {
    if (offset < board.rom.len) return board.rom[offset];
    const address_lines: u16 = @truncate(offset / 2);
    return @truncate(address_lines >> @intCast(8 * (offset % 2)));
}

fn busAfterRead(board: *const Board, comptime Data: type, aligned: u32, data: Data) u32 {
    return switch (Region.of(aligned)) {
        .on_board_ram, .rom => if (Data == u32) data else onEveryLane(u16, board.load(u16, alignedFor(u16, aligned))),
        .on_chip_ram => {
            const read_lanes = @as(u32, std.math.maxInt(Data)) << laneShift(aligned);
            return board.bus_latch & ~read_lanes | @as(u32, data) << laneShift(aligned);
        },
        .bios => board.bios_latch,
        .io, .palette_ram, .video_ram, .object_attributes, .save_memory, .unused => board.bus_latch,
    };
}

fn laneShift(aligned: u32) u5 {
    return @intCast(8 * (aligned % 4));
}

fn onEveryLane(comptime Data: type, value: Data) u32 {
    return @as(u32, value) * (std.math.maxInt(u32) / std.math.maxInt(Data));
}

fn store(board: *Board, comptime Data: type, aligned: u32, value: Data) void {
    switch (Region.of(aligned)) {
        .on_board_ram => std.mem.writeInt(Data, board.on_board_ram[aligned % board.on_board_ram.len ..][0..@sizeOf(Data)], value, .little),
        .on_chip_ram => std.mem.writeInt(Data, board.on_chip_ram[aligned % board.on_chip_ram.len ..][0..@sizeOf(Data)], value, .little),
        .bios, .io, .palette_ram, .video_ram, .object_attributes, .rom, .save_memory, .unused => {},
    }
}

const expectEqual = std.testing.expectEqual;

const zeroed_bios: [bios_size]u8 = @splat(0);

test "power-on leaves both work RAMs zeroed and no cycles counted" {
    const board: Board = .powerOn(&zeroed_bios, &.{});

    try expectEqual(0, board.cycles);
    try expectEqual(0, board.load(u32, 0x0203_FFFC));
    try expectEqual(0, board.load(u32, 0x0300_7FFC));
}

test "an internal cycle takes one cycle" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.internal();

    try expectEqual(1, board.cycles);
}

test "an on-board RAM access takes three cycles per 16-bit bus access" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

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
    var board: Board = .powerOn(&zeroed_bios, &.{});

    _ = board.read(u8, 0x0300_0000, .nonsequential);
    _ = board.read(u16, 0x0300_0000, .sequential);
    _ = board.read(u32, 0x0300_0000, .sequential);
    board.write(u8, 0x0300_0000, .nonsequential, 0);
    board.write(u16, 0x0300_0000, .sequential, 0);
    board.write(u32, 0x0300_0000, .sequential, 0);

    try expectEqual(6, board.cycles);
}

test "work RAM holds data little-endian" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.write(u32, 0x0200_0010, .nonsequential, 0x4433_2211);
    board.write(u32, 0x0300_0010, .nonsequential, 0x8877_6655);

    try expectEqual(0x11, board.read(u8, 0x0200_0010, .nonsequential));
    try expectEqual(0x4433, board.read(u16, 0x0200_0012, .nonsequential));
    try expectEqual(0x66, board.read(u8, 0x0300_0011, .nonsequential));
    try expectEqual(0x6655, board.read(u16, 0x0300_0010, .nonsequential));
}

test "a narrow write leaves the neighbouring bytes alone" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u32, 0x0200_0000, .nonsequential, 0xFFFF_FFFF);
    board.write(u32, 0x0300_0000, .nonsequential, 0xFFFF_FFFF);

    board.write(u8, 0x0200_0001, .nonsequential, 0x00);
    board.write(u16, 0x0300_0002, .nonsequential, 0x0000);

    try expectEqual(0xFFFF_00FF, board.read(u32, 0x0200_0000, .nonsequential));
    try expectEqual(0x0000_FFFF, board.read(u32, 0x0300_0000, .nonsequential));
}

test "on-board RAM repeats every 256 KB through its whole region" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.write(u32, 0x0200_0000, .nonsequential, 0x1234_5678);
    board.write(u32, 0x02FF_FFFC, .nonsequential, 0x9ABC_DEF0);

    try expectEqual(0x1234_5678, board.read(u32, 0x0204_0000, .nonsequential));
    try expectEqual(0x9ABC_DEF0, board.read(u32, 0x0203_FFFC, .nonsequential));
}

test "on-chip RAM repeats every 32 KB through its whole region" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.write(u32, 0x0300_0000, .nonsequential, 0x1234_5678);
    board.write(u32, 0x03FF_FFFC, .nonsequential, 0x9ABC_DEF0);

    try expectEqual(0x1234_5678, board.read(u32, 0x0300_8000, .nonsequential));
    try expectEqual(0x9ABC_DEF0, board.read(u32, 0x0300_7FFC, .nonsequential));
}

test "the two work RAMs are separate memories" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.write(u32, 0x0200_0000, .nonsequential, 0x1234_5678);

    try expectEqual(0, board.read(u32, 0x0300_0000, .nonsequential));
}

test "a 32-bit access ignores the low two address bits" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.write(u32, 0x0200_0007, .nonsequential, 0x1234_5678);
    board.write(u32, 0x0300_0007, .nonsequential, 0x9ABC_DEF0);

    try expectEqual(0x1234_5678, board.read(u32, 0x0200_0004, .nonsequential));
    try expectEqual(0x1234_5678, board.read(u32, 0x0200_0005, .nonsequential));
    try expectEqual(0x9ABC_DEF0, board.read(u32, 0x0300_0006, .nonsequential));
}

test "a 16-bit access ignores the low address bit" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.write(u16, 0x0200_0003, .nonsequential, 0x1234);
    board.write(u16, 0x0300_0003, .nonsequential, 0x5678);

    try expectEqual(0x1234_0000, board.read(u32, 0x0200_0000, .nonsequential));
    try expectEqual(0x5678, board.read(u16, 0x0300_0003, .nonsequential));
}

test "the CPU runs a program in on-board RAM that stores to on-chip RAM" {
    const mov_r0_0x03000000: u32 = 0xE3A0_0403;
    const str_r0_at_r0: u32 = 0xE580_0000;
    var board: Board = .powerOn(&zeroed_bios, &.{});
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

test "the ROM image appears in all three of its address ranges" {
    var board: Board = .powerOn(&zeroed_bios, &.{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 });

    try expectEqual(0x4433_2211, board.read(u32, 0x0800_0000, .nonsequential));
    try expectEqual(0x8877, board.read(u16, 0x0A00_0006, .nonsequential));
    try expectEqual(0x66, board.read(u8, 0x0C00_0005, .nonsequential));
}

test "ROM beyond the image reads as its halfword address, and the image is not repeated" {
    var board: Board = .powerOn(&zeroed_bios, &.{ 0x11, 0x22, 0x33, 0x44 });

    try expectEqual(0x0002, board.read(u16, 0x0800_0004, .nonsequential));
    try expectEqual(0x0003_0002, board.read(u32, 0x0800_0004, .nonsequential));
    try expectEqual(0x5678, board.read(u16, 0x0802_ACF0, .nonsequential));
    try expectEqual(0x78, board.read(u8, 0x0802_ACF0, .nonsequential));
    try expectEqual(0x56, board.read(u8, 0x0802_ACF1, .nonsequential));
    try expectEqual(0xFFFF, board.read(u16, 0x09FF_FFFE, .nonsequential));
    try expectEqual(0x0000_FFFF, board.read(u32, 0x0801_FFFC, .nonsequential) >> 16);
    try expectEqual(0x0001_0000, board.read(u32, 0x0A02_0000, .nonsequential));
}

test "an access that straddles the end of the ROM image takes each byte from its own side" {
    var board: Board = .powerOn(&zeroed_bios, &.{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66 });

    try expectEqual(0x0003_6655, board.read(u32, 0x0800_0004, .nonsequential));
}

test "a write to ROM changes nothing" {
    var board: Board = .powerOn(&zeroed_bios, &.{ 0x11, 0x22, 0x33, 0x44 });

    board.write(u32, 0x0800_0000, .nonsequential, 0xFFFF_FFFF);
    board.write(u16, 0x0800_0004, .nonsequential, 0xFFFF);

    try expectEqual(0x4433_2211, board.read(u32, 0x0800_0000, .nonsequential));
    try expectEqual(0x0002, board.read(u16, 0x0800_0004, .nonsequential));
}

test "a nonsequential ROM access takes five cycles in every range" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    _ = board.read(u16, 0x0800_0000, .nonsequential);
    try expectEqual(5, board.cycles);
    _ = board.read(u8, 0x0A00_0000, .nonsequential);
    try expectEqual(10, board.cycles);
    board.write(u16, 0x0C00_0000, .nonsequential, 0);
    try expectEqual(15, board.cycles);
}

test "a sequential ROM access takes three, five or nine cycles by range" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    _ = board.read(u16, 0x0800_0000, .nonsequential);
    const after_first = board.cycles;

    _ = board.read(u16, 0x0800_0002, .sequential);
    try expectEqual(3, board.cycles - after_first);
    _ = board.read(u8, 0x0BFF_FFFF, .sequential);
    try expectEqual(8, board.cycles - after_first);
    board.write(u16, 0x0DFF_FFFE, .sequential, 0);
    try expectEqual(17, board.cycles - after_first);
}

test "a 32-bit ROM access is two bus accesses, the second always sequential" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    _ = board.read(u32, 0x0800_0000, .nonsequential);
    try expectEqual(8, board.cycles);
    _ = board.read(u32, 0x0800_0004, .sequential);
    try expectEqual(14, board.cycles);
    _ = board.read(u32, 0x0A00_0000, .nonsequential);
    try expectEqual(24, board.cycles);
    _ = board.read(u32, 0x0C00_0004, .sequential);
    try expectEqual(42, board.cycles);
}

test "the first ROM access after power-on is timed as nonsequential whatever the CPU claims" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    _ = board.read(u16, 0x0800_0002, .sequential);

    try expectEqual(5, board.cycles);
}

test "an internal cycle ends a cartridge burst" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    _ = board.read(u16, 0x0800_0000, .nonsequential);
    board.internal();
    const before = board.cycles;

    _ = board.read(u16, 0x0800_0002, .sequential);

    try expectEqual(5, board.cycles - before);
}

test "an access outside ROM ends a cartridge burst" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    _ = board.read(u16, 0x0800_0000, .nonsequential);
    _ = board.read(u16, 0x0300_0000, .nonsequential);
    const before = board.cycles;

    _ = board.read(u16, 0x0800_0002, .sequential);

    try expectEqual(5, board.cycles - before);
}

test "a ROM access at the start of a 128 KB block is timed as nonsequential" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    _ = board.read(u16, 0x0801_FFFC, .nonsequential);
    const before = board.cycles;

    _ = board.read(u16, 0x0801_FFFE, .sequential);
    try expectEqual(3, board.cycles - before);
    _ = board.read(u16, 0x0802_0001, .sequential);
    try expectEqual(8, board.cycles - before);
    _ = board.read(u32, 0x0802_0004, .sequential);
    try expectEqual(14, board.cycles - before);
}

test "the CPU runs a program in ROM, and its fetch after an internal cycle is timed as nonsequential" {
    const mov_r0_3: u32 = 0xE3A0_0003;
    const mul_r1_r0_r0: u32 = 0xE001_0090;
    var rom: [12]u8 = undefined;
    std.mem.writeInt(u32, rom[0..4], mov_r0_3, .little);
    std.mem.writeInt(u32, rom[4..8], mul_r1_r0_r0, .little);
    std.mem.writeInt(u32, rom[8..12], mov_r0_3, .little);
    var board: Board = .powerOn(&zeroed_bios, &rom);
    var cpu: Cpu = .powerOn(&board);

    const before_jump = board.cycles;
    cpu.jump(&board, 0x0800_0000);
    try expectEqual(8 + 6, board.cycles - before_jump);

    cpu.step(&board);
    try expectEqual(14 + 6, board.cycles - before_jump);

    cpu.step(&board);
    try expectEqual(20 + 6 + 1, board.cycles - before_jump);
    try expectEqual(9, cpu.registers.read(1));

    cpu.step(&board);
    try expectEqual(27 + 8, board.cycles - before_jump);
}

test "a read from an unused area returns the byte lanes of the last value on the bus" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    try expectEqual(0, board.read(u32, 0x1000_0000, .nonsequential));
    board.store(u32, 0x0200_0000, 0x4433_2211);
    _ = board.read(u32, 0x0200_0000, .nonsequential);

    try expectEqual(0x4433_2211, board.read(u32, 0x1000_0000, .nonsequential));
    try expectEqual(0x4433_2211, board.read(u32, 0x0100_0003, .nonsequential));
    try expectEqual(0x2211, board.read(u16, 0xFFFF_FFFC, .nonsequential));
    try expectEqual(0x4433, board.read(u16, 0x1000_0002, .nonsequential));
    try expectEqual(0x22, board.read(u8, 0x1000_0001, .nonsequential));
    try expectEqual(0x44, board.read(u8, 0x1000_0003, .nonsequential));
    try expectEqual(0x4433_2211, board.read(u32, 0x1000_0000, .nonsequential));
}

test "the unbuilt regions read as the last value on the bus and drop writes" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    for ([_]u32{ 0x0500_0000, 0x0600_0000, 0x0700_0000, 0x0E00_0000, 0x0F00_0000 }) |address| {
        board.write(u32, address, .nonsequential, 0x1234_5678);
        board.write(u32, 0x0300_0000, .nonsequential, 0x4433_2211);

        try expectEqual(0x4433_2211, board.read(u32, address, .nonsequential));
    }
}

test "an internal cycle leaves the last value on the bus" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u32, 0x0300_0000, .nonsequential, 0x4433_2211);

    board.internal();

    try expectEqual(0x4433_2211, board.read(u32, 0x1000_0000, .nonsequential));
}

test "a write puts its value on every byte lane of the bus" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.write(u8, 0x0300_0001, .nonsequential, 0x11);
    try expectEqual(0x1111_1111, board.read(u32, 0x1000_0000, .nonsequential));
    board.write(u16, 0x0200_0002, .nonsequential, 0x3322);
    try expectEqual(0x3322_3322, board.read(u32, 0x1000_0000, .nonsequential));
    board.write(u32, 0x1000_0000, .nonsequential, 0x8877_6655);
    try expectEqual(0x8877_6655, board.read(u32, 0x1000_0000, .nonsequential));
}

test "a 16-bit read from on-board RAM or ROM leaves the halfword on both halves of the bus" {
    var board: Board = .powerOn(&zeroed_bios, &.{ 0x11, 0x22, 0x33, 0x44 });
    board.store(u32, 0x0200_0000, 0x8877_6655);

    _ = board.read(u16, 0x0200_0002, .nonsequential);
    try expectEqual(0x8877_8877, board.read(u32, 0x1000_0000, .nonsequential));
    _ = board.read(u16, 0x0800_0000, .nonsequential);
    try expectEqual(0x2211_2211, board.read(u32, 0x1000_0000, .nonsequential));
}

test "an 8-bit read from on-board RAM or ROM leaves its whole halfword on both halves of the bus" {
    var board: Board = .powerOn(&zeroed_bios, &.{ 0x11, 0x22, 0x33, 0x44 });
    board.store(u32, 0x0200_0000, 0x8877_6655);

    _ = board.read(u8, 0x0200_0003, .nonsequential);
    try expectEqual(0x8877_8877, board.read(u32, 0x1000_0000, .nonsequential));
    _ = board.read(u8, 0x0800_0000, .nonsequential);
    try expectEqual(0x2211_2211, board.read(u32, 0x1000_0000, .nonsequential));
}

test "a 32-bit read from on-board RAM or ROM leaves the whole word on the bus" {
    var board: Board = .powerOn(&zeroed_bios, &.{ 0x11, 0x22, 0x33, 0x44 });
    board.store(u32, 0x0200_0000, 0x8877_6655);

    _ = board.read(u32, 0x0200_0000, .nonsequential);
    try expectEqual(0x8877_6655, board.read(u32, 0x1000_0000, .nonsequential));
    _ = board.read(u32, 0x0800_0000, .nonsequential);
    try expectEqual(0x4433_2211, board.read(u32, 0x1000_0000, .nonsequential));
}

test "a read from on-chip RAM replaces only the byte lanes it reads" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.store(u32, 0x0300_0000, 0x4433_2211);
    board.store(u32, 0x0300_0004, 0x8877_6655);

    board.write(u32, 0x1000_0000, .nonsequential, 0xAAAA_AAAA);
    _ = board.read(u16, 0x0300_0002, .nonsequential);
    try expectEqual(0x4433_AAAA, board.read(u32, 0x1000_0000, .nonsequential));
    _ = board.read(u16, 0x0300_0004, .sequential);
    try expectEqual(0x4433_6655, board.read(u32, 0x1000_0000, .nonsequential));
    _ = board.read(u16, 0x0300_0006, .sequential);
    try expectEqual(0x8877_6655, board.read(u32, 0x1000_0000, .nonsequential));
    _ = board.read(u8, 0x0300_0001, .nonsequential);
    try expectEqual(0x8877_2255, board.read(u32, 0x1000_0000, .nonsequential));
    _ = board.read(u32, 0x0300_0000, .nonsequential);
    try expectEqual(0x4433_2211, board.read(u32, 0x1000_0000, .nonsequential));
}

test "palette RAM and video RAM take one cycle per 16-bit bus access" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    _ = board.read(u8, 0x0500_0000, .nonsequential);
    board.write(u16, 0x0600_0000, .nonsequential, 0);
    try expectEqual(2, board.cycles);
    _ = board.read(u32, 0x0500_0000, .nonsequential);
    board.write(u32, 0x0600_0000, .nonsequential, 0);
    try expectEqual(6, board.cycles);
}

test "object attribute memory and unused areas take one cycle at any width" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    _ = board.read(u8, 0x0700_0000, .nonsequential);
    board.write(u16, 0x0700_0000, .nonsequential, 0);
    _ = board.read(u32, 0x0700_0000, .nonsequential);
    _ = board.read(u8, 0x0100_0000, .nonsequential);
    board.write(u16, 0x1000_0000, .nonsequential, 0);
    _ = board.read(u32, 0xFFFF_FFFC, .nonsequential);

    try expectEqual(6, board.cycles);
}

test "a save memory access takes five cycles" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    _ = board.read(u8, 0x0E00_0000, .nonsequential);
    board.write(u8, 0x0F00_0000, .nonsequential, 0);

    try expectEqual(10, board.cycles);
}

test "the CPU loads its own prefetched opcode from an unused address" {
    const mov_r1_0x10000000: u32 = 0xE3A0_1201;
    const ldr_r0_at_r1: u32 = 0xE591_0000;
    var rom: [16]u8 = undefined;
    std.mem.writeInt(u32, rom[0..4], mov_r1_0x10000000, .little);
    std.mem.writeInt(u32, rom[4..8], ldr_r0_at_r1, .little);
    std.mem.writeInt(u32, rom[8..12], 0x1111_1111, .little);
    std.mem.writeInt(u32, rom[12..16], 0x2222_2222, .little);
    var board: Board = .powerOn(&zeroed_bios, &rom);
    var cpu: Cpu = .powerOn(&board);
    cpu.jump(&board, 0x0800_0000);

    cpu.step(&board);
    cpu.step(&board);

    try expectEqual(0x2222_2222, cpu.registers.read(0));
}

fn biosHolding(words: []const u32) [bios_size]u8 {
    var bios: [bios_size]u8 = @splat(0);
    for (words, 0..) |word, index| std.mem.writeInt(u32, bios[4 * index ..][0..4], word, .little);
    return bios;
}

test "an opcode fetch from the BIOS returns the image" {
    const bios = biosHolding(&.{ 0x4433_2211, 0x8877_6655 });
    var board: Board = .powerOn(&bios, &.{});

    try expectEqual(0x8877_6655, board.fetch(u32, 0x0000_0004, .nonsequential));
    try expectEqual(0x4433, board.fetch(u16, 0x0000_0002, .nonsequential));
}

test "a data read from the BIOS returns the image while the last opcode fetch was from the BIOS" {
    const bios = biosHolding(&.{ 0x4433_2211, 0x8877_6655 });
    var board: Board = .powerOn(&bios, &.{});
    _ = board.fetch(u32, 0x0000_3FFC, .nonsequential);

    try expectEqual(0x8877_6655, board.read(u32, 0x0000_0004, .nonsequential));
    try expectEqual(0x2211, board.read(u16, 0x0000_0000, .nonsequential));
    try expectEqual(0x77, board.read(u8, 0x0000_0006, .nonsequential));
}

test "a data read from the BIOS after an opcode fetch from elsewhere returns the last word the BIOS gave" {
    const bios = biosHolding(&.{ 0x4433_2211, 0x8877_6655 });
    var board: Board = .powerOn(&bios, &.{});
    try expectEqual(0, board.read(u32, 0x0000_0000, .nonsequential));
    _ = board.fetch(u32, 0x0000_0004, .nonsequential);
    _ = board.fetch(u32, 0x0200_0000, .nonsequential);

    try expectEqual(0x8877_6655, board.read(u32, 0x0000_0000, .nonsequential));
    try expectEqual(0x8877, board.read(u16, 0x0000_0002, .nonsequential));
    try expectEqual(0x66, board.read(u8, 0x0000_0001, .nonsequential));
    try expectEqual(0x8877_6655, board.read(u32, 0x0000_0000, .nonsequential));
}

test "an opcode fetch from beyond the BIOS image closes the BIOS to data reads" {
    const bios = biosHolding(&.{0x4433_2211});
    var board: Board = .powerOn(&bios, &.{});
    _ = board.fetch(u32, 0x0000_0000, .nonsequential);
    _ = board.fetch(u32, 0x0000_4000, .nonsequential);
    board.write(u32, 0x1000_0000, .nonsequential, 0);

    try expectEqual(0x4433_2211, board.read(u32, 0x0000_0000, .nonsequential));
    _ = board.fetch(u32, 0x0000_0008, .nonsequential);
    try expectEqual(0x4433_2211, board.read(u32, 0x0000_0000, .nonsequential));
    _ = board.fetch(u32, 0x0000_4000, .nonsequential);
    try expectEqual(0x4433_2211, board.read(u32, 0x0000_0008, .nonsequential));
}

test "a data read the BIOS allows replaces the last word it gave" {
    const bios = biosHolding(&.{ 0x4433_2211, 0x8877_6655 });
    var board: Board = .powerOn(&bios, &.{});
    _ = board.fetch(u32, 0x0000_0000, .nonsequential);
    _ = board.read(u8, 0x0000_0005, .nonsequential);
    _ = board.fetch(u32, 0x0200_0000, .nonsequential);

    try expectEqual(0x8877_6655, board.read(u32, 0x0000_0000, .nonsequential));
}

test "a read from the BIOS leaves its whole word on the bus, allowed or not" {
    const bios = biosHolding(&.{ 0x4433_2211, 0x8877_6655 });
    var board: Board = .powerOn(&bios, &.{});

    _ = board.fetch(u16, 0x0000_0002, .nonsequential);
    try expectEqual(0x4433_2211, board.read(u32, 0x1000_0000, .nonsequential));
    _ = board.fetch(u16, 0x0200_0000, .nonsequential);
    _ = board.read(u8, 0x0000_0004, .nonsequential);
    try expectEqual(0x4433_2211, board.read(u32, 0x1000_0000, .nonsequential));
}

test "a write to the BIOS changes nothing" {
    const bios = biosHolding(&.{0x4433_2211});
    var board: Board = .powerOn(&bios, &.{});
    _ = board.fetch(u32, 0x0000_0000, .nonsequential);

    board.write(u32, 0x0000_0000, .nonsequential, 0xFFFF_FFFF);
    try expectEqual(0x4433_2211, board.read(u32, 0x0000_0000, .nonsequential));
    _ = board.fetch(u32, 0x0200_0000, .nonsequential);
    board.write(u32, 0x0000_0000, .nonsequential, 0xFFFF_FFFF);
    try expectEqual(0x4433_2211, board.read(u32, 0x0000_0000, .nonsequential));
}

test "the BIOS is not repeated: the rest of its region reads as the last value on the bus" {
    const bios = biosHolding(&.{0x4433_2211});
    var board: Board = .powerOn(&bios, &.{});
    _ = board.fetch(u32, 0x0000_0000, .nonsequential);
    board.write(u32, 0x0300_0000, .nonsequential, 0x8877_6655);

    try expectEqual(0x8877_6655, board.read(u32, 0x0000_4000, .nonsequential));
    try expectEqual(0x8877_6655, board.read(u32, 0x00FF_FFFC, .nonsequential));
}

test "a BIOS access takes one cycle at any width" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    _ = board.fetch(u16, 0x0000_0000, .nonsequential);
    _ = board.fetch(u32, 0x0000_0000, .sequential);
    _ = board.read(u8, 0x0000_0000, .nonsequential);
    board.write(u32, 0x0000_0000, .nonsequential, 0);

    try expectEqual(4, board.cycles);
}

test "the CPU starts in the BIOS, and a program it hands over to reads back the last BIOS fetch" {
    const mov_r1_0x08000000: u32 = 0xE3A0_1302;
    const bx_r1: u32 = 0xE12F_FF11;
    const mov_r1_0: u32 = 0xE3A0_1000;
    const ldr_r0_at_r1: u32 = 0xE591_0000;
    const bios = biosHolding(&.{ mov_r1_0x08000000, bx_r1, 0x1111_1111, 0x2222_2222 });
    var rom: [8]u8 = undefined;
    std.mem.writeInt(u32, rom[0..4], mov_r1_0, .little);
    std.mem.writeInt(u32, rom[4..8], ldr_r0_at_r1, .little);
    var board: Board = .powerOn(&bios, &rom);
    var cpu: Cpu = .powerOn(&board);

    for (0..4) |_| cpu.step(&board);

    try expectEqual(0x2222_2222, cpu.registers.read(0));
}
