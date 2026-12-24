const std = @import("std");
const Cpu = @import("Cpu.zig");
const CartridgeBus = @import("CartridgeBus.zig");
const Timers = @import("Timers.zig");
const Interrupts = @import("Interrupts.zig");
const Dma = @import("Dma.zig");
const Ppu = @import("Ppu.zig");
const Keypad = @import("Keypad.zig");
const Serial = @import("Serial.zig");
const Apu = @import("Apu.zig");
const SaveMemory = @import("SaveMemory.zig");
const Trace = @import("Trace.zig");
const Board = @This();

cycles: u64,
bios: *const [bios_size]u8,
executing_bios: bool,
bios_latch: u32,
rom: []const u8,
save_memory: SaveMemory,
cartridge_bus: CartridgeBus,
bus_latch: u32,
on_chip_ram_latch: u32,
locked: bool,
timers: Timers,
interrupts: Interrupts,
dma: Dma,
ppu: Ppu,
keypad: Keypad,
serial: Serial,
apu: Apu,
post_boot_flag: bool,
power: Power,
trace: ?*Trace,
on_board_ram: [256 * 1024]u8,
on_chip_ram: [32 * 1024]u8,

pub const bios_size = 16 * 1024;

const Power = enum { running, halted, stopped };

pub fn powerOn(bios: *const [bios_size]u8, rom: []const u8, save_chip: SaveMemory.Kind) Board {
    return .{
        .cycles = 0,
        .bios = bios,
        .executing_bios = false,
        .bios_latch = 0,
        .rom = rom,
        .save_memory = .powerOn(save_chip),
        .cartridge_bus = .powerOn(),
        .bus_latch = 0,
        .on_chip_ram_latch = 0,
        .locked = false,
        .timers = .powerOn(),
        .interrupts = .powerOn(),
        .dma = .powerOn(),
        .ppu = .powerOn(),
        .keypad = .powerOn(),
        .serial = .powerOn(),
        .apu = .powerOn(),
        .post_boot_flag = false,
        .power = .running,
        .trace = null,
        .on_board_ram = @splat(0),
        .on_chip_ram = @splat(0),
    };
}

pub fn fetch(board: *Board, comptime Word: type, address: u32, access: Cpu.Access) Word {
    board.executing_bios = Region.of(address) == .bios;
    const opcode = board.readAs(.opcode, Word, address, access);
    board.record(.{ .bus_access = .{ .by = .cpu, .kind = .opcode_fetch, .address = address, .width = @bitSizeOf(Word), .value = opcode, .access = access } });
    return opcode;
}

pub fn read(board: *Board, comptime Data: type, address: u32, access: Cpu.Access) Data {
    const data = board.readAs(.data, Data, address, access);
    board.record(.{ .bus_access = .{ .by = .cpu, .kind = .read, .address = address, .width = @bitSizeOf(Data), .value = data, .access = access } });
    return data;
}

// GBATEK, "GBA Unpredictable Things", accessing SRAM area by 16bit/32bit.
fn readAs(board: *Board, kind: CartridgeBus.Kind, comptime Data: type, address: u32, access: Cpu.Access) Data {
    board.timeAccess(kind, Data, address, access);
    if (Region.of(address) == .save_memory) return @truncate(onEveryLane(u8, board.completeRead(u8, address)));
    return board.completeRead(Data, alignedFor(Data, address));
}

// GBATEK, "GBA Unpredictable Things", accessing SRAM area by 16bit/32bit.
pub fn write(board: *Board, comptime Data: type, address: u32, access: Cpu.Access, value: Data) void {
    board.timeAccess(.data, Data, address, access);
    board.record(.{ .bus_access = .{ .by = .cpu, .kind = .write, .address = address, .width = @bitSizeOf(Data), .value = value, .access = access } });
    if (Region.of(address) == .save_memory) {
        board.save_memory.write(address, @truncate(value >> @intCast(8 * (address % @sizeOf(Data)))));
        board.bus_latch = onEveryLane(Data, value);
        return;
    }
    board.completeWrite(Data, alignedFor(Data, address), value);
}

pub fn lock(board: *Board) void {
    board.locked = true;
}

pub fn unlock(board: *Board) void {
    board.locked = false;
}

pub fn internal(board: *Board) void {
    board.interrupts.cpuCycleBegins();
    board.freeCycle();
}

pub fn interruptRequested(board: *const Board) bool {
    return board.interrupts.seenByCpu();
}

pub fn stepHalted(board: *Board) void {
    std.debug.assert(board.power == .halted);
    board.freeCycle();
    if (board.interrupts.wakes()) {
        board.freeCycle();
        board.power = .running;
    }
}

// GBATEK, "BIOS Halt Functions": the keypad, the Game Pak or the serial input line ends stop, and nothing here drives the last two.
pub fn stepStopped(board: *Board) void {
    std.debug.assert(board.power == .stopped);
    const enabled: Interrupts.Sources = @fromBackingInt(board.interrupts.enabled());
    if (enabled.keypad and board.keypad.requests()) board.power = .running;
}

pub fn record(board: *const Board, event: Trace.Event) void {
    if (board.trace) |trace| trace.record(board.cycles, event);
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
    if (board.transferWaits()) {
        board.cartridge_bus.keepDataBurst(1);
        return;
    }
    switch (board.dma.endCycle()) {
        .nothing => {},
        .load => |unit| {
            const data = switch (unit.width) {
                .halfword => board.completeRead(u16, unit.address),
                .word => board.completeRead(u32, unit.address),
            };
            board.record(.{ .bus_access = .{ .by = .{ .transfer = unit.channel }, .kind = .read, .address = unit.address, .width = unit.width.bits(), .value = data, .access = unit.access } });
            board.dma.keep(data);
        },
        .store => |unit| {
            board.record(.{ .bus_access = .{ .by = .{ .transfer = unit.channel }, .kind = .write, .address = unit.address, .width = unit.width.bits(), .value = unit.data, .access = unit.access } });
            switch (unit.width) {
                .halfword => board.completeWrite(u16, unit.address, @truncate(unit.data)),
                .word => board.completeWrite(u32, unit.address, unit.data),
            }
        },
    }
}

fn tick(board: *Board) void {
    const timers = board.timers.tick(board.cycles);
    const refills_wanted = board.apu.tick(timers.overflowed);
    const video = board.ppu.tick();
    const dma_interrupts = board.dma.tick(video.dma_signal, refills_wanted, board.transferWaits());
    const raised: Interrupts.Sources = .{
        .vertical_blank = video.interrupts.vertical_blank,
        .horizontal_blank = video.interrupts.horizontal_blank,
        .vertical_count_match = video.interrupts.vertical_count_match,
        .timers = timers.interrupts,
        .dma = dma_interrupts,
        .serial = board.serial.tick(),
        .keypad = board.keypad.tick(),
    };
    board.interrupts.tick(raised);
    board.cartridge_bus.tick();
    board.save_memory.tick();
    board.cycles += 1;
    if (@backingInt(raised) != 0) board.record(.{ .interrupts_raised = raised });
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

fn timeAccess(board: *Board, kind: CartridgeBus.Kind, comptime Data: type, address: u32, access: Cpu.Access) void {
    board.interrupts.cpuCycleBegins();
    while (board.dma.holdsBus() and !board.locked) board.freeCycle();
    const cycles = board.beginAccess(kind, Data, address, access);
    for (0..cycles) |_| {
        board.tick();
        while (board.displayUsedMemoryAt(address)) {
            board.cartridge_bus.keepDataBurst(1);
            board.tick();
        }
    }
}

// NanoBoyAdvance hw-test, "ppu/ram-access-timing".
fn displayUsedMemoryAt(board: *const Board, address: u32) bool {
    return switch (Region.of(address)) {
        .palette_ram => board.ppu.usedPalette(),
        .video_ram => board.ppu.usedVideoRam(address),
        .object_attributes => board.ppu.usedObjectAttributes(),
        else => false,
    };
}

fn transferWaits(board: *const Board) bool {
    const address = board.dma.addressInFlight() orelse return false;
    return board.displayUsedMemoryAt(address);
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
    if (Region.of(aligned) == .rom) return board.completeRomRead(Data, board.cartridge_bus.answeredFrom(Data));
    const data = switch (Region.of(aligned)) {
        .save_memory => @as(Data, @truncate(onEveryLane(u8, board.save_memory.read(aligned)))),
        else => board.load(Data, aligned),
    };
    if (Region.of(aligned) == .bios) board.bios_latch = board.biosOutput(aligned);
    if (Region.of(aligned) == .on_chip_ram) board.on_chip_ram_latch = withLanesRead(board.on_chip_ram_latch, Data, aligned, data);
    board.bus_latch = board.busAfterRead(Data, aligned, data);
    return data;
}

fn completeRomRead(board: *Board, comptime Data: type, address: u32) Data {
    const low = board.readRomHalfword(alignedFor(u16, address));
    if (Data != u32) {
        board.bus_latch = onEveryLane(u16, low);
        return @truncate(low >> @intCast(8 * (address & 1)));
    }
    board.bus_latch = @as(u32, board.readRomHalfword(address + 2)) << 16 | low;
    return board.bus_latch;
}

fn readRomHalfword(board: *Board, address: u32) u16 {
    const halfword = board.romData(u16, address);
    if (board.reachesSerialChip(address)) _ = board.save_memory.readBit();
    return halfword;
}

fn completeWrite(board: *Board, comptime Data: type, aligned: u32, value: Data) void {
    board.store(Data, aligned, value);
    board.bus_latch = onEveryLane(Data, value);
    if (Region.of(aligned) == .on_chip_ram) board.on_chip_ram_latch = board.bus_latch;
}

pub fn load(board: *const Board, comptime Data: type, address: u32) Data {
    const aligned = alignedFor(Data, address);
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
        .save_memory => @truncate(onEveryLane(u8, board.save_memory.load(address))),
        .unused => @truncate(board.bus_latch >> laneShift(aligned)),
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
    for (&bytes, address % CartridgeBus.rom_range_size..) |*byte, offset| byte.* = board.romByte(offset);
    return std.mem.readInt(Data, &bytes, .little);
}

fn romByte(board: *const Board, offset: usize) u8 {
    const serial_bit = if (board.reachesSerialChip(offset)) board.save_memory.loadBit() else null;
    if (offset < board.rom.len and serial_bit == null) return board.rom[offset];
    const address_lines: u16 = @truncate(offset / 2);
    const halfword = if (serial_bit) |bit| address_lines & 0xFFFE | bit else address_lines;
    return @truncate(halfword >> @intCast(8 * (offset & 1)));
}

// GBATEK, "GBA Cart Backup EEPROM".
fn reachesSerialChip(board: *const Board, address: usize) bool {
    const half = CartridgeBus.rom_range_size / 2;
    const start: usize = if (board.rom.len > half) CartridgeBus.rom_range_size - 256 else half;
    return address % CartridgeBus.rom_range_size >= start;
}

fn writeSerialChip(board: *Board, comptime Data: type, address: u32, value: Data) void {
    if (!board.reachesSerialChip(address)) return;
    board.save_memory.writeBit(@truncate(value));
    if (Data == u32) board.save_memory.writeBit(@truncate(value >> 16));
}

// GBATEK, "GBA Unpredictable Things", reading from unused memory; alyosha-tas gba-tests, Bus/DMA_IWRAM_Bus, for on-chip RAM, and Bus/DMA_OAM_Bus, for object attribute memory.
fn busAfterRead(board: *const Board, comptime Data: type, aligned: u32, data: Data) u32 {
    return switch (Region.of(aligned)) {
        .on_board_ram, .palette_ram, .video_ram => if (Data == u32) data else onEveryLane(u16, board.load(u16, aligned)),
        .rom => unreachable,
        .on_chip_ram => board.on_chip_ram_latch,
        .io => withLanesRead(board.bus_latch, Data, aligned, data),
        .object_attributes => board.load(u32, aligned),
        .bios => board.biosOutput(aligned),
        .save_memory => onEveryLane(u8, @truncate(data)),
        .unused => board.bus_latch,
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
        .save_memory => board.save_memory.write(aligned, @truncate(value)),
        .rom => board.writeSerialChip(Data, aligned, value),
        .bios, .unused => {},
    }
}

// GBATEK, "GBA I/O Map"; "GBA Unpredictable Things" for the unused half beside a readable register.
const Register = enum(u10) {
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
    key_control = 0x132,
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
    const open_bus: u16 = @truncate(board.bus_latch >> laneShift(aligned));
    if (Ppu.Register.at(aligned)) |register| return board.ppu.readRegister(register) orelse open_bus;
    if (Apu.Register.at(aligned)) |register| return board.apu.readRegister(register) orelse open_bus;
    if (Serial.Register.at(aligned)) |register| return board.serial.readRegister(register) orelse open_bus;
    return switch (Register.at(aligned)) {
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
        .key_control => board.keypad.control(),
        .interrupt_enable => board.interrupts.enabled(),
        .interrupt_flags => board.interrupts.flags(),
        .wait_control => board.cartridge_bus.waitControl(),
        .interrupt_master_enable => board.interrupts.masterEnabled(),
        .post_boot_flag_and_halt => @intFromBool(board.post_boot_flag),
        .beside_wait_control, .beside_interrupt_master_enable, .beside_post_boot_flag_and_halt => 0,
        .dma_0_count, .dma_1_count, .dma_2_count, .dma_3_count => 0,
        else => open_bus,
    };
}

fn writeRegister(board: *Board, aligned: u32, value: u16, mask: u16) void {
    if (Ppu.Register.at(aligned)) |register| return board.writeVideoRegister(register, value, mask);
    if (Apu.Register.at(aligned)) |register| return board.apu.writeRegister(register, value, mask);
    if (Serial.Register.at(aligned)) |register| return board.serial.writeRegister(register, value, mask);
    switch (Register.at(aligned)) {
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
        .key_control => board.keypad.writeControl(value, mask),
        .interrupt_enable => board.interrupts.writeEnabled(value, mask),
        .interrupt_flags => board.interrupts.acknowledge(value, mask),
        .wait_control => board.cartridge_bus.writeWaitControl(value, mask),
        .interrupt_master_enable => board.interrupts.writeMasterEnabled(value, mask),
        .post_boot_flag_and_halt => board.writePostBootFlagAndHalt(value, mask),
        else => {},
    }
}

// GBATEK, "LCD I/O Display Control": bit 3 "can be set only by BIOS opcodes"; clearing it is taken the same way.
fn writeVideoRegister(board: *Board, register: Ppu.Register, value: u16, mask: u16) void {
    const bios_only: u16 = if (register == .display_control and !board.executing_bios) 0x0008 else 0;
    board.ppu.writeRegister(register, value, mask & ~bios_only);
}

// GBATEK, "GBA System Control"; NanoBoyAdvance hw-test, "haltcnt", for the BIOS-only writes.
fn writePostBootFlagAndHalt(board: *Board, value: u16, mask: u16) void {
    if (!board.executing_bios) return;
    if (value & mask & 0x0001 != 0) board.post_boot_flag = true;
    if (mask & 0xFF00 != 0) board.power = if (value & 0x8000 != 0) .stopped else .halted;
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

fn openBus(board: *Board) u32 {
    return board.read(u32, 0x1000_0000, .nonsequential);
}

test "power-on leaves both work RAMs zeroed and no cycles counted" {
    const board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    try expectEqual(0, board.cycles);
    try std.testing.expect(std.mem.allEqual(u8, &board.on_board_ram, 0));
    try std.testing.expect(std.mem.allEqual(u8, &board.on_chip_ram, 0));
}

test "an internal cycle takes one cycle" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    board.internal();

    try expectEqual(1, board.cycles);
}

// GBATEK, "GBA Memory Map": on-board RAM, palette RAM and video RAM have a 16-bit bus.
test "each region outside the Game Pak takes its own time to read or write at each width" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u16, display_control_address, .nonsequential, forced_blank);

    for ([_]struct { address: u32, byte: u64, halfword: u64, word: u64 }{
        .{ .address = 0x0000_0000, .byte = 1, .halfword = 1, .word = 1 },
        .{ .address = 0x0100_0000, .byte = 1, .halfword = 1, .word = 1 },
        .{ .address = 0x0200_0000, .byte = 3, .halfword = 3, .word = 6 },
        .{ .address = 0x0300_0000, .byte = 1, .halfword = 1, .word = 1 },
        .{ .address = wait_control_address, .byte = 1, .halfword = 1, .word = 1 },
        .{ .address = palette_address, .byte = 1, .halfword = 1, .word = 2 },
        .{ .address = video_ram_address, .byte = 1, .halfword = 1, .word = 2 },
        .{ .address = 0x0700_0000, .byte = 1, .halfword = 1, .word = 1 },
        .{ .address = 0x1000_0000, .byte = 1, .halfword = 1, .word = 1 },
        .{ .address = 0xFFFF_FFFC, .byte = 1, .halfword = 1, .word = 1 },
    }) |row| {
        try expectEqual(.{ row.byte, row.halfword, row.word }, .{
            cyclesOf(&board, u8, row.address, .nonsequential),
            cyclesOf(&board, u16, row.address, .nonsequential),
            cyclesOf(&board, u32, row.address, .nonsequential),
        });

        const before_writes = board.cycles;
        board.write(u8, row.address, .nonsequential, 0);
        board.write(u16, row.address, .nonsequential, 0);
        board.write(u32, row.address, .nonsequential, 0);
        try expectEqual(row.byte + row.halfword + row.word, board.cycles - before_writes);
    }
}

