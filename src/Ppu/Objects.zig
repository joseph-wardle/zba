const std = @import("std");
const Ppu = @import("../Ppu.zig");
const Objects = @This();

lines: [2][Ppu.width]Pixel,
next_entry: u8,
found: ?Attributes0And1,
drawing: ?Drawing,

pub const Pixel = struct {
    palette_index: ?u8,
    priority: u2,

    const none: Pixel = .{ .palette_index = null, .priority = 0 };
};

pub const Mapping = enum(u1) { two_dimensional, one_dimensional };

pub const Fetched = struct {
    read_object_attributes: bool = false,
    read_video_ram: bool = false,
};

// GBATEK, "LCD OBJ - OAM Attributes".
const Attributes0And1 = packed struct(u32) {
    y: u8,
    affine: bool,
    disabled: bool,
    mode: Mode,
    mosaic: bool,
    colours: Colours,
    shape: u2,
    x: u9,
    unused: u3,
    flipped_horizontally: bool,
    flipped_vertically: bool,
    size: u2,

    const Mode = enum(u2) { normal, semi_transparent, window, prohibited };
    const Colours = enum(u1) { sixteen_palettes_of_16, one_palette_of_256 };

    const widths: [4][4]u8 = .{ .{ 8, 16, 32, 64 }, .{ 16, 32, 32, 64 }, .{ 8, 8, 16, 32 }, .{ 8, 8, 8, 8 } };
    const heights: [4][4]u8 = .{ .{ 8, 16, 32, 64 }, .{ 8, 8, 16, 32 }, .{ 16, 32, 32, 64 }, .{ 8, 8, 8, 8 } };

    fn width(attributes: Attributes0And1) u8 {
        return widths[attributes.shape][attributes.size];
    }

    fn height(attributes: Attributes0And1) u8 {
        return heights[attributes.shape][attributes.size];
    }

    fn firstVisibleColumn(attributes: Attributes0And1) u9 {
        return if (attributes.x < Ppu.width) 0 else (0 -% attributes.x) & ~@as(u9, 1);
    }
};

const Attribute2 = packed struct(u16) {
    tile: u10,
    priority: u2,
    palette: u4,
};

const Drawing = struct {
    attributes: Attributes0And1,
    attribute_2: Attribute2,
    column: u9,
};

const entries = 128;
const tile_numbering_start = 0x1_0000;
const tile_numbering_size = 0x8000;

pub fn powerOn() Objects {
    return .{ .lines = @splat(@splat(.none)), .next_entry = 0, .found = null, .drawing = null };
}

pub fn lineBegins(objects: *Objects, line: u8) void {
    objects.lines[line % 2] = @splat(.none);
    objects.next_entry = 0;
    objects.found = null;
    objects.drawing = null;
}

pub fn displayed(objects: *const Objects, line: u8, x: usize) Pixel {
    return objects.lines[line % 2][x];
}

// NanoBoyAdvance hw-docs, "ppu/sprite".
pub fn fetchSlot(objects: *Objects, line: u8, mapping: Mapping, object_tiles_start: usize, object_attributes: *const [0x400]u8, video_ram: *const [0x1_8000]u8) Fetched {
    var fetched: Fetched = .{};
    var attribute_stage_runs = true;

    if (objects.drawing) |*drawing| {
        const is_first = drawing.column == drawing.attributes.firstVisibleColumn();
        const is_last = drawing.column + 2 == drawing.attributes.width();
        attribute_stage_runs = is_first or is_last;
        fetched.read_video_ram = objects.drawPair(drawing.*, line, mapping, object_tiles_start, video_ram);
        if (is_last) objects.drawing = null else drawing.column += 2;
    }

    if (attribute_stage_runs and objects.next_entry < entries) {
        const entry = object_attributes[@as(usize, objects.next_entry) * 8 ..];
        fetched.read_object_attributes = true;
        if (objects.found) |attributes| {
            objects.drawing = .{
                .attributes = attributes,
                .attribute_2 = @fromBackingInt(std.mem.readInt(u16, entry[4..6], .little)),
                .column = attributes.firstVisibleColumn(),
            };
            objects.found = null;
            objects.next_entry += 1;
        } else {
            const attributes: Attributes0And1 = @fromBackingInt(std.mem.readInt(u32, entry[0..4], .little));
            if (isDrawnOn(attributes, line)) objects.found = attributes else objects.next_entry += 1;
        }
    }
    return fetched;
}

