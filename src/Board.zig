const std = @import("std");
const Cpu = @import("Cpu.zig");
const CartridgeBus = @import("CartridgeBus.zig");
const Timers = @import("Timers.zig");
const Interrupts = @import("Interrupts.zig");
const Dma = @import("Dma.zig");
const Ppu = @import("Ppu.zig");
const Keypad = @import("Keypad.zig");
const Board = @This();

cycles: u64,
bios: *const [bios_size]u8,
executing_bios: bool,
bios_latch: u32,
rom: []const u8,
cartridge_bus: CartridgeBus,
bus_latch: u32,
on_chip_ram_latch: u32,
locked: bool,
timers: Timers,
interrupts: Interrupts,
dma: Dma,
ppu: Ppu,
keypad: Keypad,
post_boot_flag: bool,
halted: bool,
on_board_ram: [256 * 1024]u8,
on_chip_ram: [32 * 1024]u8,

pub const bios_size = 16 * 1024;

pub fn powerOn(bios: *const [bios_size]u8, rom: []const u8) Board {
    return .{
        .cycles = 0,
        .bios = bios,
        .executing_bios = false,
        .bios_latch = 0,
        .rom = rom,
        .cartridge_bus = .powerOn(),
        .bus_latch = 0,
        .on_chip_ram_latch = 0,
        .locked = false,
        .timers = .powerOn(),
        .interrupts = .powerOn(),
        .dma = .powerOn(),
        .ppu = .powerOn(),
        .keypad = .powerOn(),
        .post_boot_flag = false,
        .halted = false,
        .on_board_ram = @splat(0),
        .on_chip_ram = @splat(0),
    };
}

pub fn fetch(board: *Board, comptime Word: type, address: u32, access: Cpu.Access) Word {
    board.executing_bios = Region.of(address) == .bios;
    return board.readAs(.opcode, Word, address, access);
}

pub fn read(board: *Board, comptime Data: type, address: u32, access: Cpu.Access) Data {
    return board.readAs(.data, Data, address, access);
}

fn readAs(board: *Board, kind: CartridgeBus.Kind, comptime Data: type, address: u32, access: Cpu.Access) Data {
    board.timeAccess(kind, Data, address, access);
    return board.completeRead(Data, alignedFor(Data, address));
}

pub fn write(board: *Board, comptime Data: type, address: u32, access: Cpu.Access, value: Data) void {
    board.timeAccess(.data, Data, address, access);
    board.completeWrite(Data, alignedFor(Data, address), value);
}

pub fn lock(board: *Board) void {
    board.locked = true;
}

pub fn unlock(board: *Board) void {
    board.locked = false;
}

pub fn internal(board: *Board) void {
    board.freeCycle();
}

pub fn interruptRequested(board: *const Board) bool {
    return board.interrupts.requested();
}

pub fn idle(board: *Board) void {
    std.debug.assert(board.halted);
    board.freeCycle();
    if (board.interrupts.wakes()) {
        board.freeCycle();
        board.halted = false;
    }
}

fn freeCycle(board: *Board) void {
    if (board.dma.holdsBus()) board.transferCycle() else board.tick();
}

fn transferCycle(board: *Board) void {
    if (board.dma.beginCycle()) |access| {
        board.dma.accessTakes(switch (access.width) {
            .halfword => board.beginAccess(.data, u16, access.address, access.access),
            .word => board.beginAccess(.data, u32, access.address, access.access),
        });
    }
    board.tick();
    switch (board.dma.endCycle()) {
        .nothing => {},
        .read => |unit| board.dma.keep(switch (unit.width) {
            .halfword => board.completeRead(u16, unit.address),
            .word => board.completeRead(u32, unit.address),
        }),
        .wrote => |unit| switch (unit.width) {
            .halfword => board.completeWrite(u16, unit.address, @truncate(unit.data)),
            .word => board.completeWrite(u32, unit.address, unit.data),
        },
    }
}

fn tick(board: *Board) void {
    const timer_interrupts = board.timers.tick(board.cycles);
    const video = board.ppu.tick();
    board.interrupts.tick(.{
        .vertical_blank = video.interrupts.vertical_blank,
        .horizontal_blank = video.interrupts.horizontal_blank,
        .vertical_count_match = video.interrupts.vertical_count_match,
        .timers = timer_interrupts,
        .dma = board.dma.tick(video.dma_signal),
    });
    board.cartridge_bus.tick();
    board.cycles += 1;
}

fn alignedFor(comptime Data: type, address: u32) u32 {
    return address & ~@as(u32, @sizeOf(Data) - 1);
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
            0x04 => if (address < 0x0400_0400) .io else .unused,
            0x05 => .palette_ram,
            0x06 => .video_ram,
            0x07 => .object_attributes,
            0x08...0x0D => .rom,
            0x0E, 0x0F => .save_memory,
            else => .unused,
        };
    }
};

const rom_range_size = 32 * 1024 * 1024;

fn timeAccess(board: *Board, kind: CartridgeBus.Kind, comptime Data: type, address: u32, access: Cpu.Access) void {
    while (board.dma.holdsBus() and !board.locked) board.freeCycle();
    const cycles = board.beginAccess(kind, Data, address, access);
    for (0..cycles) |_| board.tick();
}

// GBATEK, "GBA Memory Map".
fn beginAccess(board: *Board, kind: CartridgeBus.Kind, comptime Data: type, address: u32, access: Cpu.Access) u8 {
    const cycles: u8 = switch (Region.of(address)) {
        .on_board_ram => if (Data == u32) 6 else 3,
        .palette_ram, .video_ram => if (Data == u32) 2 else 1,
        .rom, .save_memory => return board.cartridge_bus.begin(kind, Data, address, access),
        .bios, .on_chip_ram, .io, .object_attributes, .unused => 1,
    };
    board.cartridge_bus.keepDataBurst(cycles);
    return cycles;
}

fn completeRead(board: *Board, comptime Data: type, aligned: u32) Data {
    const data = if (Region.of(aligned) == .rom) board.romData(Data, board.cartridge_bus.answeredFrom(Data)) else board.load(Data, aligned);
    if (Region.of(aligned) == .bios) board.bios_latch = board.biosOutput(aligned);
    if (Region.of(aligned) == .on_chip_ram) board.on_chip_ram_latch = withLanesRead(board.on_chip_ram_latch, Data, aligned, data);
    board.bus_latch = board.busAfterRead(Data, aligned, data);
    return data;
}

fn completeWrite(board: *Board, comptime Data: type, aligned: u32, value: Data) void {
    board.store(Data, aligned, value);
    board.bus_latch = onEveryLane(Data, value);
    if (Region.of(aligned) == .on_chip_ram) board.on_chip_ram_latch = board.bus_latch;
}

pub fn load(board: *const Board, comptime Data: type, aligned: u32) Data {
    std.debug.assert(aligned == alignedFor(Data, aligned));
    return switch (Region.of(aligned)) {
        .on_board_ram => std.mem.readInt(Data, board.on_board_ram[aligned % board.on_board_ram.len ..][0..@sizeOf(Data)], .little),
        .on_chip_ram => std.mem.readInt(Data, board.on_chip_ram[aligned % board.on_chip_ram.len ..][0..@sizeOf(Data)], .little),
        .io => switch (Data) {
            u8 => @truncate(board.readRegister(alignedFor(u16, aligned)) >> @intCast(8 * (aligned & 1))),
            u16 => board.readRegister(aligned),
            u32 => @as(u32, board.readRegister(aligned + 2)) << 16 | board.readRegister(aligned),
            else => comptime unreachable,
        },
        .bios => @truncate(board.biosOutput(aligned) >> laneShift(aligned)),
        .rom => board.romData(Data, aligned),
        .palette_ram => board.ppu.readPalette(Data, aligned),
        .video_ram => board.ppu.readVideoRam(Data, aligned),
        .object_attributes => board.ppu.readObjectAttributes(Data, aligned),
        .save_memory, .unused => @truncate(board.bus_latch >> laneShift(aligned)),
    };
}

// GBATEK, "GBA Unpredictable Things", reading from BIOS memory.
fn biosOutput(board: *const Board, aligned: u32) u32 {
    if (!board.executing_bios) return board.bios_latch;
    return std.mem.readInt(u32, board.bios[alignedFor(u32, aligned)..][0..4], .little);
}

// GBATEK, "GBA Unpredictable Things", reading from GamePak ROM when no cartridge is inserted.
fn romData(board: *const Board, comptime Data: type, address: u32) Data {
    var bytes: [@sizeOf(Data)]u8 = undefined;
    for (&bytes, address % rom_range_size..) |*byte, offset| byte.* = board.romByte(offset);
    return std.mem.readInt(Data, &bytes, .little);
}

fn romByte(board: *const Board, offset: usize) u8 {
    if (offset < board.rom.len) return board.rom[offset];
    const address_lines: u16 = @truncate(offset / 2);
    return @truncate(address_lines >> @intCast(8 * (offset & 1)));
}

// GBATEK, "GBA Unpredictable Things", reading from unused memory; alyosha-tas gba-tests, Bus/DMA_IWRAM_Bus, for on-chip RAM, and Bus/DMA_OAM_Bus, for object attribute memory.
fn busAfterRead(board: *const Board, comptime Data: type, aligned: u32, data: Data) u32 {
    return switch (Region.of(aligned)) {
        .on_board_ram, .palette_ram, .video_ram => if (Data == u32) data else onEveryLane(u16, board.load(u16, alignedFor(u16, aligned))),
        .rom => if (Data == u32) data else onEveryLane(u16, board.romData(u16, alignedFor(u16, board.cartridge_bus.answeredFrom(Data)))),
        .on_chip_ram => board.on_chip_ram_latch,
        .io => withLanesRead(board.bus_latch, Data, aligned, data),
        .object_attributes => board.load(u32, alignedFor(u32, aligned)),
        .bios => board.biosOutput(aligned),
        .save_memory, .unused => board.bus_latch,
    };
}

fn withLanesRead(latch: u32, comptime Data: type, aligned: u32, data: Data) u32 {
    const read_lanes = @as(u32, std.math.maxInt(Data)) << laneShift(aligned);
    return (latch & ~read_lanes) | (@as(u32, data) << laneShift(aligned));
}

fn laneShift(aligned: u32) u5 {
    return @intCast(8 * (aligned & 3));
}

fn onEveryLane(comptime Data: type, value: Data) u32 {
    return @as(u32, value) * (std.math.maxInt(u32) / std.math.maxInt(Data));
}