test "work RAM holds data little-endian" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    board.write(u32, 0x0200_0010, .nonsequential, 0x4433_2211);
    board.write(u32, 0x0300_0010, .nonsequential, 0x8877_6655);

    try expectEqual(0x11, board.read(u8, 0x0200_0010, .nonsequential));
    try expectEqual(0x4433, board.read(u16, 0x0200_0012, .nonsequential));
    try expectEqual(0x66, board.read(u8, 0x0300_0011, .nonsequential));
    try expectEqual(0x6655, board.read(u16, 0x0300_0010, .nonsequential));
}

test "a narrow write leaves the neighbouring bytes alone" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u32, 0x0200_0000, .nonsequential, 0xFFFF_FFFF);
    board.write(u32, 0x0300_0000, .nonsequential, 0xFFFF_FFFF);

    board.write(u8, 0x0200_0001, .nonsequential, 0x00);
    board.write(u16, 0x0300_0002, .nonsequential, 0x0000);

    try expectEqual(0xFFFF_00FF, board.read(u32, 0x0200_0000, .nonsequential));
    try expectEqual(0x0000_FFFF, board.read(u32, 0x0300_0000, .nonsequential));
}

test "on-board RAM repeats every 256 KB through its whole region" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    board.write(u32, 0x0200_0000, .nonsequential, 0x1234_5678);
    board.write(u32, 0x02FF_FFFC, .nonsequential, 0x9ABC_DEF0);

    try expectEqual(0x1234_5678, board.read(u32, 0x0204_0000, .nonsequential));
    try expectEqual(0x9ABC_DEF0, board.read(u32, 0x0203_FFFC, .nonsequential));
}

test "on-chip RAM repeats every 32 KB through its whole region" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    board.write(u32, 0x0300_0000, .nonsequential, 0x1234_5678);
    board.write(u32, 0x03FF_FFFC, .nonsequential, 0x9ABC_DEF0);

    try expectEqual(0x1234_5678, board.read(u32, 0x0300_8000, .nonsequential));
    try expectEqual(0x9ABC_DEF0, board.read(u32, 0x0300_7FFC, .nonsequential));
}

test "a 32-bit access ignores the low two address bits" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    board.write(u32, 0x0200_0007, .nonsequential, 0x1234_5678);
    board.write(u32, 0x0300_0007, .nonsequential, 0x9ABC_DEF0);

    try expectEqual(0x1234_5678, board.read(u32, 0x0200_0004, .nonsequential));
    try expectEqual(0x1234_5678, board.read(u32, 0x0200_0005, .nonsequential));
    try expectEqual(0x9ABC_DEF0, board.read(u32, 0x0300_0006, .nonsequential));
}

test "a 16-bit access ignores the low address bit" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    board.write(u16, 0x0200_0003, .nonsequential, 0x1234);
    board.write(u16, 0x0300_0003, .nonsequential, 0x5678);

    try expectEqual(0x1234_0000, board.read(u32, 0x0200_0000, .nonsequential));
    try expectEqual(0x5678, board.read(u16, 0x0300_0003, .nonsequential));
}

test "the CPU runs a program in on-board RAM that stores to on-chip RAM" {
    const mov_r0_0x03000000: u32 = 0xE3A0_0403;
    const str_r0_at_r0: u32 = 0xE580_0000;
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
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
    var board: Board = .powerOn(&zeroed_bios, &.{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 }, .none);

    try expectEqual(0x4433_2211, board.read(u32, 0x0800_0000, .nonsequential));
    try expectEqual(0x8877, board.read(u16, 0x0A00_0006, .nonsequential));
    try expectEqual(0x66, board.read(u8, 0x0C00_0005, .nonsequential));
}

test "ROM beyond the image reads as its halfword address, and the image is not repeated" {
    var board: Board = .powerOn(&zeroed_bios, &.{ 0x11, 0x22, 0x33, 0x44 }, .none);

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
    var board: Board = .powerOn(&zeroed_bios, &.{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66 }, .none);

    try expectEqual(0x0003_6655, board.read(u32, 0x0800_0004, .nonsequential));
}

// NBA hw-test, bus/128kb-boundary.
test "a data burst lasts through an access outside the cartridge, of any length" {
    for ([_]u32{ 0x0000_0000, 0x0200_0000, 0x0300_0000, 0x0400_0000, 0x0500_0000, 0x1000_0000 }) |elsewhere| {
        var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
        _ = board.read(u16, 0x0800_0000, .nonsequential);
        board.write(u32, elsewhere, .nonsequential, 0);

        try expectEqual(3, cyclesOf(&board, u16, 0x0800_0002, .sequential));
    }
}

// NBA hw-test, dma/burst-into-tears.
test "a sequential ROM read takes its data and bus value from where the burst has reached" {
    const rom = imageHolding(8, &.{ 0x2222_1111, 0x4444_3333 });
    var board: Board = .powerOn(&zeroed_bios, &rom, .none);

    try expectEqual(0x1111, board.read(u16, 0x0800_0000, .nonsequential));
    try expectEqual(0x2222, board.read(u16, 0x0800_0000, .sequential));
    try expectEqual(0x2222_2222, openBus(&board));
    board.write(u16, 0x0300_0000, .nonsequential, 0);
    try expectEqual(0x3333, board.read(u16, 0x0800_0000, .sequential));
    try expectEqual(0x1111, board.read(u16, 0x0800_0000, .nonsequential));
}

test "the CPU runs a program in ROM, its fetch after an internal cycle timed as nonsequential" {
    const mov_r0_3: u32 = 0xE3A0_0003;
    const mul_r1_r0_r0: u32 = 0xE001_0090;
    const rom = imageHolding(12, &.{ mov_r0_3, mul_r1_r0_r0, mov_r0_3 });
    var board: Board = .powerOn(&zeroed_bios, &rom, .none);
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

// GBATEK, "GBA Unpredictable Things".
test "unmapped addresses read the byte lanes of the last value on the bus and drop writes" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    try expectEqual(0, openBus(&board));

    for ([_]u32{
        0x0000_4000, 0x00FF_FFFC, 0x0100_0000, 0x0400_008C, 0x0400_020C, 0x0400_0304, 0x0400_03FC, 0x0400_0604,
        0x0400_0A04, 0x0401_0204, 0x04FF_0204, 0x1000_0000, 0xFFFF_FFFC,
    }) |address| {
        board.write(u32, address, .nonsequential, 0x1234_5678);
        board.write(u32, 0x0300_0000, .nonsequential, 0x4433_2211);

        try expectEqual(0x4433_2211, board.read(u32, address, .nonsequential));
        try expectEqual(0x4433, board.read(u16, address + 2, .nonsequential));
        try expectEqual(0x22, board.read(u8, address + 1, .nonsequential));
    }
    try expectEqual(0, board.read(u16, wait_control_address, .nonsequential));
}

test "a write puts its value on every byte lane of the bus" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    board.write(u8, 0x0300_0001, .nonsequential, 0x11);
    try expectEqual(0x1111_1111, openBus(&board));
    board.write(u16, 0x0200_0002, .nonsequential, 0x3322);
    try expectEqual(0x3322_3322, openBus(&board));
    board.write(u32, 0x1000_0000, .nonsequential, 0x8877_6655);
    try expectEqual(0x8877_6655, openBus(&board));
    board.write(u16, 0x0800_0000, .nonsequential, 0x5544);
    try expectEqual(0x5544_5544, openBus(&board));
}

test "a read on a 16-bit bus leaves the halfwords it moved on the bus, a lone one on both halves" {
    var board: Board = .powerOn(&zeroed_bios, &.{ 0x11, 0x22, 0x33, 0x44 }, .none);
    board.store(u32, 0x0200_0000, 0x8877_6655);
    board.store(u32, palette_address, 0x4433_2211);
    board.store(u32, video_ram_address, 0x8877_6655);

    inline for (.{
        .{ u8, 0x0200_0003, 0x8877_8877 },
        .{ u16, 0x0200_0002, 0x8877_8877 },
        .{ u32, 0x0200_0000, 0x8877_6655 },
        .{ u8, 0x0800_0000, 0x2211_2211 },
        .{ u16, 0x0800_0000, 0x2211_2211 },
        .{ u32, 0x0800_0000, 0x4433_2211 },
        .{ u16, palette_address + 2, 0x4433_4433 },
        .{ u32, palette_address, 0x4433_2211 },
        .{ u8, video_ram_address + 3, 0x8877_8877 },
        .{ u32, video_ram_address, 0x8877_6655 },
    }) |row| {
        const Data, const address, const bus = row;
        _ = board.read(Data, address, .nonsequential);
        try expectEqual(bus, openBus(&board));
    }
}

// alyosha-tas gba-tests, Bus/DMA_IWRAM_Bus.
test "an on-chip RAM read leaves on-chip RAM's last value on the bus, the lanes it read replaced" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.store(u32, 0x0300_0000, 0x4433_2211);
    board.store(u32, 0x0300_0004, 0x8877_6655);

    board.write(u32, 0x1000_0000, .nonsequential, 0xAAAA_AAAA);
    _ = board.read(u16, 0x0300_0002, .nonsequential);
    try expectEqual(0x4433_0000, openBus(&board));
    _ = board.read(u16, 0x0300_0004, .sequential);
    try expectEqual(0x4433_6655, openBus(&board));
    board.write(u32, 0x1000_0000, .nonsequential, 0xAAAA_AAAA);
    _ = board.read(u8, 0x0300_0001, .nonsequential);
    try expectEqual(0x4433_2255, openBus(&board));
    _ = board.read(u32, 0x0300_0004, .nonsequential);
    try expectEqual(0x8877_6655, openBus(&board));
}