fn isDrawnOn(attributes: Attributes0And1, line: u8) bool {
    if (attributes.affine or attributes.disabled or attributes.mode == .prohibited) return false;
    return line -% attributes.y < attributes.height() and attributes.firstVisibleColumn() < attributes.width();
}

fn drawPair(objects: *Objects, drawing: Drawing, line: u8, mapping: Mapping, object_tiles_start: usize, video_ram: *const [0x1_8000]u8) bool {
    const attributes = drawing.attributes;
    const row = line -% attributes.y;
    const texture_row = if (attributes.flipped_vertically) attributes.height() - 1 - row else row;
    var read_video_ram = false;
    for ([2]u9{ drawing.column, drawing.column + 1 }) |column| {
        const texture_column = if (attributes.flipped_horizontally) attributes.width() - 1 - column else column;
        const address = texelAddress(drawing, mapping, texture_column, texture_row);
        const in_object_tiles = address >= object_tiles_start;
        read_video_ram = read_video_ram or in_object_tiles;
        const byte = if (in_object_tiles) video_ram[address] else 0;
        const palette_index: ?u8 = switch (attributes.colours) {
            .sixteen_palettes_of_16 => index: {
                const nibble: u4 = @truncate(if (texture_column % 2 == 0) byte else byte >> 4);
                break :index if (nibble == 0) null else @as(u8, drawing.attribute_2.palette) << 4 | nibble;
            },
            .one_palette_of_256 => if (byte == 0) null else byte,
        };

        const x = attributes.x +% column;
        if (x >= Ppu.width or attributes.mode == .window) continue;
        const shown = &objects.lines[line % 2][x];
        // NanoBoyAdvance, "src/nba/src/hw/ppu/sprite.cc": a transparent pixel in front still gives its priority.
        if (drawing.attribute_2.priority < shown.priority or shown.palette_index == null) {
            if (palette_index != null) shown.palette_index = palette_index;
            shown.priority = drawing.attribute_2.priority;
        }
    }
    return read_video_ram;
}

// GBATEK, "LCD OBJ - VRAM Character (Tile) Mapping".
fn texelAddress(drawing: Drawing, mapping: Mapping, texture_column: u9, texture_row: u8) usize {
    const attributes = drawing.attributes;
    const base: usize = drawing.attribute_2.tile;
    const tile_column: usize = texture_column / 8;
    const tile_row: usize = texture_row / 8;
    const tile_numbers_per_tile: usize = switch (attributes.colours) {
        .sixteen_palettes_of_16 => 1,
        .one_palette_of_256 => 2,
    };
    const tile = switch (mapping) {
        .one_dimensional => base + (tile_row * (attributes.width() / 8) + tile_column) * tile_numbers_per_tile,
        .two_dimensional => two_dimensional: {
            const first_in_row = if (attributes.colours == .one_palette_of_256) base & ~@as(usize, 1) else base;
            break :two_dimensional ((base + 32 * tile_row) & 0x3E0) | ((first_in_row + tile_column * tile_numbers_per_tile) & 0x1F);
        },
    };
    const within_tile: usize = switch (attributes.colours) {
        .sixteen_palettes_of_16 => 4 * (texture_row % 8) + texture_column % 8 / 2,
        .one_palette_of_256 => 8 * (texture_row % 8) + texture_column % 8,
    };
    return tile_numbering_start + (tile * 0x20 + within_tile) % tile_numbering_size;
}

const expectEqual = std.testing.expectEqual;

const tile_size = 0x20;
const slots_in_a_line = 616;
const slots_with_nothing_drawn = entries;

const Object = struct {
    x: u9 = 0,
    y: u8 = 0,
    shape: u2 = 0,
    size: u2 = 0,
    affine: bool = false,
    disabled: bool = false,
    mode: Attributes0And1.Mode = .normal,
    colours: Attributes0And1.Colours = .sixteen_palettes_of_16,
    flipped_horizontally: bool = false,
    flipped_vertically: bool = false,
    tile: u10 = 0,
    priority: u2 = 0,
    palette: u4 = 0,
};

