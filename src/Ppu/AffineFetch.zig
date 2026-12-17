const std = @import("std");
const Ppu = @import("../Ppu.zig");
const AffineFetch = @This();

x: Axis,
y: Axis,
map_entry: u8,

// GBATEK, "LCD I/O BG Rotation/Scaling": every value is signed with 8 fractional bits.
pub const Axis = struct {
    reference: i28,
    reference_written: bool,
    step_per_pixel: i16,
    step_per_line: i16,
    line_start: i28,
    position: i28,

    const power_on: Axis = .{
        .reference = 0,
        .reference_written = false,
        .step_per_pixel = 0,
        .step_per_line = 0,
        .line_start = 0,
        .position = 0,
    };

    pub fn writeReference(axis: *Axis, half: Half, value: u16, mask: u16) void {
        const shift: u5 = switch (half) {
            .low => 0,
            .high => 16,
        };
        const old: u32 = @as(u28, @bitCast(axis.reference));
        const new = (old & ~(@as(u32, mask) << shift)) | (@as(u32, value & mask) << shift);
        axis.reference = @bitCast(@as(u28, @truncate(new)));
        axis.reference_written = true;
    }

    pub fn writeStepPerPixel(axis: *Axis, value: u16, mask: u16) void {
        axis.step_per_pixel = merged(axis.step_per_pixel, value, mask);
    }

    pub fn writeStepPerLine(axis: *Axis, value: u16, mask: u16) void {
        axis.step_per_line = merged(axis.step_per_line, value, mask);
    }

    fn merged(old: i16, value: u16, mask: u16) i16 {
        return @bitCast((@as(u16, @bitCast(old)) & ~mask) | (value & mask));
    }

    // NanoBoyAdvance hw-test, "ppu/bgx".
    fn lineBegins(axis: *Axis, first_of_frame: bool) void {
        if (first_of_frame or axis.reference_written) axis.line_start = axis.reference;
        axis.reference_written = false;
        axis.position = axis.line_start;
    }
};

pub const Half = enum { low, high };

// GBATEK, "LCD VRAM Bitmap BG Modes".
pub const Bitmap = enum {
    colours_240_by_160,
    palette_indices_240_by_160,
    colours_160_by_128,
};

const second_bitmap_frame_start = 0xA000;
const background_video_ram_size = 0x1_0000;

pub fn powerOn() AffineFetch {
    return .{ .x = .power_on, .y = .power_on, .map_entry = 0 };
}

pub fn lineBegins(fetch: *AffineFetch, first_of_frame: bool) void {
    fetch.x.lineBegins(first_of_frame);
    fetch.y.lineBegins(first_of_frame);
}

pub fn lineEnds(fetch: *AffineFetch, steps: u5) void {
    fetch.x.line_start +%= @as(i28, steps) * fetch.x.step_per_line;
    fetch.y.line_start +%= @as(i28, steps) * fetch.y.step_per_line;
}

const MapPosition = struct { x: usize, y: usize, map_size: usize, is_in_map: bool };

// GBATEK, "LCD I/O BG Control", for the map's size.
fn mapPosition(fetch: *const AffineFetch, control: Ppu.BackgroundControl) MapPosition {
    const map_size = @as(i28, 128) << @as(u2, @bitCast(control.size));
    const x = fetch.x.position >> 8;
    const y = fetch.y.position >> 8;
    return .{
        .x = @intCast(@mod(x, map_size)),
        .y = @intCast(@mod(y, map_size)),
        .map_size = @intCast(map_size),
        .is_in_map = x >= 0 and x < map_size and y >= 0 and y < map_size,
    };
}

// GBATEK, "LCD VRAM BG Screen Data Format (BG Map)": one byte an entry.
pub fn fetchMapEntry(fetch: *AffineFetch, control: Ppu.BackgroundControl, video_ram: *const [0x1_8000]u8) bool {
    const position = fetch.mapPosition(control);
    const address = @as(usize, control.map_block) * 0x800 + position.y / 8 * (position.map_size / 8) + position.x / 8;
    const is_readable = address < background_video_ram_size;
    fetch.map_entry = if (is_readable) video_ram[address] else 0;
    return is_readable;
}