test "a write to on-chip RAM replaces what on-chip RAM last drove on every byte lane" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u32, 0x0300_0000, .nonsequential, 0x4433_2211);

    board.write(u8, 0x0300_0005, .nonsequential, 0x77);
    board.write(u32, 0x1000_0000, .nonsequential, 0xAAAA_AAAA);
    _ = board.read(u8, 0x0300_0000, .nonsequential);

    try expectEqual(0x7777_7711, openBus(&board));
}

test "a save memory access takes five cycles, or the time the wait-control register sets" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    _ = board.read(u8, 0x0E00_0000, .nonsequential);
    board.write(u8, 0x0F00_0000, .nonsequential, 0);
    try expectEqual(10, board.cycles);

    board.write(u16, wait_control_address, .nonsequential, 3);
    try expectEqual(9, cyclesOf(&board, u8, 0x0F00_0000, .nonsequential));
}

// jsmolka gba-tests, "save/sram".
test "a wide read of save memory repeats the byte at the address as given" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .static_ram);
    board.write(u8, 0x0E00_0021, .nonsequential, 0x5A);

    try expectEqual(0x5A5A, board.read(u16, 0x0E00_0021, .nonsequential));
    try expectEqual(0x5A5A_5A5A, board.read(u32, 0x0E00_0021, .nonsequential));
    try expectEqual(0xFFFF_FFFF, board.read(u32, 0x0E00_0020, .nonsequential));
}

fn startFlashProgram(board: *Board, address: u32, value: u8) void {
    board.write(u8, 0x0E00_5555, .nonsequential, 0xAA);
    board.write(u8, 0x0E00_2AAA, .nonsequential, 0x55);
    board.write(u8, 0x0E00_5555, .nonsequential, 0xA0);
    board.write(u8, address, .nonsequential, value);
}

test "a read of a busy flash chip alternates its bit 6 once, and a load leaves it alone" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .{ .flash = .sst_39vf512 });
    startFlashProgram(&board, 0x0E00_0000, 0x7F);

    const loaded = board.load(u8, 0x0E00_0000);
    const read_bytes = .{ board.read(u8, 0x0E00_0000, .nonsequential), board.read(u8, 0x0E00_0000, .nonsequential), board.read(u8, 0x0E00_0000, .nonsequential) };

    try expectEqual(.{ 0x80, .{ 0x80, 0xC0, 0x80 } }, .{ loaded, read_bytes });
}

test "a flash operation finishes as the board's cycles pass" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .{ .flash = .sst_39vf512 });
    startFlashProgram(&board, 0x0E00_0000, 0x7F);
    const started = board.cycles;

    while (board.cycles < started + 234) _ = board.read(u8, 0x0300_0000, .nonsequential);

    try expectEqual(0x7F, board.read(u8, 0x0E00_0000, .nonsequential));
}

// jsmolka gba-tests, "save/sram".
test "a wide write to save memory stores one byte, the one its address selects, at the address as given" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .static_ram);

    board.write(u16, 0x0E00_0021, .nonsequential, 0xAABB);
    board.write(u32, 0x0E00_0042, .nonsequential, 0xAABB_CCDD);
    board.write(u32, 0x0F00_0064, .nonsequential, 0xAABB_CCDD);

    const bytes = board.save_memory.bytes();
    try expectEqual(.{ 0xFF, 0xAA, 0xFF }, .{ bytes[0x20], bytes[0x21], bytes[0x22] });
    try expectEqual(.{ 0xFF, 0xBB, 0xFF }, .{ bytes[0x41], bytes[0x42], bytes[0x43] });
    try expectEqual(.{ 0xFF, 0xDD, 0xFF }, .{ bytes[0x63], bytes[0x64], bytes[0x65] });
}

test "a wide write to save memory leaves its whole value on the bus, and a read its byte on every lane" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .static_ram);

    board.write(u32, 0x0E00_0001, .nonsequential, 0x4433_2211);
    try expectEqual(0x4433_2211, openBus(&board));

    board.write(u32, 0x0300_0000, .nonsequential, 0);
    _ = board.read(u8, 0x0E00_0001, .nonsequential);
    try expectEqual(0x2222_2222, openBus(&board));
}

test "a load at an unaligned address answers from the aligned one, as a read does" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u32, 0x0300_0000, .nonsequential, 0x4433_2211);

    const loaded = .{ board.load(u16, 0x0300_0003), board.load(u32, 0x0300_0003) };

    try expectEqual(.{ 0x4433, 0x4433_2211 }, loaded);
    try expectEqual(loaded, .{ board.read(u16, 0x0300_0003, .nonsequential), board.read(u32, 0x0300_0003, .nonsequential) });
}

test "a wide load of save memory answers with the byte at the address as given on every lane, as a read does" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .static_ram);
    @memcpy(board.save_memory.bytes()[0..4], &[_]u8{ 0x11, 0x22, 0x33, 0x44 });

    const loaded = .{ board.load(u16, 0x0E00_0001), board.load(u32, 0x0E00_0003) };

    try expectEqual(.{ 0x2222, 0x4444_4444 }, loaded);
    try expectEqual(loaded, .{ board.read(u16, 0x0E00_0001, .nonsequential), board.read(u32, 0x0E00_0003, .nonsequential) });
}

// jsmolka gba-tests, "save/none".
test "a cartridge with no save chip reads 0xFF at every width" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    board.write(u32, 0x0E00_0000, .nonsequential, 0);

    try expectEqual(0xFFFF_FFFF, board.read(u32, 0x0E00_0000, .nonsequential));
    try expectEqual(0xFFFF, board.read(u16, 0x0E00_0002, .nonsequential));
    try expectEqual(0xFF, board.read(u8, 0x0F00_0001, .nonsequential));
}

fn sendToSerialChip(board: *Board, address: u32, comptime Bits: type, bits: Bits) void {
    for (0..@bitSizeOf(Bits)) |sent| board.write(u16, address, .nonsequential, @truncate(bits >> @intCast(@bitSizeOf(Bits) - 1 - sent)));
}

const read_block_0 = 0b11_000000_0;

// GBATEK, "GBA Cart Backup EEPROM".
test "an EEPROM answers in the upper half of each ROM range, its bit in bit 0 over the halfword address" {
    for ([_]u32{ 0x0900_0000, 0x0B00_0000, 0x0D00_0000 }) |range| {
        var board: Board = .powerOn(&zeroed_bios, &.{}, .{ .eeprom = .rohm_9853 });
        const idle = board.read(u16, range + 0x2468, .nonsequential);

        sendToSerialChip(&board, range, u9, read_block_0);

        try expectEqual(.{ 0x1235, 0x1234 }, .{ idle, board.read(u16, range + 0x2468, .nonsequential) });
    }
}

test "the lower half of each ROM range does not reach an EEPROM" {
    for ([_]u32{ 0x0800_0000, 0x0A00_0000, 0x0C00_0000 }) |range| {
        var board: Board = .powerOn(&zeroed_bios, &.{}, .{ .eeprom = .rohm_9853 });
        const idle = board.read(u16, range + 0x00FF_FFFC, .nonsequential);

        sendToSerialChip(&board, range + 0x00FF_FFFC, u9, read_block_0);
        const after_a_request_there = board.read(u16, 0x0D00_0000, .nonsequential);
        sendToSerialChip(&board, 0x0D00_0000, u9, read_block_0);
        _ = board.read(u16, range + 0x00FF_FFFC, .nonsequential);

        try expectEqual(.{ 0xFFFE, 1, 0 }, .{ idle, after_a_request_there, board.read(u16, 0x0D00_0000, .nonsequential) });
    }
}

test "a ROM image of exactly 16 MB leaves the upper half of each ROM range to an EEPROM" {
    const rom_of_16_mb = struct {
        var image: [CartridgeBus.rom_range_size / 2]u8 = @splat(0);
    };
    var board: Board = .powerOn(&zeroed_bios, &rom_of_16_mb.image, .{ .eeprom = .rohm_9853 });

    try expectEqual(0x1235, board.read(u16, 0x0900_2468, .nonsequential));
}

test "a cartridge with no EEPROM reads the upper half of each ROM range as ROM" {
    const rom_over_16_mb = struct {
        var image: [CartridgeBus.rom_range_size / 2 + 2]u8 = @splat(0);
    };
    rom_over_16_mb.image[rom_over_16_mb.image.len - 2] = 0x5A;
    var with_an_image: Board = .powerOn(&zeroed_bios, &rom_over_16_mb.image, .static_ram);
    var without_one: Board = .powerOn(&zeroed_bios, &.{}, .static_ram);

    try expectEqual(.{ 0x005A, 0x1234 }, .{ with_an_image.read(u16, 0x0900_0000, .nonsequential), without_one.read(u16, 0x0900_2468, .nonsequential) });
}

test "under a ROM image over 16 MB an EEPROM answers only in the last 256 bytes of each ROM range, in the image's place" {
    const rom_of_32_mb = struct {
        var image: [CartridgeBus.rom_range_size]u8 = @splat(0);
    };
    @memset(rom_of_32_mb.image[rom_of_32_mb.image.len - 258 ..], 0x5A);
    var board: Board = .powerOn(&zeroed_bios, &rom_of_32_mb.image, .{ .eeprom = .rohm_9853 });

    try expectEqual(.{ 0x0000, 0x5A5A, 0xFF81 }, .{ board.read(u16, 0x0900_0000, .nonsequential), board.read(u16, 0x09FF_FEFE, .nonsequential), board.read(u16, 0x09FF_FF00, .nonsequential) });

    sendToSerialChip(&board, 0x0900_0000, u9, read_block_0);
    const still_idle = board.read(u16, 0x0DFF_FFFE, .nonsequential);
    sendToSerialChip(&board, 0x0DFF_FF00, u9, read_block_0);

    try expectEqual(.{ 0xFFFF, 0xFFFE }, .{ still_idle, board.read(u16, 0x0DFF_FFFE, .nonsequential) });
}

test "a 32-bit access moves two bits through an EEPROM, its low halfword's first" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .{ .eeprom = .rohm_9853 });
    const start_then_write: u32 = 0x0000_0001;
    const one_then_zero: u32 = 0x0000_0001;

    board.write(u32, 0x0D00_0000, .nonsequential, start_then_write);
    for (0..3) |_| board.write(u32, 0x0D00_0000, .nonsequential, 0);
    for (0..32) |_| board.write(u32, 0x0D00_0000, .nonsequential, one_then_zero);
    board.write(u16, 0x0D00_0000, .nonsequential, 0);
    try expectEqual(0xAA, board.save_memory.bytes()[0]);

    for (0..108_368) |_| board.internal();
    sendToSerialChip(&board, 0x0D00_0000, u9, read_block_0);
    const before_the_block = .{ board.read(u32, 0x0D00_0000, .nonsequential), board.read(u32, 0x0D00_0000, .nonsequential) };

    try expectEqual(.{ .{ 0x0001_0000, 0x0001_0001 }, 0x0000_0001 }, .{ before_the_block, board.read(u32, 0x0D00_0000, .nonsequential) });
}

test "a byte written to an EEPROM carries its bit 0, and a byte read is its own half of the halfword" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .{ .eeprom = .rohm_9853 });

    for ([_]u8{ 1, 1, 0, 0, 0, 0, 0, 0, 0 }) |bit| board.write(u8, 0x0D00_2469, .nonsequential, bit);

    try expectEqual(.{ 0x34, 0x12, 0x35 }, .{ board.read(u8, 0x0D00_2468, .nonsequential), board.read(u8, 0x0D00_2469, .nonsequential), board.read(u8, 0x0D00_2468, .nonsequential) });
}

test "a read of an EEPROM leaves the halfwords it read on the bus, and a load leaves the chip's bits where they were" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .{ .eeprom = .rohm_9853 });
    sendToSerialChip(&board, 0x0D00_0000, u9, read_block_0);

    const loaded = .{ board.load(u16, 0x0D00_2468), board.load(u32, 0x0D00_2468) };
    _ = board.read(u16, 0x0D00_2468, .nonsequential);
    const after_a_halfword = board.bus_latch;
    _ = board.read(u32, 0x0D00_2468, .nonsequential);

    try expectEqual(.{ .{ 0x1234, 0x1234_1234 }, 0x1234_1234, 0x1235_1235 }, .{ loaded, after_a_halfword, board.bus_latch });
}

test "an EEPROM write finishes as the board's cycles pass" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .{ .eeprom = .rohm_9853 });
    sendToSerialChip(&board, 0x0D00_0000, u73, 0b10_000000 << 65);
    const started = board.cycles;

    while (board.cycles < started + 108_368 - 1) board.internal();
    const before = board.load(u16, 0x0D00_0000);
    board.internal();

    try expectEqual(.{ 0, 1 }, .{ before, board.load(u16, 0x0D00_0000) });
}

test "the CPU loads its own prefetched opcode from an unused address" {
    const mov_r1_0x10000000: u32 = 0xE3A0_1201;
    const ldr_r0_at_r1: u32 = 0xE591_0000;
    const rom = imageHolding(16, &.{ mov_r1_0x10000000, ldr_r0_at_r1, 0x1111_1111, 0x2222_2222 });
    var board: Board = .powerOn(&zeroed_bios, &rom, .none);
    var cpu: Cpu = .powerOn(&board);
    cpu.jump(&board, 0x0800_0000);

    cpu.step(&board);
    cpu.step(&board);

    try expectEqual(0x2222_2222, cpu.registers.read(0));
}