fn objectAttributesWith(listed: []const Object) [0x400]u8 {
    var object_attributes: [0x400]u8 = undefined;
    for (0..entries) |entry| {
        const object: Object = if (entry < listed.len) listed[entry] else .{ .disabled = true };
        const attributes: Attributes0And1 = .{
            .y = object.y,
            .affine = object.affine,
            .disabled = object.disabled,
            .mode = object.mode,
            .mosaic = false,
            .colours = object.colours,
            .shape = object.shape,
            .x = object.x,
            .unused = 0,
            .flipped_horizontally = object.flipped_horizontally,
            .flipped_vertically = object.flipped_vertically,
            .size = object.size,
        };
        const attribute_2: Attribute2 = .{ .tile = object.tile, .priority = object.priority, .palette = object.palette };
        std.mem.writeInt(u32, object_attributes[entry * 8 ..][0..4], @backingInt(attributes), .little);
        std.mem.writeInt(u32, object_attributes[entry * 8 + 4 ..][0..4], @backingInt(attribute_2), .little);
    }
    return object_attributes;
}

fn videoRamWith(halfwords: []const struct { usize, u16 }) [0x1_8000]u8 {
    var video_ram: [0x1_8000]u8 = @splat(0);
    for (halfwords) |entry| {
        const offset, const halfword = entry;
        std.mem.writeInt(u16, video_ram[offset..][0..2], halfword, .little);
    }
    return video_ram;
}

fn tileAddress(number: usize) usize {
    return tile_numbering_start + number * tile_size;
}

fn pixel(palette_index: usize, priority: u2) Pixel {
    return .{ .palette_index = @intCast(palette_index), .priority = priority };
}

const Evaluated = struct {
    objects: Objects,
    tile_reads: usize,
    slots: usize,

    fn shown(evaluated: Evaluated, line: u8, x: usize) Pixel {
        return evaluated.objects.displayed(line, x);
    }
};

fn evaluate(line: u8, object_attributes: *const [0x400]u8, video_ram: *const [0x1_8000]u8) Evaluated {
    return evaluateWith(line, .one_dimensional, tile_numbering_start, object_attributes, video_ram);
}

fn evaluateWith(line: u8, mapping: Mapping, object_tiles_start: usize, object_attributes: *const [0x400]u8, video_ram: *const [0x1_8000]u8) Evaluated {
    var evaluated: Evaluated = .{ .objects = .powerOn(), .tile_reads = 0, .slots = 0 };
    evaluated.objects.lineBegins(line);
    for (0..slots_in_a_line) |slot| {
        const fetched = evaluated.objects.fetchSlot(line, mapping, object_tiles_start, object_attributes, video_ram);
        if (fetched.read_video_ram) evaluated.tile_reads += 1;
        if (fetched.read_object_attributes or evaluated.objects.drawing != null) evaluated.slots = slot + 1;
    }
    return evaluated;
}

test "power-on leaves both lines empty and no object in hand" {
    const objects: Objects = .powerOn();

    for (0..2) |line| {
        for (0..Ppu.width) |x| try expectEqual(Pixel.none, objects.displayed(@intCast(line), x));
    }
    try expectEqual(.{ 0, null, null }, .{ objects.next_entry, objects.found, objects.drawing });
}

// NanoBoyAdvance hw-docs, "ppu/sprite".
test "an object on the line takes two attribute reads, then a tile read for every two pixels, and the next attribute read comes with its first and its last" {
    const object_attributes = objectAttributesWith(&.{ .{}, .{}, .{}, .{} });
    const video_ram: [0x1_8000]u8 = @splat(0);
    var objects: Objects = .powerOn();
    objects.lineBegins(0);

    for (0..24) |slot| {
        const fetched = objects.fetchSlot(0, .one_dimensional, tile_numbering_start, &object_attributes, &video_ram);
        const reads_attributes = switch (slot) {
            0, 1, 2, 5, 6, 9, 10, 13, 14, 17 => true,
            else => slot > 17,
        };
        try expectEqual(.{ reads_attributes, slot >= 2 and slot <= 17 }, .{ fetched.read_object_attributes, fetched.read_video_ram });
    }
}