fn store(board: *Board, comptime Data: type, aligned: u32, value: Data) void {
    switch (Region.of(aligned)) {
        .on_board_ram => std.mem.writeInt(Data, board.on_board_ram[aligned % board.on_board_ram.len ..][0..@sizeOf(Data)], value, .little),
        .on_chip_ram => std.mem.writeInt(Data, board.on_chip_ram[aligned % board.on_chip_ram.len ..][0..@sizeOf(Data)], value, .little),
        .io => switch (Data) {
            u8 => {
                const shift: u4 = @intCast(8 * (aligned & 1));
                board.writeRegister(alignedFor(u16, aligned), @as(u16, value) << shift, @as(u16, 0xFF) << shift);
            },
            u16 => board.writeRegister(aligned, value, 0xFFFF),
            u32 => {
                board.writeRegister(aligned, @truncate(value), 0xFFFF);
                board.writeRegister(aligned + 2, @truncate(value >> 16), 0xFFFF);
            },
            else => comptime unreachable,
        },
        .palette_ram => board.ppu.writePalette(Data, aligned, value),
        .video_ram => board.ppu.writeVideoRam(Data, aligned, value),
        .object_attributes => board.ppu.writeObjectAttributes(Data, aligned, value),
        .bios, .rom, .save_memory, .unused => {},
    }
}

// GBATEK, "GBA I/O Map"; "GBA Unpredictable Things" for the unused half beside a readable register.
const Register = enum(u10) {
    display_control = 0x00,
    display_status = 0x04,
    vertical_count = 0x06,
    dma_0_source_low = 0xB0,
    dma_0_source_high = 0xB2,
    dma_0_destination_low = 0xB4,
    dma_0_destination_high = 0xB6,
    dma_0_count = 0xB8,
    dma_0_control = 0xBA,
    dma_1_source_low = 0xBC,
    dma_1_source_high = 0xBE,
    dma_1_destination_low = 0xC0,
    dma_1_destination_high = 0xC2,
    dma_1_count = 0xC4,
    dma_1_control = 0xC6,
    dma_2_source_low = 0xC8,
    dma_2_source_high = 0xCA,
    dma_2_destination_low = 0xCC,
    dma_2_destination_high = 0xCE,
    dma_2_count = 0xD0,
    dma_2_control = 0xD2,
    dma_3_source_low = 0xD4,
    dma_3_source_high = 0xD6,
    dma_3_destination_low = 0xD8,
    dma_3_destination_high = 0xDA,
    dma_3_count = 0xDC,
    dma_3_control = 0xDE,
    timer_0_counter = 0x100,
    timer_0_control = 0x102,
    timer_1_counter = 0x104,
    timer_1_control = 0x106,
    timer_2_counter = 0x108,
    timer_2_control = 0x10A,
    timer_3_counter = 0x10C,
    timer_3_control = 0x10E,
    key_input = 0x130,
    interrupt_enable = 0x200,
    interrupt_flags = 0x202,
    wait_control = 0x204,
    beside_wait_control = 0x206,
    interrupt_master_enable = 0x208,
    beside_interrupt_master_enable = 0x20A,
    post_boot_flag_and_halt = 0x300,
    beside_post_boot_flag_and_halt = 0x302,
    _,

    fn at(aligned: u32) Register {
        return @fromBackingInt(@as(u10, @truncate(aligned)));
    }
};

fn readRegister(board: *const Board, aligned: u32) u16 {
    return switch (Register.at(aligned)) {
        .display_control => board.ppu.displayControl(),
        .display_status => board.ppu.displayStatus(),
        .vertical_count => board.ppu.verticalCount(),
        .dma_0_control => board.dma.control(0),
        .dma_1_control => board.dma.control(1),
        .dma_2_control => board.dma.control(2),
        .dma_3_control => board.dma.control(3),
        .timer_0_counter => board.timers.counter(0),
        .timer_0_control => board.timers.control(0),
        .timer_1_counter => board.timers.counter(1),
        .timer_1_control => board.timers.control(1),
        .timer_2_counter => board.timers.counter(2),
        .timer_2_control => board.timers.control(2),
        .timer_3_counter => board.timers.counter(3),
        .timer_3_control => board.timers.control(3),
        .key_input => board.keypad.input(),
        .interrupt_enable => board.interrupts.enabled(),
        .interrupt_flags => board.interrupts.flags(),
        .wait_control => board.cartridge_bus.waitControl(),
        .interrupt_master_enable => board.interrupts.masterEnabled(),
        .post_boot_flag_and_halt => @intFromBool(board.post_boot_flag),
        .beside_wait_control, .beside_interrupt_master_enable, .beside_post_boot_flag_and_halt => 0,
        .dma_0_count, .dma_1_count, .dma_2_count, .dma_3_count => 0,
        else => @truncate(board.bus_latch >> laneShift(aligned)),
    };
}

fn writeRegister(board: *Board, aligned: u32, value: u16, mask: u16) void {
    switch (Register.at(aligned)) {
        .display_control => board.writeDisplayControl(value, mask),
        .display_status => board.ppu.writeDisplayStatus(value, mask),
        .dma_0_source_low => board.dma.writeSource(0, .low, value, mask),
        .dma_0_source_high => board.dma.writeSource(0, .high, value, mask),
        .dma_0_destination_low => board.dma.writeDestination(0, .low, value, mask),
        .dma_0_destination_high => board.dma.writeDestination(0, .high, value, mask),
        .dma_0_count => board.dma.writeCount(0, value, mask),
        .dma_0_control => board.dma.writeControl(0, value, mask),
        .dma_1_source_low => board.dma.writeSource(1, .low, value, mask),
        .dma_1_source_high => board.dma.writeSource(1, .high, value, mask),
        .dma_1_destination_low => board.dma.writeDestination(1, .low, value, mask),
        .dma_1_destination_high => board.dma.writeDestination(1, .high, value, mask),
        .dma_1_count => board.dma.writeCount(1, value, mask),
        .dma_1_control => board.dma.writeControl(1, value, mask),
        .dma_2_source_low => board.dma.writeSource(2, .low, value, mask),
        .dma_2_source_high => board.dma.writeSource(2, .high, value, mask),
        .dma_2_destination_low => board.dma.writeDestination(2, .low, value, mask),
        .dma_2_destination_high => board.dma.writeDestination(2, .high, value, mask),
        .dma_2_count => board.dma.writeCount(2, value, mask),
        .dma_2_control => board.dma.writeControl(2, value, mask),
        .dma_3_source_low => board.dma.writeSource(3, .low, value, mask),
        .dma_3_source_high => board.dma.writeSource(3, .high, value, mask),
        .dma_3_destination_low => board.dma.writeDestination(3, .low, value, mask),
        .dma_3_destination_high => board.dma.writeDestination(3, .high, value, mask),
        .dma_3_count => board.dma.writeCount(3, value, mask),
        .dma_3_control => board.dma.writeControl(3, value, mask),
        .timer_0_counter => board.timers.writeReload(0, value, mask),
        .timer_0_control => board.timers.writeControl(0, value, mask),
        .timer_1_counter => board.timers.writeReload(1, value, mask),
        .timer_1_control => board.timers.writeControl(1, value, mask),
        .timer_2_counter => board.timers.writeReload(2, value, mask),
        .timer_2_control => board.timers.writeControl(2, value, mask),
        .timer_3_counter => board.timers.writeReload(3, value, mask),
        .timer_3_control => board.timers.writeControl(3, value, mask),
        .interrupt_enable => board.interrupts.writeEnabled(value, mask),
        .interrupt_flags => board.interrupts.acknowledge(value, mask),
        .wait_control => board.cartridge_bus.writeWaitControl(value, mask),
        .interrupt_master_enable => board.interrupts.writeMasterEnabled(value, mask),
        .post_boot_flag_and_halt => board.writePostBootFlagAndHalt(value, mask),
        else => {},
    }
}

// GBATEK, "LCD I/O Display Control": bit 3 "can be set only by BIOS opcodes"; clearing it is taken the same way.
fn writeDisplayControl(board: *Board, value: u16, mask: u16) void {
    const bios_only: u16 = 0x0008;
    board.ppu.writeDisplayControl(value, if (board.executing_bios) mask else mask & ~bios_only);
}

// GBATEK, "GBA System Control"; NanoBoyAdvance hw-test, "haltcnt", for the BIOS-only writes. Stop (bit 15) is not built.
fn writePostBootFlagAndHalt(board: *Board, value: u16, mask: u16) void {
    if (!board.executing_bios) return;
    if (value & mask & 0x0001 != 0) board.post_boot_flag = true;
    if (mask & 0xFF00 != 0 and value & 0x8000 == 0) board.halted = true;
}

const expectEqual = std.testing.expectEqual;

const zeroed_bios: [bios_size]u8 = @splat(0);
const wait_control_address = 0x0400_0204;

fn imageHolding(comptime size: usize, words: []const u32) [size]u8 {
    var image: [size]u8 = @splat(0);
    for (words, 0..) |word, index| std.mem.writeInt(u32, image[4 * index ..][0..4], word, .little);
    return image;
}

fn cyclesOf(board: *Board, comptime Data: type, address: u32, access: Cpu.Access) u64 {
    const before = board.cycles;
    _ = board.read(Data, address, access);
    return board.cycles - before;
}

test "power-on leaves both work RAMs zeroed and no cycles counted" {
    const board: Board = .powerOn(&zeroed_bios, &.{});

    try expectEqual(0, board.cycles);
    try std.testing.expect(std.mem.allEqual(u8, &board.on_board_ram, 0));
    try std.testing.expect(std.mem.allEqual(u8, &board.on_chip_ram, 0));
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
    _ = board.read(u8, 0x0A00_0000, .sequential);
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

// NBA hw-test, bus/128kb-boundary.
test "a data burst lasts through an access outside the cartridge, of any length" {
    for ([_]u32{ 0x0000_0000, 0x0200_0000, 0x0300_0000, 0x0400_0000, 0x0500_0000, 0x1000_0000 }) |elsewhere| {
        var board: Board = .powerOn(&zeroed_bios, &.{});
        _ = board.read(u16, 0x0800_0000, .nonsequential);
        board.write(u32, elsewhere, .nonsequential, 0);

        try expectEqual(3, cyclesOf(&board, u16, 0x0800_0002, .sequential));
    }
}

test "a save memory access ends a cartridge burst" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    _ = board.read(u16, 0x0800_0000, .nonsequential);
    _ = board.read(u8, 0x0E00_0000, .nonsequential);

    try expectEqual(5, cyclesOf(&board, u16, 0x0800_0002, .sequential));
}

