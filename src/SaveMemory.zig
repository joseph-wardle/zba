const std = @import("std");
const Flash = @import("SaveMemory/Flash.zig");
const Eeprom = @import("SaveMemory/Eeprom.zig");
const SaveMemory = @This();

chip: Chip,

pub const Kind = union(enum) { none, static_ram, flash: Flash.Part, eeprom: Eeprom.Part };

// GBATEK, "GBA Cart Backup SRAM/FRAM".
const Chip = union(enum) {
    none,
    static_ram: [32 * 1024]u8,
    flash: Flash,
    eeprom: Eeprom,
};

pub fn powerOn(kind: Kind) SaveMemory {
    return .{ .chip = switch (kind) {
        .none => .none,
        .static_ram => .{ .static_ram = @splat(0xFF) },
        .flash => |part| .{ .flash = .powerOn(part) },
        .eeprom => |part| .{ .eeprom = .powerOn(part) },
    } };
}

pub fn bytes(save_memory: *SaveMemory) []u8 {
    return switch (save_memory.chip) {
        .none => &.{},
        .static_ram => |*static_ram| static_ram,
        .flash => |*flash| flash.bytes(),
        .eeprom => |*eeprom| eeprom.bytes(),
    };
}

pub fn tick(save_memory: *SaveMemory) void {
    switch (save_memory.chip) {
        .none, .static_ram => {},
        .flash => |*flash| flash.tick(),
        .eeprom => |*eeprom| eeprom.tick(),
    }
}

pub fn read(save_memory: *SaveMemory, address: u32) u8 {
    return switch (save_memory.chip) {
        .none, .static_ram, .eeprom => save_memory.load(address),
        .flash => |*flash| flash.read(address),
    };
}

pub fn load(save_memory: *const SaveMemory, address: u32) u8 {
    return switch (save_memory.chip) {
        .none, .eeprom => 0xFF,
        .static_ram => |*static_ram| static_ram[address % static_ram.len],
        .flash => |*flash| flash.load(address),
    };
}

pub fn write(save_memory: *SaveMemory, address: u32, value: u8) void {
    switch (save_memory.chip) {
        .none, .eeprom => {},
        .static_ram => |*static_ram| static_ram[address % static_ram.len] = value,
        .flash => |*flash| flash.write(address, value),
    }
}

pub fn readBit(save_memory: *SaveMemory) ?u1 {
    return switch (save_memory.chip) {
        .none, .static_ram, .flash => null,
        .eeprom => |*eeprom| eeprom.read(),
    };
}

pub fn loadBit(save_memory: *const SaveMemory) ?u1 {
    return switch (save_memory.chip) {
        .none, .static_ram, .flash => null,
        .eeprom => |*eeprom| eeprom.load(),
    };
}

pub fn writeBit(save_memory: *SaveMemory, bit: u1) void {
    switch (save_memory.chip) {
        .none, .static_ram, .flash => {},
        .eeprom => |*eeprom| eeprom.write(bit),
    }
}

const expectEqual = std.testing.expectEqual;

test "static RAM holds 0xFF in every byte at power-on" {
    var save_memory: SaveMemory = .powerOn(.static_ram);

    try expectEqual(true, std.mem.allEqual(u8, save_memory.bytes(), 0xFF));
}

test "static RAM lends its 32 KB, a flash chip or an EEPROM all of its bytes, and a cartridge with no save chip nothing" {
    for ([_]struct { kind: Kind, size: usize }{
        .{ .kind = .static_ram, .size = 32 * 1024 },
        .{ .kind = .{ .flash = .sst_39vf512 }, .size = 64 * 1024 },
        .{ .kind = .{ .flash = .macronix_mx29l010 }, .size = 128 * 1024 },
        .{ .kind = .{ .eeprom = .rohm_9853 }, .size = 512 },
        .{ .kind = .{ .eeprom = .rohm_9854 }, .size = 8 * 1024 },
        .{ .kind = .none, .size = 0 },
    }) |row| {
        var save_memory: SaveMemory = .powerOn(row.kind);

        try expectEqual(row.size, save_memory.bytes().len);
    }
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

test "an EEPROM answers the save region as a cartridge with no save chip does" {
    var save_memory: SaveMemory = .powerOn(.{ .eeprom = .rohm_9853 });

    save_memory.write(0x0E00_0000, 0x5A);

    try expectEqual(.{ 0xFF, 0xFF, 0xFF }, .{ save_memory.read(0x0E00_0000), save_memory.load(0x0E00_0000), save_memory.bytes()[0] });
}

test "only an EEPROM answers one bit at a time" {
    for ([_]struct { kind: Kind, bit: ?u1 }{
        .{ .kind = .none, .bit = null },
        .{ .kind = .static_ram, .bit = null },
        .{ .kind = .{ .flash = .sst_39vf512 }, .bit = null },
        .{ .kind = .{ .eeprom = .rohm_9853 }, .bit = 1 },
    }) |row| {
        var save_memory: SaveMemory = .powerOn(row.kind);

        save_memory.writeBit(1);

        try expectEqual(.{ row.bit, row.bit }, .{ save_memory.loadBit(), save_memory.readBit() });
    }
}