test "an object not on the line takes one attribute read, and nothing is read after the 128th object" {
    const object_attributes = objectAttributesWith(&.{});
    const video_ram: [0x1_8000]u8 = @splat(0xFF);
    var objects: Objects = .powerOn();
    objects.lineBegins(0);

    for (0..slots_in_a_line) |slot| {
        const fetched = objects.fetchSlot(0, .one_dimensional, tile_numbering_start, &object_attributes, &video_ram);
        try expectEqual(Fetched{ .read_object_attributes = slot < entries, .read_video_ram = false }, fetched);
    }
}

// NanoBoyAdvance hw-docs, "ppu/sprite".
test "attribute 2 is read in the slot after attributes 0 and 1" {
    const palette_1 = objectAttributesWith(&.{.{ .palette = 1 }});
    const palette_2 = objectAttributesWith(&.{.{ .palette = 2 }});
    const video_ram = videoRamWith(&.{.{ tileAddress(0), 0x0007 }});
    var objects: Objects = .powerOn();
    objects.lineBegins(0);

    _ = objects.fetchSlot(0, .one_dimensional, tile_numbering_start, &palette_1, &video_ram);
    for (1..3) |_| _ = objects.fetchSlot(0, .one_dimensional, tile_numbering_start, &palette_2, &video_ram);
    try expectEqual(pixel(0x27, 0), objects.displayed(0, 0));
}

// GBATEK, "LCD OBJ - OAM Attributes".
test "a 4-bit pixel joins the object's palette, an 8-bit pixel is the index, and 0 is transparent at either depth" {
    var object_attributes = objectAttributesWith(&.{.{ .tile = 1, .palette = 5 }});
    var video_ram = videoRamWith(&.{.{ tileAddress(1), 0x0F03 }});
    var evaluated = evaluate(0, &object_attributes, &video_ram);
    try expectEqual(.{ pixel(0x53, 0), Pixel.none, pixel(0x5F, 0), Pixel.none }, .{ evaluated.shown(0, 0), evaluated.shown(0, 1), evaluated.shown(0, 2), evaluated.shown(0, 3) });

    object_attributes = objectAttributesWith(&.{.{ .tile = 2, .palette = 5, .colours = .one_palette_of_256 }});
    video_ram = videoRamWith(&.{ .{ tileAddress(2), 0x0003 }, .{ tileAddress(2) + 2, 0x00FF } });
    evaluated = evaluate(0, &object_attributes, &video_ram);
    try expectEqual(.{ pixel(0x03, 0), Pixel.none, pixel(0xFF, 0), Pixel.none }, .{ evaluated.shown(0, 0), evaluated.shown(0, 1), evaluated.shown(0, 2), evaluated.shown(0, 3) });
}

// GBATEK, "LCD OBJ - OAM Attributes".
test "the shape and the size give the width, which is the tile reads times two, and the height in lines" {
    const video_ram: [0x1_8000]u8 = @splat(0);

    for ([4][4][2]u8{
        .{ .{ 8, 8 }, .{ 16, 16 }, .{ 32, 32 }, .{ 64, 64 } },
        .{ .{ 16, 8 }, .{ 32, 8 }, .{ 32, 16 }, .{ 64, 32 } },
        .{ .{ 8, 16 }, .{ 8, 32 }, .{ 16, 32 }, .{ 32, 64 } },
        .{ .{ 8, 8 }, .{ 8, 8 }, .{ 8, 8 }, .{ 8, 8 } },
    }, 0..) |sizes, shape| {
        for (sizes, 0..) |width_and_height, size| {
            const width, const height = width_and_height;
            const object_attributes = objectAttributesWith(&.{.{ .shape = @intCast(shape), .size = @intCast(size) }});

            try expectEqual(width / 2, evaluate(height - 1, &object_attributes, &video_ram).tile_reads);
            try expectEqual(0, evaluate(height, &object_attributes, &video_ram).tile_reads);
        }
    }
}

