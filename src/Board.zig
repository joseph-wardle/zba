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
wait_control: WaitControl,
on_board_ram: [256 * 1024]u8,
on_chip_ram: [32 * 1024]u8,

const bios_size = 16 * 1024;

pub fn powerOn(bios: *const [bios_size]u8, rom: []const u8) Board {
    return .{
        .cycles = 0,
        .bios = bios,
        .executing_bios = false,
        .bios_latch = 0,
        .rom = rom,
        .cartridge_mid_burst = false,
        .bus_latch = 0,
        .wait_control = @fromBackingInt(0),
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
    board.timeAccess(Data, aligned, access);
    const data = board.load(Data, aligned);
    if (Region.of(aligned) == .bios) board.bios_latch = board.biosOutput(aligned);
    board.bus_latch = board.busAfterRead(Data, aligned, data);
    return data;
}

pub fn write(board: *Board, comptime Data: type, address: u32, access: Cpu.Access, value: Data) void {
    const aligned = alignedFor(Data, address);
    board.timeAccess(Data, aligned, access);
    board.store(Data, aligned, value);
    board.bus_latch = onEveryLane(Data, value);
}

pub fn lock(_: *Board) void {}

pub fn unlock(_: *Board) void {}

pub fn internal(board: *Board) void {
    board.tick();
    board.cartridge_mid_burst = false;
}

pub fn interruptRequested(_: *const Board) bool {
    return false;
}

fn tick(board: *Board) void {
    board.cycles += 1;
}

fn alignedFor(comptime Data: type, address: u32) u32 {
    return address & ~@as(u32, @sizeOf(Data) - 1);
}

fn timeAccess(board: *Board, comptime Data: type, aligned: u32, access: Cpu.Access) void {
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

// GBATEK, "GBA System Control", WAITCNT.
const WaitControl = packed struct(u16) {
    save_memory: u2,
    rom_0: RomWaits,
    rom_1: RomWaits,
    rom_2: RomWaits,
    clock_output: u2,
    unused: u1,
    prefetch_enabled: bool,
    cartridge_is_cgb: bool,

    const RomWaits = packed struct(u3) { first_access: u2, second_access: u1 };
};

const rom_range_size = 32 * 1024 * 1024;
const rom_burst_size = 128 * 1024;
const first_access_cycles = [4]u32{ 5, 4, 3, 9 };
const second_access_cycles = [3][2]u32{ .{ 3, 2 }, .{ 5, 2 }, .{ 9, 2 } };

// GBATEK, "GBA Memory Map" and "GBA System Control".
fn accessCycles(board: *const Board, comptime Data: type, aligned: u32, access: Cpu.Access) u32 {
    return switch (Region.of(aligned)) {
        .on_board_ram => if (Data == u32) 6 else 3,
        .palette_ram, .video_ram => if (Data == u32) 2 else 1,
        .save_memory => first_access_cycles[board.wait_control.save_memory],
        .bios, .on_chip_ram, .io, .object_attributes, .unused => 1,
        .rom => {
            const continues_burst = access == .sequential and board.cartridge_mid_burst and aligned % rom_burst_size != 0;
            const range = (aligned - 0x0800_0000) / rom_range_size;
            const waits = switch (range) {
                0 => board.wait_control.rom_0,
                1 => board.wait_control.rom_1,
                else => board.wait_control.rom_2,
            };
            const sequential_cycles = second_access_cycles[range][waits.second_access];
            const opening_cycles = if (continues_burst) sequential_cycles else first_access_cycles[waits.first_access];
            return if (Data == u32) opening_cycles + sequential_cycles else opening_cycles;
        },
    };
}

fn load(board: *const Board, comptime Data: type, aligned: u32) Data {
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
        .rom => {
            var bytes: [@sizeOf(Data)]u8 = undefined;
            for (&bytes, aligned % rom_range_size..) |*byte, offset| byte.* = board.romByte(offset);
            return std.mem.readInt(Data, &bytes, .little);
        },
        .palette_ram, .video_ram, .object_attributes, .save_memory, .unused => @truncate(board.bus_latch >> laneShift(aligned)),
    };
}

// GBATEK, "GBA Unpredictable Things", reading from BIOS memory.
fn biosOutput(board: *const Board, aligned: u32) u32 {
    if (!board.executing_bios) return board.bios_latch;
    return std.mem.readInt(u32, board.bios[alignedFor(u32, aligned)..][0..4], .little);
}

// GBATEK, "GBA Unpredictable Things", reading from GamePak ROM when no cartridge is inserted.
fn romByte(board: *const Board, offset: usize) u8 {
    if (offset < board.rom.len) return board.rom[offset];
    const address_lines: u16 = @truncate(offset / 2);
    return @truncate(address_lines >> @intCast(8 * (offset & 1)));
}

// GBATEK, "GBA Unpredictable Things", reading from unused memory.
fn busAfterRead(board: *const Board, comptime Data: type, aligned: u32, data: Data) u32 {
    return switch (Region.of(aligned)) {
        .on_board_ram, .rom => if (Data == u32) data else onEveryLane(u16, board.load(u16, alignedFor(u16, aligned))),
        .on_chip_ram, .io => {
            const read_lanes = @as(u32, std.math.maxInt(Data)) << laneShift(aligned);
            return (board.bus_latch & ~read_lanes) | (@as(u32, data) << laneShift(aligned));
        },
        .bios => board.biosOutput(aligned),
        .palette_ram, .video_ram, .object_attributes, .save_memory, .unused => board.bus_latch,
    };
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
        .bios, .palette_ram, .video_ram, .object_attributes, .rom, .save_memory, .unused => {},
    }
}

