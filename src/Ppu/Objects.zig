const std = @import("std");
const Ppu = @import("../Ppu.zig");
const Objects = @This();

lines: [2][Ppu.width]Pixel,
held: Pixel,
next_entry: u8,
reading: Reading,
drawing: ?Drawing,

pub const Pixel = struct {
    palette_index: ?u8,
    priority: u2,
    is_in_object_window: bool,
    is_semi_transparent: bool,
    is_mosaic: bool,

    const none: Pixel = .{ .palette_index = null, .priority = 0, .is_in_object_window = false, .is_semi_transparent = false, .is_mosaic = false };
};

pub const Mapping = enum(u1) { two_dimensional, one_dimensional };

pub const Fetched = struct {
    read_object_attributes: bool = false,
    read_video_ram: bool = false,
};

// GBATEK, "LCD OBJ - OAM Attributes".
const Attributes0And1 = packed struct(u32) {
    y: u8,
    kind: Kind,
    mode: Mode,
    mosaic: bool,
    colours: Colours,
    shape: u2,
    x: u9,
    orientation: packed union { flips: Flips, matrix: u5 },
    size: u2,

    const Kind = enum(u2) { regular, affine, disabled, affine_double_size };
    const Mode = enum(u2) { normal, semi_transparent, window, prohibited };
    const Colours = enum(u1) { sixteen_palettes_of_16, one_palette_of_256 };
    const Flips = packed struct(u5) { unused: u3 = 0, horizontally: bool = false, vertically: bool = false };

    const widths: [4][4]u8 = .{ .{ 8, 16, 32, 64 }, .{ 16, 32, 32, 64 }, .{ 8, 8, 16, 32 }, .{ 8, 8, 8, 8 } };
    const heights: [4][4]u8 = .{ .{ 8, 16, 32, 64 }, .{ 8, 8, 16, 32 }, .{ 16, 32, 32, 64 }, .{ 8, 8, 8, 8 } };

    fn width(attributes: Attributes0And1) u8 {
        return widths[attributes.shape][attributes.size];
    }

    fn height(attributes: Attributes0And1) u8 {
        return heights[attributes.shape][attributes.size];
    }

    // NanoBoyAdvance, "src/nba/src/hw/ppu/sprite.cc".
    fn isMosaic(attributes: Attributes0And1) bool {
        return attributes.mosaic and attributes.mode != .window;
    }

    // ares, "ares/gba/ppu/object.cpp".
    fn row(attributes: Attributes0And1, line: u8, mosaic_first_line: u8) u8 {
        const own = line -% attributes.y;
        return if (attributes.isMosaic()) own -| (line - mosaic_first_line) else own;
    }

    fn isAffine(attributes: Attributes0And1) bool {
        return attributes.kind == .affine or attributes.kind == .affine_double_size;
    }

    fn boxWidth(attributes: Attributes0And1) u9 {
        return if (attributes.kind == .affine_double_size) 2 * @as(u9, attributes.width()) else attributes.width();
    }

    fn boxHeight(attributes: Attributes0And1) u8 {
        return if (attributes.kind == .affine_double_size) 2 * attributes.height() else attributes.height();
    }

    fn firstVisibleColumn(attributes: Attributes0And1) u9 {
        if (attributes.x < Ppu.width) return 0;
        const columns_off_the_left = 0 -% attributes.x;
        return if (attributes.isAffine()) columns_off_the_left else columns_off_the_left & ~@as(u9, 1);
    }
};

const Attribute2 = packed struct(u16) {
    tile: u10,
    priority: u2,
    palette: u4,
};

const Reading = union(enum) {
    attributes_0_and_1,
    attribute_2: Attributes0And1,
    matrix: struct { attributes: Attributes0And1, attribute_2: Attribute2, parameters: [4]i16, parameters_read: u2 },
};

const Drawing = struct {
    attributes: Attributes0And1,
    attribute_2: Attribute2,
    matrix: ?[4]i16,
    row: u8,
    slots_done: u9,

    // NanoBoyAdvance hw-docs, "ppu/sprite": an affine object's first slot reads no tile.
    fn slotCount(drawing: Drawing) u9 {
        const columns = drawing.attributes.boxWidth() - drawing.attributes.firstVisibleColumn();
        return if (drawing.matrix == null) columns / 2 else 1 + columns;
    }
};

const entries = 128;
const tile_numbering_start = 0x1_0000;
const tile_numbering_size = 0x8000;

pub fn powerOn() Objects {
    return .{ .lines = @splat(@splat(.none)), .held = .none, .next_entry = 0, .reading = .attributes_0_and_1, .drawing = null };
}

pub fn lineBegins(objects: *Objects, line: u8) void {
    objects.lines[line % 2] = @splat(.none);
    objects.next_entry = 0;
    objects.reading = .attributes_0_and_1;
    objects.drawing = null;
}

pub fn drawn(objects: *const Objects, line: u8, x: usize) Pixel {
    return objects.lines[line % 2][x];
}

// mGBA issue 2933; ares, "ares/gba/ppu/object.cpp".
pub fn columnBegins(objects: *Objects, line: u8, x: usize, mosaic_block_begins: bool) void {
    const here = objects.drawn(line, x);
    const held = objects.held;
    if (mosaic_block_begins or !here.is_mosaic or !held.is_mosaic or here.priority < held.priority) objects.held = here;
}