// GBATEK, "LCD I/O BG Control": a position outside the map is transparent unless bit 13 wraps it.
pub fn fetchTilePixel(fetch: *AffineFetch, control: Ppu.BackgroundControl, video_ram: *const [0x1_8000]u8) Ppu.BackgroundPixel {
    const position = fetch.mapPosition(control);
    fetch.x.position +%= fetch.x.step_per_pixel;
    fetch.y.position +%= fetch.y.step_per_pixel;

    const address = @as(usize, control.tile_block) * 0x4000 + @as(usize, fetch.map_entry) * 64 + 8 * (position.y % 8) + position.x % 8;
    const index = video_ram[address];
    const is_shown = control.wraps or position.is_in_map;
    return if (index == 0 or !is_shown) .transparent else .{ .palette_index = index };
}

pub fn fetchBitmap(fetch: *AffineFetch, bitmap: Bitmap, bitmap_frame: u1, video_ram: *const [0x1_8000]u8) Ppu.BackgroundPixel {
    const x = fetch.x.position >> 8;
    const y = fetch.y.position >> 8;
    fetch.x.position +%= fetch.x.step_per_pixel;
    fetch.y.position +%= fetch.y.step_per_pixel;

    const bitmap_width: usize, const bitmap_height: usize = switch (bitmap) {
        .colours_240_by_160, .palette_indices_240_by_160 => .{ 240, 160 },
        .colours_160_by_128 => .{ 160, 128 },
    };
    if (x < 0 or x >= bitmap_width or y < 0 or y >= bitmap_height) return .transparent;
    const pixel = @as(usize, @intCast(y)) * bitmap_width + @as(usize, @intCast(x));
    const bitmap_start = @as(usize, bitmap_frame) * second_bitmap_frame_start;

    switch (bitmap) {
        .colours_240_by_160 => return .{ .colour = .fromHalfword(std.mem.readInt(u16, video_ram[2 * pixel ..][0..2], .little)) },
        .colours_160_by_128 => return .{ .colour = .fromHalfword(std.mem.readInt(u16, video_ram[bitmap_start + 2 * pixel ..][0..2], .little)) },
        .palette_indices_240_by_160 => {
            const index = video_ram[bitmap_start + pixel];
            return if (index == 0) .transparent else .{ .palette_index = index };
        },
    }
}

const expectEqual = std.testing.expectEqual;
const BackgroundPixel = Ppu.BackgroundPixel;

const one = 0x100;

fn at(x: i28, y: i28) AffineFetch {
    var fetch: AffineFetch = .powerOn();
    writeWholeReference(&fetch.x, x);
    writeWholeReference(&fetch.y, y);
    fetch.lineBegins(true);
    return fetch;
}

fn writeWholeReference(axis: *Axis, coordinate: i28) void {
    const bits: u28 = @bitCast(coordinate);
    axis.writeReference(.low, @truncate(bits), 0xFFFF);
    axis.writeReference(.high, @truncate(bits >> 16), 0xFFFF);
}

fn colour(halfword: u16) BackgroundPixel {
    return .{ .colour = .fromHalfword(halfword) };
}

fn videoRamWith(halfwords: []const struct { usize, u16 }) [0x1_8000]u8 {
    var video_ram: [0x1_8000]u8 = @splat(0);
    for (halfwords) |entry| {
        const offset, const halfword = entry;
        std.mem.writeInt(u16, video_ram[offset..][0..2], halfword, .little);
    }
    return video_ram;
}

test "power-on leaves the reference point, the steps, the position and the map entry zero, with no write waiting" {
    const fetch: AffineFetch = .powerOn();

    for ([_]Axis{ fetch.x, fetch.y }) |axis| {
        try expectEqual(.{ 0, false, 0, 0, 0, 0 }, .{ axis.reference, axis.reference_written, axis.step_per_pixel, axis.step_per_line, axis.line_start, axis.position });
    }
    try expectEqual(0, fetch.map_entry);
}

// GBATEK, "LCD VRAM Bitmap BG Modes".
test "a 240 by 160 bitmap of colours has one halfword a pixel, row after row, whatever the frame select" {
    const video_ram = videoRamWith(&.{ .{ 2 * (240 * 3 + 7), 0x1234 }, .{ 2 * (240 * 159 + 239), 0x5678 }, .{ 0xA000 + 2 * (240 * 3 + 7), 0x7FFF } });

    for ([_]u1{ 0, 1 }) |frame| {
        var fetch = at(7 * one, 3 * one);
        try expectEqual(colour(0x1234), fetch.fetchBitmap(.colours_240_by_160, frame, &video_ram));
        fetch = at(239 * one, 159 * one);
        try expectEqual(colour(0x5678), fetch.fetchBitmap(.colours_240_by_160, frame, &video_ram));
    }
}

