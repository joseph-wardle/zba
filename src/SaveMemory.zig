const std = @import("std");
const SaveMemory = @This();

chip: Chip,

pub const Kind = enum { none, static_ram };

// GBATEK, "GBA Cart Backup SRAM/FRAM".
const Chip = union(Kind) {
    none,
    static_ram: [32 * 1024]u8,
};

pub fn powerOn(kind: Kind) SaveMemory {
    return .{ .chip = switch (kind) {
        .none => .none,
        .static_ram => .{ .static_ram = @splat(0xFF) },
    } };
}

pub fn bytes(save_memory: *SaveMemory) []u8 {
    return switch (save_memory.chip) {
        .none => &.{},
        .static_ram => |*static_ram| static_ram,
    };
}

pub fn read(save_memory: *const SaveMemory, address: u32) u8 {
    return switch (save_memory.chip) {
        .none => 0xFF,
        .static_ram => |*static_ram| static_ram[address % static_ram.len],
    };
}

pub fn write(save_memory: *SaveMemory, address: u32, value: u8) void {
    switch (save_memory.chip) {
        .none => {},
        .static_ram => |*static_ram| static_ram[address % static_ram.len] = value,
    }
}

const expectEqual = std.testing.expectEqual;

test "static RAM holds 0xFF in every byte at power-on" {
    var save_memory: SaveMemory = .powerOn(.static_ram);

    try expectEqual(true, std.mem.allEqual(u8, save_memory.bytes(), 0xFF));
}

test "static RAM lends its 32 KB, and a cartridge with no save chip lends nothing" {
    var static_ram: SaveMemory = .powerOn(.static_ram);
    var none: SaveMemory = .powerOn(.none);

    try expectEqual(.{ 32 * 1024, 0 }, .{ static_ram.bytes().len, none.bytes().len });
}

test "a byte written to static RAM reads back, and its neighbours keep theirs" {
    var save_memory: SaveMemory = .powerOn(.static_ram);

    save_memory.write(0x0E00_0021, 0x5A);

    try expectEqual(.{ 0xFF, 0x5A, 0xFF }, .{ save_memory.read(0x0E00_0020), save_memory.read(0x0E00_0021), save_memory.read(0x0E00_0022) });
}

// jsmolka gba-tests, "save/sram".
test "static RAM repeats every 32 KB, through both halves of the save region" {
    var save_memory: SaveMemory = .powerOn(.static_ram);

    save_memory.write(0x0E00_7FFF, 0x11);
    save_memory.write(0x0F00_8000, 0x22);

    try expectEqual(.{ 0x11, 0x11, 0x11 }, .{ save_memory.read(0x0E00_FFFF), save_memory.read(0x0E01_7FFF), save_memory.read(0x0F00_7FFF) });
    try expectEqual(.{ 0x22, 0x11 }, .{ save_memory.bytes()[0], save_memory.bytes()[0x7FFF] });
}

// jsmolka gba-tests, "save/none".
test "a cartridge with no save chip reads 0xFF and drops writes" {
    var save_memory: SaveMemory = .powerOn(.none);

    save_memory.write(0x0E00_0000, 0x5A);

    try expectEqual(.{ 0xFF, 0xFF }, .{ save_memory.read(0x0E00_0000), save_memory.read(0x0F00_0000) });
}