// NanoBoyAdvance hw-docs, "ppu/sprite".
pub fn fetchSlot(objects: *Objects, line: u8, mosaic_first_line: u8, mapping: Mapping, object_tiles_start: usize, object_attributes: *const [0x400]u8, video_ram: *const [0x1_8000]u8) Fetched {
    var fetched: Fetched = .{};
    var attribute_stage_runs = true;

    if (objects.drawing) |*drawing| {
        const is_first = drawing.slots_done == 0;
        const is_last = drawing.slots_done + 1 == drawing.slotCount();
        attribute_stage_runs = is_first or is_last;
        const first_visible_column = drawing.attributes.firstVisibleColumn();
        if (drawing.matrix) |matrix| {
            if (!is_first) fetched.read_video_ram = objects.drawPixel(drawing.*, matrix, first_visible_column + drawing.slots_done - 1, line, mapping, object_tiles_start, video_ram);
        } else {
            fetched.read_video_ram = objects.drawPair(drawing.*, first_visible_column + 2 * drawing.slots_done, line, mapping, object_tiles_start, video_ram);
        }
        if (is_last) objects.drawing = null else drawing.slots_done += 1;
    }

    if (!attribute_stage_runs) return fetched;
    const entry = object_attributes[@as(usize, objects.next_entry % entries) * 8 ..];
    switch (objects.reading) {
        .attributes_0_and_1 => if (objects.next_entry < entries) {
            fetched.read_object_attributes = true;
            const attributes: Attributes0And1 = @fromBackingInt(std.mem.readInt(u32, entry[0..4], .little));
            if (isDrawnOn(attributes, line)) objects.reading = .{ .attribute_2 = attributes } else objects.next_entry += 1;
        },
        .attribute_2 => |attributes| {
            fetched.read_object_attributes = true;
            const attribute_2: Attribute2 = @fromBackingInt(std.mem.readInt(u16, entry[4..6], .little));
            if (attributes.isAffine()) {
                objects.reading = .{ .matrix = .{ .attributes = attributes, .attribute_2 = attribute_2, .parameters = @splat(0), .parameters_read = 0 } };
            } else objects.beginDrawing(attributes, attribute_2, null, attributes.row(line, mosaic_first_line));
        },
        .matrix => |*matrix| {
            fetched.read_object_attributes = true;
            const parameter = @as(usize, matrix.attributes.orientation.matrix) * 32 + 6 + @as(usize, matrix.parameters_read) * 8;
            matrix.parameters[matrix.parameters_read] = std.mem.readInt(i16, object_attributes[parameter..][0..2], .little);
            if (matrix.parameters_read == 3) objects.beginDrawing(matrix.attributes, matrix.attribute_2, matrix.parameters, matrix.attributes.row(line, mosaic_first_line)) else matrix.parameters_read += 1;
        },
    }
    return fetched;
}

fn beginDrawing(objects: *Objects, attributes: Attributes0And1, attribute_2: Attribute2, matrix: ?[4]i16, row: u8) void {
    objects.drawing = .{ .attributes = attributes, .attribute_2 = attribute_2, .matrix = matrix, .row = row, .slots_done = 0 };
    objects.reading = .attributes_0_and_1;
    objects.next_entry += 1;
}

// GBATEK, "LCD OBJ - OAM Attributes": a box that runs past line 255 is shown from line 0 and not at its Y.
fn isDrawnOn(attributes: Attributes0And1, line: u8) bool {
    if (attributes.kind == .disabled or attributes.mode == .prohibited) return false;
    const end = attributes.y +% attributes.boxHeight();
    const is_on_line = if (end > attributes.y) line >= attributes.y and line < end else line < end;
    return is_on_line and attributes.firstVisibleColumn() < attributes.boxWidth();
}

fn drawPair(objects: *Objects, drawing: Drawing, first_column: u9, line: u8, mapping: Mapping, object_tiles_start: usize, video_ram: *const [0x1_8000]u8) bool {
    const attributes = drawing.attributes;
    const flips = attributes.orientation.flips;
    const texture_row = if (flips.vertically) attributes.height() - 1 - drawing.row else drawing.row;
    var read_video_ram = false;
    for ([2]u9{ first_column, first_column + 1 }) |column| {
        const texture_column = if (flips.horizontally) attributes.width() - 1 - column else column;
        const texel = readTexel(drawing, mapping, texture_column, texture_row, object_tiles_start, video_ram);
        read_video_ram = read_video_ram or texel.read_video_ram;
        objects.show(drawing, line, column, texel.palette_index);
    }
    return read_video_ram;
}