// GBATEK, "LCD VRAM Bitmap BG Modes".
test "a 240 by 160 bitmap of palette indices has one byte a pixel, in the frame selected" {
    var video_ram: [0x1_8000]u8 = @splat(0);
    video_ram[240 * 3 + 7] = 0x12;
    video_ram[0xA000 + 240 * 3 + 7] = 0x34;
    video_ram[0xA000 + 240 * 159 + 239] = 0xFF;

    var fetch = at(7 * one, 3 * one);
    try expectEqual(BackgroundPixel{ .palette_index = 0x12 }, fetch.fetchBitmap(.palette_indices_240_by_160, 0, &video_ram));
    fetch = at(7 * one, 3 * one);
    try expectEqual(BackgroundPixel{ .palette_index = 0x34 }, fetch.fetchBitmap(.palette_indices_240_by_160, 1, &video_ram));
    fetch = at(239 * one, 159 * one);
    try expectEqual(BackgroundPixel{ .palette_index = 0xFF }, fetch.fetchBitmap(.palette_indices_240_by_160, 1, &video_ram));
}

test "palette index 0 is transparent" {
    var video_ram: [0x1_8000]u8 = @splat(0xFF);
    video_ram[240 * 3 + 7] = 0;

    var fetch = at(7 * one, 3 * one);
    try expectEqual(BackgroundPixel.transparent, fetch.fetchBitmap(.palette_indices_240_by_160, 0, &video_ram));
}

// GBATEK, "LCD VRAM Bitmap BG Modes".
test "a 160 by 128 bitmap of colours has one halfword a pixel, in the frame selected" {
    const video_ram = videoRamWith(&.{ .{ 2 * (160 * 3 + 7), 0x1234 }, .{ 0xA000 + 2 * (160 * 3 + 7), 0x5678 }, .{ 0xA000 + 2 * (160 * 127 + 159), 0x7FFF } });

    var fetch = at(7 * one, 3 * one);
    try expectEqual(colour(0x1234), fetch.fetchBitmap(.colours_160_by_128, 0, &video_ram));
    fetch = at(7 * one, 3 * one);
    try expectEqual(colour(0x5678), fetch.fetchBitmap(.colours_160_by_128, 1, &video_ram));
    fetch = at(159 * one, 127 * one);
    try expectEqual(colour(0x7FFF), fetch.fetchBitmap(.colours_160_by_128, 1, &video_ram));
}

test "a position outside the bitmap is transparent on every side" {
    const video_ram: [0x1_8000]u8 = @splat(0xFF);

    for ([_]struct { Bitmap, i28, i28 }{
        .{ .colours_240_by_160, -1, 0 },
        .{ .colours_240_by_160, 240 * one, 0 },
        .{ .colours_240_by_160, 0, -1 },
        .{ .colours_240_by_160, 0, 160 * one },
        .{ .palette_indices_240_by_160, -1, 0 },
        .{ .palette_indices_240_by_160, 240 * one, 0 },
        .{ .palette_indices_240_by_160, 0, -1 },
        .{ .palette_indices_240_by_160, 0, 160 * one },
        .{ .colours_160_by_128, -1, 0 },
        .{ .colours_160_by_128, 160 * one, 0 },
        .{ .colours_160_by_128, 0, -1 },
        .{ .colours_160_by_128, 0, 128 * one },
    }) |case| {
        const bitmap, const x, const y = case;
        var fetch = at(x, y);
        try expectEqual(BackgroundPixel.transparent, fetch.fetchBitmap(bitmap, 0, &video_ram));
    }
}

test "the fraction of a position is dropped, towards minus infinity" {
    const video_ram = videoRamWith(&.{ .{ 2 * (240 * 3 + 7), 0x1234 }, .{ 0, 0x5678 } });

    var fetch = at(7 * one + 0xFF, 3 * one + 0xFF);
    try expectEqual(colour(0x1234), fetch.fetchBitmap(.colours_240_by_160, 0, &video_ram));
    fetch = at(0xFF, 0xFF);
    try expectEqual(colour(0x5678), fetch.fetchBitmap(.colours_240_by_160, 0, &video_ram));
    fetch = at(-1, 0);
    try expectEqual(BackgroundPixel.transparent, fetch.fetchBitmap(.colours_240_by_160, 0, &video_ram));
}