// NanoBoyAdvance hw-docs, "ppu/sprite".
test "an object on the line takes its width in cycles, less the two its first and last tile reads share with attribute reads" {
    const video_ram: [0x1_8000]u8 = @splat(0);

    for ([_]struct { u2, usize }{ .{ 0, 8 }, .{ 1, 16 }, .{ 2, 32 }, .{ 3, 64 } }) |case| {
        const size, const width = case;
        const object_attributes = objectAttributesWith(&.{.{ .size = size }});

        try expectEqual(slots_with_nothing_drawn + width / 2 - 1, evaluate(0, &object_attributes, &video_ram).slots);
    }
}

test "an object's Y wraps at 256" {
    const object_attributes = objectAttributesWith(&.{.{ .y = 250, .size = 1 }});
    const video_ram = videoRamWith(&.{.{ tileAddress(0) + 4 * 6, 0x0007 }});

    try expectEqual(pixel(7, 0), evaluate(0, &object_attributes, &video_ram).shown(0, 0));
    try expectEqual(8, evaluate(9, &object_attributes, &video_ram).tile_reads);
    try expectEqual(0, evaluate(10, &object_attributes, &video_ram).tile_reads);
}

// NanoBoyAdvance hw-docs, "ppu/sprite".
test "an X of 240 or more is negative, and the tile reads begin at the first pair with a pixel on the display" {
    const video_ram = videoRamWith(&.{ .{ tileAddress(0), 0x4321 }, .{ tileAddress(0) + 2, 0x8765 } });

    for ([_]struct { u9, usize, usize }{
        .{ 511, 4, slots_with_nothing_drawn + 3 },
        .{ 510, 3, slots_with_nothing_drawn + 2 },
        .{ 509, 3, slots_with_nothing_drawn + 2 },
        .{ 508, 2, slots_with_nothing_drawn + 1 },
        .{ 506, 1, slots_with_nothing_drawn + 1 },
        .{ 505, 1, slots_with_nothing_drawn + 1 },
        .{ 504, 0, slots_with_nothing_drawn },
        .{ 240, 0, slots_with_nothing_drawn },
    }) |case| {
        const x, const tile_reads, const slots = case;
        const object_attributes = objectAttributesWith(&.{.{ .x = x }});
        const evaluated = evaluate(0, &object_attributes, &video_ram);

        try expectEqual(.{ tile_reads, slots }, .{ evaluated.tile_reads, evaluated.slots });
        const columns_off_the_left: usize = 512 - @as(usize, x);
        for (0..8) |shown_x| {
            const expected = if (shown_x + columns_off_the_left < 8) pixel(shown_x + columns_off_the_left + 1, 0) else Pixel.none;
            try expectEqual(expected, evaluated.shown(0, shown_x));
        }
    }
}

// NanoBoyAdvance hw-docs, "ppu/sprite".
test "an object over the right edge makes every tile read and its pixels past column 239 are dropped" {
    const object_attributes = objectAttributesWith(&.{.{ .x = 236 }});
    const video_ram = videoRamWith(&.{ .{ tileAddress(0), 0x4321 }, .{ tileAddress(0) + 2, 0x8765 } });
    const evaluated = evaluate(0, &object_attributes, &video_ram);

    try expectEqual(.{ 4, slots_with_nothing_drawn + 3 }, .{ evaluated.tile_reads, evaluated.slots });
    for (236..240) |x| try expectEqual(pixel(x - 235, 0), evaluated.shown(0, x));
    for (0..8) |x| try expectEqual(Pixel.none, evaluated.shown(0, x));
}

// GBATEK, "LCD OBJ - OAM Attributes".
test "an object flipped horizontally is drawn from its last column, at either depth" {
    var object_attributes = objectAttributesWith(&.{.{ .flipped_horizontally = true }});
    var video_ram = videoRamWith(&.{ .{ tileAddress(0), 0x4321 }, .{ tileAddress(0) + 2, 0x8765 } });
    var evaluated = evaluate(0, &object_attributes, &video_ram);
    for (0..8) |x| try expectEqual(pixel(8 - x, 0), evaluated.shown(0, x));

    object_attributes = objectAttributesWith(&.{.{ .flipped_horizontally = true, .colours = .one_palette_of_256 }});
    video_ram = videoRamWith(&.{
        .{ tileAddress(0), 0x0201 },
        .{ tileAddress(0) + 2, 0x0403 },
        .{ tileAddress(0) + 4, 0x0605 },
        .{ tileAddress(0) + 6, 0x0807 },
    });
    evaluated = evaluate(0, &object_attributes, &video_ram);
    for (0..8) |x| try expectEqual(pixel(8 - x, 0), evaluated.shown(0, x));
}