// GBATEK, "LCD I/O BG Rotation/Scaling"; NanoBoyAdvance, "src/nba/src/hw/ppu/sprite.cc", for a texel outside the object.
fn drawPixel(objects: *Objects, drawing: Drawing, matrix: [4]i16, column: u9, line: u8, mapping: Mapping, object_tiles_start: usize, video_ram: *const [0x1_8000]u8) bool {
    const attributes = drawing.attributes;
    const from_centre_x = @as(i32, column) - attributes.boxWidth() / 2;
    const from_centre_y = @as(i32, drawing.row) - attributes.boxHeight() / 2;
    const texture_column = ((matrix[0] * from_centre_x + matrix[1] * from_centre_y) >> 8) + attributes.width() / 2;
    const texture_row = ((matrix[2] * from_centre_x + matrix[3] * from_centre_y) >> 8) + attributes.height() / 2;
    if (texture_column < 0 or texture_column >= attributes.width() or texture_row < 0 or texture_row >= attributes.height()) return false;

    const texel = readTexel(drawing, mapping, @intCast(texture_column), @intCast(texture_row), object_tiles_start, video_ram);
    objects.show(drawing, line, column, texel.palette_index);
    return texel.read_video_ram;
}

const Texel = struct { palette_index: ?u8, read_video_ram: bool };

fn readTexel(drawing: Drawing, mapping: Mapping, texture_column: u9, texture_row: u8, object_tiles_start: usize, video_ram: *const [0x1_8000]u8) Texel {
    const address = texelAddress(drawing, mapping, texture_column, texture_row);
    const in_object_tiles = address >= object_tiles_start;
    const byte = if (in_object_tiles) video_ram[address] else 0;
    const palette_index: ?u8 = switch (drawing.attributes.colours) {
        .sixteen_palettes_of_16 => index: {
            const nibble: u4 = @truncate(if (texture_column % 2 == 0) byte else byte >> 4);
            break :index if (nibble == 0) null else @as(u8, drawing.attribute_2.palette) << 4 | nibble;
        },
        .one_palette_of_256 => if (byte == 0) null else byte,
    };
    return .{ .palette_index = palette_index, .read_video_ram = in_object_tiles };
}

fn show(objects: *Objects, drawing: Drawing, line: u8, column: u9, palette_index: ?u8) void {
    const x = drawing.attributes.x +% column;
    if (x >= Ppu.width) return;
    const shown = &objects.lines[line % 2][x];
    // NanoBoyAdvance, "src/nba/src/hw/ppu/sprite.cc": a transparent pixel in front still gives its priority, a window object's too.
    if (drawing.attributes.mode == .window and palette_index != null) {
        shown.is_in_object_window = true;
    } else if (drawing.attribute_2.priority < shown.priority or shown.palette_index == null) {
        if (palette_index != null) {
            shown.palette_index = palette_index;
            shown.is_semi_transparent = drawing.attributes.mode == .semi_transparent;
        }
        shown.priority = drawing.attribute_2.priority;
        shown.is_mosaic = drawing.attributes.isMosaic();
    }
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
    kind: Attributes0And1.Kind = .regular,
    matrix: u5 = 0,
    mode: Attributes0And1.Mode = .normal,
    mosaic: bool = false,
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
        const object: Object = if (entry < listed.len) listed[entry] else .{ .kind = .disabled };
        const attributes: Attributes0And1 = .{
            .y = object.y,
            .kind = object.kind,
            .mode = object.mode,
            .mosaic = object.mosaic,
            .colours = object.colours,
            .shape = object.shape,
            .x = object.x,
            .orientation = switch (object.kind) {
                .regular, .disabled => .{ .flips = .{ .horizontally = object.flipped_horizontally, .vertically = object.flipped_vertically } },
                .affine, .affine_double_size => .{ .matrix = object.matrix },
            },
            .size = object.size,
        };
        const attribute_2: Attribute2 = .{ .tile = object.tile, .priority = object.priority, .palette = object.palette };
        std.mem.writeInt(u32, object_attributes[entry * 8 ..][0..4], @backingInt(attributes), .little);
        std.mem.writeInt(u32, object_attributes[entry * 8 + 4 ..][0..4], @backingInt(attribute_2), .little);
    }
    return object_attributes;
}

const identity: [4]i16 = .{ 0x100, 0, 0, 0x100 };

fn withMatrix(object_attributes: [0x400]u8, group: usize, parameters: [4]i16) [0x400]u8 {
    var with_matrix = object_attributes;
    for (parameters, 0..) |parameter, index| std.mem.writeInt(i16, with_matrix[group * 32 + 6 + index * 8 ..][0..2], parameter, .little);
    return with_matrix;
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
    return .{ .palette_index = @intCast(palette_index), .priority = priority, .is_in_object_window = false, .is_semi_transparent = false, .is_mosaic = false };
}

const Evaluated = struct {
    objects: Objects,
    tile_reads: usize,
    slots: usize,

    fn shown(evaluated: Evaluated, line: u8, x: usize) Pixel {
        return evaluated.objects.drawn(line, x);
    }
};

fn evaluate(line: u8, object_attributes: *const [0x400]u8, video_ram: *const [0x1_8000]u8) Evaluated {
    return evaluateWith(line, .one_dimensional, tile_numbering_start, object_attributes, video_ram);
}