test "each fetch steps the position by the two steps per pixel" {
    const video_ram = videoRamWith(&.{ .{ 2 * (240 * 10 + 20), 0x0001 }, .{ 2 * (240 * 9 + 22), 0x0002 }, .{ 2 * (240 * 8 + 24), 0x0003 } });
    var fetch = at(20 * one, 10 * one);
    fetch.x.writeStepPerPixel(2 * one, 0xFFFF);
    fetch.y.writeStepPerPixel(@bitCast(@as(i16, -one)), 0xFFFF);

    try expectEqual(colour(0x0001), fetch.fetchBitmap(.colours_240_by_160, 0, &video_ram));
    try expectEqual(colour(0x0002), fetch.fetchBitmap(.colours_240_by_160, 0, &video_ram));
    try expectEqual(colour(0x0003), fetch.fetchBitmap(.colours_240_by_160, 0, &video_ram));
}

test "a fetch outside the bitmap steps the position too" {
    const video_ram = videoRamWith(&.{.{ 0, 0x1234 }});
    var fetch = at(-2 * one, 0);
    fetch.x.writeStepPerPixel(one, 0xFFFF);

    try expectEqual(BackgroundPixel.transparent, fetch.fetchBitmap(.colours_240_by_160, 0, &video_ram));
    try expectEqual(BackgroundPixel.transparent, fetch.fetchBitmap(.colours_240_by_160, 0, &video_ram));
    try expectEqual(colour(0x1234), fetch.fetchBitmap(.colours_240_by_160, 0, &video_ram));
}

test "a line begins where the last began, moved by the two steps per line if it ended" {
    const video_ram = videoRamWith(&.{ .{ 2 * (240 * 10 + 20), 0x0001 }, .{ 2 * (240 * 12 + 19), 0x0002 } });
    var fetch = at(20 * one, 10 * one);
    fetch.x.writeStepPerPixel(one, 0xFFFF);
    fetch.x.writeStepPerLine(@bitCast(@as(i16, -one)), 0xFFFF);
    fetch.y.writeStepPerLine(2 * one, 0xFFFF);
    _ = fetch.fetchBitmap(.colours_240_by_160, 0, &video_ram);
    _ = fetch.fetchBitmap(.colours_240_by_160, 0, &video_ram);

    fetch.lineBegins(false);
    try expectEqual(colour(0x0001), fetch.fetchBitmap(.colours_240_by_160, 0, &video_ram));

    fetch.lineEnds(1);
    fetch.lineBegins(false);
    try expectEqual(colour(0x0002), fetch.fetchBitmap(.colours_240_by_160, 0, &video_ram));
}

// NanoBoyAdvance hw-test, "ppu/bgx".
test "a reference point written during a line is taken when the next line begins, each coordinate by itself" {
    var fetch = at(20 * one, 10 * one);
    fetch.y.writeStepPerLine(one, 0xFFFF);
    fetch.lineEnds(1);

    fetch.x.writeReference(.low, 50 * one, 0xFFFF);
    try expectEqual(.{ 20 * one, 10 * one }, .{ fetch.x.position, fetch.y.position });
    fetch.lineBegins(false);
    try expectEqual(.{ 50 * one, 11 * one }, .{ fetch.x.position, fetch.y.position });

    fetch.lineEnds(1);
    fetch.y.writeReference(.low, 70 * one, 0xFFFF);
    fetch.lineBegins(false);
    try expectEqual(.{ 50 * one, 70 * one }, .{ fetch.x.position, fetch.y.position });

    fetch.lineEnds(1);
    fetch.lineBegins(false);
    try expectEqual(.{ 50 * one, 71 * one }, .{ fetch.x.position, fetch.y.position });
}

test "a line's end moves the line start by the step per line as many times as it is given steps, and not at all for none" {
    var fetch = at(20 * one, 10 * one);
    fetch.x.writeStepPerLine(one, 0xFFFF);
    fetch.y.writeStepPerLine(@bitCast(@as(i16, -one)), 0xFFFF);

    fetch.lineEnds(0);
    fetch.lineBegins(false);
    try expectEqual(.{ 20 * one, 10 * one }, .{ fetch.x.position, fetch.y.position });

    fetch.lineEnds(16);
    fetch.lineBegins(false);
    try expectEqual(.{ 36 * one, -6 * one }, .{ fetch.x.position, fetch.y.position });
}