// GBATEK, "LCD OBJ - OAM Attributes".
test "an object flipped vertically is drawn from its last row, at either depth" {
    var object_attributes = objectAttributesWith(&.{.{ .flipped_vertically = true }});
    var video_ram = videoRamWith(&.{.{ tileAddress(0) + 4 * 7, 0x0007 }});
    try expectEqual(pixel(7, 0), evaluate(0, &object_attributes, &video_ram).shown(0, 0));
    try expectEqual(Pixel.none, evaluate(7, &object_attributes, &video_ram).shown(7, 0));

    object_attributes = objectAttributesWith(&.{.{ .flipped_vertically = true, .colours = .one_palette_of_256 }});
    video_ram = videoRamWith(&.{.{ tileAddress(0) + 8 * 7, 0x0007 }});
    try expectEqual(pixel(7, 0), evaluate(0, &object_attributes, &video_ram).shown(0, 0));
    try expectEqual(Pixel.none, evaluate(7, &object_attributes, &video_ram).shown(7, 0));
}

test "an object of several tiles is flipped whole" {
    const object_attributes = objectAttributesWith(&.{.{ .size = 1, .flipped_horizontally = true, .flipped_vertically = true }});
    const video_ram = videoRamWith(&.{.{ tileAddress(3) + 4 * 7 + 2, 0x7000 }});

    try expectEqual(pixel(7, 0), evaluate(0, &object_attributes, &video_ram).shown(0, 0));
}

test "an object that is not square is flipped within its own width and its own height" {
    const video_ram = videoRamWith(&.{ .{ tileAddress(0) + 2, 0x6000 }, .{ tileAddress(0) + 4 * 7, 0x0005 } });

    const wide = objectAttributesWith(&.{.{ .shape = 1, .flipped_vertically = true }});
    try expectEqual(pixel(5, 0), evaluate(0, &wide, &video_ram).shown(0, 0));

    const tall = objectAttributesWith(&.{.{ .shape = 2, .flipped_horizontally = true }});
    try expectEqual(pixel(6, 0), evaluate(0, &tall, &video_ram).shown(0, 0));
}

// GBATEK, "LCD OBJ - VRAM Character (Tile) Mapping".
test "one-dimensional mapping numbers an object's tiles in a run, two-dimensional in rows of 32 it does not leave, and an 8-bit tile takes two numbers" {
    for ([_]struct { Mapping, Attributes0And1.Colours, u10, [4]usize }{
        .{ .one_dimensional, .sixteen_palettes_of_16, 4, .{ 4, 5, 6, 7 } },
        .{ .one_dimensional, .one_palette_of_256, 4, .{ 4, 6, 8, 10 } },
        .{ .one_dimensional, .one_palette_of_256, 5, .{ 5, 7, 9, 11 } },
        .{ .two_dimensional, .sixteen_palettes_of_16, 4, .{ 4, 5, 36, 37 } },
        .{ .two_dimensional, .sixteen_palettes_of_16, 31, .{ 31, 0, 63, 32 } },
        .{ .two_dimensional, .one_palette_of_256, 4, .{ 4, 6, 36, 38 } },
        .{ .two_dimensional, .one_palette_of_256, 5, .{ 4, 6, 36, 38 } },
    }) |case| {
        const mapping, const colours, const first_tile, const tiles = case;
        const object_attributes = objectAttributesWith(&.{.{ .size = 1, .colours = colours, .tile = first_tile }});
        const video_ram = videoRamWith(&.{
            .{ tileAddress(tiles[0]), 0x0001 },
            .{ tileAddress(tiles[1]), 0x0002 },
            .{ tileAddress(tiles[2]), 0x0003 },
            .{ tileAddress(tiles[3]), 0x0004 },
        });

        const top = evaluateWith(0, mapping, tile_numbering_start, &object_attributes, &video_ram);
        const bottom = evaluateWith(8, mapping, tile_numbering_start, &object_attributes, &video_ram);
        try expectEqual(.{ pixel(1, 0), pixel(2, 0), pixel(3, 0), pixel(4, 0) }, .{ top.shown(0, 0), top.shown(0, 8), bottom.shown(8, 0), bottom.shown(8, 8) });
    }
}