test "an opcode fetch from the BIOS returns the image" {
    const bios = imageHolding(bios_size, &.{ 0x4433_2211, 0x8877_6655 });
    var board: Board = .powerOn(&bios, &.{}, .none);

    try expectEqual(0x8877_6655, board.fetch(u32, 0x0000_0004, .nonsequential));
    try expectEqual(0x4433, board.fetch(u16, 0x0000_0002, .nonsequential));
}

test "an opcode fetch ignores the address bits below its width" {
    const bios = imageHolding(bios_size, &.{ 0x4433_2211, 0x8877_6655 });
    var board: Board = .powerOn(&bios, &.{}, .none);

    try expectEqual(0x8877_6655, board.fetch(u32, 0x0000_0007, .nonsequential));
    try expectEqual(0x4433, board.fetch(u16, 0x0000_0003, .nonsequential));
}

test "a data read from the BIOS returns the image while the last opcode fetch was from the BIOS" {
    const bios = imageHolding(bios_size, &.{ 0x4433_2211, 0x8877_6655 });
    var board: Board = .powerOn(&bios, &.{}, .none);
    _ = board.fetch(u32, 0x0000_3FFC, .nonsequential);

    try expectEqual(0x8877_6655, board.read(u32, 0x0000_0004, .nonsequential));
    try expectEqual(0x2211, board.read(u16, 0x0000_0000, .nonsequential));
    try expectEqual(0x77, board.read(u8, 0x0000_0006, .nonsequential));
}

test "a BIOS data read after a fetch from elsewhere returns the last word the BIOS gave" {
    const bios = imageHolding(bios_size, &.{ 0x4433_2211, 0x8877_6655 });
    var board: Board = .powerOn(&bios, &.{}, .none);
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
    var board: Board = .powerOn(&bios, &.{}, .none);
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
    var board: Board = .powerOn(&bios, &.{}, .none);
    _ = board.fetch(u32, 0x0000_0000, .nonsequential);
    _ = board.read(u8, 0x0000_0005, .nonsequential);
    _ = board.fetch(u32, 0x0200_0000, .nonsequential);

    try expectEqual(0x8877_6655, board.read(u32, 0x0000_0000, .nonsequential));
}

test "a read from the BIOS leaves its whole word on the bus, allowed or not" {
    const bios = imageHolding(bios_size, &.{ 0x4433_2211, 0x8877_6655 });
    var board: Board = .powerOn(&bios, &.{}, .none);

    _ = board.fetch(u16, 0x0000_0002, .nonsequential);
    try expectEqual(0x4433_2211, openBus(&board));
    _ = board.fetch(u16, 0x0200_0000, .nonsequential);
    _ = board.read(u8, 0x0000_0004, .nonsequential);
    try expectEqual(0x4433_2211, openBus(&board));
}

test "a write to the BIOS changes nothing" {
    const bios = imageHolding(bios_size, &.{0x4433_2211});
    var board: Board = .powerOn(&bios, &.{}, .none);
    _ = board.fetch(u32, 0x0000_0000, .nonsequential);

    board.write(u32, 0x0000_0000, .nonsequential, 0xFFFF_FFFF);
    try expectEqual(0x4433_2211, board.read(u32, 0x0000_0000, .nonsequential));
    _ = board.fetch(u32, 0x0200_0000, .nonsequential);
    board.write(u32, 0x0000_0000, .nonsequential, 0xFFFF_FFFF);
    try expectEqual(0x4433_2211, board.read(u32, 0x0000_0000, .nonsequential));
}

test "the CPU starts in the BIOS, and a program it hands over to reads back the last BIOS fetch" {
    const mov_r1_0x08000000: u32 = 0xE3A0_1302;
    const bx_r1: u32 = 0xE12F_FF11;
    const mov_r1_0: u32 = 0xE3A0_1000;
    const ldr_r0_at_r1: u32 = 0xE591_0000;
    const bios = imageHolding(bios_size, &.{ mov_r1_0x08000000, bx_r1, 0x1111_1111, 0x2222_2222 });
    const rom = imageHolding(8, &.{ mov_r1_0, ldr_r0_at_r1 });
    var board: Board = .powerOn(&bios, &rom, .none);
    var cpu: Cpu = .powerOn(&board);

    for (0..4) |_| cpu.step(&board);

    try expectEqual(0x2222_2222, cpu.registers.read(0));
}

test "an 8-bit register access reaches only its own byte" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u16, wait_control_address, .nonsequential, 0x1234);

    board.write(u8, wait_control_address, .nonsequential, 0x56);
    try expectEqual(0x1256, board.read(u16, wait_control_address, .nonsequential));
    board.write(u8, wait_control_address + 1, .nonsequential, 0xFF);
    try expectEqual(0x5F56, board.read(u16, wait_control_address, .nonsequential));
    try expectEqual(0x56, board.read(u8, wait_control_address, .nonsequential));
    try expectEqual(0x5F, board.read(u8, wait_control_address + 1, .nonsequential));
}

test "a 32-bit register access is two 16-bit register accesses" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    board.write(u32, wait_control_address, .nonsequential, 0xFFFF_1234);
    try expectEqual(0x1234, board.read(u16, wait_control_address, .nonsequential));
    board.write(u32, 0x1000_0000, .nonsequential, 0xAAAA_AAAA);
    try expectEqual(0x0000_1234, board.read(u32, wait_control_address, .nonsequential));
}

test "the unused half beside the wait-control register reads as zero and drops writes" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    board.write(u16, wait_control_address + 2, .nonsequential, 0xFFFF);
    board.write(u32, 0x1000_0000, .nonsequential, 0xAAAA_AAAA);

    try expectEqual(0x0000, board.read(u16, wait_control_address + 2, .nonsequential));
    try expectEqual(0x00, board.read(u8, wait_control_address + 3, .nonsequential));
}

test "a register read replaces only the byte lanes it reads on the bus" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u16, wait_control_address, .nonsequential, 0x1234);
    board.write(u32, 0x1000_0000, .nonsequential, 0xAAAA_AAAA);

    _ = board.read(u8, wait_control_address + 1, .nonsequential);
    try expectEqual(0xAAAA_12AA, openBus(&board));
    _ = board.read(u16, wait_control_address, .nonsequential);
    try expectEqual(0xAAAA_1234, openBus(&board));
}

test "the CPU speeds up its own ROM fetches by writing the wait-control register" {
    const mov_r0_0x04000000: u32 = 0xE3A0_0301;
    const mov_r1_0x18: u32 = 0xE3A0_1018;
    const add_r0_r0_0x204: u32 = 0xE280_0F81;
    const strh_r1_at_r0: u32 = 0xE1C0_10B0;
    const rom = imageHolding(24, &.{ mov_r0_0x04000000, mov_r1_0x18, add_r0_r0_0x204, strh_r1_at_r0, mov_r1_0x18, mov_r1_0x18 });
    var board: Board = .powerOn(&zeroed_bios, &rom, .none);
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
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    for ([_]u32{ 0x0400_0100, 0x0400_0104, 0x0400_0108, 0x0400_010C }, [_]u16{ 0x1000, 0x2000, 0x3000, 0x4000 }, 0..) |address, reload, prescaler| {
        const control = timer_enabled | @as(u16, @intCast(prescaler));
        board.write(u16, address, .nonsequential, reload);
        board.write(u16, address + 2, .nonsequential, control);
        board.internal();

        try expectEqual(reload, board.read(u16, address, .nonsequential));
        try expectEqual(control, board.read(u16, address + 2, .nonsequential));
    }
}

test "a timer counts every cycle of an access, the waiting ones too" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u16, timer_0_address + 2, .nonsequential, timer_enabled);
    board.internal();
    try expectEqual(0, board.read(u16, timer_0_address, .nonsequential));

    _ = board.read(u32, 0x0200_0000, .nonsequential);

    try expectEqual(6 + 1, board.read(u16, timer_0_address, .nonsequential));
}

test "a prescaled timer counts on every 64th cycle since power-on" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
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
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    for (program, 0..) |opcode, index| board.store(u32, @intCast(0x0300_0000 + 4 * index), opcode);
    var cpu: Cpu = .powerOn(&board);
    cpu.jump(&board, 0x0300_0000);
    for (program) |_| cpu.step(&board);
    return cpu;
}

test "with prefetch enabled, a fetch after idle cycles is served by the prefetcher in one cycle" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u16, wait_control_address, .nonsequential, 0x4014);

    _ = board.fetch(u16, 0x0800_0000, .nonsequential);
    board.internal();
    _ = board.read(u16, 0x0300_0000, .nonsequential);
    const before = board.cycles;
    _ = board.fetch(u16, 0x0800_0002, .sequential);

    try expectEqual(1, board.cycles - before);
}

test "a data read at the address the prefetcher holds is not served by it" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u16, wait_control_address, .nonsequential, 0x4014);

    _ = board.fetch(u16, 0x0800_0000, .nonsequential);
    board.internal();
    board.internal();

    try expectEqual(4, cyclesOf(&board, u16, 0x0800_0002, .sequential));
}

test "a write at the address the prefetcher holds is a data access, and leaves no prefetcher" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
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

test "the prefetcher sees the fetch address as given, so a 32-bit fetch with bit 1 set misses it" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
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
    var board: Board = .powerOn(&zeroed_bios, &rom, .none);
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

const interrupt_enable_address = 0x0400_0200;
const interrupt_flags_address = 0x0400_0202;
const interrupt_master_enable_address = 0x0400_0208;
const timer_0_interrupt = 0x0008;
const timer_overflowing_every_cycle_with_interrupt = 0x00C0_FFFF;

test "the interrupt enable register reads back its fourteen documented bits" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    board.write(u16, interrupt_enable_address, .nonsequential, 0xFFFF);
    try expectEqual(0x3FFF, board.read(u16, interrupt_enable_address, .nonsequential));
    board.write(u8, interrupt_enable_address + 1, .nonsequential, 0x00);
    try expectEqual(0x00FF, board.read(u16, interrupt_enable_address, .nonsequential));
}

test "the master enable keeps bit 0; the unused half beside it reads as zero and drops writes" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    board.write(u32, interrupt_master_enable_address, .nonsequential, 0xFFFE_FFFF);
    board.write(u32, 0x1000_0000, .nonsequential, 0xAAAA_AAAA);

    try expectEqual(0x0000_0001, board.read(u32, interrupt_master_enable_address, .nonsequential));
}

test "every timer's overflow sets its own interrupt flag" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    for (0..4) |number| board.write(u32, @intCast(timer_0_address + 4 * number), .nonsequential, timer_overflowing_every_cycle_with_interrupt);

    for (0..3) |_| board.internal();

    try expectEqual(0x0078, board.read(u16, interrupt_flags_address, .nonsequential));
}

test "a flag acknowledged by the write in whose cycle it was raised stays clear" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u32, timer_0_address, .nonsequential, timer_overflowing_every_cycle_with_interrupt);
    for (0..2) |_| board.internal();
    board.write(u16, timer_0_address + 2, .nonsequential, 0);

    board.write(u16, interrupt_flags_address, .nonsequential, timer_0_interrupt);

    try expectEqual(0, board.read(u16, interrupt_flags_address, .nonsequential));
}

test "the board requests an interrupt in the third cycle after a timer overflows" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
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

// alyosha-tas, "Interactions/Internal_Cycle_DMA_IRQ_br".
test "an access of several cycles sees the interrupt request as it stood when the access began" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u16, interrupt_enable_address, .nonsequential, timer_0_interrupt);
    board.write(u16, interrupt_master_enable_address, .nonsequential, 1);
    board.write(u32, timer_0_address, .nonsequential, timer_overflowing_every_cycle_with_interrupt);
    for (0..3) |_| board.internal();

    try expectEqual(6, cyclesOf(&board, u32, 0x0200_0000, .nonsequential));
    try expectEqual(false, board.interruptRequested());
    board.internal();
    try expectEqual(true, board.interruptRequested());
}

test "the CPU takes a timer interrupt before the seventh instruction after starting the timer" {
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
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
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
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    _ = board.fetch(u32, 0x0000_0000, .nonsequential);
    return board;
}

// NanoBoyAdvance hw-test, "haltcnt".
test "a BIOS write to the halt register halts, or stops with bit 7 set; bit 0 sets the post-boot flag" {
    inline for (.{
        .{ u8, halt_address, 0x00, .halted, false },
        .{ u8, halt_address, 0x7F, .halted, false },
        .{ u8, halt_address, 0x80, .stopped, false },
        .{ u8, halt_address, 0xFF, .stopped, false },
        .{ u8, post_boot_flag_address, 0x01, .running, true },
        .{ u16, post_boot_flag_address, 0x0000, .halted, false },
        .{ u16, post_boot_flag_address, 0x0001, .halted, true },
        .{ u16, post_boot_flag_address, 0x0080, .halted, false },
        .{ u16, post_boot_flag_address, 0x8000, .stopped, false },
        .{ u32, post_boot_flag_address, 0x0000_0000, .halted, false },
    }) |row| {
        const Data, const address, const value, const power, const post_boot_flag = row;
        var board = executingBios();

        board.write(Data, address, .nonsequential, value);

        try expectEqual(.{ power, post_boot_flag }, .{ board.power, board.post_boot_flag });
    }
}

// NanoBoyAdvance hw-test, "haltcnt".
test "halt and post-boot flag writes are dropped once the CPU fetches from outside the BIOS" {
    var board = executingBios();
    _ = board.fetch(u32, 0x0300_0000, .nonsequential);

    board.write(u8, halt_address, .nonsequential, 0x00);
    board.write(u8, post_boot_flag_address, .nonsequential, 0x01);

    try expectEqual(.{ .running, false }, .{ board.power, board.post_boot_flag });
}