// NanoBoyAdvance hw-test, "ppu/bgx".
test "the first line of a frame begins at the reference point, written or not" {
    var fetch = at(20 * one, 10 * one);
    fetch.x.writeStepPerLine(one, 0xFFFF);
    fetch.y.writeStepPerLine(one, 0xFFFF);
    fetch.lineEnds(1);
    fetch.lineBegins(false);
    try expectEqual(.{ 21 * one, 11 * one }, .{ fetch.x.position, fetch.y.position });

    fetch.lineEnds(1);
    fetch.lineBegins(true);
    try expectEqual(.{ 20 * one, 10 * one }, .{ fetch.x.position, fetch.y.position });
}

// GBATEK, "LCD I/O BG Rotation/Scaling".
test "a reference coordinate is 28 bits in two halves, signed, changing only the lanes in the mask" {
    var fetch: AffineFetch = .powerOn();

    fetch.x.writeReference(.low, 0x5678, 0xFFFF);
    fetch.x.writeReference(.high, 0x0234, 0xFFFF);
    try expectEqual(0x234_5678, fetch.x.reference);

    fetch.x.writeReference(.low, 0xFFAB, 0x00FF);
    fetch.x.writeReference(.high, 0x01FF, 0xFF00);
    try expectEqual(0x134_56AB, fetch.x.reference);

    fetch.x.writeReference(.high, 0xFFFF, 0xFFFF);
    try expectEqual(-0xA955, fetch.x.reference);
    fetch.x.writeReference(.high, 0xF7FF, 0xFFFF);
    try expectEqual(0x7FF_56AB, fetch.x.reference);
    try expectEqual(0, fetch.y.reference);
}

test "a step is taken as signed and changes only the lanes in the mask" {
    var fetch: AffineFetch = .powerOn();

    fetch.x.writeStepPerPixel(0x1234, 0xFFFF);
    fetch.x.writeStepPerPixel(0xFFFF, 0xFF00);
    fetch.y.writeStepPerLine(0x1234, 0xFFFF);
    fetch.y.writeStepPerLine(0x00FF, 0x00FF);

    try expectEqual(.{ -0x00CC, 0 }, .{ fetch.x.step_per_pixel, fetch.x.step_per_line });
    try expectEqual(.{ 0, 0x12FF }, .{ fetch.y.step_per_pixel, fetch.y.step_per_line });
}

test "a position wraps at 28 bits" {
    var fetch = at(std.math.maxInt(i28), std.math.minInt(i28));
    fetch.x.writeStepPerPixel(1, 0xFFFF);
    fetch.y.writeStepPerLine(0xFFFF, 0xFFFF);
    const video_ram: [0x1_8000]u8 = @splat(0);

    _ = fetch.fetchBitmap(.colours_240_by_160, 0, &video_ram);
    try expectEqual(std.math.minInt(i28), fetch.x.position);
    fetch.lineEnds(1);
    fetch.lineBegins(false);
    try expectEqual(std.math.maxInt(i28), fetch.y.position);
}

fn controlWith(bits: u16) Ppu.BackgroundControl {
    return @fromBackingInt(bits);
}

fn fetchTile(fetch: *AffineFetch, control: Ppu.BackgroundControl, video_ram: *const [0x1_8000]u8) BackgroundPixel {
    _ = fetch.fetchMapEntry(control, video_ram);
    return fetch.fetchTilePixel(control, video_ram);
}

// GBATEK, "LCD VRAM BG Screen Data Format (BG Map)".
test "an affine map has one byte an entry, in the map block, in rows of 16, 32, 64 or 128 entries by the size" {
    for (0..4) |size| {
        const control = controlWith(@intCast(0x0200 | size << 14));
        const entries_in_a_row = @as(usize, 16) << @intCast(size);
        var video_ram: [0x1_8000]u8 = @splat(0);
        video_ram[0x1000 + 3 * entries_in_a_row + 5] = 7;
        video_ram[7 * 64 + 8 * 2 + 1] = 0x21;

        var fetch = at((8 * 5 + 1) * one, (8 * 3 + 2) * one);
        try expectEqual(true, fetch.fetchMapEntry(control, &video_ram));
        try expectEqual(BackgroundPixel{ .palette_index = 0x21 }, fetch.fetchTilePixel(control, &video_ram));
    }
}