// NBA hw-test, dma/burst-into-tears.
test "a sequential ROM read returns the data where the burst has reached, not at the address asked" {
    const rom = imageHolding(8, &.{ 0x2222_1111, 0x4444_3333 });
    var board: Board = .powerOn(&zeroed_bios, &rom);

    try expectEqual(0x1111, board.read(u16, 0x0800_0000, .nonsequential));
    try expectEqual(0x2222, board.read(u16, 0x0800_0000, .sequential));
    board.write(u16, 0x0300_0000, .nonsequential, 0);
    try expectEqual(0x3333, board.read(u16, 0x0800_0000, .sequential));
    try expectEqual(0x1111, board.read(u16, 0x0800_0000, .nonsequential));
}

test "the ROM access after one that ends at a 128 KB block is timed as nonsequential" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    _ = board.read(u16, 0x0800_FFFE, .nonsequential);
    try expectEqual(3, cyclesOf(&board, u16, 0x0801_0000, .sequential));
    _ = board.read(u16, 0x0801_FFFC, .nonsequential);
    const before = board.cycles;

    _ = board.read(u16, 0x0801_FFFE, .sequential);
    try expectEqual(3, board.cycles - before);
    _ = board.read(u16, 0x0802_0000, .sequential);
    try expectEqual(8, board.cycles - before);
    _ = board.read(u32, 0x0802_0004, .sequential);
    try expectEqual(14, board.cycles - before);
    _ = board.read(u32, 0x0803_FFFC, .sequential);
    try expectEqual(20, board.cycles - before);
    _ = board.read(u32, 0x0804_0000, .sequential);
    try expectEqual(28, board.cycles - before);
}

test "the CPU runs a program in ROM, and its fetch after an internal cycle is timed as nonsequential" {
    const mov_r0_3: u32 = 0xE3A0_0003;
    const mul_r1_r0_r0: u32 = 0xE001_0090;
    const rom = imageHolding(12, &.{ mov_r0_3, mul_r1_r0_r0, mov_r0_3 });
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

test "save memory reads as the last value on the bus and drops writes" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    for ([_]u32{ 0x0E00_0000, 0x0F00_0000 }) |address| {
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
    board.write(u16, 0x0800_0000, .nonsequential, 0x5544);
    try expectEqual(0x5544_5544, board.read(u32, 0x1000_0000, .nonsequential));
}

test "a 16-bit read that continues a ROM burst leaves on the bus the halfword the burst had reached" {
    const rom = imageHolding(8, &.{0x2222_1111});
    var board: Board = .powerOn(&zeroed_bios, &rom);
    _ = board.read(u16, 0x0800_0000, .nonsequential);

    try expectEqual(0x2222, board.read(u16, 0x0800_0000, .sequential));
    try expectEqual(0x2222_2222, board.read(u32, 0x1000_0000, .nonsequential));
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

// alyosha-tas gba-tests, Bus/DMA_IWRAM_Bus.
test "a read from on-chip RAM puts on the bus what on-chip RAM last drove, with the byte lanes it reads replaced" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.store(u32, 0x0300_0000, 0x4433_2211);
    board.store(u32, 0x0300_0004, 0x8877_6655);

    board.write(u32, 0x1000_0000, .nonsequential, 0xAAAA_AAAA);
    _ = board.read(u16, 0x0300_0002, .nonsequential);
    try expectEqual(0x4433_0000, board.read(u32, 0x1000_0000, .nonsequential));
    _ = board.read(u16, 0x0300_0004, .sequential);
    try expectEqual(0x4433_6655, board.read(u32, 0x1000_0000, .nonsequential));
    board.write(u32, 0x1000_0000, .nonsequential, 0xAAAA_AAAA);
    _ = board.read(u8, 0x0300_0001, .nonsequential);
    try expectEqual(0x4433_2255, board.read(u32, 0x1000_0000, .nonsequential));
    _ = board.read(u32, 0x0300_0004, .nonsequential);
    try expectEqual(0x8877_6655, board.read(u32, 0x1000_0000, .nonsequential));
}

test "a write to on-chip RAM replaces what on-chip RAM last drove on every byte lane" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u32, 0x0300_0000, .nonsequential, 0x4433_2211);

    board.write(u8, 0x0300_0005, .nonsequential, 0x77);
    board.write(u32, 0x1000_0000, .nonsequential, 0xAAAA_AAAA);
    _ = board.read(u8, 0x0300_0000, .nonsequential);

    try expectEqual(0x7777_7711, board.read(u32, 0x1000_0000, .nonsequential));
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
    const rom = imageHolding(16, &.{ mov_r1_0x10000000, ldr_r0_at_r1, 0x1111_1111, 0x2222_2222 });
    var board: Board = .powerOn(&zeroed_bios, &rom);
    var cpu: Cpu = .powerOn(&board);
    cpu.jump(&board, 0x0800_0000);

    cpu.step(&board);
    cpu.step(&board);

    try expectEqual(0x2222_2222, cpu.registers.read(0));
}

test "an opcode fetch from the BIOS returns the image" {
    const bios = imageHolding(bios_size, &.{ 0x4433_2211, 0x8877_6655 });
    var board: Board = .powerOn(&bios, &.{});

    try expectEqual(0x8877_6655, board.fetch(u32, 0x0000_0004, .nonsequential));
    try expectEqual(0x4433, board.fetch(u16, 0x0000_0002, .nonsequential));
}

test "an opcode fetch ignores the address bits below its width" {
    const bios = imageHolding(bios_size, &.{ 0x4433_2211, 0x8877_6655 });
    var board: Board = .powerOn(&bios, &.{});

    try expectEqual(0x8877_6655, board.fetch(u32, 0x0000_0007, .nonsequential));
    try expectEqual(0x4433, board.fetch(u16, 0x0000_0003, .nonsequential));
}

test "a data read from the BIOS returns the image while the last opcode fetch was from the BIOS" {
    const bios = imageHolding(bios_size, &.{ 0x4433_2211, 0x8877_6655 });
    var board: Board = .powerOn(&bios, &.{});
    _ = board.fetch(u32, 0x0000_3FFC, .nonsequential);

    try expectEqual(0x8877_6655, board.read(u32, 0x0000_0004, .nonsequential));
    try expectEqual(0x2211, board.read(u16, 0x0000_0000, .nonsequential));
    try expectEqual(0x77, board.read(u8, 0x0000_0006, .nonsequential));
}

test "a data read from the BIOS after an opcode fetch from elsewhere returns the last word the BIOS gave" {
    const bios = imageHolding(bios_size, &.{ 0x4433_2211, 0x8877_6655 });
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
    const bios = imageHolding(bios_size, &.{ 0x4433_2211, 0x8877_6655 });
    var board: Board = .powerOn(&bios, &.{});
    _ = board.fetch(u32, 0x0000_0004, .nonsequential);
    _ = board.fetch(u32, 0x0000_4000, .nonsequential);
    board.write(u32, 0x1000_0000, .nonsequential, 0);

    try expectEqual(0x8877_6655, board.read(u32, 0x0000_0000, .nonsequential));
    _ = board.fetch(u32, 0x0000_0008, .nonsequential);
    try expectEqual(0x4433_2211, board.read(u32, 0x0000_0000, .nonsequential));
    _ = board.fetch(u32, 0x0000_4000, .nonsequential);
    try expectEqual(0x4433_2211, board.read(u32, 0x0000_0008, .nonsequential));
}

test "a data read the BIOS allows replaces the last word it gave" {
    const bios = imageHolding(bios_size, &.{ 0x4433_2211, 0x8877_6655 });
    var board: Board = .powerOn(&bios, &.{});
    _ = board.fetch(u32, 0x0000_0000, .nonsequential);
    _ = board.read(u8, 0x0000_0005, .nonsequential);
    _ = board.fetch(u32, 0x0200_0000, .nonsequential);

    try expectEqual(0x8877_6655, board.read(u32, 0x0000_0000, .nonsequential));
}

test "a read from the BIOS leaves its whole word on the bus, allowed or not" {
    const bios = imageHolding(bios_size, &.{ 0x4433_2211, 0x8877_6655 });
    var board: Board = .powerOn(&bios, &.{});

    _ = board.fetch(u16, 0x0000_0002, .nonsequential);
    try expectEqual(0x4433_2211, board.read(u32, 0x1000_0000, .nonsequential));
    _ = board.fetch(u16, 0x0200_0000, .nonsequential);
    _ = board.read(u8, 0x0000_0004, .nonsequential);
    try expectEqual(0x4433_2211, board.read(u32, 0x1000_0000, .nonsequential));
}

test "a write to the BIOS changes nothing" {
    const bios = imageHolding(bios_size, &.{0x4433_2211});
    var board: Board = .powerOn(&bios, &.{});
    _ = board.fetch(u32, 0x0000_0000, .nonsequential);

    board.write(u32, 0x0000_0000, .nonsequential, 0xFFFF_FFFF);
    try expectEqual(0x4433_2211, board.read(u32, 0x0000_0000, .nonsequential));
    _ = board.fetch(u32, 0x0200_0000, .nonsequential);
    board.write(u32, 0x0000_0000, .nonsequential, 0xFFFF_FFFF);
    try expectEqual(0x4433_2211, board.read(u32, 0x0000_0000, .nonsequential));
}

test "the BIOS is not repeated: the rest of its region reads as the last value on the bus" {
    const bios = imageHolding(bios_size, &.{0x4433_2211});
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
    const bios = imageHolding(bios_size, &.{ mov_r1_0x08000000, bx_r1, 0x1111_1111, 0x2222_2222 });
    const rom = imageHolding(8, &.{ mov_r1_0, ldr_r0_at_r1 });
    var board: Board = .powerOn(&bios, &rom);
    var cpu: Cpu = .powerOn(&board);

    for (0..4) |_| cpu.step(&board);

    try expectEqual(0x2222_2222, cpu.registers.read(0));
}

test "the wait-control register reads back what was written, except bits 13 and 15" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    try expectEqual(0x0000, board.read(u16, wait_control_address, .nonsequential));

    board.write(u16, wait_control_address, .nonsequential, 0xFFFF);
    try expectEqual(0x5FFF, board.read(u16, wait_control_address, .nonsequential));
    board.write(u16, wait_control_address, .nonsequential, 0x4014);
    try expectEqual(0x4014, board.read(u16, wait_control_address, .nonsequential));
}

test "an 8-bit register access reaches only its own byte" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u16, wait_control_address, .nonsequential, 0x1234);

    board.write(u8, wait_control_address, .nonsequential, 0x56);
    try expectEqual(0x1256, board.read(u16, wait_control_address, .nonsequential));
    board.write(u8, wait_control_address + 1, .nonsequential, 0xFF);
    try expectEqual(0x5F56, board.read(u16, wait_control_address, .nonsequential));
    try expectEqual(0x56, board.read(u8, wait_control_address, .nonsequential));
    try expectEqual(0x5F, board.read(u8, wait_control_address + 1, .nonsequential));
}