// NanoBoyAdvance hw-test, "haltcnt".
test "the post-boot flag keeps bit 0 once the BIOS sets it; the three bytes beside it read zero" {
    var board = executingBios();

    board.write(u8, post_boot_flag_address, .nonsequential, 0xFE);
    try expectEqual(0, board.read(u32, post_boot_flag_address, .nonsequential));
    board.write(u8, post_boot_flag_address, .nonsequential, 0xFF);
    try expectEqual(1, board.read(u32, post_boot_flag_address, .nonsequential));
    board.write(u8, post_boot_flag_address, .nonsequential, 0x01);
    try expectEqual(1, board.read(u32, post_boot_flag_address, .nonsequential));
    board.write(u8, post_boot_flag_address, .nonsequential, 0x00);
    try expectEqual(1, board.read(u32, post_boot_flag_address, .nonsequential));
}

const key_control_address = 0x0400_0132;
const a_selected_with_interrupt = 0x4001;
const keypad_interrupt = 0x1000;
const every_interrupt_but_the_keypads = 0x2FFF;

fn stoppedWith(key_control: u16, interrupt_enable: u16) Board {
    var board = executingBios();
    board.write(u16, key_control_address, .nonsequential, key_control);
    board.write(u16, interrupt_enable_address, .nonsequential, interrupt_enable);
    board.write(u8, halt_address, .nonsequential, 0x80);
    return board;
}

// GBATEK, "BIOS Halt Functions".
test "a stopped board wakes when the keypad requests its interrupt and the interrupt is enabled, the master enable clear" {
    for ([_]struct { key_control: u16, interrupt_enable: u16, held: Keypad.Keys, power: Power }{
        .{ .key_control = a_selected_with_interrupt, .interrupt_enable = keypad_interrupt, .held = .{ .a = true }, .power = .running },
        .{ .key_control = a_selected_with_interrupt, .interrupt_enable = keypad_interrupt, .held = .{ .b = true }, .power = .stopped },
        .{ .key_control = 0x0001, .interrupt_enable = keypad_interrupt, .held = .{ .a = true }, .power = .stopped },
        .{ .key_control = a_selected_with_interrupt, .interrupt_enable = every_interrupt_but_the_keypads, .held = .{ .a = true }, .power = .stopped },
    }) |row| {
        var board = stoppedWith(row.key_control, row.interrupt_enable);
        board.keypad.held = row.held;

        board.stepStopped();

        try expectEqual(row.power, board.power);
    }
}

// GBATEK, "BIOS Halt Functions".
test "no cycle passes while a board is stopped" {
    const timer_counting_every_cycle = 0x0080_0000;
    var board = stoppedWith(a_selected_with_interrupt, keypad_interrupt);
    board.write(u32, timer_0_address, .nonsequential, timer_counting_every_cycle);
    const stopped_at = .{ board.cycles, board.load(u16, timer_0_address) };

    for (0..100) |_| board.stepStopped();

    try expectEqual(stopped_at, .{ board.cycles, board.load(u16, timer_0_address) });
}

test "a stopped board wakes without a cycle passing" {
    var board = stoppedWith(a_selected_with_interrupt, keypad_interrupt);
    const stopped_at = board.cycles;
    board.keypad.held = .{ .a = true };

    board.stepStopped();

    try expectEqual(.{ .running, stopped_at }, .{ board.power, board.cycles });
}

test "a board stopped with its waking key already held wakes at once, and no second interrupt is raised" {
    var board = executingBios();
    board.keypad.held = .{ .a = true };
    board.write(u16, key_control_address, .nonsequential, a_selected_with_interrupt);
    board.write(u16, interrupt_enable_address, .nonsequential, keypad_interrupt);
    board.write(u16, interrupt_flags_address, .nonsequential, keypad_interrupt);
    board.write(u8, halt_address, .nonsequential, 0x80);

    board.stepStopped();
    board.internal();
    board.internal();

    try expectEqual(.{ .running, 0 }, .{ board.power, board.load(u16, interrupt_flags_address) });
}

test "the first cycle after a stopped board wakes raises the keypad's interrupt, readable a cycle later" {
    var board = stoppedWith(a_selected_with_interrupt, keypad_interrupt);
    board.keypad.held = .{ .a = true };
    board.stepStopped();
    try expectEqual(0, board.load(u16, interrupt_flags_address));

    board.internal();
    board.internal();

    try expectEqual(keypad_interrupt, board.load(u16, interrupt_flags_address));
}

test "a halted board steps one cycle at a time while no enabled interrupt flag is set" {
    var board = executingBios();
    board.write(u32, timer_0_address, .nonsequential, timer_overflowing_every_cycle_with_interrupt);
    board.write(u8, halt_address, .nonsequential, 0x00);
    const halted_at = board.cycles;

    for (0..100) |_| board.stepHalted();

    try expectEqual(.{ .halted, halted_at + 100 }, .{ board.power, board.cycles });
    try expectEqual(timer_0_interrupt, board.read(u16, interrupt_flags_address, .nonsequential));
}

fn startingTimer0WithItsInterruptEnabled(master_enable: u16) Board {
    var board = executingBios();
    board.write(u16, interrupt_enable_address, .nonsequential, timer_0_interrupt);
    board.write(u16, interrupt_master_enable_address, .nonsequential, master_enable);
    board.write(u32, timer_0_address, .nonsequential, timer_overflowing_every_cycle_with_interrupt);
    return board;
}

fn stepsUntilResumed(board: *Board) !usize {
    for (0..100) |steps| {
        if (board.power == .running) return steps;
        board.stepHalted();
    }
    return error.StillHalted;
}

// alyosha-tas, "irq/halt_pc".
test "a halted board resumes in the cycle a running CPU would see the interrupt request" {
    var running = startingTimer0WithItsInterruptEnabled(1);
    running.internal();
    for (0..100) |_| {
        if (running.interruptRequested()) break;
        running.internal();
    } else return error.NeverRequested;

    var board = startingTimer0WithItsInterruptEnabled(1);
    board.write(u8, halt_address, .nonsequential, 0x00);
    _ = try stepsUntilResumed(&board);

    try expectEqual(running.cycles, board.cycles);
}

// alyosha-tas, "irq/halt_pc_3": a halted CPU has no cycles of its own to sample in.
test "a request that rises in the cycle of the halt write is not seen until the first cycle after waking" {
    var board = startingTimer0WithItsInterruptEnabled(1);
    for (0..4) |_| board.internal();
    board.write(u8, halt_address, .nonsequential, 0x00);

    board.stepHalted();
    try expectEqual(.{ .running, false }, .{ board.power, board.interruptRequested() });
    board.internal();
    try expectEqual(true, board.interruptRequested());
}

// NanoBoyAdvance hw-test, "haltcnt".
test "a halted board resumes in the same cycle with the master enable clear, requesting nothing" {
    var with_master_enable = startingTimer0WithItsInterruptEnabled(1);
    with_master_enable.write(u8, halt_address, .nonsequential, 0x00);
    const steps = try stepsUntilResumed(&with_master_enable);

    var board = startingTimer0WithItsInterruptEnabled(0);
    board.write(u8, halt_address, .nonsequential, 0x00);
    for (0..steps) |_| board.stepHalted();

    try expectEqual(.{ .running, with_master_enable.cycles }, .{ board.power, board.cycles });
    board.internal();
    try expectEqual(false, board.interruptRequested());
}

// NanoBoyAdvance hw-test, "haltcnt"; alyosha-tas, "irq/halt_pc_2".
test "a board halted with an enabled interrupt flag already set resumes after two cycles" {
    var board = startingTimer0WithItsInterruptEnabled(1);
    for (0..10) |_| board.internal();
    board.write(u8, halt_address, .nonsequential, 0x00);
    const halted_at = board.cycles;

    board.stepHalted();

    try expectEqual(.{ .running, halted_at + 2 }, .{ board.power, board.cycles });
}

test "the Game Pak prefetcher keeps reading while halted, no faster than while running" {
    for ([_]struct { steps: usize, cycles: u64 }{ .{ .steps = 1, .cycles = 5 }, .{ .steps = 20, .cycles = 4 } }) |row| {
        var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
        board.write(u16, wait_control_address, .nonsequential, 0x4014);
        _ = board.fetch(u16, 0x0800_0000, .nonsequential);
        _ = board.fetch(u32, 0x0000_0000, .nonsequential);
        board.write(u8, halt_address, .nonsequential, 0x00);

        for (0..row.steps) |_| board.stepHalted();

        const before = board.cycles;
        for (1..5) |halfword| _ = board.fetch(u16, @intCast(0x0800_0000 + 2 * halfword), .sequential);
        try expectEqual(row.cycles, board.cycles - before);
    }
}

test "a halt write halts the board once the post-boot flag is set" {
    var board = executingBios();
    board.write(u8, post_boot_flag_address, .nonsequential, 0x01);

    board.write(u8, halt_address, .nonsequential, 0x00);

    try expectEqual(.halted, board.power);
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

test "each DMA control reads back, its count as zero and its addresses as the last bus value" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    const controls = [_]u16{ 0x0020, 0x0040, 0x0080, 0x0100 };
    for (controls, 0..) |control, channel| {
        const address: u32 = @intCast(dma_0_address + 12 * channel);
        board.write(u32, address, .nonsequential, 0x1234_5678);
        board.write(u32, address + 4, .nonsequential, 0x1234_5678);
        board.write(u32, address + 8, .nonsequential, @as(u32, control) << 16 | 0xFFFF);
    }

    for (controls, 0..) |control, channel| {
        const address: u32 = @intCast(dma_0_address + 12 * channel);
        board.write(u32, 0x0300_0000, .nonsequential, 0x4433_2211);
        try expectEqual(0x4433_2211, board.read(u32, address, .nonsequential));
        try expectEqual(0x4433_2211, board.read(u32, address + 4, .nonsequential));
        try expectEqual(@as(u32, control) << 16, board.read(u32, address + 8, .nonsequential));
    }
}

test "each DMA channel moves its count of units from its source to its destination" {
    for (0..4) |channel| {
        var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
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

test "a transfer reads save memory as a byte on every lane of its unit and stores its unit's low byte there" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .static_ram);
    board.write(u8, 0x0E00_0020, .nonsequential, 0x11);
    board.write(u8, 0x0E00_0022, .nonsequential, 0x22);

    startTransfer(&board, 3, 0x0E00_0020, 0x0300_0100, 2, 0);
    for (0..100) |_| board.internal();
    try expectEqual(0x2222_1111, board.load(u32, 0x0300_0100));

    board.store(u16, 0x0300_0200, 0xAABB);
    startTransfer(&board, 3, 0x0300_0200, 0x0E00_0040, 1, 0);
    for (0..100) |_| board.internal();
    try expectEqual(.{ 0xBB, 0xFF }, .{ board.save_memory.bytes()[0x40], board.save_memory.bytes()[0x41] });
}

fn runTransferOnChannel3(board: *Board, source: u32, destination: u32, count: u16) void {
    startTransfer(board, 3, source, destination, count, 0);
    while (board.dma.control(3) & dma_enabled != 0) board.internal();
}

fn transferToSerialChip(board: *Board, comptime Bits: type, bits: Bits) void {
    for (0..@bitSizeOf(Bits)) |sent| board.store(u16, @intCast(0x0300_0100 + 2 * sent), @as(u1, @truncate(bits >> @intCast(@bitSizeOf(Bits) - 1 - sent))));
    runTransferOnChannel3(board, 0x0300_0100, 0x0D00_0000, @bitSizeOf(Bits));
}

// zeldaret/tmc, "src/eeprom.c".
test "transfers on channel 3 write a block to an EEPROM and read it back, a halfword for each bit" {
    for ([_]SaveMemory.Kind{ .{ .eeprom = .rohm_9853 }, .{ .eeprom = .rohm_9854 } }) |kind| {
        var board: Board = .powerOn(&zeroed_bios, &.{}, kind);
        const block = 0x0123_4567_89AB_CDEF;

        switch (kind.eeprom) {
            .rohm_9853 => transferToSerialChip(&board, u73, 0b10 << 71 | 5 << 65 | block << 1),
            .rohm_9854 => transferToSerialChip(&board, u81, 0b10 << 79 | 5 << 65 | block << 1),
        }
        for (0..108_368) |_| board.internal();
        switch (kind.eeprom) {
            .rohm_9853 => transferToSerialChip(&board, u9, 0b11 << 7 | 5 << 1),
            .rohm_9854 => transferToSerialChip(&board, u17, 0b11 << 15 | 5 << 1),
        }
        runTransferOnChannel3(&board, 0x0D00_0000, 0x0300_0100, 68);

        var received: u68 = 0;
        for (0..68) |index| received = received << 1 | (board.load(u16, @intCast(0x0300_0100 + 2 * index)) & 1);
        try expectEqual(0x7_0123_4567_89AB_CDEF, received);
        try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF }, board.save_memory.bytes()[40..48]);
    }
}

