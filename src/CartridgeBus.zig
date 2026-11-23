const std = @import("std");
const Access = @import("Cpu.zig").Access;
const CartridgeBus = @This();

wait_control: WaitControl,
cpu_holds: u8,
burst: Burst,

pub const Kind = enum { opcode, data };

const Burst = union(enum) {
    none,
    data,
    opcodes: u32,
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

const rom_start = 0x0800_0000;
const rom_range_size = 32 * 1024 * 1024;
const rom_burst_size = 128 * 1024;
const save_memory_start = 0x0E00_0000;
const first_access_cycles = [4]u8{ 5, 4, 3, 9 };
const second_access_cycles = [3][2]u8{ .{ 3, 2 }, .{ 5, 2 }, .{ 9, 2 } };

pub fn powerOn() CartridgeBus {
    return .{ .wait_control = @fromBackingInt(0), .cpu_holds = 0, .burst = .none };
}

pub fn waitControl(bus: *const CartridgeBus) u16 {
    return @backingInt(bus.wait_control);
}

pub fn writeWaitControl(bus: *CartridgeBus, value: u16, mask: u16) void {
    bus.wait_control = @fromBackingInt((bus.waitControl() & ~mask) | (value & mask));
    bus.wait_control.unused = 0;
    bus.wait_control.cartridge_is_cgb = false;
}

pub fn begin(bus: *CartridgeBus, kind: Kind, comptime Data: type, aligned: u32, access: Access) u8 {
    const in_rom = aligned < save_memory_start;
    const cycles = if (in_rom) bus.romCycles(Data, aligned, access) else first_access_cycles[bus.wait_control.save_memory];
    bus.burst = if (!in_rom) .none else switch (kind) {
        .data => .data,
        .opcode => .{ .opcodes = aligned + @sizeOf(Data) },
    };
    bus.cpu_holds = cycles;
    return cycles;
}

pub fn tick(bus: *CartridgeBus) void {
    if (bus.cpu_holds > 0) {
        bus.cpu_holds -= 1;
    } else {
        bus.burst = .none;
    }
}

// GBATEK, "GBA Memory Map" and "GBA System Control".
fn romCycles(bus: *const CartridgeBus, comptime Data: type, aligned: u32, access: Access) u8 {
    const continues_burst = access == .sequential and bus.burst != .none and aligned % rom_burst_size != 0;
    const range = (aligned - rom_start) / rom_range_size;
    const waits = switch (range) {
        0 => bus.wait_control.rom_0,
        1 => bus.wait_control.rom_1,
        else => bus.wait_control.rom_2,
    };
    const sequential_cycles = second_access_cycles[range][waits.second_access];
    const opening_cycles = if (continues_burst) sequential_cycles else first_access_cycles[waits.first_access];
    return if (Data == u32) opening_cycles + sequential_cycles else opening_cycles;
}

const expectEqual = std.testing.expectEqual;

fn held(bus: *CartridgeBus, cycles: u8) void {
    for (0..cycles) |_| bus.tick();
}

test "power-on leaves the wait-control register zero and no burst" {
    const bus: CartridgeBus = .powerOn();

    try expectEqual(0, bus.waitControl());
    try expectEqual(.none, bus.burst);
}

test "the wait-control register keeps its documented bits, in the lanes of the mask" {
    var bus: CartridgeBus = .powerOn();

    bus.writeWaitControl(0xFFFF, 0xFFFF);
    try expectEqual(0x5FFF, bus.waitControl());

    bus.writeWaitControl(0x0000, 0x00FF);
    try expectEqual(0x5F00, bus.waitControl());
}

test "a burst lasts while the CPU holds the bus and ends on the first idle cycle" {
    var bus: CartridgeBus = .powerOn();

    const cycles = bus.begin(.data, u16, 0x0800_0000, .nonsequential);
    try expectEqual(5, cycles);
    held(&bus, cycles);
    try expectEqual(.data, bus.burst);
    try expectEqual(3, bus.begin(.data, u16, 0x0800_0002, .sequential));
    held(&bus, 3);

    bus.tick();
    try expectEqual(.none, bus.burst);
    try expectEqual(5, bus.begin(.data, u16, 0x0800_0004, .sequential));
}

test "an opcode fetch leaves a burst at the address after it, which a data access continues" {
    var bus: CartridgeBus = .powerOn();

    held(&bus, bus.begin(.opcode, u32, 0x0800_0000, .nonsequential));
    try expectEqual(Burst{ .opcodes = 0x0800_0004 }, bus.burst);
    try expectEqual(3, bus.begin(.data, u16, 0x0800_0100, .sequential));
}

test "a save memory access ends a burst" {
    var bus: CartridgeBus = .powerOn();

    held(&bus, bus.begin(.data, u16, 0x0800_0000, .nonsequential));
    held(&bus, bus.begin(.data, u8, 0x0E00_0000, .nonsequential));

    try expectEqual(.none, bus.burst);
    try expectEqual(5, bus.begin(.data, u16, 0x0800_0002, .sequential));
}