fn evaluateWith(line: u8, mapping: Mapping, object_tiles_start: usize, object_attributes: *const [0x400]u8, video_ram: *const [0x1_8000]u8) Evaluated {
    var evaluated: Evaluated = .{ .objects = .powerOn(), .tile_reads = 0, .slots = 0 };
    evaluated.objects.lineBegins(line);
    for (0..slots_in_a_line) |slot| {
        const fetched = evaluated.objects.fetchSlot(line, line, mapping, object_tiles_start, object_attributes, video_ram);
        if (fetched.read_video_ram) evaluated.tile_reads += 1;
        if (fetched.read_object_attributes or evaluated.objects.drawing != null) evaluated.slots = slot + 1;
    }
    return evaluated;
}

test "power-on leaves both lines empty and no object in hand" {
    const objects: Objects = .powerOn();

    for (0..2) |line| {
        for (0..Ppu.width) |x| try expectEqual(Pixel.none, objects.drawn(@intCast(line), x));
    }
    try expectEqual(.{ 0, Reading.attributes_0_and_1, null }, .{ objects.next_entry, objects.reading, objects.drawing });
}

// NanoBoyAdvance hw-docs, "ppu/sprite".
test "an object on the line takes two attribute reads, then a tile read for every two pixels, and the next attribute read comes with its first and its last" {
    const object_attributes = objectAttributesWith(&.{ .{}, .{}, .{}, .{} });
    const video_ram: [0x1_8000]u8 = @splat(0);
    var objects: Objects = .powerOn();
    objects.lineBegins(0);

    for (0..24) |slot| {
        const fetched = objects.fetchSlot(0, 0, .one_dimensional, tile_numbering_start, &object_attributes, &video_ram);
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
        const fetched = objects.fetchSlot(0, 0, .one_dimensional, tile_numbering_start, &object_attributes, &video_ram);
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

    _ = objects.fetchSlot(0, 0, .one_dimensional, tile_numbering_start, &palette_1, &video_ram);
    for (1..3) |_| _ = objects.fetchSlot(0, 0, .one_dimensional, tile_numbering_start, &palette_2, &video_ram);
    try expectEqual(pixel(0x27, 0), objects.drawn(0, 0));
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
        _ = objects.fetchSlot(8, 8, mapping, tile_numbering_start, &object_attributes, &video_ram);
    }
    try expectEqual(.{ pixel(1, 0), pixel(2, 0) }, .{ objects.drawn(8, 0), objects.drawn(8, 8) });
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

    const affine_below = withMatrix(objectAttributesWith(&.{.{ .kind = .affine, .tile = 511 }}), 0, identity);
    try expectEqual(0, evaluateWith(0, .one_dimensional, bitmap_mode_start, &affine_below, &video_ram).tile_reads);
}

test "a disabled object and one in the prohibited mode each take one attribute read and draw nothing" {
    const video_ram: [0x1_8000]u8 = @splat(0x11);

    for ([_]Object{ .{ .kind = .disabled }, .{ .mode = .prohibited } }) |object| {
        const evaluated = evaluate(0, &objectAttributesWith(&.{object}), &video_ram);

        try expectEqual(.{ 0, slots_with_nothing_drawn, Pixel.none }, .{ evaluated.tile_reads, evaluated.slots, evaluated.shown(0, 0) });
    }
}

// NanoBoyAdvance hw-docs, "ppu/sprite".
test "an affine object takes two attribute reads, four matrix reads and a slot with no tile read, then a tile read for every pixel, and the next attribute read comes with its first slot and its last" {
    const object_attributes = objectAttributesWith(&.{ .{ .kind = .affine }, .{ .kind = .affine }, .{ .kind = .affine } });
    const video_ram: [0x1_8000]u8 = @splat(0);
    var objects: Objects = .powerOn();
    objects.lineBegins(0);

    for (0..28) |slot| {
        const fetched = objects.fetchSlot(0, 0, .one_dimensional, tile_numbering_start, &object_attributes, &video_ram);
        const reads_attributes = switch (slot) {
            0...6, 14...19, 27 => true,
            else => false,
        };
        const reads_tile = switch (slot) {
            7...14, 20...27 => true,
            else => false,
        };
        try expectEqual(.{ reads_attributes, reads_tile }, .{ fetched.read_object_attributes, fetched.read_video_ram });
    }
}

// NanoBoyAdvance hw-docs, "ppu/sprite".
test "an affine object on the line takes five slots and one for every column of its box, which is the object's size or twice it" {
    const video_ram: [0x1_8000]u8 = @splat(0);

    for ([_]struct { Attributes0And1.Kind, u2, usize }{
        .{ .affine, 0, 8 },
        .{ .affine, 3, 64 },
        .{ .affine_double_size, 0, 16 },
        .{ .affine_double_size, 3, 128 },
    }) |case| {
        const kind, const size, const box = case;
        const object_attributes = objectAttributesWith(&.{.{ .kind = kind, .size = size }});

        try expectEqual(slots_with_nothing_drawn + 4 + box, evaluate(@intCast(box - 1), &object_attributes, &video_ram).slots);
        try expectEqual(slots_with_nothing_drawn, evaluate(@intCast(box), &object_attributes, &video_ram).slots);
    }
}