test "a 32-bit register access is two 16-bit register accesses" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.write(u32, wait_control_address, .nonsequential, 0xFFFF_1234);
    try expectEqual(0x1234, board.read(u16, wait_control_address, .nonsequential));
    board.write(u32, 0x1000_0000, .nonsequential, 0xAAAA_AAAA);
    try expectEqual(0x0000_1234, board.read(u32, wait_control_address, .nonsequential));
}

test "the unused half beside the wait-control register reads as zero and drops writes" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.write(u16, wait_control_address + 2, .nonsequential, 0xFFFF);
    board.write(u32, 0x1000_0000, .nonsequential, 0xAAAA_AAAA);

    try expectEqual(0x0000, board.read(u16, wait_control_address + 2, .nonsequential));
    try expectEqual(0x00, board.read(u8, wait_control_address + 3, .nonsequential));
}

test "unbuilt registers and the gaps between registers read as the last value on the bus and drop writes" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    for ([_]u32{ 0x0400_0060, 0x0400_0304, 0x0400_020C, 0x0400_03FC }) |address| {
        board.write(u32, address, .nonsequential, 0x1234_5678);
        board.write(u32, 0x0300_0000, .nonsequential, 0x4433_2211);

        try expectEqual(0x4433_2211, board.read(u32, address, .nonsequential));
        try expectEqual(0x4433, board.read(u16, address + 2, .nonsequential));
        try expectEqual(0x22, board.read(u8, address + 1, .nonsequential));
    }
}

test "the registers are not repeated: the rest of their region reads as the last value on the bus" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    for ([_]u32{ 0x0400_0604, 0x0400_0A04, 0x0401_0204, 0x04FF_0204 }) |address| {
        board.write(u16, address, .nonsequential, 0x1234);
        board.write(u32, 0x0300_0000, .nonsequential, 0x4433_2211);

        try expectEqual(0x2211, board.read(u16, address, .nonsequential));
    }
    try expectEqual(0x0000, board.read(u16, wait_control_address, .nonsequential));
}

test "a register read replaces only the byte lanes it reads on the bus" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u16, wait_control_address, .nonsequential, 0x1234);
    board.write(u32, 0x1000_0000, .nonsequential, 0xAAAA_AAAA);

    _ = board.read(u8, wait_control_address + 1, .nonsequential);
    try expectEqual(0xAAAA_12AA, board.read(u32, 0x1000_0000, .nonsequential));
    _ = board.read(u16, wait_control_address, .nonsequential);
    try expectEqual(0xAAAA_1234, board.read(u32, 0x1000_0000, .nonsequential));
}

test "a register access takes one cycle at any width" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    _ = board.read(u8, wait_control_address, .nonsequential);
    board.write(u16, wait_control_address, .nonsequential, 0);
    _ = board.read(u32, wait_control_address, .nonsequential);
    board.write(u32, 0x0400_0800, .nonsequential, 0);

    try expectEqual(4, board.cycles);
}

test "the wait-control register sets the first-access time of each ROM range separately" {
    for ([_]u32{ 0x0800_0000, 0x0A00_0000, 0x0C00_0000 }, 0..) |range, index| {
        for ([_]u64{ 5, 4, 3, 9 }, 0..) |cycles, setting| {
            var board: Board = .powerOn(&zeroed_bios, &.{});
            board.write(u16, wait_control_address, .nonsequential, @intCast(setting << @intCast(2 + 3 * index)));

            for ([_]u32{ 0x0800_0000, 0x0A00_0000, 0x0C00_0000 }) |probed| {
                try expectEqual(if (probed == range) cycles else 5, cyclesOf(&board, u16, probed, .nonsequential));
            }
        }
    }
}

test "the wait-control register sets the second-access time of each ROM range separately" {
    for ([_]u32{ 0x0800_0000, 0x0A00_0000, 0x0C00_0000 }, [_]u64{ 3, 5, 9 }, 0..) |range, slow_cycles, index| {
        var board: Board = .powerOn(&zeroed_bios, &.{});
        _ = board.read(u16, range, .nonsequential);
        try expectEqual(slow_cycles, cyclesOf(&board, u16, range + 2, .sequential));

        board.write(u16, wait_control_address, .nonsequential, @as(u16, 0x0010) << @intCast(3 * index));
        _ = board.read(u16, range, .nonsequential);
        try expectEqual(2, cyclesOf(&board, u16, range + 2, .sequential));
        try expectEqual(5 + 2, cyclesOf(&board, u32, range + 8, .nonsequential));

        board.write(u16, wait_control_address, .nonsequential, ~(@as(u16, 0x0010) << @intCast(3 * index)));
        _ = board.read(u16, range, .nonsequential);
        try expectEqual(slow_cycles, cyclesOf(&board, u16, range + 2, .sequential));
    }
}

test "the wait-control register sets the save memory access time" {
    for ([_]u64{ 5, 4, 3, 9 }, 0..) |cycles, setting| {
        var board: Board = .powerOn(&zeroed_bios, &.{});
        board.write(u16, wait_control_address, .nonsequential, @intCast(setting));

        try expectEqual(cycles, cyclesOf(&board, u8, 0x0E00_0000, .nonsequential));
    }
}

test "the CPU speeds up its own ROM fetches by writing the wait-control register" {
    const mov_r0_0x04000000: u32 = 0xE3A0_0301;
    const mov_r1_0x18: u32 = 0xE3A0_1018;
    const add_r0_r0_0x204: u32 = 0xE280_0F81;
    const strh_r1_at_r0: u32 = 0xE1C0_10B0;
    const rom = imageHolding(24, &.{ mov_r0_0x04000000, mov_r1_0x18, add_r0_r0_0x204, strh_r1_at_r0, mov_r1_0x18, mov_r1_0x18 });
    var board: Board = .powerOn(&zeroed_bios, &rom);
    var cpu: Cpu = .powerOn(&board);
    cpu.jump(&board, 0x0800_0000);
    for (0..3) |_| cpu.step(&board);
    const before_store = board.cycles;

    cpu.step(&board);
    try expectEqual(6 + 1, board.cycles - before_store);
    cpu.step(&board);
    try expectEqual(7 + 3 + 2, board.cycles - before_store);
    cpu.step(&board);
    try expectEqual(12 + 2 + 2, board.cycles - before_store);
}

const timer_0_address = 0x0400_0100;
const timer_enabled = 0x0080;

test "each timer has a counter register that takes its reload and a control register beside it" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    for ([_]u32{ 0x0400_0100, 0x0400_0104, 0x0400_0108, 0x0400_010C }, [_]u16{ 0x1000, 0x2000, 0x3000, 0x4000 }, 0..) |address, reload, prescaler| {
        const control = timer_enabled | @as(u16, @intCast(prescaler));
        board.write(u16, address, .nonsequential, reload);
        board.write(u16, address + 2, .nonsequential, control);
        board.internal();

        try expectEqual(reload, board.read(u16, address, .nonsequential));
        try expectEqual(control, board.read(u16, address + 2, .nonsequential));
    }
}

test "a 32-bit write to a timer sets its reload and starts it from that reload" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.write(u32, timer_0_address, .nonsequential, 0x0080_1234);
    board.internal();

    try expectEqual(0x0080_1234, board.read(u32, timer_0_address, .nonsequential));
}

test "an 8-bit write reaches one byte of a timer's reload" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.write(u8, timer_0_address + 1, .nonsequential, 0x12);
    board.write(u8, timer_0_address, .nonsequential, 0x34);
    board.write(u8, timer_0_address + 2, .nonsequential, timer_enabled);
    board.internal();

    try expectEqual(0x1234, board.read(u16, timer_0_address, .nonsequential));
}

test "a timer counts every cycle of an access, the waiting ones too" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u16, timer_0_address + 2, .nonsequential, timer_enabled);
    board.internal();
    try expectEqual(0, board.read(u16, timer_0_address, .nonsequential));

    _ = board.read(u32, 0x0200_0000, .nonsequential);

    try expectEqual(6 + 1, board.read(u16, timer_0_address, .nonsequential));
}

test "a prescaled timer counts on every 64th cycle since power-on" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u16, timer_0_address + 2, .nonsequential, timer_enabled | 1);
    for (1..63) |_| board.internal();

    try expectEqual(0, board.read(u16, timer_0_address, .nonsequential));
    try expectEqual(64, board.cycles);
    try expectEqual(1, board.read(u16, timer_0_address, .nonsequential));
}

const nop: u32 = 0xE1A0_0000;
const mov_r1_0x04000000: u32 = 0xE3A0_1301;
const add_r1_r1_0x100: u32 = 0xE281_1C01;
const ldrh_r0_at_r1: u32 = 0xE1D1_00B0;

fn cpuAfterRunningInOnChipRam(program: []const u32) Cpu {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    for (program, 0..) |opcode, index| board.store(u32, @intCast(0x0300_0000 + 4 * index), opcode);
    var cpu: Cpu = .powerOn(&board);
    cpu.jump(&board, 0x0300_0000);
    for (program) |_| cpu.step(&board);
    return cpu;
}

test "with prefetch enabled, an opcode fetch after idle cycles is served by the prefetcher in one cycle" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u16, wait_control_address, .nonsequential, 0x4014);
    try expectEqual(0x4014, board.read(u16, wait_control_address, .nonsequential));

    _ = board.fetch(u16, 0x0800_0000, .nonsequential);
    board.internal();
    _ = board.read(u16, 0x0300_0000, .nonsequential);
    const before = board.cycles;
    _ = board.fetch(u16, 0x0800_0002, .sequential);

    try expectEqual(1, board.cycles - before);
}

test "a data read at the address the prefetcher holds is not served by it" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u16, wait_control_address, .nonsequential, 0x4014);

    _ = board.fetch(u16, 0x0800_0000, .nonsequential);
    board.internal();
    board.internal();

    try expectEqual(4, cyclesOf(&board, u16, 0x0800_0002, .sequential));
}

test "a write at the address the prefetcher holds is a data access, and leaves no prefetcher" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u16, wait_control_address, .nonsequential, 0x4014);

    _ = board.fetch(u16, 0x0800_0000, .nonsequential);
    board.internal();
    board.internal();
    const before = board.cycles;
    board.write(u16, 0x0800_0002, .sequential, 0);
    try expectEqual(4, board.cycles - before);

    board.internal();
    try expectEqual(4, cyclesOf(&board, u16, 0x0800_0004, .sequential));
}