// GBATEK, "GBA I/O Map"; "GBA Unpredictable Things" for the unused half beside a readable register.
const Register = enum(u10) {
    display_control = 0x000,
    green_swap = 0x002,
    display_status = 0x004,
    vertical_count = 0x006,
    background_0_control = 0x008,
    background_1_control = 0x00A,
    background_2_control = 0x00C,
    background_3_control = 0x00E,
    background_0_scroll_x = 0x010,
    background_0_scroll_y = 0x012,
    background_1_scroll_x = 0x014,
    background_1_scroll_y = 0x016,
    background_2_scroll_x = 0x018,
    background_2_scroll_y = 0x01A,
    background_3_scroll_x = 0x01C,
    background_3_scroll_y = 0x01E,
    background_2_matrix_a = 0x020,
    background_2_matrix_b = 0x022,
    background_2_matrix_c = 0x024,
    background_2_matrix_d = 0x026,
    background_2_reference_x_low = 0x028,
    background_2_reference_x_high = 0x02A,
    background_2_reference_y_low = 0x02C,
    background_2_reference_y_high = 0x02E,
    background_3_matrix_a = 0x030,
    background_3_matrix_b = 0x032,
    background_3_matrix_c = 0x034,
    background_3_matrix_d = 0x036,
    background_3_reference_x_low = 0x038,
    background_3_reference_x_high = 0x03A,
    background_3_reference_y_low = 0x03C,
    background_3_reference_y_high = 0x03E,
    window_0_horizontal = 0x040,
    window_1_horizontal = 0x042,
    window_0_vertical = 0x044,
    window_1_vertical = 0x046,
    window_inside = 0x048,
    window_outside = 0x04A,
    mosaic = 0x04C,
    blend_control = 0x050,
    blend_alpha = 0x052,
    blend_brightness = 0x054,
    sound_1_sweep = 0x060,
    sound_1_envelope = 0x062,
    sound_1_frequency = 0x064,
    sound_2_envelope = 0x068,
    sound_2_frequency = 0x06C,
    sound_3_enable = 0x070,
    sound_3_volume = 0x072,
    sound_3_frequency = 0x074,
    sound_4_envelope = 0x078,
    sound_4_frequency = 0x07C,
    sound_volume = 0x080,
    sound_mixing = 0x082,
    sound_enable = 0x084,
    sound_bias = 0x088,
    wave_ram_0 = 0x090,
    wave_ram_1 = 0x092,
    wave_ram_2 = 0x094,
    wave_ram_3 = 0x096,
    wave_ram_4 = 0x098,
    wave_ram_5 = 0x09A,
    wave_ram_6 = 0x09C,
    wave_ram_7 = 0x09E,
    sound_fifo_a_low = 0x0A0,
    sound_fifo_a_high = 0x0A2,
    sound_fifo_b_low = 0x0A4,
    sound_fifo_b_high = 0x0A6,
    dma_0_source_low = 0x0B0,
    dma_0_source_high = 0x0B2,
    dma_0_destination_low = 0x0B4,
    dma_0_destination_high = 0x0B6,
    dma_0_count = 0x0B8,
    dma_0_control = 0x0BA,
    dma_1_source_low = 0x0BC,
    dma_1_source_high = 0x0BE,
    dma_1_destination_low = 0x0C0,
    dma_1_destination_high = 0x0C2,
    dma_1_count = 0x0C4,
    dma_1_control = 0x0C6,
    dma_2_source_low = 0x0C8,
    dma_2_source_high = 0x0CA,
    dma_2_destination_low = 0x0CC,
    dma_2_destination_high = 0x0CE,
    dma_2_count = 0x0D0,
    dma_2_control = 0x0D2,
    dma_3_source_low = 0x0D4,
    dma_3_source_high = 0x0D6,
    dma_3_destination_low = 0x0D8,
    dma_3_destination_high = 0x0DA,
    dma_3_count = 0x0DC,
    dma_3_control = 0x0DE,
    timer_0_counter = 0x100,
    timer_0_control = 0x102,
    timer_1_counter = 0x104,
    timer_1_control = 0x106,
    timer_2_counter = 0x108,
    timer_2_control = 0x10A,
    timer_3_counter = 0x10C,
    timer_3_control = 0x10E,
    serial_data_0 = 0x120,
    serial_data_1 = 0x122,
    serial_data_2 = 0x124,
    serial_data_3 = 0x126,
    serial_control = 0x128,
    serial_send = 0x12A,
    key_input = 0x130,
    key_control = 0x132,
    serial_mode = 0x134,
    joybus_control = 0x140,
    joybus_receive_low = 0x150,
    joybus_receive_high = 0x152,
    joybus_transmit_low = 0x154,
    joybus_transmit_high = 0x156,
    joybus_status = 0x158,
    interrupt_enable = 0x200,
    interrupt_flags = 0x202,
    wait_control = 0x204,
    beside_wait_control = 0x206,
    interrupt_master_enable = 0x208,
    post_boot_and_halt = 0x300,
    _,

    fn at(aligned: u32) Register {
        return @fromBackingInt(@as(u10, @truncate(aligned)));
    }
};