// NanoBoyAdvance hw-docs, "ppu/sprite".
test "the four matrix parameters are read one a slot, PA to PD, after attribute 2" {
    const video_ram = videoRamWith(&.{.{ tileAddress(0), 0x0001 }});

    for (0..4) |parameter| {
        var wrong = identity;
        wrong[parameter] = 0x200;
        const object_attributes = objectAttributesWith(&.{.{ .kind = .affine }});
        const with_identity = withMatrix(object_attributes, 0, identity);
        const with_wrong_parameter = withMatrix(object_attributes, 0, wrong);
        var objects: Objects = .powerOn();
        objects.lineBegins(0);

        for (0..15) |slot| {
            const read = if (slot == 2 + parameter) &with_identity else &with_wrong_parameter;
            _ = objects.fetchSlot(0, 0, .one_dimensional, tile_numbering_start, read, &video_ram);
        }
        try expectEqual(pixel(1, 0), objects.drawn(0, 0));
    }
}

// GBATEK, "LCD OBJ - OAM Rotation/Scaling Parameters".
test "an affine object's matrix is the group its attribute 1 numbers, and it is not flipped" {
    const object_attributes = withMatrix(objectAttributesWith(&.{.{ .kind = .affine, .matrix = 31 }}), 31, identity);
    const video_ram = videoRamWith(&.{ .{ tileAddress(0), 0x4321 }, .{ tileAddress(0) + 2, 0x8765 } });
    const evaluated = evaluate(0, &object_attributes, &video_ram);

    for (0..8) |x| try expectEqual(pixel(x + 1, 0), evaluated.shown(0, x));
}

// GBATEK, "LCD I/O BG Rotation/Scaling".
test "PA steps the texture column for each pixel from the centre of the box, rounding down, and a pixel outside the object reads nothing" {
    const video_ram = videoRamWith(&.{ .{ tileAddress(0), 0x4321 }, .{ tileAddress(0) + 2, 0x8765 } });

    for ([_]struct { i16, [8]?u8 }{
        .{ 0x200, .{ null, null, 1, 3, 5, 7, null, null } },
        .{ 0x080, .{ 3, 3, 4, 4, 5, 5, 6, 6 } },
    }) |case| {
        const pa, const shown = case;
        const object_attributes = withMatrix(objectAttributesWith(&.{.{ .kind = .affine }}), 0, .{ pa, 0, 0, 0x100 });
        const evaluated = evaluate(0, &object_attributes, &video_ram);

        var inside: usize = 0;
        for (shown, 0..) |palette_index, x| {
            try expectEqual(Pixel{ .palette_index = palette_index, .priority = 0, .is_in_object_window = false, .is_semi_transparent = false, .is_mosaic = false }, evaluated.shown(0, x));
            if (palette_index != null) inside += 1;
        }
        try expectEqual(inside, evaluated.tile_reads);
    }
}

// GBATEK, "LCD I/O BG Rotation/Scaling".
test "PD steps the texture row for each line from the centre of the box, rounding down, and a line outside the object reads nothing" {
    var video_ram: [0x1_8000]u8 = @splat(0);
    for (0..8) |row| video_ram[tileAddress(0) + 4 * row] = @intCast(row + 1);

    for ([_]struct { i16, [8]?u8 }{
        .{ 0x200, .{ null, null, 1, 3, 5, 7, null, null } },
        .{ 0x080, .{ 3, 3, 4, 4, 5, 5, 6, 6 } },
    }) |case| {
        const pd, const shown = case;
        const object_attributes = withMatrix(objectAttributesWith(&.{.{ .kind = .affine }}), 0, .{ 0x100, 0, 0, pd });

        for (shown, 0..) |palette_index, line| {
            const evaluated = evaluate(@intCast(line), &object_attributes, &video_ram);

            try expectEqual(Pixel{ .palette_index = palette_index, .priority = 0, .is_in_object_window = false, .is_semi_transparent = false, .is_mosaic = false }, evaluated.shown(@intCast(line), 0));
            const tile_reads: usize = if (palette_index == null) 0 else 8;
            try expectEqual(tile_reads, evaluated.tile_reads);
        }
    }
}

// GBATEK, "LCD I/O BG Rotation/Scaling".
test "PB steps the texture column for each line and PC the texture row for each pixel" {
    const object_attributes = withMatrix(objectAttributesWith(&.{.{ .kind = .affine }}), 0, .{ 0, 0x100, -0x100, 0 });
    var video_ram: [0x1_8000]u8 = @splat(0);
    for (0..8) |row| video_ram[tileAddress(0) + 4 * row] = @intCast((0xF - row) << 4 | (row + 1));

    for (0..2) |line| {
        const evaluated = evaluate(@intCast(line), &object_attributes, &video_ram);

        try expectEqual(Pixel.none, evaluated.shown(@intCast(line), 0));
        for (1..8) |x| {
            const texture_row = 8 - x;
            const expected = if (line == 0) texture_row + 1 else 0xF - texture_row;
            try expectEqual(pixel(expected, 0), evaluated.shown(@intCast(line), x));
        }
    }
}