test "each DMA channel takes its addresses, count and control whole when written bytewise" {
    const destination_fixed = 0x0040;
    const registers = [_]u32{ 0x0201_1140, 0x0202_0504, @as(u32, dma_enabled | destination_fixed) << 16 | 0x0201 };

    for (0..4) |channel| {
        var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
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
test "the CPU's first access past two cycles after an enabling write waits out the transfer" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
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

fn enablingInterruptsTwoCyclesBeforeATransferHoldsTheBus() Board {
    var board = startingTimer0WithItsInterruptEnabled(0);
    for (0..3) |_| board.internal();
    startTransfer(&board, 0, 0x0200_0000, 0x0300_0100, 2, dma_words);
    board.write(u16, interrupt_master_enable_address, .nonsequential, 1);
    board.internal();
    return board;
}

// alyosha-tas, "Interactions/Internal_Cycle_DMA_IRQ".
test "an access that waits out a transfer sees the interrupt request as it stood before the wait" {
    var board = enablingInterruptsTwoCyclesBeforeATransferHoldsTheBus();

    try expectEqual(1 + 2 * (6 + 1) + 1 + 1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
    try expectEqual(false, board.interruptRequested());
    board.internal();
    try expectEqual(true, board.interruptRequested());
}

// alyosha-tas, "Interactions/Internal_Cycle_DMA_IRQ_7".
test "an access that begins while a transfer holds the bus sees a request that rose the cycle before" {
    var board = startingTimer0WithItsInterruptEnabled(1);
    startTransfer(&board, 0, 0x0200_0000, 0x0300_0100, 2, dma_words);
    for (0..2) |_| board.internal();
    try expectEqual(false, board.interruptRequested());

    try expectEqual(1 + 2 * (6 + 1) + 1 + 1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
    try expectEqual(true, board.interruptRequested());
}

test "a locked access samples the interrupt request though it does not wait for the transfer" {
    var board = startingTimer0WithItsInterruptEnabled(1);
    startTransfer(&board, 0, 0x0200_0000, 0x0300_0100, 2, dma_words);
    for (0..2) |_| board.internal();
    try expectEqual(false, board.interruptRequested());

    board.lock();
    try expectEqual(1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
    try expectEqual(true, board.interruptRequested());
}

test "an internal cycle given to a transfer still samples the interrupt request" {
    var board = enablingInterruptsTwoCyclesBeforeATransferHoldsTheBus();

    board.internal();
    try expectEqual(false, board.interruptRequested());
    board.internal();
    try expectEqual(.{ true, true }, .{ board.interruptRequested(), board.dma.holdsBus() });
}

test "a CPU access under way when a channel asks for the bus runs to its end first" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.store(u16, 0x0300_0000, 0x1234);

    startTransfer(&board, 0, 0x0300_0000, 0x0300_0100, 1, 0);
    try expectEqual(6, cyclesOf(&board, u32, 0x0200_0000, .nonsequential));
    try expectEqual(0, board.load(u16, 0x0300_0100));

    try expectEqual(1 + (1 + 1) + 1 + 1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
    try expectEqual(0x1234, board.load(u16, 0x0300_0100));
}

test "a transfer runs through the CPU's internal cycles, one cycle of it in each" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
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
    var board: Board = .powerOn(&zeroed_bios, &rom, .none);

    startTransfer(&board, 1, 0x0800_0000, 0x0300_0100, 3, 0);
    board.internal();
    board.internal();

    try expectEqual(1 + (5 + 1) + 2 * (3 + 1) + 1 + 1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
    try expectEqual(0x3333_2222_1111, board.load(u32, 0x0300_0100) | @as(u64, board.load(u16, 0x0300_0104)) << 32);
}

test "a transfer of words from ROM continues its burst from one word to the next" {
    const rom = imageHolding(8, &.{ 0x2222_1111, 0x4444_3333 });
    var board: Board = .powerOn(&zeroed_bios, &rom, .none);

    startTransfer(&board, 1, 0x0800_0000, 0x0300_0100, 2, dma_words);
    board.internal();
    board.internal();

    try expectEqual(1 + (5 + 3 + 1) + (3 + 3 + 1) + 1 + 1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
    try expectEqual(.{ 0x2222_1111, 0x4444_3333 }, .{ board.load(u32, 0x0300_0100), board.load(u32, 0x0300_0104) });
}

test "a channel that follows another onto ROM opens a burst of its own" {
    const rom = imageHolding(8, &.{ 0x2222_1111, 0x4444_3333 });
    var board: Board = .powerOn(&zeroed_bios, &rom, .none);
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
    var board: Board = .powerOn(&bios, &.{}, .none);
    _ = board.fetch(u32, 0x0000_0000, .nonsequential);
    board.write(u32, 0x0300_0100, .nonsequential, 0xFFFF_FFFF);

    startTransfer(&board, 1, 0x0000_0000, 0x0300_0100, 1, dma_words);
    for (0..6) |_| board.internal();

    try expectEqual(0, board.load(u32, 0x0300_0100));
    try expectEqual(0x4433_2211, board.read(u32, 0x0000_0000, .nonsequential));
}

// alyosha-tas gba-tests, Bus/DMA_CPU_Bus_Interaction.
test "a transfer's accesses leave their values on the bus as the CPU's do" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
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
    try expectEqual(0xBBAA_BBAA, openBus(&board));
}

test "an access the CPU has locked does not wait for a transfer; the first after the unlock does" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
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

test "a transfer with its interrupt bit set raises its flag, seen by the CPU's next read" {
    for (0..4) |channel| {
        var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

        startTransfer(&board, channel, 0x0300_0000, 0x0300_0100, 2, 0);
        for (0..10) |_| board.internal();
        try expectEqual(0, board.read(u16, interrupt_flags_address, .nonsequential));

        startTransfer(&board, channel, 0x0300_0000, 0x0300_0100, 2, dma_interrupt);
        board.internal();
        board.internal();
        try expectEqual(@as(u16, dma_0_interrupt) << @intCast(channel), board.read(u16, interrupt_flags_address, .nonsequential));
    }
}

test "a halted board runs a transfer and wakes on its interrupt" {
    var board = executingBios();
    board.store(u16, 0x0300_0000, 0x1234);
    board.write(u16, interrupt_enable_address, .nonsequential, dma_0_interrupt);
    startTransfer(&board, 0, 0x0300_0000, 0x0300_0100, 1, dma_interrupt);
    board.write(u8, halt_address, .nonsequential, 0x00);

    _ = try stepsUntilResumed(&board);

    try expectEqual(0x1234, board.load(u16, 0x0300_0100));
    try expectEqual(1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
}

test "the cycle in which a halted board wakes goes to a transfer that holds the bus" {
    var board = executingBios();
    board.write(u16, interrupt_enable_address, .nonsequential, dma_0_interrupt);
    startTransfer(&board, 0, 0x0300_0000, 0x0300_0100, 1, dma_interrupt);
    startTransfer(&board, 1, 0x0300_0000, 0x0300_0100, 4, 0);
    board.write(u8, halt_address, .nonsequential, 0x00);

    try expectEqual(1, try stepsUntilResumed(&board));

    try expectEqual(4 * (1 + 1) + 1 + 1, cyclesOf(&board, u8, 0x0300_0000, .nonsequential));
}

const dma_at_vertical_blank = 0x1000;
const dma_at_horizontal_blank = 0x2000;
const dma_at_video_capture = 0x3000;
const dma_repeating = 0x0200;

// NBA hw-test, ppu/status-irq-dma.
test "the CPU's first access past two cycles after a display signal waits out the transfer" {
    const cases = [_]struct { usize, u16, u64 }{
        .{ 0, dma_at_vertical_blank, 160 * 1232 },
        .{ 0, dma_at_horizontal_blank, 1007 },
        .{ 3, dma_at_video_capture, (228 + 2) * 1232 + 3 },
    };
    for (cases) |case| {
        const channel, const start, const signal_cycle = case;
        var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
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

test "a repeating horizontal-blank channel runs on each of a frame's 160 visible lines" {
    const source_fixed = 0x0100;
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.store(u16, 0x0300_0000, 0x1234);
    startTransfer(&board, 0, 0x0300_0000, 0x0200_0000, 1, dma_at_horizontal_blank | dma_repeating | source_fixed);

    for (0..228 * 1232) |_| board.internal();

    try expectEqual(.{ 0x1234, 0 }, .{ board.load(u16, 0x0200_0000 + 2 * 159), board.load(u16, 0x0200_0000 + 2 * 160) });
}

const display_control_address = 0x0400_0000;
const palette_address = 0x0500_0000;
const video_ram_address = 0x0600_0000;
const object_attributes_address = 0x0700_0000;
const object_tiles_address = 0x0601_4000;
const forced_blank = 0x0080;
const mode_0 = 0x0000;
const mode_3_with_background_2 = 0x0403;
const first_palette_read_cycle = 46;
const mode_0_with_objects = 0x1000;
const attribute_read_alone_cycle = 40;
const tile_read_alone_cycle = 46;
const lines_until_a_background_written_on_shows = 2;
const first_bitmap_fetch_cycle = lines_until_a_background_written_on_shows * 1232 + 34;
const mode_0_with_background_0 = 0x0100;
const mode_0_with_backgrounds_0_and_1 = 0x0300;
const first_text_fetch_cycle = lines_until_a_background_written_on_shows * 1232 + 31;

test "palette, video RAM and object attributes are separate memories, read back at every width" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    board.write(u32, palette_address, .nonsequential, 0x4433_2211);
    board.write(u32, video_ram_address, .nonsequential, 0x8877_6655);
    board.write(u32, object_attributes_address, .nonsequential, 0xCCBB_AA99);

    try expectEqual(0x4433_2211, board.read(u32, palette_address, .nonsequential));
    try expectEqual(0x8877, board.read(u16, video_ram_address + 2, .nonsequential));
    try expectEqual(0xAA, board.read(u8, object_attributes_address + 1, .nonsequential));
}

test "each video memory repeats through its whole region" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    board.write(u32, 0x05FF_FFFC, .nonsequential, 0x4433_2211);
    board.write(u32, 0x06FF_7FFC, .nonsequential, 0x8877_6655);
    board.write(u32, 0x07FF_FFFC, .nonsequential, 0xCCBB_AA99);

    try expectEqual(0x4433_2211, board.read(u32, palette_address + 0x3FC, .nonsequential));
    try expectEqual(0x8877_6655, board.read(u32, video_ram_address + 0x1_7FFC, .nonsequential));
    try expectEqual(0xCCBB_AA99, board.read(u32, object_attributes_address + 0x3FC, .nonsequential));
}

// alyosha-tas gba-tests, Bus/DMA_OAM_Bus.
test "a read from object attribute memory leaves its whole word on the bus at any width" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.store(u32, object_attributes_address, 0x4433_2211);
    board.store(u32, object_attributes_address + 4, 0x8877_6655);

    _ = board.read(u8, object_attributes_address + 3, .nonsequential);
    try expectEqual(0x4433_2211, openBus(&board));
    _ = board.read(u16, object_attributes_address + 6, .nonsequential);
    try expectEqual(0x8877_6655, openBus(&board));
    _ = board.read(u32, object_attributes_address, .nonsequential);
    try expectEqual(0x4433_2211, openBus(&board));
}

// GBATEK, "LCD I/O Display Control".
test "bit 3 of the display control register changes only while the CPU fetches from the BIOS" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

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

const display_status_address = 0x0400_0004;
const vertical_count_address = 0x0400_0006;

test "the vertical count register reads the display's line, and a write to it changes nothing" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    try expectEqual(0, board.read(u16, vertical_count_address, .nonsequential));
    for (0..1232) |_| board.internal();

    try expectEqual(1, board.read(u16, vertical_count_address, .nonsequential));
    board.write(u16, vertical_count_address, .nonsequential, 0x00FF);
    try expectEqual(1, board.read(u16, vertical_count_address, .nonsequential));
}

// NanoBoyAdvance hw-test, "ppu/status-irq-dma".
test "each video interrupt sets its own flag, readable two cycles after its status flag" {
    const cases = [_]struct { u16, u16, u16, u64 }{
        .{ 0xFF08, 0x0001, 0x0001, 160 * 1232 },
        .{ 0xFF10, 0x0002, 0x0002, 1007 },
        .{ 0x0320, 0x0004, 0x0004, 3 * 1232 + 1 },
    };
    for (cases) |case| {
        const display_status, const status_flag, const interrupt_flag, const cycle_status_flag_rises = case;
        var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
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
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.keypad.held = .{ .a = true };

    try expectEqual(0x03FE, board.read(u16, key_input_address, .nonsequential));
    board.write(u16, key_input_address, .nonsequential, 0x0000);
    try expectEqual(0x03FE, board.read(u16, key_input_address, .nonsequential));
}

test "the key control register reads back, and the keypad's interrupt sets bit 12 of the interrupt flags" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.keypad.held = .{ .a = true };

    board.write(u16, key_control_address, .nonsequential, 0x4001);

    try expectEqual(0x4001, board.read(u16, key_control_address, .nonsequential));
    try expectEqual(0x1000, board.read(u16, interrupt_flags_address, .nonsequential));
}

test "the serial registers are at 0x0400_0120 to 0x0400_015A, and the space between them reads open bus" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    board.write(u32, 0x0400_0128, .nonsequential, 0x1234_1000);
    board.write(u32, 0x0400_0120, .nonsequential, 0x89AB_CDEF);
    board.write(u32, 0x0400_0134, .nonsequential, 0xFFFF_0100);
    board.write(u32, 0x0400_0140, .nonsequential, 0xFFFF_0040);
    board.write(u32, 0x0400_0158, .nonsequential, 0xFFFF_0030);
    board.write(u32, 0x1000_0000, .nonsequential, 0x1234_5678);

    try expectEqual(0x1234_5678, board.read(u32, 0x0400_012C, .nonsequential));
    try expectEqual(0x1234_5678, board.read(u32, 0x0400_0138, .nonsequential));
    try expectEqual(0x89AB_CDEF, board.read(u32, 0x0400_0120, .nonsequential));
    try expectEqual(0x1234_1004, board.read(u32, 0x0400_0128, .nonsequential));
    try expectEqual(0x0000_0105, board.read(u32, 0x0400_0134, .nonsequential));
    try expectEqual(0x0000_0040, board.read(u32, 0x0400_0140, .nonsequential));
    try expectEqual(0x0000_0030, board.read(u32, 0x0400_0158, .nonsequential));
}

test "the serial port's interrupt sets bit 7 of the interrupt flags" {
    const mode_and_lines_address = 0x0400_0134;
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    board.write(u16, mode_and_lines_address, .nonsequential, 0x8140);

    try expectEqual(0x814B, board.read(u16, mode_and_lines_address, .nonsequential));
    try expectEqual(0x0080, board.read(u16, interrupt_flags_address, .nonsequential));
}

test "the sound registers read back at 0x0400_0080 to 0x0400_0088, and the halves beside the status and bias registers read zero" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);

    board.write(u32, 0x0400_0084, .nonsequential, 0xFFFF_0080);
    board.write(u32, 0x0400_0080, .nonsequential, 0x0304_1200);
    board.write(u32, 0x0400_0088, .nonsequential, 0xFFFF_4200);

    try expectEqual(0x0304_1200, board.read(u32, 0x0400_0080, .nonsequential));
    try expectEqual(0x0000_0080, board.read(u32, 0x0400_0084, .nonsequential));
    try expectEqual(0x0000_4200, board.read(u32, 0x0400_0088, .nonsequential));
}

// mGBA suite, "io-read.c".
test "the generators' registers read back the bits written to them that the mGBA suite lists, and the unused registers among them zero" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u16, 0x0400_0084, .nonsequential, 0x0080);

    for ([_]struct { address: u32, read_back: u16 }{
        .{ .address = 0x0400_0060, .read_back = 0x007F },
        .{ .address = 0x0400_0062, .read_back = 0xFFC0 },
        .{ .address = 0x0400_0064, .read_back = 0x4000 },
        .{ .address = 0x0400_0066, .read_back = 0 },
        .{ .address = 0x0400_0068, .read_back = 0xFFC0 },
        .{ .address = 0x0400_006A, .read_back = 0 },
        .{ .address = 0x0400_006C, .read_back = 0x4000 },
        .{ .address = 0x0400_006E, .read_back = 0 },
        .{ .address = 0x0400_0070, .read_back = 0x00E0 },
        .{ .address = 0x0400_0072, .read_back = 0xE000 },
        .{ .address = 0x0400_0074, .read_back = 0x4000 },
        .{ .address = 0x0400_0076, .read_back = 0 },
        .{ .address = 0x0400_0078, .read_back = 0xFF00 },
        .{ .address = 0x0400_007A, .read_back = 0 },
        .{ .address = 0x0400_007C, .read_back = 0x40FF },
        .{ .address = 0x0400_007E, .read_back = 0 },
        .{ .address = 0x0400_0090, .read_back = 0xFFFF },
        .{ .address = 0x0400_009E, .read_back = 0xFFFF },
    }) |row| {
        board.write(u16, row.address, .nonsequential, 0xFFFF);

        try expectEqual(row.read_back, board.read(u16, row.address, .nonsequential));
    }
}