test "one-dimensional mapping numbers the rows of an object that is not square by its width in tiles" {
    const object_attributes = objectAttributesWith(&.{.{ .shape = 2, .tile = 4 }});
    const video_ram = videoRamWith(&.{.{ tileAddress(5), 0x0001 }});

    try expectEqual(pixel(1, 0), evaluate(8, &object_attributes, &video_ram).shown(8, 0));
}

test "the mapping is the one given with each tile read" {
    const object_attributes = objectAttributesWith(&.{.{ .size = 1 }});
    const video_ram = videoRamWith(&.{ .{ tileAddress(2), 0x0001 }, .{ tileAddress(33), 0x0002 } });
    var objects: Objects = .powerOn();
    objects.lineBegins(8);

    for (0..10) |slot| {
        const mapping: Mapping = if (slot < 6) .one_dimensional else .two_dimensional;
        _ = objects.fetchSlot(8, mapping, tile_numbering_start, &object_attributes, &video_ram);
    }
    try expectEqual(.{ pixel(1, 0), pixel(2, 0) }, .{ objects.displayed(8, 0), objects.displayed(8, 8) });
}

test "an 8-bit tile numbered 1023 ends in the first tile" {
    const object_attributes = objectAttributesWith(&.{.{ .colours = .one_palette_of_256, .tile = 1023 }});
    const video_ram = videoRamWith(&.{ .{ tileAddress(1023), 0x0001 }, .{ tileAddress(0), 0x0002 } });

    try expectEqual(pixel(1, 0), evaluate(0, &object_attributes, &video_ram).shown(0, 0));
    try expectEqual(pixel(2, 0), evaluate(4, &object_attributes, &video_ram).shown(4, 0));
}

test "a tile below where the object tiles start takes its slots, reads nothing and is transparent" {
    const bitmap_mode_start = tileAddress(512);
    const video_ram: [0x1_8000]u8 = @splat(0x11);

    const below = evaluateWith(0, .one_dimensional, bitmap_mode_start, &objectAttributesWith(&.{.{ .tile = 511 }}), &video_ram);
    try expectEqual(.{ 0, slots_with_nothing_drawn + 3, Pixel.none }, .{ below.tile_reads, below.slots, below.shown(0, 0) });

    const at = evaluateWith(0, .one_dimensional, bitmap_mode_start, &objectAttributesWith(&.{.{ .tile = 512 }}), &video_ram);
    try expectEqual(.{ 4, slots_with_nothing_drawn + 3 }, .{ at.tile_reads, at.slots });
    try expectEqual(pixel(1, 0), at.shown(0, 0));
}

test "an affine object, a disabled one and one in the prohibited mode each take one attribute read and draw nothing" {
    const video_ram: [0x1_8000]u8 = @splat(0x11);

    for ([_]Object{ .{ .affine = true }, .{ .affine = true, .disabled = true }, .{ .disabled = true }, .{ .mode = .prohibited } }) |object| {
        const evaluated = evaluate(0, &objectAttributesWith(&.{object}), &video_ram);

        try expectEqual(.{ 0, slots_with_nothing_drawn, Pixel.none }, .{ evaluated.tile_reads, evaluated.slots, evaluated.shown(0, 0) });
    }
}

test "an object-window object makes its reads and draws nothing, and a semi-transparent one is drawn" {
    const video_ram: [0x1_8000]u8 = @splat(0x11);

    const window = evaluate(0, &objectAttributesWith(&.{.{ .mode = .window }}), &video_ram);
    try expectEqual(.{ 4, slots_with_nothing_drawn + 3, Pixel.none }, .{ window.tile_reads, window.slots, window.shown(0, 0) });

    const semi_transparent = evaluate(0, &objectAttributesWith(&.{.{ .mode = .semi_transparent }}), &video_ram);
    try expectEqual(pixel(1, 0), semi_transparent.shown(0, 0));
}