test "a double-size affine object is drawn in the middle of its box" {
    const object_attributes = withMatrix(objectAttributesWith(&.{.{ .kind = .affine_double_size }}), 0, identity);
    const video_ram = videoRamWith(&.{ .{ tileAddress(0), 0x4321 }, .{ tileAddress(0) + 2, 0x8765 } });

    const evaluated = evaluate(4, &object_attributes, &video_ram);
    for (0..16) |x| {
        const expected = if (x >= 4 and x < 12) pixel(x - 3, 0) else Pixel.none;
        try expectEqual(expected, evaluated.shown(4, x));
    }
    try expectEqual(8, evaluated.tile_reads);
    try expectEqual(0, evaluate(3, &object_attributes, &video_ram).tile_reads);
    try expectEqual(0, evaluate(12, &object_attributes, &video_ram).tile_reads);
}

test "a box 128 lines tall that runs past line 255 is drawn from line 0 and not at its Y" {
    const half_steps: [4]i16 = .{ 0x80, 0, 0, 0x80 };
    const object_attributes = withMatrix(objectAttributesWith(&.{.{ .kind = .affine_double_size, .size = 3, .y = 140 }}), 0, half_steps);
    const video_ram = videoRamWith(&.{});

    try expectEqual(128, evaluate(11, &object_attributes, &video_ram).tile_reads);
    try expectEqual(0, evaluate(12, &object_attributes, &video_ram).tile_reads);
    try expectEqual(0, evaluate(140, &object_attributes, &video_ram).tile_reads);
}

test "a double-size affine object is on the line with more than the object's width off the left edge" {
    const object_attributes = withMatrix(objectAttributesWith(&.{.{ .kind = .affine_double_size, .x = 503 }}), 0, identity);
    const video_ram = videoRamWith(&.{ .{ tileAddress(0), 0x4321 }, .{ tileAddress(0) + 2, 0x8765 } });
    const evaluated = evaluate(4, &object_attributes, &video_ram);

    try expectEqual(.{ pixel(6, 0), pixel(8, 0), Pixel.none }, .{ evaluated.shown(4, 0), evaluated.shown(4, 2), evaluated.shown(4, 3) });
}

// NanoBoyAdvance hw-docs, "ppu/sprite".
test "an affine object off the left edge begins at its first column on the display, odd or even" {
    const video_ram = videoRamWith(&.{ .{ tileAddress(0), 0x4321 }, .{ tileAddress(0) + 2, 0x8765 } });

    for ([_]u9{ 511, 510, 509, 505, 504, 240 }) |x| {
        const object_attributes = withMatrix(objectAttributesWith(&.{.{ .kind = .affine, .x = x }}), 0, identity);
        const evaluated = evaluate(0, &object_attributes, &video_ram);

        const columns_off_the_left: usize = 512 - @as(usize, x);
        const columns_drawn = 8 -| columns_off_the_left;
        const slots = if (columns_drawn == 0) slots_with_nothing_drawn else slots_with_nothing_drawn + 4 + columns_drawn;
        try expectEqual(.{ columns_drawn, slots }, .{ evaluated.tile_reads, evaluated.slots });
        for (0..8) |shown_x| {
            const expected = if (shown_x < columns_drawn) pixel(shown_x + columns_off_the_left + 1, 0) else Pixel.none;
            try expectEqual(expected, evaluated.shown(0, shown_x));
        }
    }
}

// NanoBoyAdvance hw-docs, "ppu/sprite".
test "an affine object over the right edge takes every slot of its box and its pixels past column 239 are dropped" {
    const object_attributes = withMatrix(objectAttributesWith(&.{.{ .kind = .affine, .x = 236 }}), 0, identity);
    const video_ram = videoRamWith(&.{ .{ tileAddress(0), 0x4321 }, .{ tileAddress(0) + 2, 0x8765 } });
    const evaluated = evaluate(0, &object_attributes, &video_ram);

    try expectEqual(.{ 8, slots_with_nothing_drawn + 12 }, .{ evaluated.tile_reads, evaluated.slots });
    for (236..240) |x| try expectEqual(pixel(x - 235, 0), evaluated.shown(0, x));
    for (0..8) |x| try expectEqual(Pixel.none, evaluated.shown(0, x));
}

// NanoBoyAdvance, "src/nba/src/hw/ppu/sprite.cc".
test "an affine object's pixel outside the object leaves the priority, and a transparent one inside takes it" {
    const object_attributes = withMatrix(objectAttributesWith(&.{
        .{ .tile = 1, .priority = 2 },
        .{ .kind = .affine, .tile = 0, .priority = 1 },
    }), 0, .{ 0x200, 0, 0, 0x100 });
    const evaluated = evaluate(0, &object_attributes, &tiles_of_one_colour);

    try expectEqual(.{ pixel(1, 2), pixel(1, 1) }, .{ evaluated.shown(0, 0), evaluated.shown(0, 2) });
}

fn inObjectWindow(shown: Pixel) Pixel {
    return .{ .palette_index = shown.palette_index, .priority = shown.priority, .is_in_object_window = true, .is_semi_transparent = false, .is_mosaic = false };
}

test "an object-window object makes its reads and marks its pixels without drawing them, and a semi-transparent one is drawn and marked so" {
    const video_ram: [0x1_8000]u8 = @splat(0x11);

    const window = evaluate(0, &objectAttributesWith(&.{.{ .mode = .window, .priority = 2 }}), &video_ram);
    try expectEqual(.{ 4, slots_with_nothing_drawn + 3 }, .{ window.tile_reads, window.slots });
    try expectEqual(.{ inObjectWindow(.none), inObjectWindow(.none), Pixel.none }, .{ window.shown(0, 0), window.shown(0, 7), window.shown(0, 8) });

    const semi_transparent = evaluate(0, &objectAttributesWith(&.{.{ .mode = .semi_transparent }}), &video_ram);
    try expectEqual(Pixel{ .palette_index = 1, .priority = 0, .is_in_object_window = false, .is_semi_transparent = true, .is_mosaic = false }, semi_transparent.shown(0, 0));
}