fn readRegister(board: *const Board, aligned: u32) u16 {
    return switch (Register.at(aligned)) {
        .wait_control => @backingInt(board.wait_control),
        .beside_wait_control => 0,
        .display_control,
        .green_swap,
        .display_status,
        .vertical_count,
        .background_0_control,
        .background_1_control,
        .background_2_control,
        .background_3_control,
        .background_0_scroll_x,
        .background_0_scroll_y,
        .background_1_scroll_x,
        .background_1_scroll_y,
        .background_2_scroll_x,
        .background_2_scroll_y,
        .background_3_scroll_x,
        .background_3_scroll_y,
        .background_2_matrix_a,
        .background_2_matrix_b,
        .background_2_matrix_c,
        .background_2_matrix_d,
        .background_2_reference_x_low,
        .background_2_reference_x_high,
        .background_2_reference_y_low,
        .background_2_reference_y_high,
        .background_3_matrix_a,
        .background_3_matrix_b,
        .background_3_matrix_c,
        .background_3_matrix_d,
        .background_3_reference_x_low,
        .background_3_reference_x_high,
        .background_3_reference_y_low,
        .background_3_reference_y_high,
        .window_0_horizontal,
        .window_1_horizontal,
        .window_0_vertical,
        .window_1_vertical,
        .window_inside,
        .window_outside,
        .mosaic,
        .blend_control,
        .blend_alpha,
        .blend_brightness,
        .sound_1_sweep,
        .sound_1_envelope,
        .sound_1_frequency,
        .sound_2_envelope,
        .sound_2_frequency,
        .sound_3_enable,
        .sound_3_volume,
        .sound_3_frequency,
        .sound_4_envelope,
        .sound_4_frequency,
        .sound_volume,
        .sound_mixing,
        .sound_enable,
        .sound_bias,
        .wave_ram_0,
        .wave_ram_1,
        .wave_ram_2,
        .wave_ram_3,
        .wave_ram_4,
        .wave_ram_5,
        .wave_ram_6,
        .wave_ram_7,
        .sound_fifo_a_low,
        .sound_fifo_a_high,
        .sound_fifo_b_low,
        .sound_fifo_b_high,
        .dma_0_source_low,
        .dma_0_source_high,
        .dma_0_destination_low,
        .dma_0_destination_high,
        .dma_0_count,
        .dma_0_control,
        .dma_1_source_low,
        .dma_1_source_high,
        .dma_1_destination_low,
        .dma_1_destination_high,
        .dma_1_count,
        .dma_1_control,
        .dma_2_source_low,
        .dma_2_source_high,
        .dma_2_destination_low,
        .dma_2_destination_high,
        .dma_2_count,
        .dma_2_control,
        .dma_3_source_low,
        .dma_3_source_high,
        .dma_3_destination_low,
        .dma_3_destination_high,
        .dma_3_count,
        .dma_3_control,
        .timer_0_counter,
        .timer_0_control,
        .timer_1_counter,
        .timer_1_control,
        .timer_2_counter,
        .timer_2_control,
        .timer_3_counter,
        .timer_3_control,
        .serial_data_0,
        .serial_data_1,
        .serial_data_2,
        .serial_data_3,
        .serial_control,
        .serial_send,
        .key_input,
        .key_control,
        .serial_mode,
        .joybus_control,
        .joybus_receive_low,
        .joybus_receive_high,
        .joybus_transmit_low,
        .joybus_transmit_high,
        .joybus_status,
        .interrupt_enable,
        .interrupt_flags,
        .interrupt_master_enable,
        .post_boot_and_halt,
        _,
        => @truncate(board.bus_latch >> laneShift(aligned)),
    };
}