test "the prefetcher is given the fetch address with its low bits, and a 32-bit fetch with bit 1 set misses it" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u16, wait_control_address, .nonsequential, 0x4014);

    _ = board.fetch(u32, 0x0800_0002, .nonsequential);
    board.internal();
    board.internal();
    const before = board.cycles;
    _ = board.fetch(u32, 0x0800_0006, .sequential);

    try expectEqual(4 + 2, board.cycles - before);
}

// alyosha-tas gba-tests, prefetcher/prefetcher_branch_thumb_arm_3, the first check.
test "the CPU counts 0x4C timer cycles across a detour through Thumb code with prefetch enabled" {
    const mov_r0_0: u32 = 0xE3A0_0000;
    const str_r0_at_r3: u32 = 0xE583_0000;
    const ldr_r0_at_r4: u32 = 0xE594_0000;
    const ldr_r0_at_r3: u32 = 0xE593_0000;
    const add_r2_pc_9: u32 = 0xE28F_2009;
    const bx_r2: u32 = 0xE12F_FF12;
    const thumb_mov_r0_r0_then_ldr_r0_at_r1: u32 = 0x6808_1C00;
    const thumb_ldr_r0_at_r1_then_bx_pc: u32 = 0x4778_6808;
    const timer_enabled_from_zero: u32 = 0x0080_0000;
    const rom = imageHolding(0x5C, &.{
        nop,                               mov_r0_0,                      str_r0_at_r3,            ldr_r0_at_r4,
        str_r0_at_r3,                      nop,                           nop,                     nop,
        add_r2_pc_9,                       bx_r2,                         nop,                     nop,
        thumb_mov_r0_r0_then_ldr_r0_at_r1, thumb_ldr_r0_at_r1_then_bx_pc, nop,                     nop,
        nop,                               nop,                           nop,                     ldr_r0_at_r3,
        nop,                               nop,                           timer_enabled_from_zero,
    });
    var board: Board = .powerOn(&zeroed_bios, &rom);
    board.write(u16, wait_control_address, .nonsequential, 0x4014);
    var cpu: Cpu = .powerOn(&board);
    cpu.registers.write(1, 0x0200_0000);
    cpu.registers.write(3, timer_0_address);
    cpu.registers.write(4, 0x0800_0058);
    cpu.jump(&board, 0x0800_0000);

    for (0..20) |_| cpu.step(&board);

    try expectEqual(0x0800_0050, cpu.decodedAddress());
    try expectEqual(0x0080_004C, cpu.registers.read(0));
}

test "the CPU starts and stops a timer and reads 3 and 8, as NBA's start-stop ROM does" {
    const mov_r4_0x80: u32 = 0xE3A0_4080;
    const mov_r5_0: u32 = 0xE3A0_5000;
    const strh_r4_at_r1_plus_2: u32 = 0xE1C1_40B2;
    const strh_r5_at_r1_plus_2: u32 = 0xE1C1_50B2;
    const ldrh_r2_at_r1: u32 = 0xE1D1_20B0;

    const cpu = cpuAfterRunningInOnChipRam(&.{
        mov_r1_0x04000000,    add_r1_r1_0x100, mov_r4_0x80,          mov_r5_0,
        strh_r4_at_r1_plus_2, nop,             nop,                  nop,
        ldrh_r0_at_r1,        nop,             strh_r5_at_r1_plus_2, nop,
        nop,                  nop,             ldrh_r2_at_r1,
    });

    try expectEqual(3, cpu.registers.read(0));
    try expectEqual(8, cpu.registers.read(2));
}

test "the CPU starts a timer eight counts from overflow and reads the count after its reload, as NBA's reload ROM does" {
    const mov_r3_0x00800000: u32 = 0xE3A0_3502;
    const orr_r3_r3_0xFF00: u32 = 0xE383_3CFF;
    const orr_r3_r3_0xF8: u32 = 0xE383_30F8;
    const str_r3_at_r1: u32 = 0xE581_3000;

    const cpu = cpuAfterRunningInOnChipRam(&.{
        mov_r1_0x04000000, add_r1_r1_0x100, mov_r3_0x00800000, orr_r3_r3_0xFF00, orr_r3_r3_0xF8,
        str_r3_at_r1,      nop,             nop,               nop,              nop,
        nop,               nop,             nop,               nop,              nop,
        ldrh_r0_at_r1,
    });

    try expectEqual(0xFFF9, cpu.registers.read(0));
}

test "an 8-bit write reaches one byte of any timer's reload and control" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    for ([_]u32{ 0x0400_0100, 0x0400_0104, 0x0400_0108, 0x0400_010C }) |address| {
        board.write(u16, address, .nonsequential, 0x1234);
        board.write(u8, address + 1, .nonsequential, 0x56);
        board.write(u16, address + 2, .nonsequential, 0x0043);
        board.write(u8, address + 3, .nonsequential, 0xFF);
        try expectEqual(0x0043, board.read(u16, address + 2, .nonsequential));

        board.write(u8, address + 2, .nonsequential, timer_enabled | 3);
        board.internal();
        try expectEqual(0x5634, board.read(u16, address, .nonsequential));
    }
}

const interrupt_enable_address = 0x0400_0200;
const interrupt_flags_address = 0x0400_0202;
const interrupt_master_enable_address = 0x0400_0208;
const timer_0_interrupt = 0x0008;
const timer_overflowing_every_cycle_with_interrupt = 0x00C0_FFFF;

test "the interrupt enable register reads back its fourteen documented bits" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.write(u16, interrupt_enable_address, .nonsequential, 0xFFFF);
    try expectEqual(0x3FFF, board.read(u16, interrupt_enable_address, .nonsequential));
    board.write(u8, interrupt_enable_address + 1, .nonsequential, 0x00);
    try expectEqual(0x00FF, board.read(u16, interrupt_enable_address, .nonsequential));
}

test "the interrupt master enable keeps bit 0, and the unused half beside it reads as zero and drops writes" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.write(u32, interrupt_master_enable_address, .nonsequential, 0xFFFE_FFFF);
    board.write(u32, 0x1000_0000, .nonsequential, 0xAAAA_AAAA);

    try expectEqual(0x0000_0001, board.read(u32, interrupt_master_enable_address, .nonsequential));
}

test "an 8-bit write to the upper byte of the interrupt master enable leaves it as it was" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u16, interrupt_master_enable_address, .nonsequential, 1);

    board.write(u8, interrupt_master_enable_address + 1, .nonsequential, 0x00);

    try expectEqual(1, board.read(u16, interrupt_master_enable_address, .nonsequential));
}

test "every timer's overflow sets its own interrupt flag" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    for (0..4) |number| board.write(u32, @intCast(timer_0_address + 4 * number), .nonsequential, timer_overflowing_every_cycle_with_interrupt);

    for (0..3) |_| board.internal();

    try expectEqual(0x0078, board.read(u16, interrupt_flags_address, .nonsequential));
}

test "a timer overflow sets its interrupt flag, and writing the flag as one clears it" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u32, timer_0_address, .nonsequential, timer_overflowing_every_cycle_with_interrupt);
    for (0..3) |_| board.internal();
    board.write(u16, timer_0_address + 2, .nonsequential, 0);
    board.internal();
    try expectEqual(timer_0_interrupt, board.read(u16, interrupt_flags_address, .nonsequential));

    board.write(u16, interrupt_flags_address, .nonsequential, 0);
    try expectEqual(timer_0_interrupt, board.read(u16, interrupt_flags_address, .nonsequential));
    board.write(u16, interrupt_flags_address, .nonsequential, timer_0_interrupt);
    try expectEqual(0, board.read(u16, interrupt_flags_address, .nonsequential));
}

test "a flag acknowledged by the write in whose cycle it was raised stays clear" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u32, timer_0_address, .nonsequential, timer_overflowing_every_cycle_with_interrupt);
    for (0..2) |_| board.internal();
    board.write(u16, timer_0_address + 2, .nonsequential, 0);

    board.write(u16, interrupt_flags_address, .nonsequential, timer_0_interrupt);

    try expectEqual(0, board.read(u16, interrupt_flags_address, .nonsequential));
}

test "the board requests an interrupt in the third cycle after a timer overflows" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u16, interrupt_enable_address, .nonsequential, timer_0_interrupt);
    board.write(u16, interrupt_master_enable_address, .nonsequential, 1);

    board.write(u32, timer_0_address, .nonsequential, timer_overflowing_every_cycle_with_interrupt);
    for (0..3) |_| board.internal();
    for (0..2) |_| {
        board.internal();
        try expectEqual(false, board.interruptRequested());
    }
    board.internal();
    try expectEqual(true, board.interruptRequested());
}

test "the CPU takes a timer interrupt to the vector before the seventh instruction after the one that started the timer" {
    const add_r2_r1_0x200: u32 = 0xE281_2C02;
    const mov_r0_8: u32 = 0xE3A0_0008;
    const strh_r0_at_r2: u32 = 0xE1C2_00B0;
    const mov_r0_1: u32 = 0xE3A0_0001;
    const strh_r0_at_r2_plus_8: u32 = 0xE1C2_00B8;
    const msr_cpsr_c_system_mode: u32 = 0xE321_F01F;
    const mov_r3_0x00C00000: u32 = 0xE3A0_38C0;
    const orr_r3_r3_0xFF00: u32 = 0xE383_3CFF;
    const orr_r3_r3_0xFF: u32 = 0xE383_30FF;
    const str_r3_at_r1: u32 = 0xE581_3000;
    const setup = [_]u32{
        mov_r1_0x04000000,    add_r2_r1_0x200,        mov_r0_8,        strh_r0_at_r2,     mov_r0_1,
        strh_r0_at_r2_plus_8, msr_cpsr_c_system_mode, add_r1_r1_0x100, mov_r3_0x00C00000, orr_r3_r3_0xFF00,
        orr_r3_r3_0xFF,       str_r3_at_r1,
    };
    var board: Board = .powerOn(&zeroed_bios, &.{});
    for (setup, 0..) |opcode, index| board.store(u32, @intCast(0x0300_0000 + 4 * index), opcode);
    for (setup.len..setup.len + 8) |index| board.store(u32, @intCast(0x0300_0000 + 4 * index), nop);
    var cpu: Cpu = .powerOn(&board);
    cpu.jump(&board, 0x0300_0000);
    for (setup) |_| cpu.step(&board);

    for (0..6) |_| cpu.step(&board);
    try expectEqual(.system, cpu.registers.cpsr.mode);
    cpu.step(&board);

    const seventh_instruction = 0x0300_0000 + 4 * (setup.len + 6);
    try expectEqual(.irq, cpu.registers.cpsr.mode);
    try expectEqual(true, cpu.registers.cpsr.irq_disabled);
    try expectEqual(seventh_instruction + 4, cpu.registers.read(14));
    try expectEqual(0x0000_0018, cpu.decodedAddress());
}