test "a FIFO whose timer overflows is refilled by its transfer channel and plays what was moved" {
    for ([_]struct { fifo: u1, fifo_address: u32, channel_address: u32 }{
        .{ .fifo = 0, .fifo_address = 0x0400_00A0, .channel_address = 0x0400_00BC },
        .{ .fifo = 1, .fifo_address = 0x0400_00A4, .channel_address = 0x0400_00C8 },
    }) |row| {
        var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
        board.write(u32, 0x0200_0000, .nonsequential, 0x0403_0201);
        board.write(u32, 0x0400_0084, .nonsequential, 0x0000_0080);
        board.write(u32, row.channel_address, .nonsequential, 0x0200_0000);
        board.write(u32, row.channel_address + 4, .nonsequential, row.fifo_address);
        board.write(u32, row.channel_address + 8, .nonsequential, 0xB000_0000);

        board.write(u32, timer_0_address, .nonsequential, 0x0080_FFC0);
        for (0..64 + 32) |_| board.internal();
        try expectEqual(.{ 0, 0 }, .{ board.apu.fifoSample(0), board.apu.fifoSample(1) });
        for (0..64) |_| board.internal();

        try expectEqual(1, board.apu.fifoSample(row.fifo));
        try expectEqual(0, board.apu.fifoSample(~row.fifo));
    }
}

test "the FIFO registers read open bus" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u32, 0x0400_0084, .nonsequential, 0x0000_0080);
    board.write(u32, 0x0400_00A0, .nonsequential, 0x1111_1111);
    board.write(u32, 0x1000_0000, .nonsequential, 0x1234_5678);

    try expectEqual(0x1234_5678, board.read(u32, 0x0400_00A0, .nonsequential));
    try expectEqual(0x1234_5678, board.read(u32, 0x0400_00A4, .nonsequential));
}

test "a video register that does not read back reads open bus, and so does the space after the video registers" {
    const background_2_pa_address = 0x0400_0020;
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u16, background_2_pa_address, .nonsequential, 0x0100);
    board.write(u32, 0x1000_0000, .nonsequential, 0x1234_5678);

    try expectEqual(0x5678, board.read(u16, background_2_pa_address, .nonsequential));
    try expectEqual(0x1234, board.read(u16, 0x0400_0056, .nonsequential));
    try expectEqual(0x5678, board.read(u16, 0x0400_0058, .nonsequential));
}

test "each background's control is at 0x08 + 2b of the video registers and its two scrolls are at 0x10 + 4b" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    for ([_]u32{ 0, 1, 2, 3 }) |background| {
        board.write(u16, 0x0400_0008 + 2 * background, .nonsequential, @intCast(0x0100 + background));
        board.write(u16, 0x0400_0010 + 4 * background, .nonsequential, @intCast(0x0010 + background));
        board.write(u16, 0x0400_0012 + 4 * background, .nonsequential, @intCast(0x0020 + background));
    }

    for ([_]u32{ 0, 1, 2, 3 }) |background| {
        const written = board.ppu.backgrounds[background];
        try expectEqual(.{ 0x0100 + background, 0x0010 + background, 0x0020 + background }, .{ @backingInt(written.control), written.scroll_x, written.scroll_y });
        try expectEqual(0x0100 + background, board.read(u16, 0x0400_0008 + 2 * background, .nonsequential));
    }
}

test "writes to the video registers and video RAM draw background 2 into the frame" {
    const background_2_pa_address = 0x0400_0020;
    const background_2_x_address = 0x0400_0028;
    const background_2_y_address = 0x0400_002C;
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u16, display_control_address, .nonsequential, 0x0403);
    for ([_]u16{ 0x0100, 0x0100, 0x0100, 0x0200 }, 0..) |step, index| {
        board.write(u16, background_2_pa_address + 2 * @as(u32, @intCast(index)), .nonsequential, step);
    }
    board.write(u32, background_2_x_address, .nonsequential, 0x0FFF_FF00);
    board.write(u8, background_2_x_address + 1, .nonsequential, 0xFE);
    board.write(u32, background_2_y_address, .nonsequential, 0x0FFF_FF00);
    board.write(u16, video_ram_address + 2 * (240 * 13 + 8), .nonsequential, 0x7FFF);

    for (0..2 * 228 * 1232) |_| board.internal();

    var expected: [160][240]Ppu.Colour = @splat(@splat(.black));
    expected[4][6] = .white;
    try expectEqual(expected, board.ppu.frame);
}

// GBATEK, "LCD I/O BG Rotation/Scaling".
test "background 3's four steps are written at 0x0400_0030 to 0x0400_0037 and its reference point at 0x0400_0038 to 0x0400_003F" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    for ([_]u16{ 0x0101, 0x0102, 0x0103, 0x0104 }, 0..) |step, index| {
        board.write(u16, 0x0400_0030 + 2 * @as(u32, @intCast(index)), .nonsequential, step);
    }
    board.write(u32, 0x0400_0038, .nonsequential, 0x0123_4567);
    board.write(u32, 0x0400_003C, .nonsequential, 0x0765_4321);

    const background_3 = board.ppu.affine_fetches[1];
    try expectEqual([4]i16{ 0x0101, 0x0102, 0x0103, 0x0104 }, .{ background_3.x.step_per_pixel, background_3.x.step_per_line, background_3.y.step_per_pixel, background_3.y.step_per_line });
    try expectEqual([2]i28{ 0x0123_4567, 0x0765_4321 }, .{ background_3.x.reference, background_3.y.reference });
}

// GBATEK, "LCD I/O Window Feature".
test "the windows' bounds are written at 0x0400_0040 to 0x0400_0047 and the two layer registers are at 0x0400_0048 and 0x0400_004A" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    for ([_]u16{ 0x0102, 0x0304, 0x0506, 0x0708 }, 0..) |bounds, index| {
        board.write(u16, 0x0400_0040 + 2 * @as(u32, @intCast(index)), .nonsequential, bounds);
    }
    board.write(u16, 0x0400_0048, .nonsequential, 0x1122);
    board.write(u16, 0x0400_004A, .nonsequential, 0x3334);

    const windows = board.ppu.windows;
    try expectEqual([4]u16{ 0x0102, 0x0304, 0x0506, 0x0708 }, .{ @backingInt(windows.horizontal[0].bounds), @backingInt(windows.horizontal[1].bounds), @backingInt(windows.vertical[0].bounds), @backingInt(windows.vertical[1].bounds) });
    try expectEqual(.{ 0x1122, 0x3334 }, .{ board.read(u16, 0x0400_0048, .nonsequential), board.read(u16, 0x0400_004A, .nonsequential) });
}

fn displayingAtCycle(display_control: u16, cycle: u64) Board {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u16, display_control_address, .nonsequential, display_control);
    while (board.cycles < cycle) board.internal();
    return board;
}

test "a palette read, write or opcode fetch repeats a cycle in which the display reads the palette" {
    var early = displayingAtCycle(mode_0, first_palette_read_cycle - 1);
    var reading = displayingAtCycle(mode_0, first_palette_read_cycle);
    var writing = displayingAtCycle(mode_0, first_palette_read_cycle);
    var fetching = displayingAtCycle(mode_0, first_palette_read_cycle);
    var late = displayingAtCycle(mode_0, first_palette_read_cycle + 1);

    try expectEqual(.{ 1, 2, 1 }, .{
        cyclesOf(&early, u16, palette_address, .nonsequential),
        cyclesOf(&reading, u16, palette_address, .nonsequential),
        cyclesOf(&late, u16, palette_address, .nonsequential),
    });
    writing.write(u8, palette_address, .nonsequential, 0);
    _ = fetching.fetch(u16, palette_address, .nonsequential);
    try expectEqual(.{ first_palette_read_cycle + 2, first_palette_read_cycle + 2 }, .{ writing.cycles, fetching.cycles });
}

test "a video RAM access repeats a cycle in which the display fetches a bitmap pixel, and one to the object tiles in that cycle does not" {
    var background = displayingAtCycle(mode_3_with_background_2, first_bitmap_fetch_cycle);
    var objects = displayingAtCycle(mode_3_with_background_2, first_bitmap_fetch_cycle);
    var late = displayingAtCycle(mode_3_with_background_2, first_bitmap_fetch_cycle + 1);

    try expectEqual(.{ 2, 1, 1 }, .{
        cyclesOf(&background, u16, video_ram_address, .nonsequential),
        cyclesOf(&objects, u16, object_tiles_address, .nonsequential),
        cyclesOf(&late, u16, video_ram_address, .nonsequential),
    });
}

test "a video RAM access repeats each of two cycles in a row in which the display fetches for a text background" {
    var one_background = displayingAtCycle(mode_0_with_background_0, first_text_fetch_cycle);
    var at_first = displayingAtCycle(mode_0_with_backgrounds_0_and_1, first_text_fetch_cycle);
    var at_second = displayingAtCycle(mode_0_with_backgrounds_0_and_1, first_text_fetch_cycle + 1);
    var late = displayingAtCycle(mode_0_with_backgrounds_0_and_1, first_text_fetch_cycle + 2);

    try expectEqual(.{ 2, 3, 2, 1 }, .{
        cyclesOf(&one_background, u16, video_ram_address, .nonsequential),
        cyclesOf(&at_first, u16, video_ram_address, .nonsequential),
        cyclesOf(&at_second, u16, video_ram_address, .nonsequential),
        cyclesOf(&late, u16, video_ram_address, .nonsequential),
    });
}

test "either cycle of a 32-bit access to video memory repeats, the second as well as the first" {
    var first = displayingAtCycle(mode_0, first_palette_read_cycle);
    var second = displayingAtCycle(mode_0, first_palette_read_cycle - 1);
    var neither = displayingAtCycle(mode_0, first_palette_read_cycle + 1);

    try expectEqual(.{ 3, 3, 2 }, .{
        cyclesOf(&first, u32, palette_address, .nonsequential),
        cyclesOf(&second, u32, palette_address, .nonsequential),
        cyclesOf(&neither, u32, palette_address, .nonsequential),
    });
}