fn writeRegister(board: *Board, aligned: u32, value: u16, mask: u16) void {
    switch (Register.at(aligned)) {
        .wait_control => {
            const kept = @backingInt(board.wait_control);
            board.wait_control = @fromBackingInt((kept & ~mask) | (value & mask));
            board.wait_control.unused = 0;
            board.wait_control.cartridge_is_cgb = false;
        },
        .beside_wait_control,
        .display_control,
        .green_swap,
        .display_status,
        .vertical_count,
        .background_0_control,
        .background_1_control,
        .background_2_control,
        .background_3_control,
        .background_0_scroll_x,
        .background_0_scroll_y,
        .background_1_scroll_x,
        .background_1_scroll_y,
        .background_2_scroll_x,
        .background_2_scroll_y,
        .background_3_scroll_x,
        .background_3_scroll_y,
        .background_2_matrix_a,
        .background_2_matrix_b,
        .background_2_matrix_c,
        .background_2_matrix_d,
        .background_2_reference_x_low,
        .background_2_reference_x_high,
        .background_2_reference_y_low,
        .background_2_reference_y_high,
        .background_3_matrix_a,
        .background_3_matrix_b,
        .background_3_matrix_c,
        .background_3_matrix_d,
        .background_3_reference_x_low,
        .background_3_reference_x_high,
        .background_3_reference_y_low,
        .background_3_reference_y_high,
        .window_0_horizontal,
        .window_1_horizontal,
        .window_0_vertical,
        .window_1_vertical,
        .window_inside,
        .window_outside,
        .mosaic,
        .blend_control,
        .blend_alpha,
        .blend_brightness,
        .sound_1_sweep,
        .sound_1_envelope,
        .sound_1_frequency,
        .sound_2_envelope,
        .sound_2_frequency,
        .sound_3_enable,
        .sound_3_volume,
        .sound_3_frequency,
        .sound_4_envelope,
        .sound_4_frequency,
        .sound_volume,
        .sound_mixing,
        .sound_enable,
        .sound_bias,
        .wave_ram_0,
        .wave_ram_1,
        .wave_ram_2,
        .wave_ram_3,
        .wave_ram_4,
        .wave_ram_5,
        .wave_ram_6,
        .wave_ram_7,
        .sound_fifo_a_low,
        .sound_fifo_a_high,
        .sound_fifo_b_low,
        .sound_fifo_b_high,
        .dma_0_source_low,
        .dma_0_source_high,
        .dma_0_destination_low,
        .dma_0_destination_high,
        .dma_0_count,
        .dma_0_control,
        .dma_1_source_low,
        .dma_1_source_high,
        .dma_1_destination_low,
        .dma_1_destination_high,
        .dma_1_count,
        .dma_1_control,
        .dma_2_source_low,
        .dma_2_source_high,
        .dma_2_destination_low,
        .dma_2_destination_high,
        .dma_2_count,
        .dma_2_control,
        .dma_3_source_low,
        .dma_3_source_high,
        .dma_3_destination_low,
        .dma_3_destination_high,
        .dma_3_count,
        .dma_3_control,
        .timer_0_counter,
        .timer_0_control,
        .timer_1_counter,
        .timer_1_control,
        .timer_2_counter,
        .timer_2_control,
        .timer_3_counter,
        .timer_3_control,
        .serial_data_0,
        .serial_data_1,
        .serial_data_2,
        .serial_data_3,
        .serial_control,
        .serial_send,
        .key_input,
        .key_control,
        .serial_mode,
        .joybus_control,
        .joybus_receive_low,
        .joybus_receive_high,
        .joybus_transmit_low,
        .joybus_transmit_high,
        .joybus_status,
        .interrupt_enable,
        .interrupt_flags,
        .interrupt_master_enable,
        .post_boot_and_halt,
        _,
        => {},
    }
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

test "the board never requests an interrupt" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u16, 0x0400_0200, .nonsequential, 0xFFFF);
    board.write(u16, 0x0400_0202, .nonsequential, 0xFFFF);
    board.write(u16, 0x0400_0208, .nonsequential, 0x0001);

    try expectEqual(false, board.interruptRequested());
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