const post_boot_flag_address = 0x0400_0300;
const halt_address = 0x0400_0301;

fn executingBios() Board {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    _ = board.fetch(u32, 0x0000_0000, .nonsequential);
    return board;
}

test "power-on leaves the board running with the post-boot flag clear" {
    const board: Board = .powerOn(&zeroed_bios, &.{});

    try expectEqual(.{ false, false }, .{ board.halted, board.post_boot_flag });
}

test "a byte written to the halt register by the BIOS halts the board and leaves the post-boot flag clear" {
    var board = executingBios();

    board.write(u8, halt_address, .nonsequential, 0x00);

    try expectEqual(.{ true, false }, .{ board.halted, board.post_boot_flag });
}

// NanoBoyAdvance hw-test, "haltcnt".
test "a 16-bit or 32-bit write at the post-boot flag reaches the halt register beside it" {
    inline for (.{ u16, u32 }) |Data| {
        var board = executingBios();

        board.write(Data, post_boot_flag_address, .nonsequential, 0);

        try expectEqual(true, board.halted);
    }
}

test "a byte written to the post-boot flag does not halt the board" {
    var board = executingBios();

    board.write(u8, post_boot_flag_address, .nonsequential, 0x01);

    try expectEqual(false, board.halted);
}

test "a halt write with bit 7 set, which asks for stop, is dropped" {
    var board = executingBios();

    board.write(u8, halt_address, .nonsequential, 0x80);

    try expectEqual(false, board.halted);
}

// NanoBoyAdvance hw-test, "haltcnt".
test "a halt write is dropped once the CPU fetches from outside the BIOS" {
    var board = executingBios();
    _ = board.fetch(u32, 0x0300_0000, .nonsequential);

    board.write(u8, halt_address, .nonsequential, 0x00);

    try expectEqual(false, board.halted);
}

// NanoBoyAdvance hw-test, "haltcnt".
test "the post-boot flag keeps bit 0 once the BIOS sets it, and the three bytes beside it read as zero" {
    var board = executingBios();

    board.write(u8, post_boot_flag_address, .nonsequential, 0xFE);
    try expectEqual(0, board.read(u32, post_boot_flag_address, .nonsequential));
    board.write(u8, post_boot_flag_address, .nonsequential, 0xFF);
    try expectEqual(1, board.read(u32, post_boot_flag_address, .nonsequential));
    board.write(u8, post_boot_flag_address, .nonsequential, 0x00);
    try expectEqual(1, board.read(u32, post_boot_flag_address, .nonsequential));
}

test "a post-boot flag write is dropped once the CPU fetches from outside the BIOS" {
    var board = executingBios();
    _ = board.fetch(u32, 0x0300_0000, .nonsequential);

    board.write(u8, post_boot_flag_address, .nonsequential, 0x01);

    try expectEqual(0, board.read(u8, post_boot_flag_address, .nonsequential));
}

test "a halted board idles one cycle at a time while no enabled interrupt flag is set" {
    var board = executingBios();
    board.write(u32, timer_0_address, .nonsequential, timer_overflowing_every_cycle_with_interrupt);
    board.write(u8, halt_address, .nonsequential, 0x00);
    const halted_at = board.cycles;

    for (0..100) |_| board.idle();

    try expectEqual(.{ true, halted_at + 100 }, .{ board.halted, board.cycles });
    try expectEqual(timer_0_interrupt, board.read(u16, interrupt_flags_address, .nonsequential));
}

fn startingTimer0WithItsInterruptEnabled(master_enable: u16) Board {
    var board = executingBios();
    board.write(u16, interrupt_enable_address, .nonsequential, timer_0_interrupt);
    board.write(u16, interrupt_master_enable_address, .nonsequential, master_enable);
    board.write(u32, timer_0_address, .nonsequential, timer_overflowing_every_cycle_with_interrupt);
    return board;
}

fn idlesUntilResumed(board: *Board) !usize {
    for (0..100) |idles| {
        if (!board.halted) return idles;
        board.idle();
    }
    return error.StillHalted;
}

// alyosha-tas, "irq/halt_pc".
test "a halted board resumes in the cycle the interrupt request reaches the CPU" {
    var running = startingTimer0WithItsInterruptEnabled(1);
    running.internal();
    for (0..100) |_| {
        if (running.interruptRequested()) break;
        running.internal();
    } else return error.NeverRequested;

    var board = startingTimer0WithItsInterruptEnabled(1);
    board.write(u8, halt_address, .nonsequential, 0x00);
    _ = try idlesUntilResumed(&board);

    try expectEqual(.{ running.cycles, true }, .{ board.cycles, board.interruptRequested() });
}

// NanoBoyAdvance hw-test, "haltcnt".
test "a halted board resumes in the same cycle with the master enable clear, and requests nothing" {
    var with_master_enable = startingTimer0WithItsInterruptEnabled(1);
    with_master_enable.write(u8, halt_address, .nonsequential, 0x00);
    const idles = try idlesUntilResumed(&with_master_enable);

    var board = startingTimer0WithItsInterruptEnabled(0);
    board.write(u8, halt_address, .nonsequential, 0x00);
    for (0..idles) |_| board.idle();

    try expectEqual(.{ false, with_master_enable.cycles }, .{ board.halted, board.cycles });
    try expectEqual(false, board.interruptRequested());
}

// NanoBoyAdvance hw-test, "haltcnt"; alyosha-tas, "irq/halt_pc_2".
test "a board halted with an enabled interrupt flag already set resumes after two cycles" {
    var board = startingTimer0WithItsInterruptEnabled(1);
    for (0..10) |_| board.internal();
    board.write(u8, halt_address, .nonsequential, 0x00);
    const halted_at = board.cycles;

    board.idle();

    try expectEqual(.{ false, halted_at + 2 }, .{ board.halted, board.cycles });
}

test "the Game Pak prefetcher keeps reading while the board is halted" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u16, wait_control_address, .nonsequential, 0x4014);
    _ = board.fetch(u16, 0x0800_0000, .nonsequential);
    _ = board.fetch(u32, 0x0000_0000, .nonsequential);
    board.write(u8, halt_address, .nonsequential, 0x00);

    for (0..20) |_| board.idle();

    const before = board.cycles;
    for (1..5) |halfword| _ = board.fetch(u16, @intCast(0x0800_0000 + 2 * halfword), .sequential);
    try expectEqual(4, board.cycles - before);
}

test "a byte written to the halt register with bit 7 clear halts the board whatever its other bits, and leaves the post-boot flag clear" {
    var board = executingBios();

    board.write(u8, halt_address, .nonsequential, 0x7F);

    try expectEqual(.{ true, false }, .{ board.halted, board.post_boot_flag });
}

test "a 16-bit write that sets the post-boot flag halts the board as well" {
    var board = executingBios();

    board.write(u16, post_boot_flag_address, .nonsequential, 0x0001);

    try expectEqual(.{ true, true }, .{ board.halted, board.post_boot_flag });
}

test "a halt write halts the board once the post-boot flag is set" {
    var board = executingBios();
    board.write(u8, post_boot_flag_address, .nonsequential, 0x01);

    board.write(u8, halt_address, .nonsequential, 0x00);

    try expectEqual(true, board.halted);
}

test "the post-boot flag stays set when it is written as one again" {
    var board = executingBios();
    board.write(u8, post_boot_flag_address, .nonsequential, 0x01);

    board.write(u8, post_boot_flag_address, .nonsequential, 0x01);

    try expectEqual(1, board.read(u8, post_boot_flag_address, .nonsequential));
}

test "the Game Pak prefetcher reads no faster while the board is halted" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u16, wait_control_address, .nonsequential, 0x4014);
    _ = board.fetch(u16, 0x0800_0000, .nonsequential);
    _ = board.fetch(u32, 0x0000_0000, .nonsequential);
    board.write(u8, halt_address, .nonsequential, 0x00);

    board.idle();

    const before = board.cycles;
    for (1..5) |halfword| _ = board.fetch(u16, @intCast(0x0800_0000 + 2 * halfword), .sequential);
    try expectEqual(5, board.cycles - before);
}

const dma_0_address = 0x0400_00B0;
const dma_enabled = 0x8000;
const dma_interrupt = 0x4000;
const dma_words = 0x0400;
const dma_0_interrupt = 0x0100;

fn startTransfer(board: *Board, channel: usize, source: u32, destination: u32, count: u16, control: u16) void {
    const address: u32 = @intCast(dma_0_address + 12 * channel);
    board.write(u32, address, .nonsequential, source);
    board.write(u32, address + 4, .nonsequential, destination);
    board.write(u32, address + 8, .nonsequential, @as(u32, dma_enabled | control) << 16 | count);
}

test "each DMA channel's control register reads back, its count reads as zero and its addresses read as the last value on the bus" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    for ([_]u32{ 0x77E0_0000, 0x77E0_0000, 0x77E0_0000, 0x7FE0_0000 }, 0..) |count_and_control, channel| {
        const address: u32 = @intCast(dma_0_address + 12 * channel);
        board.write(u32, address, .nonsequential, 0x1234_5678);
        board.write(u32, address + 4, .nonsequential, 0x1234_5678);
        board.write(u32, address + 8, .nonsequential, 0x7FFF_FFFF);
        board.write(u32, 0x0300_0000, .nonsequential, 0x4433_2211);

        try expectEqual(0x4433_2211, board.read(u32, address, .nonsequential));
        try expectEqual(0x4433_2211, board.read(u32, address + 4, .nonsequential));
        try expectEqual(count_and_control, board.read(u32, address + 8, .nonsequential));
    }
}

test "each DMA channel's control register reads back its own value" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    const controls = [_]u16{ 0x0020, 0x0040, 0x0080, 0x0100 };

    for (controls, 0..) |control, channel| board.write(u16, @intCast(dma_0_address + 12 * channel + 10), .nonsequential, control);

    for (controls, 0..) |control, channel| {
        try expectEqual(control, board.read(u16, @intCast(dma_0_address + 12 * channel + 10), .nonsequential));
    }
}

test "each DMA channel moves its count of units from its source to its destination" {
    for (0..4) |channel| {
        var board: Board = .powerOn(&zeroed_bios, &.{});
        const words = [_]u32{ 0x1111_1111, 0x2222_2222, 0x3333_3333, 0x4444_4444, 0x5555_5555 };
        for (words, 0..) |word, index| board.store(u32, @intCast(0x0201_0040 + 4 * index), word);

        startTransfer(&board, channel, 0x0201_0040, 0x0300_0100, @intCast(channel + 1), dma_words);
        for (0..100) |_| board.internal();

        for (words, 0..) |word, index| {
            const moved: u32 = if (index <= channel) word else 0;
            try expectEqual(moved, board.load(u32, @intCast(0x0300_0100 + 4 * index)));
        }
    }
}