const tiles_of_one_colour = videoRamWith(&.{
    .{ tileAddress(1), 0x1111 },
    .{ tileAddress(2), 0x2222 },
    .{ tileAddress(3), 0x3333 },
});

// NanoBoyAdvance, "src/nba/src/hw/ppu/sprite.cc".
test "where objects overlap the lowest priority value is shown, and of equals the lowest-numbered object" {
    const lower_value_second = objectAttributesWith(&.{ .{ .tile = 1, .priority = 1 }, .{ .tile = 2, .priority = 0 } });
    try expectEqual(pixel(2, 0), evaluate(0, &lower_value_second, &tiles_of_one_colour).shown(0, 0));

    const lower_value_first = objectAttributesWith(&.{ .{ .tile = 1, .priority = 1 }, .{ .tile = 2, .priority = 2 } });
    try expectEqual(pixel(1, 1), evaluate(0, &lower_value_first, &tiles_of_one_colour).shown(0, 0));

    const equal = objectAttributesWith(&.{ .{ .tile = 1, .priority = 1 }, .{ .tile = 2, .priority = 1 } });
    try expectEqual(pixel(1, 1), evaluate(0, &equal, &tiles_of_one_colour).shown(0, 0));
}

test "an object's pixel is drawn where every object before it was transparent, whatever its priority" {
    const object_attributes = objectAttributesWith(&.{ .{ .tile = 0, .priority = 0 }, .{ .tile = 2, .priority = 3 } });

    try expectEqual(pixel(2, 3), evaluate(0, &object_attributes, &tiles_of_one_colour).shown(0, 0));
}

test "a transparent pixel of a lower priority value takes the priority and leaves the colour" {
    const object_attributes = objectAttributesWith(&.{
        .{ .tile = 1, .priority = 2 },
        .{ .tile = 0, .priority = 1 },
        .{ .tile = 3, .priority = 1 },
    });
    try expectEqual(pixel(1, 1), evaluate(0, &object_attributes, &tiles_of_one_colour).shown(0, 0));

    const higher_value = objectAttributesWith(&.{ .{ .tile = 1, .priority = 1 }, .{ .tile = 0, .priority = 2 } });
    try expectEqual(pixel(1, 1), evaluate(0, &higher_value, &tiles_of_one_colour).shown(0, 0));
}

test "a line keeps its pixels while the next is evaluated and loses them as the one after begins" {
    const object_attributes = objectAttributesWith(&.{ .{ .y = 5, .tile = 1 }, .{ .y = 6, .tile = 2 } });
    var evaluated = evaluate(5, &object_attributes, &tiles_of_one_colour);

    evaluated.objects.lineBegins(6);
    for (0..slots_in_a_line) |_| _ = evaluated.objects.fetchSlot(6, .one_dimensional, tile_numbering_start, &object_attributes, &tiles_of_one_colour);
    try expectEqual(.{ pixel(1, 0), pixel(2, 0) }, .{ evaluated.shown(5, 0), evaluated.shown(6, 0) });

    evaluated.objects.lineBegins(7);
    try expectEqual(.{ Pixel.none, pixel(2, 0) }, .{ evaluated.shown(7, 0), evaluated.shown(6, 0) });
}

test "a line begins at the first object with none in hand" {
    const object_attributes = objectAttributesWith(&.{ .{ .size = 3 }, .{ .size = 3 } });
    const video_ram: [0x1_8000]u8 = @splat(0);
    var objects: Objects = .powerOn();
    objects.lineBegins(0);
    for (0..3) |_| _ = objects.fetchSlot(0, .one_dimensional, tile_numbering_start, &object_attributes, &video_ram);

    objects.lineBegins(1);
    try expectEqual(.{ 0, null, null }, .{ objects.next_entry, objects.found, objects.drawing });
    try expectEqual(Fetched{ .read_object_attributes = true, .read_video_ram = false }, objects.fetchSlot(1, .one_dimensional, tile_numbering_start, &object_attributes, &video_ram));
}