// GBATEK, "LCD VRAM Character Data".
test "an affine tile is 64 palette indices in the tile block, whatever the colours bit, and index 0 is transparent" {
    var video_ram: [0x1_8000]u8 = @splat(0);
    video_ram[0] = 3;
    video_ram[0x8000 + 3 * 64 + 8 * 7 + 7] = 9;

    for ([_]u16{ 0x0008, 0x0088 }) |bits| {
        var fetch = at(7 * one, 7 * one);
        try expectEqual(BackgroundPixel{ .palette_index = 9 }, fetchTile(&fetch, controlWith(bits), &video_ram));
        fetch = at(6 * one, 7 * one);
        try expectEqual(BackgroundPixel.transparent, fetchTile(&fetch, controlWith(bits), &video_ram));
    }
}

// NanoBoyAdvance hw-docs, "ppu/background".
test "a position outside the map is transparent on every side, and its map entry is read all the same" {
    const video_ram: [0x1_8000]u8 = @splat(0x11);
    const control = controlWith(0);

    for ([_]struct { i28, i28 }{ .{ -1, 0 }, .{ 128 * one, 0 }, .{ 0, -1 }, .{ 0, 128 * one } }) |case| {
        const x, const y = case;
        var fetch = at(x, y);
        try expectEqual(true, fetch.fetchMapEntry(control, &video_ram));
        try expectEqual(BackgroundPixel.transparent, fetch.fetchTilePixel(control, &video_ram));
    }

    var fetch = at(127 * one, 127 * one);
    try expectEqual(BackgroundPixel{ .palette_index = 0x11 }, fetchTile(&fetch, control, &video_ram));
}

// GBATEK, "LCD I/O BG Control".
test "with bit 13 of the control set a position outside the map wraps into it" {
    var video_ram: [0x1_8000]u8 = @splat(0);
    video_ram[16 * 1 + 15] = 2;
    video_ram[2 * 64 + 8 * 1 + 7] = 5;

    var fetch = at(-1, (128 + 9) * one);
    try expectEqual(BackgroundPixel{ .palette_index = 5 }, fetchTile(&fetch, controlWith(0x2000), &video_ram));
    fetch = at((128 + 127) * one, -119 * one);
    try expectEqual(BackgroundPixel{ .palette_index = 5 }, fetchTile(&fetch, controlWith(0x2000), &video_ram));
}

test "an affine map entry at or past 64 KB is not read and is tile 0" {
    const control = controlWith(0xDF00);
    var video_ram: [0x1_8000]u8 = @splat(0);
    video_ram[0xFFFF] = 5;
    video_ram[0x1_007F] = 5;
    video_ram[5 * 64 + 8 * 7] = 2;
    video_ram[0] = 1;
    var fetch = at(1016 * one, 127 * one);
    fetch.y.writeStepPerPixel(one, 0xFFFF);

    try expectEqual(true, fetch.fetchMapEntry(control, &video_ram));
    try expectEqual(BackgroundPixel{ .palette_index = 2 }, fetch.fetchTilePixel(control, &video_ram));
    try expectEqual(false, fetch.fetchMapEntry(control, &video_ram));
    try expectEqual(BackgroundPixel{ .palette_index = 1 }, fetch.fetchTilePixel(control, &video_ram));
}

test "the map read leaves the position and the tile read steps it by the two steps per pixel, in the map or out of it" {
    const video_ram: [0x1_8000]u8 = @splat(0);
    const y: i28 = 10 * one;

    for ([_]i28{ 20 * one, -20 * one }) |x| {
        var fetch = at(x, y);
        fetch.x.writeStepPerPixel(2 * one, 0xFFFF);
        fetch.y.writeStepPerPixel(@bitCast(@as(i16, -one)), 0xFFFF);

        _ = fetch.fetchMapEntry(controlWith(0), &video_ram);
        try expectEqual(.{ x, y }, .{ fetch.x.position, fetch.y.position });
        _ = fetch.fetchTilePixel(controlWith(0), &video_ram);
        try expectEqual(.{ x + 2 * one, y - one }, .{ fetch.x.position, fetch.y.position });
    }
}
