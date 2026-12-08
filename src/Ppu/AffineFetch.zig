const std = @import("std");
const Ppu = @import("../Ppu.zig");
const AffineFetch = @This();

x: Axis,
y: Axis,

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

pub fn powerOn() AffineFetch {
    return .{ .x = .power_on, .y = .power_on };
}

pub fn lineBegins(fetch: *AffineFetch, first_of_frame: bool) void {
    fetch.x.lineBegins(first_of_frame);
    fetch.y.lineBegins(first_of_frame);
}

pub fn lineEnds(fetch: *AffineFetch) void {
    fetch.x.line_start +%= fetch.x.step_per_line;
    fetch.y.line_start +%= fetch.y.step_per_line;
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

test "power-on leaves the reference point, the steps and the position zero, with no write waiting" {
    const fetch: AffineFetch = .powerOn();

    for ([_]Axis{ fetch.x, fetch.y }) |axis| {
        try expectEqual(.{ 0, false, 0, 0, 0, 0 }, .{ axis.reference, axis.reference_written, axis.step_per_pixel, axis.step_per_line, axis.line_start, axis.position });
    }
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

    fetch.lineEnds();
    fetch.lineBegins(false);
    try expectEqual(colour(0x0002), fetch.fetchBitmap(.colours_240_by_160, 0, &video_ram));
}

// NanoBoyAdvance hw-test, "ppu/bgx".
test "a reference point written during a line is taken when the next line begins, each coordinate by itself" {
    var fetch = at(20 * one, 10 * one);
    fetch.y.writeStepPerLine(one, 0xFFFF);
    fetch.lineEnds();

    fetch.x.writeReference(.low, 50 * one, 0xFFFF);
    try expectEqual(.{ 20 * one, 10 * one }, .{ fetch.x.position, fetch.y.position });
    fetch.lineBegins(false);
    try expectEqual(.{ 50 * one, 11 * one }, .{ fetch.x.position, fetch.y.position });

    fetch.lineEnds();
    fetch.y.writeReference(.low, 70 * one, 0xFFFF);
    fetch.lineBegins(false);
    try expectEqual(.{ 50 * one, 70 * one }, .{ fetch.x.position, fetch.y.position });

    fetch.lineEnds();
    fetch.lineBegins(false);
    try expectEqual(.{ 50 * one, 71 * one }, .{ fetch.x.position, fetch.y.position });
}

// NanoBoyAdvance hw-test, "ppu/bgx".
test "the first line of a frame begins at the reference point, written or not" {
    var fetch = at(20 * one, 10 * one);
    fetch.x.writeStepPerLine(one, 0xFFFF);
    fetch.y.writeStepPerLine(one, 0xFFFF);
    fetch.lineEnds();
    fetch.lineBegins(false);
    try expectEqual(.{ 21 * one, 11 * one }, .{ fetch.x.position, fetch.y.position });

    fetch.lineEnds();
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
    fetch.lineEnds();
    fetch.lineBegins(false);
    try expectEqual(std.math.maxInt(i28), fetch.y.position);
}