test "an 8-bit write to the upper byte of a DMA control register starts its transfer" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.store(u16, 0x0300_0000, 0x1234);
    board.write(u32, dma_0_address, .nonsequential, 0x0300_0000);
    board.write(u32, dma_0_address + 4, .nonsequential, 0x0300_0100);
    board.write(u16, dma_0_address + 8, .nonsequential, 1);

    board.write(u8, dma_0_address + 11, .nonsequential, dma_enabled >> 8);
    for (0..6) |_| board.internal();

    try expectEqual(0x1234, board.load(u16, 0x0300_0100));
}

test "each DMA channel takes its addresses, count and control whole when they are written a byte at a time" {
    const destination_fixed = 0x0040;
    const registers = [_]u32{ 0x0201_1140, 0x0202_0504, @as(u32, dma_enabled | destination_fixed) << 16 | 0x0201 };

    for (0..4) |channel| {
        var board: Board = .powerOn(&zeroed_bios, &.{});
        board.store(u16, 0x0201_1140 + 2 * 0x0200, 0x1234);

        for (registers, 0..) |register, index| {
            for (0..4) |lane| {
                const address: u32 = @intCast(dma_0_address + 12 * channel + 4 * index + lane);
                board.write(u8, address, .nonsequential, @truncate(register >> @intCast(8 * lane)));
            }
        }
        board.internal();
        board.internal();

        try expectEqual(1 + 0x0201 * (3 + 3) + 1 + 1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
        try expectEqual(0x1234, board.load(u16, 0x0202_0504));
    }
}

// NBA hw-test, dma/start-delay.
test "the CPU's first access to begin later than two cycles after an enabling write waits for the transfer, an idle cycle on each side of it" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.store(u32, 0x0200_0000, 0x1111_1111);
    board.store(u32, 0x0200_0004, 0x2222_2222);

    startTransfer(&board, 0, 0x0200_0000, 0x0300_0100, 2, dma_words);
    try expectEqual(1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
    try expectEqual(1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
    try expectEqual(0, board.load(u32, 0x0300_0100));

    try expectEqual(1 + 2 * (6 + 1) + 1 + 1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
    try expectEqual(.{ 0x1111_1111, 0x2222_2222 }, .{ board.load(u32, 0x0300_0100), board.load(u32, 0x0300_0104) });
    try expectEqual(1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
}

test "a CPU access under way when a channel asks for the bus runs to its end first" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.store(u16, 0x0300_0000, 0x1234);

    startTransfer(&board, 0, 0x0300_0000, 0x0300_0100, 1, 0);
    try expectEqual(6, cyclesOf(&board, u32, 0x0200_0000, .nonsequential));
    try expectEqual(0, board.load(u16, 0x0300_0100));

    try expectEqual(1 + (1 + 1) + 1 + 1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
    try expectEqual(0x1234, board.load(u16, 0x0300_0100));
}

test "a transfer runs through the CPU's internal cycles, one cycle of it in each" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.store(u16, 0x0200_0000, 0x1234);
    startTransfer(&board, 0, 0x0200_0000, 0x0300_0100, 1, 0);
    board.internal();
    board.internal();
    const before = board.cycles;

    for (0..1 + 3) |_| board.internal();
    try expectEqual(.{ 4, 0 }, .{ board.cycles - before, board.load(u16, 0x0300_0100) });
    board.internal();
    try expectEqual(.{ 5, 0x1234 }, .{ board.cycles - before, board.load(u16, 0x0300_0100) });

    try expectEqual(1 + 1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
}

test "a transfer from ROM opens a burst with its first read and continues it with the rest" {
    const rom = imageHolding(8, &.{ 0x2222_1111, 0x4444_3333 });
    var board: Board = .powerOn(&zeroed_bios, &rom);

    startTransfer(&board, 1, 0x0800_0000, 0x0300_0100, 3, 0);
    board.internal();
    board.internal();

    try expectEqual(1 + (5 + 1) + 2 * (3 + 1) + 1 + 1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
    try expectEqual(0x3333_2222_1111, board.load(u32, 0x0300_0100) | @as(u64, board.load(u16, 0x0300_0104)) << 32);
}

test "a transfer of words from ROM continues its burst from one word to the next" {
    const rom = imageHolding(8, &.{ 0x2222_1111, 0x4444_3333 });
    var board: Board = .powerOn(&zeroed_bios, &rom);

    startTransfer(&board, 1, 0x0800_0000, 0x0300_0100, 2, dma_words);
    board.internal();
    board.internal();

    try expectEqual(1 + (5 + 3 + 1) + (3 + 3 + 1) + 1 + 1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
    try expectEqual(.{ 0x2222_1111, 0x4444_3333 }, .{ board.load(u32, 0x0300_0100), board.load(u32, 0x0300_0104) });
}

test "a channel that follows another onto ROM opens a burst of its own" {
    const rom = imageHolding(8, &.{ 0x2222_1111, 0x4444_3333 });
    var board: Board = .powerOn(&zeroed_bios, &rom);
    const dma_2_address = dma_0_address + 2 * 12;
    board.write(u32, dma_2_address, .nonsequential, 0x0800_0004);
    board.write(u32, dma_2_address + 4, .nonsequential, 0x0300_0104);

    startTransfer(&board, 1, 0x0800_0000, 0x0300_0100, 1, 0);
    board.write(u32, dma_2_address + 8, .nonsequential, dma_enabled << 16 | 1);
    board.internal();

    try expectEqual(1 + (5 + 1) + (5 + 1) + 1 + 1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
    try expectEqual(.{ 0x1111, 0x3333 }, .{ board.load(u16, 0x0300_0100), board.load(u16, 0x0300_0104) });
}

// alyosha-tas gba-tests, Bus/DMA_Outside_Bios_Bus.
test "a transfer from the BIOS reads nothing, even while the CPU could" {
    const bios = imageHolding(bios_size, &.{0x4433_2211});
    var board: Board = .powerOn(&bios, &.{});
    _ = board.fetch(u32, 0x0000_0000, .nonsequential);
    board.write(u32, 0x0300_0100, .nonsequential, 0xFFFF_FFFF);

    startTransfer(&board, 1, 0x0000_0000, 0x0300_0100, 1, dma_words);
    for (0..6) |_| board.internal();

    try expectEqual(0, board.load(u32, 0x0300_0100));
    try expectEqual(0x4433_2211, board.read(u32, 0x0000_0000, .nonsequential));
}

// alyosha-tas gba-tests, Bus/DMA_CPU_Bus_Interaction.
test "a transfer's accesses leave their values on the bus as the CPU's do" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.store(u32, 0x0200_0000, 0x4433_2211);
    board.store(u16, 0x0300_0002, 0xBBAA);

    startTransfer(&board, 0, 0x0200_0000, 0x0300_0100, 1, dma_words);
    for (0..2 + 1 + 6) |_| board.internal();
    try expectEqual(0x4433_2211, board.bus_latch);
    for (0..1 + 1) |_| board.internal();
    try expectEqual(0x4433_2211, board.on_chip_ram_latch);

    startTransfer(&board, 0, 0x0300_0002, 0x0200_0100, 1, 0);
    for (0..2 + 1 + 1) |_| board.internal();
    try expectEqual(0xBBAA_2211, board.bus_latch);
    for (0..3 + 1) |_| board.internal();
    try expectEqual(0xBBAA_BBAA, board.read(u32, 0x1000_0000, .nonsequential));
}

test "an access the CPU has locked does not wait for a transfer, and the first one after the unlock does" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.store(u16, 0x0300_0000, 0x1234);
    startTransfer(&board, 0, 0x0300_0000, 0x0300_0100, 1, 0);
    board.internal();
    board.internal();

    board.lock();
    try expectEqual(1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
    board.write(u8, 0x0300_0000, .nonsequential, 0x56);
    board.unlock();
    try expectEqual(0, board.load(u16, 0x0300_0100));

    try expectEqual(1 + (1 + 1) + 1 + 1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
    try expectEqual(0x1256, board.load(u16, 0x0300_0100));
}

test "a transfer with its interrupt bit set raises its channel's interrupt flag, which the CPU's first read after it sees" {
    for (0..4) |channel| {
        var board: Board = .powerOn(&zeroed_bios, &.{});

        startTransfer(&board, channel, 0x0300_0000, 0x0300_0100, 2, 0);
        for (0..10) |_| board.internal();
        try expectEqual(0, board.read(u16, interrupt_flags_address, .nonsequential));

        startTransfer(&board, channel, 0x0300_0000, 0x0300_0100, 2, dma_interrupt);
        board.internal();
        board.internal();
        try expectEqual(@as(u16, dma_0_interrupt) << @intCast(channel), board.read(u16, interrupt_flags_address, .nonsequential));
    }
}

test "an 8-bit write acknowledges only the interrupt flags in its own byte" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    startTransfer(&board, 0, 0x0300_0000, 0x0300_0100, 1, dma_interrupt);
    for (0..10) |_| board.internal();

    board.write(u8, interrupt_flags_address, .nonsequential, 0xFF);
    try expectEqual(dma_0_interrupt, board.read(u16, interrupt_flags_address, .nonsequential));
    board.write(u8, interrupt_flags_address + 1, .nonsequential, dma_0_interrupt >> 8);
    try expectEqual(0, board.read(u16, interrupt_flags_address, .nonsequential));
}

test "a halted board runs a transfer and wakes on its interrupt" {
    var board = executingBios();
    board.store(u16, 0x0300_0000, 0x1234);
    board.write(u16, interrupt_enable_address, .nonsequential, dma_0_interrupt);
    startTransfer(&board, 0, 0x0300_0000, 0x0300_0100, 1, dma_interrupt);
    board.write(u8, halt_address, .nonsequential, 0x00);

    _ = try idlesUntilResumed(&board);

    try expectEqual(0x1234, board.load(u16, 0x0300_0100));
    try expectEqual(1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
}

test "the cycle in which a halted board wakes goes to a transfer that holds the bus" {
    var board = executingBios();
    board.write(u16, interrupt_enable_address, .nonsequential, dma_0_interrupt);
    startTransfer(&board, 0, 0x0300_0000, 0x0300_0100, 1, dma_interrupt);
    startTransfer(&board, 1, 0x0300_0000, 0x0300_0100, 4, 0);
    board.write(u8, halt_address, .nonsequential, 0x00);

    try expectEqual(1, try idlesUntilResumed(&board));

    try expectEqual(4 * (1 + 1) + 1 + 1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
}

const dma_at_vertical_blank = 0x1000;
const dma_at_horizontal_blank = 0x2000;
const dma_at_video_capture = 0x3000;
const dma_repeating = 0x0200;

// NBA hw-test, ppu/status-irq-dma.
test "the CPU's first access to begin later than two cycles after a channel's display signal waits for its transfer" {
    const cases = [_]struct { usize, u16, u64 }{
        .{ 0, dma_at_vertical_blank, 160 * 1232 },
        .{ 0, dma_at_horizontal_blank, 1007 },
        .{ 3, dma_at_video_capture, (228 + 2) * 1232 + 3 },
    };
    for (cases) |case| {
        const channel, const start, const signal_cycle = case;
        var board: Board = .powerOn(&zeroed_bios, &.{});
        board.store(u16, 0x0300_0000, 0x1234);
        startTransfer(&board, channel, 0x0300_0000, 0x0300_0100, 1, start);

        while (board.cycles < signal_cycle) board.internal();
        try expectEqual(1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
        try expectEqual(1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
        try expectEqual(0, board.load(u16, 0x0300_0100));

        try expectEqual(1 + (1 + 1) + 1 + 1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
        try expectEqual(0x1234, board.load(u16, 0x0300_0100));
    }
}

test "a repeating channel set to horizontal blank runs its transfer on each of a frame's 160 visible lines" {
    const source_fixed = 0x0100;
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.store(u16, 0x0300_0000, 0x1234);
    startTransfer(&board, 0, 0x0300_0000, 0x0200_0000, 1, dma_at_horizontal_blank | dma_repeating | source_fixed);

    for (0..228 * 1232) |_| board.internal();

    try expectEqual(.{ 0x1234, 0 }, .{ board.load(u16, 0x0200_0000 + 2 * 159), board.load(u16, 0x0200_0000 + 2 * 160) });
}

const display_control_address = 0x0400_0000;
const palette_address = 0x0500_0000;
const video_ram_address = 0x0600_0000;
const object_attributes_address = 0x0700_0000;

test "palette RAM, video RAM and object attribute memory are separate memories, read back at every width" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.write(u32, palette_address, .nonsequential, 0x4433_2211);
    board.write(u32, video_ram_address, .nonsequential, 0x8877_6655);
    board.write(u32, object_attributes_address, .nonsequential, 0xCCBB_AA99);

    try expectEqual(0x4433_2211, board.read(u32, palette_address, .nonsequential));
    try expectEqual(0x8877, board.read(u16, video_ram_address + 2, .nonsequential));
    try expectEqual(0xAA, board.read(u8, object_attributes_address + 1, .nonsequential));
}

test "each video memory repeats through its whole region" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.write(u32, 0x05FF_FFFC, .nonsequential, 0x4433_2211);
    board.write(u32, 0x06FF_7FFC, .nonsequential, 0x8877_6655);
    board.write(u32, 0x07FF_FFFC, .nonsequential, 0xCCBB_AA99);

    try expectEqual(0x4433_2211, board.read(u32, palette_address + 0x3FC, .nonsequential));
    try expectEqual(0x8877_6655, board.read(u32, video_ram_address + 0x1_7FFC, .nonsequential));
    try expectEqual(0xCCBB_AA99, board.read(u32, object_attributes_address + 0x3FC, .nonsequential));
}

// GBATEK, "Writing 8bit Data to Video Memory"; alyosha-tas gba-tests, memory/PAL_8_bit_writes and memory/VRAM_8_bit_writes.
test "a byte written to palette RAM or video RAM lands on both bytes of its halfword, and one written to object attribute memory is dropped" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.write(u8, palette_address + 1, .nonsequential, 0xAB);
    board.write(u8, video_ram_address, .nonsequential, 0xCD);
    board.write(u8, object_attributes_address, .nonsequential, 0xEF);

    try expectEqual(0xABAB, board.read(u16, palette_address, .nonsequential));
    try expectEqual(0xCDCD, board.read(u16, video_ram_address, .nonsequential));
    try expectEqual(0x0000, board.read(u16, object_attributes_address, .nonsequential));
}

test "a 16-bit or 8-bit read from palette RAM or video RAM leaves its whole halfword on both halves of the bus" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.store(u32, palette_address, 0x4433_2211);
    board.store(u32, video_ram_address, 0x8877_6655);

    _ = board.read(u16, palette_address + 2, .nonsequential);
    try expectEqual(0x4433_4433, board.read(u32, 0x1000_0000, .nonsequential));
    _ = board.read(u8, video_ram_address + 3, .nonsequential);
    try expectEqual(0x8877_8877, board.read(u32, 0x1000_0000, .nonsequential));
}

test "a 32-bit read from palette RAM or video RAM leaves the whole word on the bus" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.store(u32, palette_address, 0x4433_2211);
    board.store(u32, video_ram_address, 0x8877_6655);

    _ = board.read(u32, palette_address, .nonsequential);
    try expectEqual(0x4433_2211, board.read(u32, 0x1000_0000, .nonsequential));
    _ = board.read(u32, video_ram_address, .nonsequential);
    try expectEqual(0x8877_6655, board.read(u32, 0x1000_0000, .nonsequential));
}

// alyosha-tas gba-tests, Bus/DMA_OAM_Bus.
test "a read from object attribute memory leaves its whole word on the bus at any width" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.store(u32, object_attributes_address, 0x4433_2211);
    board.store(u32, object_attributes_address + 4, 0x8877_6655);

    _ = board.read(u8, object_attributes_address + 3, .nonsequential);
    try expectEqual(0x4433_2211, board.read(u32, 0x1000_0000, .nonsequential));
    _ = board.read(u16, object_attributes_address + 6, .nonsequential);
    try expectEqual(0x8877_6655, board.read(u32, 0x1000_0000, .nonsequential));
    _ = board.read(u32, object_attributes_address, .nonsequential);
    try expectEqual(0x4433_2211, board.read(u32, 0x1000_0000, .nonsequential));
}

test "the display control register reads back what was written, a byte at a time too" {
    var board = executingBios();

    board.write(u16, display_control_address, .nonsequential, 0xFFFF);
    try expectEqual(0xFFFF, board.read(u16, display_control_address, .nonsequential));
    board.write(u8, display_control_address + 1, .nonsequential, 0x12);
    try expectEqual(0x12FF, board.read(u16, display_control_address, .nonsequential));
    try expectEqual(0x12, board.read(u8, display_control_address + 1, .nonsequential));
}

// GBATEK, "LCD I/O Display Control".
test "bit 3 of the display control register changes only while the CPU fetches from the BIOS" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    _ = board.fetch(u32, 0x0300_0000, .nonsequential);
    board.write(u16, display_control_address, .nonsequential, 0xFFFF);
    try expectEqual(0xFFF7, board.read(u16, display_control_address, .nonsequential));
    _ = board.fetch(u32, 0x0000_0000, .nonsequential);
    board.write(u16, display_control_address, .nonsequential, 0xFFFF);
    try expectEqual(0xFFFF, board.read(u16, display_control_address, .nonsequential));
    _ = board.fetch(u32, 0x0300_0000, .nonsequential);
    board.write(u16, display_control_address, .nonsequential, 0x0000);
    try expectEqual(0x0008, board.read(u16, display_control_address, .nonsequential));
}

// NanoBoyAdvance hw-test, "vram-mirror".
test "the display control's mode reaches video RAM: 0x18000 repeats the object tiles in mode 0 and reads zero in mode 3" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u32, video_ram_address + 0x1_0000, .nonsequential, 0x4433_2211);

    try expectEqual(0x4433_2211, board.read(u32, video_ram_address + 0x1_8000, .nonsequential));
    board.write(u16, display_control_address, .nonsequential, 3);
    try expectEqual(0, board.read(u32, video_ram_address + 0x1_8000, .nonsequential));
    try expectEqual(0x4433_2211, board.read(u32, video_ram_address + 0x1_0000, .nonsequential));
}

const display_status_address = 0x0400_0004;
const vertical_count_address = 0x0400_0006;

test "the display status register keeps its enables and compare value, a byte at a time too" {
    var board: Board = .powerOn(&zeroed_bios, &.{});

    board.write(u16, display_status_address, .nonsequential, 0xFFFF);
    try expectEqual(0xFF38, board.read(u16, display_status_address, .nonsequential) & 0xFFF8);
    board.write(u8, display_status_address + 1, .nonsequential, 0x12);
    try expectEqual(0x1238, board.read(u16, display_status_address, .nonsequential) & 0xFFF8);
    try expectEqual(0x12, board.read(u8, display_status_address + 1, .nonsequential));
}

test "the vertical count register reads the display's line, and a write to it changes nothing" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    try expectEqual(0, board.read(u16, vertical_count_address, .nonsequential));
    for (0..1232) |_| board.internal();

    try expectEqual(1, board.read(u16, vertical_count_address, .nonsequential));
    board.write(u16, vertical_count_address, .nonsequential, 0x00FF);
    try expectEqual(1, board.read(u16, vertical_count_address, .nonsequential));
}

// NanoBoyAdvance hw-test, "ppu/status-irq-dma".
test "each video interrupt sets its own interrupt flag, readable two cycles after its status flag" {
    const cases = [_]struct { u16, u16, u16, u64 }{
        .{ 0xFF08, 0x0001, 0x0001, 160 * 1232 },
        .{ 0xFF10, 0x0002, 0x0002, 1007 },
        .{ 0x0320, 0x0004, 0x0004, 3 * 1232 + 1 },
    };
    for (cases) |case| {
        const display_status, const status_flag, const interrupt_flag, const cycle_status_flag_rises = case;
        var board: Board = .powerOn(&zeroed_bios, &.{});
        while (board.cycles < cycle_status_flag_rises - 3) board.internal();
        board.write(u16, display_status_address, .nonsequential, display_status);

        try expectEqual(0, board.read(u16, display_status_address, .nonsequential) & status_flag);
        try expectEqual(status_flag, board.read(u16, display_status_address, .nonsequential) & status_flag);
        try expectEqual(0, board.read(u16, interrupt_flags_address, .nonsequential));
        try expectEqual(interrupt_flag, board.read(u16, interrupt_flags_address, .nonsequential));
    }
}

test "the key input register reads the keypad, and a write to it changes nothing" {
    const key_input_address = 0x0400_0130;
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.keypad.held = .{ .a = true };

    try expectEqual(0x03FE, board.read(u16, key_input_address, .nonsequential));
    board.write(u16, key_input_address, .nonsequential, 0x0000);
    try expectEqual(0x03FE, board.read(u16, key_input_address, .nonsequential));
}