const tiles_of_one_colour = videoRamWith(&.{
    .{ tileAddress(1), 0x1111 },
    .{ tileAddress(2), 0x2222 },
    .{ tileAddress(3), 0x3333 },
});

// NanoBoyAdvance, "src/nba/src/hw/ppu/sprite.cc".
test "an object-window object's mark leaves the colour and priority of the objects it overlaps, whichever comes first" {
    const window_second = objectAttributesWith(&.{ .{ .tile = 1, .priority = 2 }, .{ .tile = 2, .priority = 1, .mode = .window } });
    try expectEqual(inObjectWindow(pixel(1, 2)), evaluate(0, &window_second, &tiles_of_one_colour).shown(0, 0));

    const window_first = objectAttributesWith(&.{ .{ .tile = 2, .priority = 1, .mode = .window }, .{ .tile = 1, .priority = 2 } });
    try expectEqual(inObjectWindow(pixel(1, 2)), evaluate(0, &window_first, &tiles_of_one_colour).shown(0, 0));
}

// NanoBoyAdvance, "src/nba/src/hw/ppu/sprite.cc".
test "a transparent pixel of an object-window object sets no mark and takes the priority as any object's does" {
    const object_attributes = objectAttributesWith(&.{ .{ .tile = 1, .priority = 2 }, .{ .tile = 0, .priority = 1, .mode = .window } });

    try expectEqual(pixel(1, 1), evaluate(0, &object_attributes, &tiles_of_one_colour).shown(0, 0));
}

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

