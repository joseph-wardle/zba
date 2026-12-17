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
    first_line: u8,

    const power_on: Block = .{ .across = 0, .down = 0, .first_line = 0 };

    // NanoBoyAdvance, commit 44896b2, for a count past a lowered size running on; ares, "ares/gba/ppu/object.cpp", for it passing 15 without a new block.
    fn lineBegins(block: *Block, size: Size, line: u8) void {
        if (line == 0 or block.down == size.height_less_one) {
            block.down = 0;
            block.first_line = line;
        } else block.down +%= 1;
    }

    fn columnBegins(block: *Block, size: Size, x: usize) void {
        block.across = if (x == 0 or block.across == size.width_less_one) 0 else block.across +% 1;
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

pub fn backgroundLinesEnding(mosaic: *const Mosaic) u5 {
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
    var across: [7]u4 = undefined;

    for (&across, [7]usize{ 0, 1, 2, 3, 4, 0, 1 }) |*count, x| {
        mosaic.columnBegins(x);
        count.* = mosaic.backgrounds.across;
    }

    try expectEqual([7]u4{ 0, 1, 2, 0, 1, 0, 1 }, across);
}

test "a block already taller than a height written goes on until its count has passed 15 and come to the height" {
    var mosaic = withSizes(0x0030);
    _ = firstLinesFrom(&mosaic, 3, 0);

    mosaic.write(0x0010, 0xFFFF);

    try expectEqual(@as([15]u8, @splat(0)) ++ [3]u8{ 18, 18, 20 }, firstLinesFrom(&mosaic, 18, 3));
}

test "the lines of background ending are a block's height on its last line and none before it" {
    var mosaic = withSizes(0x0020);
    var ending: [4]u5 = undefined;

    for (&ending, 0..) |*lines, line| {
        mosaic.backgroundLineBegins(@intCast(line));
        lines.* = mosaic.backgroundLinesEnding();
    }

    try expectEqual([4]u5{ 0, 0, 3, 0 }, ending);
}

test "the objects' block has its width in bits 8 to 11 and its height in bits 12 to 15, and its own counts" {
    var mosaic = withSizes(0x2100);
    var first_lines: [6]u8 = undefined;
    var across: [4]u4 = undefined;

    for (&first_lines, 0..) |*first_line, line| {
        mosaic.objectLineBegins(@intCast(line));
        first_line.* = mosaic.objects.first_line;
    }
    for (&across, 0..) |*count, x| {
        mosaic.columnBegins(x);
        count.* = mosaic.objects.across;
    }

    try expectEqual(.{ [6]u8{ 0, 0, 0, 3, 3, 3 }, [4]u4{ 0, 1, 0, 1 } }, .{ first_lines, across });
    try expectEqual(Block.power_on, mosaic.backgrounds);
}

test "a write changes only the lanes in the mask" {
    var mosaic = withSizes(0x0020);

    mosaic.write(0xFFFF, 0xFF00);

    try expectEqual([4]u8{ 0, 0, 0, 3 }, firstLinesFrom(&mosaic, 4, 0));
}
