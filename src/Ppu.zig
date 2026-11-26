const std = @import("std");
const Ppu = @This();

display_control: DisplayControl,
palette: [0x400]u8,
video_ram: [0x1_8000]u8,
object_attributes: [0x400]u8,

// GBATEK, "LCD I/O Display Control".
const DisplayControl = packed struct(u16) {
    mode: u3,
    rest: u13,
};

pub fn powerOn() Ppu {
    return .{
        .display_control = @fromBackingInt(0),
        .palette = @splat(0),
        .video_ram = @splat(0),
        .object_attributes = @splat(0),
    };
}

pub fn displayControl(ppu: *const Ppu) u16 {
    return @backingInt(ppu.display_control);
}

pub fn writeDisplayControl(ppu: *Ppu, value: u16, mask: u16) void {
    ppu.display_control = @fromBackingInt((@backingInt(ppu.display_control) & ~mask) | (value & mask));
}

pub fn readPalette(ppu: *const Ppu, comptime Data: type, aligned: u32) Data {
    return std.mem.readInt(Data, ppu.palette[aligned % ppu.palette.len ..][0..@sizeOf(Data)], .little);
}

// alyosha-tas, "memory/PAL_8_bit_writes".
pub fn writePalette(ppu: *Ppu, comptime Data: type, aligned: u32, value: Data) void {
    const index = aligned % ppu.palette.len;
    if (Data == u8) {
        ppu.palette[index & ~@as(usize, 1) ..][0..2].* = @splat(value);
    } else std.mem.writeInt(Data, ppu.palette[index..][0..@sizeOf(Data)], value, .little);
}

pub fn readVideoRam(ppu: *const Ppu, comptime Data: type, aligned: u32) Data {
    const index = ppu.videoRamIndex(aligned) orelse return 0;
    return std.mem.readInt(Data, ppu.video_ram[index..][0..@sizeOf(Data)], .little);
}

// GBATEK, "Writing 8bit Data to Video Memory"; alyosha-tas, "memory/VRAM_8_bit_writes", for the byte that lands.
pub fn writeVideoRam(ppu: *Ppu, comptime Data: type, aligned: u32, value: Data) void {
    const index = ppu.videoRamIndex(aligned) orelse return;
    if (Data == u8) {
        if (index >= ppu.objectTilesStart()) return;
        ppu.video_ram[index & ~@as(usize, 1) ..][0..2].* = @splat(value);
    } else std.mem.writeInt(Data, ppu.video_ram[index..][0..@sizeOf(Data)], value, .little);
}

fn objectTilesStart(ppu: *const Ppu) usize {
    return if (ppu.display_control.mode >= 3) 0x1_4000 else 0x1_0000;
}

// NanoBoyAdvance hw-test, "vram-mirror".
fn videoRamIndex(ppu: *const Ppu, aligned: u32) ?usize {
    const offset = aligned % 0x2_0000;
    if (offset < ppu.video_ram.len) return offset;
    const repeated = offset - 0x8000;
    return if (repeated < ppu.objectTilesStart()) null else repeated;
}

pub fn readObjectAttributes(ppu: *const Ppu, comptime Data: type, aligned: u32) Data {
    return std.mem.readInt(Data, ppu.object_attributes[aligned % ppu.object_attributes.len ..][0..@sizeOf(Data)], .little);
}

// GBATEK, "Writing 8bit Data to Video Memory".
pub fn writeObjectAttributes(ppu: *Ppu, comptime Data: type, aligned: u32, value: Data) void {
    if (Data == u8) return;
    std.mem.writeInt(Data, ppu.object_attributes[aligned % ppu.object_attributes.len ..][0..@sizeOf(Data)], value, .little);
}

const expectEqual = std.testing.expectEqual;

const tile_modes = [_]u16{ 0, 1, 2 };
const bitmap_modes = [_]u16{ 3, 4, 5, 6, 7 };

fn inMode(mode: u16) Ppu {
    var ppu: Ppu = .powerOn();
    ppu.writeDisplayControl(mode, 0xFFFF);
    return ppu;
}

test "power-on leaves the display control and all three memories zero" {
    const ppu: Ppu = .powerOn();

    try expectEqual(0, ppu.displayControl());
    try expectEqual(@as([0x400]u8, @splat(0)), ppu.palette);
    try expectEqual(@as([0x1_8000]u8, @splat(0)), ppu.video_ram);
    try expectEqual(@as([0x400]u8, @splat(0)), ppu.object_attributes);
}