test "an access waits only for the memory it addresses" {
    var video_ram_at_palette_read = displayingAtCycle(mode_0, first_palette_read_cycle);
    var palette_at_fetch = displayingAtCycle(mode_3_with_background_2, first_bitmap_fetch_cycle);
    var attributes_at_fetch = displayingAtCycle(mode_3_with_background_2, first_bitmap_fetch_cycle);
    var attributes_at_palette_read = displayingAtCycle(mode_0, first_palette_read_cycle);

    try expectEqual(.{ 1, 1, 1, 1 }, .{
        cyclesOf(&video_ram_at_palette_read, u16, video_ram_address, .nonsequential),
        cyclesOf(&palette_at_fetch, u16, palette_address, .nonsequential),
        cyclesOf(&attributes_at_fetch, u16, object_attributes_address, .nonsequential),
        cyclesOf(&attributes_at_palette_read, u16, object_attributes_address, .nonsequential),
    });
}

test "an access to the object attributes or the object tiles repeats a cycle in which the display reads that memory for an object" {
    var attributes_at_attribute_read = displayingAtCycle(mode_0_with_objects, attribute_read_alone_cycle);
    var attributes_late = displayingAtCycle(mode_0_with_objects, attribute_read_alone_cycle + 1);
    var attributes_at_tile_read = displayingAtCycle(mode_0_with_objects, tile_read_alone_cycle);
    var tiles_at_tile_read = displayingAtCycle(mode_0_with_objects, tile_read_alone_cycle);
    var tiles_late = displayingAtCycle(mode_0_with_objects, tile_read_alone_cycle + 1);
    var tiles_at_attribute_read = displayingAtCycle(mode_0_with_objects, attribute_read_alone_cycle);
    var background_at_tile_read = displayingAtCycle(mode_0_with_objects, tile_read_alone_cycle);

    try expectEqual(.{ 2, 1, 1 }, .{
        cyclesOf(&attributes_at_attribute_read, u16, object_attributes_address, .nonsequential),
        cyclesOf(&attributes_late, u16, object_attributes_address, .nonsequential),
        cyclesOf(&attributes_at_tile_read, u16, object_attributes_address, .nonsequential),
    });
    try expectEqual(.{ 2, 1, 1, 1 }, .{
        cyclesOf(&tiles_at_tile_read, u16, object_tiles_address, .nonsequential),
        cyclesOf(&tiles_late, u16, object_tiles_address, .nonsequential),
        cyclesOf(&tiles_at_attribute_read, u16, object_tiles_address, .nonsequential),
        cyclesOf(&background_at_tile_read, u16, video_ram_address, .nonsequential),
    });
}

test "no palette access waits under forced blank, after a line's last pixel or in vertical blank" {
    var blanked = displayingAtCycle(forced_blank, first_palette_read_cycle);
    var after_last_pixel = displayingAtCycle(mode_0, first_palette_read_cycle + 4 * 240);
    var vertical_blank = displayingAtCycle(mode_0, 160 * 1232 + first_palette_read_cycle);

    try expectEqual(.{ 1, 1, 1 }, .{
        cyclesOf(&blanked, u16, palette_address, .nonsequential),
        cyclesOf(&after_last_pixel, u16, palette_address, .nonsequential),
        cyclesOf(&vertical_blank, u16, palette_address, .nonsequential),
    });
}

// NBA hw-test, bus/128kb-boundary.
test "a data burst lasts through an access that waits for the display" {
    const rom_read_cycles = 5;
    var board = displayingAtCycle(mode_0, first_palette_read_cycle - rom_read_cycles);

    _ = board.read(u16, 0x0800_0000, .nonsequential);
    board.write(u16, palette_address, .nonsequential, 0);

    try expectEqual(first_palette_read_cycle + 2, board.cycles);
    try expectEqual(3, cyclesOf(&board, u16, 0x0800_0002, .sequential));
}

const registers_written_by_start_transfer = 3;
const start_delay = 2;
const idle_cycle = 1;
const transfer_read_after_start = registers_written_by_start_transfer + start_delay + idle_cycle;
const transfer_write_after_start = transfer_read_after_start + 1;
const cpu_read = 1;
const behind_one_halfword = idle_cycle + (1 + 1) + idle_cycle + cpu_read;
const behind_one_word_to_video_ram = idle_cycle + (1 + 2) + idle_cycle + cpu_read;

fn cyclesOfAReadBehindATransfer(board: *Board, source: u32, destination: u32, count: u16, control: u16) u64 {
    startTransfer(board, 3, source, destination, count, control);
    board.internal();
    board.internal();
    return cyclesOf(board, u8, 0x0300_0000, .nonsequential);
}

test "a transfer's write to video RAM repeats a cycle in which the display fetches a bitmap pixel, then stores its unit" {
    const write_at_fetch = first_bitmap_fetch_cycle - transfer_write_after_start;
    var waiting = displayingAtCycle(mode_3_with_background_2, write_at_fetch);
    var late = displayingAtCycle(mode_3_with_background_2, write_at_fetch + 1);
    waiting.store(u16, 0x0300_0000, 0x1234);

    try expectEqual(.{ behind_one_halfword + 1, behind_one_halfword }, .{
        cyclesOfAReadBehindATransfer(&waiting, 0x0300_0000, video_ram_address, 1, 0),
        cyclesOfAReadBehindATransfer(&late, 0x0300_0000, video_ram_address, 1, 0),
    });
    try expectEqual(0x1234, waiting.load(u16, video_ram_address));
}

test "a transfer's write to the palette repeats a cycle in which the display reads the palette" {
    const write_at_palette_read = first_palette_read_cycle - transfer_write_after_start;
    var waiting = displayingAtCycle(mode_0, write_at_palette_read);
    var late = displayingAtCycle(mode_0, write_at_palette_read + 1);

    try expectEqual(.{ behind_one_halfword + 1, behind_one_halfword }, .{
        cyclesOfAReadBehindATransfer(&waiting, 0x0300_0000, palette_address, 1, 0),
        cyclesOfAReadBehindATransfer(&late, 0x0300_0000, palette_address, 1, 0),
    });
}

test "a transfer's read from video RAM repeats a cycle in which the display fetches a bitmap pixel" {
    const read_at_fetch = first_bitmap_fetch_cycle - transfer_read_after_start;
    var waiting = displayingAtCycle(mode_3_with_background_2, read_at_fetch);
    var late = displayingAtCycle(mode_3_with_background_2, read_at_fetch + 1);

    try expectEqual(.{ behind_one_halfword + 1, behind_one_halfword }, .{
        cyclesOfAReadBehindATransfer(&waiting, video_ram_address, 0x0300_0100, 1, 0),
        cyclesOfAReadBehindATransfer(&late, video_ram_address, 0x0300_0100, 1, 0),
    });
}

test "a transfer's write to the object attributes or the object tiles repeats a cycle in which the display reads that memory for an object" {
    const write_at_attribute_read = attribute_read_alone_cycle - transfer_write_after_start;
    const write_at_tile_read = tile_read_alone_cycle - transfer_write_after_start;
    var attributes_waiting = displayingAtCycle(mode_0_with_objects, write_at_attribute_read);
    var attributes_late = displayingAtCycle(mode_0_with_objects, write_at_attribute_read + 1);
    var tiles_waiting = displayingAtCycle(mode_0_with_objects, write_at_tile_read);
    var tiles_late = displayingAtCycle(mode_0_with_objects, write_at_tile_read + 1);

    try expectEqual(.{ behind_one_halfword + 1, behind_one_halfword, behind_one_halfword + 1, behind_one_halfword }, .{
        cyclesOfAReadBehindATransfer(&attributes_waiting, 0x0300_0000, object_attributes_address, 1, 0),
        cyclesOfAReadBehindATransfer(&attributes_late, 0x0300_0000, object_attributes_address, 1, 0),
        cyclesOfAReadBehindATransfer(&tiles_waiting, 0x0300_0000, object_tiles_address, 1, 0),
        cyclesOfAReadBehindATransfer(&tiles_late, 0x0300_0000, object_tiles_address, 1, 0),
    });
}

test "either cycle of a transfer's 32-bit write to video RAM repeats, the second as well as the first" {
    const first_at_fetch = first_bitmap_fetch_cycle - transfer_write_after_start;
    const second_at_fetch = first_at_fetch - 1;
    var first = displayingAtCycle(mode_3_with_background_2, first_at_fetch);
    var second = displayingAtCycle(mode_3_with_background_2, second_at_fetch);
    var neither = displayingAtCycle(mode_3_with_background_2, first_at_fetch + 1);

    try expectEqual(.{ behind_one_word_to_video_ram + 1, behind_one_word_to_video_ram + 1, behind_one_word_to_video_ram }, .{
        cyclesOfAReadBehindATransfer(&first, 0x0300_0000, video_ram_address, 1, dma_words),
        cyclesOfAReadBehindATransfer(&second, 0x0300_0000, video_ram_address, 1, dma_words),
        cyclesOfAReadBehindATransfer(&neither, 0x0300_0000, video_ram_address, 1, dma_words),
    });
}

// NBA hw-test, bus/128kb-boundary.
test "a data burst lasts through a transfer's access that waits for the display" {
    const rom_read_cycles = 5;
    const write_at_fetch = first_bitmap_fetch_cycle - transfer_read_after_start - rom_read_cycles;
    var waiting = displayingAtCycle(mode_3_with_background_2, write_at_fetch);
    var never_waiting = displayingAtCycle(forced_blank, write_at_fetch);

    const unwaited = cyclesOfAReadBehindATransfer(&never_waiting, 0x0800_0000, video_ram_address, 2, 0);
    try expectEqual(unwaited + 1, cyclesOfAReadBehindATransfer(&waiting, 0x0800_0000, video_ram_address, 2, 0));
}

fn stepsUntilATransferToVideoRamWakes(transfer_start: u64) !usize {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u16, display_control_address, .nonsequential, mode_3_with_background_2);
    _ = board.fetch(u32, 0x0000_0000, .nonsequential);
    board.write(u16, interrupt_enable_address, .nonsequential, dma_0_interrupt);
    while (board.cycles < transfer_start) board.internal();
    startTransfer(&board, 0, 0x0300_0000, video_ram_address, 1, dma_interrupt);
    board.write(u8, halt_address, .nonsequential, 0x00);
    return stepsUntilResumed(&board);
}

test "a transfer whose last write waits raises its interrupt a cycle later" {
    const write_at_fetch = first_bitmap_fetch_cycle - transfer_write_after_start;

    try expectEqual(.{ 7, 6 }, .{
        try stepsUntilATransferToVideoRamWakes(write_at_fetch),
        try stepsUntilATransferToVideoRamWakes(write_at_fetch + 1),
    });
}

test "a CPU access is recorded at the cycle it completes, with what it moved" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    var records: [3]Trace.Record = undefined;
    var trace: Trace = .init(&records);
    board.trace = &trace;

    board.write(u16, 0x0200_0002, .nonsequential, 0x1234);
    const written_at = board.cycles;
    _ = board.read(u8, 0x0200_0003, .sequential);
    const read_at = board.cycles;
    _ = board.fetch(u32, 0x0200_0000, .nonsequential);

    try expectEqual(Trace.Record{ .cycle = written_at, .event = .{ .bus_access = .{ .by = .cpu, .kind = .write, .address = 0x0200_0002, .width = 16, .value = 0x1234, .access = .nonsequential } } }, trace.at(0));
    try expectEqual(Trace.Record{ .cycle = read_at, .event = .{ .bus_access = .{ .by = .cpu, .kind = .read, .address = 0x0200_0003, .width = 8, .value = 0x12, .access = .sequential } } }, trace.at(1));
    try expectEqual(Trace.Record{ .cycle = board.cycles, .event = .{ .bus_access = .{ .by = .cpu, .kind = .opcode_fetch, .address = 0x0200_0000, .width = 32, .value = 0x1234_0000, .access = .nonsequential } } }, trace.at(2));
}

test "a transfer's load and store are recorded as accesses by its channel, at its unit's width" {
    const Unit = struct { control: u16, width: u8, value: u32 };
    for ([_]Unit{
        .{ .control = 0, .width = 16, .value = 0x1111 },
        .{ .control = dma_words, .width = 32, .value = 0x1111_1111 },
    }) |unit| {
        var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
        board.store(u32, 0x0201_0040, 0x1111_1111);
        startTransfer(&board, 2, 0x0201_0040, 0x0300_0100, 1, unit.control);
        var records: [3]Trace.Record = undefined;
        var trace: Trace = .init(&records);
        board.trace = &trace;

        for (0..100) |_| board.internal();

        try expectEqual(2, trace.count());
        try expectEqual(Trace.Event{ .bus_access = .{ .by = .{ .transfer = 2 }, .kind = .read, .address = 0x0201_0040, .width = unit.width, .value = unit.value, .access = .nonsequential } }, trace.at(0).event);
        try expectEqual(Trace.Event{ .bus_access = .{ .by = .{ .transfer = 2 }, .kind = .write, .address = 0x0300_0100, .width = unit.width, .value = unit.value, .access = .nonsequential } }, trace.at(1).event);
        try expectEqual(trace.at(0).cycle + 1, trace.at(1).cycle);
    }
}

test "the sources raised in a cycle are recorded at that cycle, and a cycle raising none records nothing" {
    var board: Board = .powerOn(&zeroed_bios, &.{}, .none);
    board.write(u16, key_control_address, .nonsequential, a_selected_with_interrupt);
    board.keypad.held = .{ .a = true };
    var records: [2]Trace.Record = undefined;
    var trace: Trace = .init(&records);
    board.trace = &trace;

    board.internal();
    const raised_at = board.cycles;
    board.internal();

    try expectEqual(1, trace.count());
    try expectEqual(Trace.Record{ .cycle = raised_at, .event = .{ .interrupts_raised = .{ .keypad = true } } }, trace.at(0));
}
