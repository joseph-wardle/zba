const std = @import("std");
const Mosaic = @This();

sizes: Sizes,
backgrounds: Block,
objects: Block,

// GBATEK, "LCD I/O Mosaic Function".
const Sizes = packed struct(u16) {
    backgrounds: Size,
    objects: Size,
};

const Size = packed struct(u8) { width_less_one: u4, height_less_one: u4 };

pub const Block = struct {
    across: u4,
    down: u4,
    first_column: usize,
    first_line: u8,

    const power_on: Block = .{ .across = 0, .down = 0, .first_column = 0, .first_line = 0 };

    // NanoBoyAdvance, commit 44896b2, for a count past a lowered size running on; ares, "ares/gba/ppu/object.cpp", for it passing 15 without a new block.
    fn lineBegins(block: *Block, size: Size, line: u8) void {
        if (line == 0 or block.down == size.height_less_one) {
            block.down = 0;
            block.first_line = line;
        } else block.down +%= 1;
    }

    fn columnBegins(block: *Block, size: Size, x: usize) void {
        if (x == 0 or block.across == size.width_less_one) {
            block.across = 0;
            block.first_column = x;
        } else block.across +%= 1;
    }
};

pub fn powerOn() Mosaic {
    return .{ .sizes = @fromBackingInt(0), .backgrounds = .power_on, .objects = .power_on };
}

pub fn write(mosaic: *Mosaic, value: u16, mask: u16) void {
    mosaic.sizes = @fromBackingInt((@backingInt(mosaic.sizes) & ~mask) | (value & mask));
}

pub fn backgroundLineBegins(mosaic: *Mosaic, line: u8) void {
    mosaic.backgrounds.lineBegins(mosaic.sizes.backgrounds, line);
}

pub fn objectLineBegins(mosaic: *Mosaic, line: u8) void {
    mosaic.objects.lineBegins(mosaic.sizes.objects, line);
}

pub fn columnBegins(mosaic: *Mosaic, x: usize) void {
    mosaic.backgrounds.columnBegins(mosaic.sizes.backgrounds, x);
    mosaic.objects.columnBegins(mosaic.sizes.objects, x);
}

pub fn backgroundStepsDue(mosaic: *const Mosaic) u5 {
    const height_less_one = mosaic.sizes.backgrounds.height_less_one;
    return if (mosaic.backgrounds.down == height_less_one) @as(u5, height_less_one) + 1 else 0;
}

const expectEqual = std.testing.expectEqual;

fn withSizes(sizes: u16) Mosaic {
    var mosaic: Mosaic = .powerOn();
    mosaic.write(sizes, 0xFFFF);
    return mosaic;
}

fn firstLinesFrom(mosaic: *Mosaic, comptime count: usize, first: u8) [count]u8 {
    var first_lines: [count]u8 = undefined;
    for (&first_lines, first..) |*first_line, line| {
        mosaic.backgroundLineBegins(@intCast(line));
        first_line.* = mosaic.backgrounds.first_line;
    }
    return first_lines;
}

fn firstColumnsFrom(mosaic: *Mosaic, comptime count: usize, first: usize) [count]usize {
    var first_columns: [count]usize = undefined;
    for (&first_columns, first..) |*first_column, x| {
        mosaic.columnBegins(x);
        first_column.* = mosaic.backgrounds.first_column;
    }
    return first_columns;
}

test "a block of backgrounds is as tall as bits 4 to 7 and one more, the first beginning on line 0" {
    var mosaic = withSizes(0x0020);

    try expectEqual([8]u8{ 0, 0, 0, 3, 3, 3, 6, 6 }, firstLinesFrom(&mosaic, 8, 0));
}

test "line 0 begins a block wherever the last one had reached" {
    var mosaic = withSizes(0x0040);
    _ = firstLinesFrom(&mosaic, 228, 0);

    try expectEqual([6]u8{ 0, 0, 0, 0, 0, 5 }, firstLinesFrom(&mosaic, 6, 0));
}

test "a block across is as wide as bits 0 to 3 and one more, the first beginning at column 0" {
    var mosaic = withSizes(0x0002);

    try expectEqual([8]usize{ 0, 0, 0, 3, 3, 3, 6, 6 }, firstColumnsFrom(&mosaic, 8, 0));
}

test "column 0 begins a block wherever the last one had reached" {
    var mosaic = withSizes(0x0004);
    _ = firstColumnsFrom(&mosaic, 4, 0);

    try expectEqual([6]usize{ 0, 0, 0, 0, 0, 5 }, firstColumnsFrom(&mosaic, 6, 0));
}

test "a block already taller than a height written goes on until its count has passed 15 and come to the height" {
    var mosaic = withSizes(0x0030);
    _ = firstLinesFrom(&mosaic, 3, 0);

    mosaic.write(0x0010, 0xFFFF);

    try expectEqual(@as([15]u8, @splat(0)) ++ [3]u8{ 18, 18, 20 }, firstLinesFrom(&mosaic, 18, 3));
}

test "a block already wider than a width written goes on until its count has passed 15 and come to the width" {
    var mosaic = withSizes(0x0003);
    _ = firstColumnsFrom(&mosaic, 3, 0);

    mosaic.write(0x0001, 0xFFFF);

    try expectEqual(@as([15]usize, @splat(0)) ++ [3]usize{ 18, 18, 20 }, firstColumnsFrom(&mosaic, 18, 3));
}

test "the steps due to a background are a block's height on its last line and none before it" {
    var mosaic = withSizes(0x0020);
    var steps_due: [4]u5 = undefined;

    for (&steps_due, 0..) |*steps, line| {
        mosaic.backgroundLineBegins(@intCast(line));
        steps.* = mosaic.backgroundStepsDue();
    }

    try expectEqual([4]u5{ 0, 0, 3, 0 }, steps_due);
}

test "the objects' block has its width in bits 8 to 11 and its height in bits 12 to 15, and its own counts" {
    var mosaic = withSizes(0x2100);
    var first_lines: [6]u8 = undefined;
    var first_columns: [4]usize = undefined;

    for (&first_lines, 0..) |*first_line, line| {
        mosaic.objectLineBegins(@intCast(line));
        first_line.* = mosaic.objects.first_line;
    }
    for (&first_columns, 0..) |*first_column, x| {
        mosaic.columnBegins(x);
        first_column.* = mosaic.objects.first_column;
    }

    try expectEqual(.{ [6]u8{ 0, 0, 0, 3, 3, 3 }, [4]usize{ 0, 0, 2, 2 } }, .{ first_lines, first_columns });
    try expectEqual(.{ 0, 3 }, .{ mosaic.backgrounds.first_line, mosaic.backgrounds.first_column });
}

test "a write changes the lanes in the mask and no others" {
    var mosaic = withSizes(0x0020);

    mosaic.write(0x10FF, 0xFF00);
    mosaic.objectLineBegins(0);
    mosaic.objectLineBegins(1);
    mosaic.objectLineBegins(2);

    try expectEqual(.{ 2, [4]u8{ 0, 0, 0, 3 } }, .{ mosaic.objects.first_line, firstLinesFrom(&mosaic, 4, 0) });
}