test "the display control reads back every bit written, changing only the lanes in the mask" {
    var ppu: Ppu = .powerOn();

    ppu.writeDisplayControl(0xFFFF, 0xFFFF);
    try expectEqual(0xFFFF, ppu.displayControl());
    ppu.writeDisplayControl(0x1234, 0xFF00);
    try expectEqual(0x12FF, ppu.displayControl());
    ppu.writeDisplayControl(0xFF00, 0x00FF);
    try expectEqual(0x1200, ppu.displayControl());
}

test "the palette reads back at every width, low byte first" {
    var ppu: Ppu = .powerOn();

    ppu.writePalette(u32, 0x10, 0x4433_2211);
    ppu.writePalette(u16, 0x14, 0x6655);

    try expectEqual(0x4433_2211, ppu.readPalette(u32, 0x10));
    try expectEqual(.{ 0x2211, 0x4433, 0x6655 }, .{ ppu.readPalette(u16, 0x10), ppu.readPalette(u16, 0x12), ppu.readPalette(u16, 0x14) });
    try expectEqual(.{ 0x11, 0x22, 0x66 }, .{ ppu.readPalette(u8, 0x10), ppu.readPalette(u8, 0x11), ppu.readPalette(u8, 0x15) });
}

test "the palette repeats every 0x400" {
    var ppu: Ppu = .powerOn();

    ppu.writePalette(u16, 0x0500_07FE, 0xBEEF);

    try expectEqual(0xBEEF, ppu.readPalette(u16, 0x0500_03FE));
    try expectEqual(0xBEEF, ppu.readPalette(u16, 0x05FF_FFFE));
}

// alyosha-tas, "memory/PAL_8_bit_writes".
test "a byte written to the palette lands on both bytes of its halfword" {
    var ppu: Ppu = .powerOn();

    ppu.writePalette(u8, 0x20, 0xAB);
    ppu.writePalette(u8, 0x23, 0xCD);

    try expectEqual(0xCDCD_ABAB, ppu.readPalette(u32, 0x20));
}

test "video RAM reads back at every width, low byte first" {
    var ppu: Ppu = .powerOn();

    ppu.writeVideoRam(u32, 0x1_7FF8, 0x4433_2211);
    ppu.writeVideoRam(u16, 0x1_7FFC, 0x6655);

    try expectEqual(0x4433_2211, ppu.readVideoRam(u32, 0x1_7FF8));
    try expectEqual(.{ 0x2211, 0x4433, 0x6655 }, .{ ppu.readVideoRam(u16, 0x1_7FF8), ppu.readVideoRam(u16, 0x1_7FFA), ppu.readVideoRam(u16, 0x1_7FFC) });
    try expectEqual(.{ 0x11, 0x22, 0x66 }, .{ ppu.readVideoRam(u8, 0x1_7FF8), ppu.readVideoRam(u8, 0x1_7FF9), ppu.readVideoRam(u8, 0x1_7FFD) });
}

test "video RAM repeats every 0x20000" {
    var ppu: Ppu = .powerOn();

    ppu.writeVideoRam(u16, 0x0602_0000, 0xBEEF);
    ppu.writeVideoRam(u16, 0x06FF_7FFE, 0xF00D);

    try expectEqual(.{ 0xBEEF, 0xF00D }, .{ ppu.readVideoRam(u16, 0x0600_0000), ppu.readVideoRam(u16, 0x0601_7FFE) });
}

// NanoBoyAdvance hw-test, "vram-mirror".
test "in a tile mode the last 0x8000 of video RAM's 0x20000 is the 0x8000 before it" {
    for (tile_modes) |mode| {
        var ppu = inMode(mode);

        ppu.writeVideoRam(u16, 0x1_8000, 0x1111);
        ppu.writeVideoRam(u16, 0x1_7FFE, 0x2222);

        try expectEqual(.{ 0x1111, 0x2222 }, .{ ppu.readVideoRam(u16, 0x1_0000), ppu.readVideoRam(u16, 0x1_FFFE) });
    }
}