// NanoBoyAdvance, "src/nba/src/hw/ppu/sprite.cc".
test "a pixel is semi-transparent when the object whose colour it shows is" {
    const covered = objectAttributesWith(&.{ .{ .tile = 1, .priority = 1, .mode = .semi_transparent }, .{ .tile = 2, .priority = 0 } });
    try expectEqual(pixel(2, 0), evaluate(0, &covered, &tiles_of_one_colour).shown(0, 0));

    const under_a_transparent_pixel = objectAttributesWith(&.{ .{ .tile = 1, .priority = 1, .mode = .semi_transparent }, .{ .tile = 0, .priority = 0 } });
    const semi_transparent: Pixel = .{ .palette_index = 1, .priority = 0, .is_in_object_window = false, .is_semi_transparent = true, .is_mosaic = false };
    try expectEqual(semi_transparent, evaluate(0, &under_a_transparent_pixel, &tiles_of_one_colour).shown(0, 0));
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

fn mosaic(shown: Pixel) Pixel {
    var with_flag = shown;
    with_flag.is_mosaic = true;
    return with_flag;
}

fn tileWithNumberedRows() [0x1_8000]u8 {
    var video_ram: [0x1_8000]u8 = @splat(0);
    for (0..8) |row| @memset(video_ram[tileAddress(0) + 4 * row ..][0..4], @intCast(0x11 * (row + 1)));
    return video_ram;
}

fn evaluateInBlockFrom(mosaic_first_line: u8, line: u8, object_attributes: *const [0x400]u8, video_ram: *const [0x1_8000]u8) Objects {
    var objects: Objects = .powerOn();
    objects.lineBegins(line);
    for (0..slots_in_a_line) |_| _ = objects.fetchSlot(line, mosaic_first_line, .one_dimensional, tile_numbering_start, object_attributes, video_ram);
    return objects;
}

// ares, "ares/gba/ppu/object.cpp".
test "a mosaic object is drawn with its row on the block's first line, or its first row where the block began above it, and any other with its own" {
    const video_ram = tileWithNumberedRows();
    for ([_]struct { bool, u8, u8, u8 }{
        .{ true, 5, 5, 3 },
        .{ true, 3, 5, 1 },
        .{ true, 0, 5, 0 },
        .{ false, 3, 5, 3 },
    }) |case| {
        const is_mosaic, const mosaic_first_line, const line, const row = case;
        const objects = evaluateInBlockFrom(mosaic_first_line, line, &objectAttributesWith(&.{.{ .y = 2, .mosaic = is_mosaic }}), &video_ram);

        try expectEqual(@as(?u8, row + 1), objects.drawn(line, 0).palette_index);
    }
}

test "a mosaic affine object's matrix is given its row on the block's first line" {
    const video_ram = tileWithNumberedRows();
    const object_attributes = withMatrix(objectAttributesWith(&.{.{ .kind = .affine, .mosaic = true }}), 0, identity);

    const objects = evaluateInBlockFrom(3, 5, &object_attributes, &video_ram);

    try expectEqual(3 + 1, objects.drawn(5, 0).palette_index);
}

test "a mosaic object flipped vertically is flipped from its row on the block's first line" {
    const video_ram = tileWithNumberedRows();
    const object_attributes = objectAttributesWith(&.{.{ .flipped_vertically = true, .mosaic = true }});

    const objects = evaluateInBlockFrom(3, 5, &object_attributes, &video_ram);

    try expectEqual(4 + 1, objects.drawn(5, 0).palette_index);
}

// NanoBoyAdvance, "src/nba/src/hw/ppu/sprite.cc".
test "an object-window object with the mosaic bit set marks the pixels of its own row and is not mosaic" {
    var video_ram: [0x1_8000]u8 = @splat(0);
    @memset(video_ram[tileAddress(0) + 4 ..][0..4], 0x11);
    const object_attributes = objectAttributesWith(&.{ .{ .mode = .window, .mosaic = true }, .{ .x = 8, .mode = .window, .mosaic = true, .tile = 1 } });

    const objects = evaluateInBlockFrom(0, 1, &object_attributes, &video_ram);

    try expectEqual(.{ inObjectWindow(.none), Pixel.none }, .{ objects.drawn(1, 0), objects.drawn(1, 8) });
}

// NanoBoyAdvance, "src/nba/src/hw/ppu/sprite.cc".
test "a pixel is mosaic when the object that gave it its priority is, though that object is transparent there" {
    for ([_]struct { bool, bool, Pixel }{
        .{ true, false, mosaic(pixel(1, 0)) },
        .{ false, true, pixel(1, 0) },
        .{ true, true, mosaic(pixel(1, 0)) },
    }) |case| {
        const transparent_in_front_is_mosaic, const coloured_behind_is_mosaic, const shown = case;
        const object_attributes = objectAttributesWith(&.{ .{ .tile = 1, .priority = 1, .mosaic = coloured_behind_is_mosaic }, .{ .tile = 0, .priority = 0, .mosaic = transparent_in_front_is_mosaic } });

        try expectEqual(shown, evaluate(0, &object_attributes, &tiles_of_one_colour).shown(0, 0));
    }
}

// mGBA issue 2933; ares, "ares/gba/ppu/object.cpp".
test "the pixel held is kept while the block goes on, it and the one drawn are both mosaic and the one drawn is not in front" {
    for ([_]struct { Pixel, bool, Pixel, enum { is_kept, is_the_one_drawn } }{
        .{ mosaic(pixel(1, 1)), false, mosaic(pixel(2, 1)), .is_kept },
        .{ mosaic(pixel(1, 1)), false, mosaic(pixel(2, 2)), .is_kept },
        .{ mosaic(.none), false, mosaic(pixel(2, 1)), .is_kept },
        .{ mosaic(pixel(1, 1)), true, mosaic(pixel(2, 1)), .is_the_one_drawn },
        .{ mosaic(pixel(1, 1)), false, pixel(2, 1), .is_the_one_drawn },
        .{ mosaic(pixel(1, 1)), false, .none, .is_the_one_drawn },
        .{ pixel(1, 1), false, mosaic(pixel(2, 1)), .is_the_one_drawn },
        .{ mosaic(pixel(1, 1)), false, mosaic(pixel(2, 0)), .is_the_one_drawn },
    }) |case| {
        const before, const mosaic_block_begins, const here, const expected = case;
        var objects: Objects = .powerOn();
        objects.lines[0][0] = before;
        objects.lines[0][1] = here;

        objects.columnBegins(0, 0, true);
        objects.columnBegins(0, 1, mosaic_block_begins);

        try expectEqual(if (expected == .is_kept) before else here, objects.held);
    }
}

test "a line keeps its pixels while the next is evaluated and loses them as the one after begins" {
    const object_attributes = objectAttributesWith(&.{ .{ .y = 5, .tile = 1 }, .{ .y = 6, .tile = 2 } });
    var evaluated = evaluate(5, &object_attributes, &tiles_of_one_colour);

    evaluated.objects.lineBegins(6);
    for (0..slots_in_a_line) |_| _ = evaluated.objects.fetchSlot(6, 6, .one_dimensional, tile_numbering_start, &object_attributes, &tiles_of_one_colour);
    try expectEqual(.{ pixel(1, 0), pixel(2, 0) }, .{ evaluated.shown(5, 0), evaluated.shown(6, 0) });

    evaluated.objects.lineBegins(7);
    try expectEqual(.{ Pixel.none, pixel(2, 0) }, .{ evaluated.shown(7, 0), evaluated.shown(6, 0) });
}

test "a line begins at the first object with none in hand" {
    const object_attributes = objectAttributesWith(&.{ .{ .size = 3 }, .{ .size = 3 } });
    const video_ram: [0x1_8000]u8 = @splat(0);
    var objects: Objects = .powerOn();
    objects.lineBegins(0);
    for (0..3) |_| _ = objects.fetchSlot(0, 0, .one_dimensional, tile_numbering_start, &object_attributes, &video_ram);

    objects.lineBegins(1);
    try expectEqual(.{ 0, Reading.attributes_0_and_1, null }, .{ objects.next_entry, objects.reading, objects.drawing });
    try expectEqual(Fetched{ .read_object_attributes = true, .read_video_ram = false }, objects.fetchSlot(1, 1, .one_dimensional, tile_numbering_start, &object_attributes, &video_ram));
}