test "an access to any other region ends a cartridge burst" {
    for ([_]u32{ 0x0000_0000, 0x0200_0000, 0x0300_0000, 0x0400_0000, 0x0500_0000, 0x0E00_0000, 0x1000_0000 }) |elsewhere| {
        var board: Board = .powerOn(&zeroed_bios, &.{});
        _ = board.read(u16, 0x0800_0000, .nonsequential);
        _ = board.read(u16, elsewhere, .nonsequential);

        try expectEqual(5, cyclesOf(&board, u16, 0x0800_0002, .sequential));
    }
}

test "a ROM access at the start of a 128 KB block is timed as nonsequential" {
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
    _ = board.read(u32, 0x0804_0000, .sequential);
    try expectEqual(22, board.cycles - before);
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

    for ([_]u32{ 0x0400_0000, 0x0400_0200, 0x0400_0208, 0x0400_0300, 0x0400_020C, 0x0400_03FC }) |address| {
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

test "the prefetch enable bit is stored, and ROM is still timed as with prefetch disabled" {
    var board: Board = .powerOn(&zeroed_bios, &.{});
    board.write(u16, wait_control_address, .nonsequential, 0x4000);

    _ = board.read(u16, 0x0800_0000, .nonsequential);
    board.internal();

    try expectEqual(5, cyclesOf(&board, u16, 0x0800_0002, .sequential));
    try expectEqual(0x4000, board.read(u16, wait_control_address, .nonsequential));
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