// NanoBoyAdvance hw-test, "vram-mirror".
test "in a bitmap mode the first 0x4000 of video RAM's last 0x8000 reads zero and drops writes, and the rest still repeats" {
    for (bitmap_modes) |mode| {
        var ppu = inMode(mode);
        ppu.writeVideoRam(u32, 0x1_0000, 0x1111_1111);
        ppu.writeVideoRam(u32, 0x1_3FFC, 0x2222_2222);

        ppu.writeVideoRam(u32, 0x1_8000, 0x3333_3333);
        ppu.writeVideoRam(u32, 0x1_BFFC, 0x4444_4444);
        ppu.writeVideoRam(u32, 0x1_C000, 0x5555_5555);

        try expectEqual(.{ 0, 0, 0x5555_5555 }, .{ ppu.readVideoRam(u32, 0x1_8000), ppu.readVideoRam(u32, 0x1_BFFC), ppu.readVideoRam(u32, 0x1_C000) });
        try expectEqual(.{ 0x1111_1111, 0x2222_2222, 0x5555_5555 }, .{ ppu.readVideoRam(u32, 0x1_0000), ppu.readVideoRam(u32, 0x1_3FFC), ppu.readVideoRam(u32, 0x1_4000) });
    }
}

// alyosha-tas, "memory/VRAM_8_bit_writes".
test "a byte written to video RAM below the object tiles lands on both bytes of its halfword" {
    for (tile_modes) |mode| {
        var ppu = inMode(mode);

        ppu.writeVideoRam(u8, 0x0000, 0xAB);
        ppu.writeVideoRam(u8, 0xFFFF, 0xCD);

        try expectEqual(.{ 0x0000_ABAB, 0xCDCD }, .{ ppu.readVideoRam(u32, 0x0000), ppu.readVideoRam(u16, 0xFFFE) });
    }
    for (bitmap_modes) |mode| {
        var ppu = inMode(mode);

        ppu.writeVideoRam(u8, 0x1_3FFF, 0xCD);

        try expectEqual(0xCDCD, ppu.readVideoRam(u16, 0x1_3FFE));
    }
}

// GBATEK, "Writing 8bit Data to Video Memory".
test "a byte written to the object tiles is dropped, through the repeat too" {
    for (tile_modes) |mode| {
        var ppu = inMode(mode);

        ppu.writeVideoRam(u8, 0x1_0000, 0xAB);
        ppu.writeVideoRam(u8, 0x1_FFFF, 0xCD);

        try expectEqual(.{ 0, 0 }, .{ ppu.readVideoRam(u16, 0x1_0000), ppu.readVideoRam(u16, 0x1_7FFE) });
    }
    for (bitmap_modes) |mode| {
        var ppu = inMode(mode);

        ppu.writeVideoRam(u8, 0x1_4000, 0xAB);
        ppu.writeVideoRam(u8, 0x1_FFFF, 0xCD);

        try expectEqual(.{ 0, 0 }, .{ ppu.readVideoRam(u16, 0x1_4000), ppu.readVideoRam(u16, 0x1_7FFE) });
    }
}

test "the object attributes read back at every width, low byte first" {
    var ppu: Ppu = .powerOn();

    ppu.writeObjectAttributes(u32, 0x10, 0x4433_2211);
    ppu.writeObjectAttributes(u16, 0x14, 0x6655);

    try expectEqual(0x4433_2211, ppu.readObjectAttributes(u32, 0x10));
    try expectEqual(.{ 0x2211, 0x4433, 0x6655 }, .{ ppu.readObjectAttributes(u16, 0x10), ppu.readObjectAttributes(u16, 0x12), ppu.readObjectAttributes(u16, 0x14) });
    try expectEqual(.{ 0x11, 0x22, 0x66 }, .{ ppu.readObjectAttributes(u8, 0x10), ppu.readObjectAttributes(u8, 0x11), ppu.readObjectAttributes(u8, 0x15) });
}

test "the object attributes repeat every 0x400" {
    var ppu: Ppu = .powerOn();

    ppu.writeObjectAttributes(u16, 0x0700_07FE, 0xBEEF);

    try expectEqual(0xBEEF, ppu.readObjectAttributes(u16, 0x0700_03FE));
    try expectEqual(0xBEEF, ppu.readObjectAttributes(u16, 0x07FF_FFFE));
}

test "a byte written to the object attributes is dropped" {
    var ppu: Ppu = .powerOn();
    ppu.writeObjectAttributes(u16, 0x20, 0x1234);

    ppu.writeObjectAttributes(u8, 0x20, 0xAB);
    ppu.writeObjectAttributes(u8, 0x21, 0xCD);

    try expectEqual(0x1234, ppu.readObjectAttributes(u16, 0x20));
}
