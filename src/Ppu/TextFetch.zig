const std = @import("std");
const Ppu = @import("../Ppu.zig");
const TextFetch = @This();

entry: ?MapEntry,
data: u16,

// GBATEK, "LCD VRAM BG Screen Data Format (BG Map)".
const MapEntry = packed struct(u16) {
    tile: u10,
    flipped_horizontally: bool,
    flipped_vertically: bool,
    palette: u4,
};

pub const MapFetch = enum { kept, dropped, none };

pub const Fetched = struct {
    pixel: Ppu.BackgroundPixel = .transparent,
    read_video_ram: bool = false,
};

pub const first_displayed_slot = 8;

const background_video_ram_size = 0x1_0000;

pub fn powerOn() TextFetch {
    return .{ .entry = null, .data = 0 };
}

pub fn lineBegins(fetch: *TextFetch) void {
    fetch.entry = null;
}

// NanoBoyAdvance hw-docs, "ppu/background".
pub fn fetchSlot(fetch: *TextFetch, slot: u9, map_fetch: MapFetch, background: Ppu.Background, line: u8, video_ram: *const [0x1_8000]u8) Fetched {
    const control = background.control;
    const x = background.scroll_x +% slot -% first_displayed_slot;
    const y = background.scroll_y +% line;
    var fetched: Fetched = .{};

    if (fetch.entry) |entry| {
        const halfwords_per_row: usize = switch (control.colours) {
            .sixteen_palettes_of_16 => 2,
            .one_palette_of_256 => 4,
        };
        const pixels_per_halfword = 8 / halfwords_per_row;
        if (x % pixels_per_halfword == 0) {
            const halfword = x % 8 / pixels_per_halfword;
            const row: usize = if (entry.flipped_vertically) 7 - y % 8 else y % 8;
            const column = if (entry.flipped_horizontally) halfwords_per_row - 1 - halfword else halfword;
            const tile_size = 16 * halfwords_per_row;
            const address = @as(usize, control.tile_block) * 0x4000 + entry.tile * tile_size + 2 * (row * halfwords_per_row + column);
            const read = readBackground(video_ram, address);
            fetched.read_video_ram = read != null;
            fetch.data = if (entry.flipped_horizontally) mirrored(read orelse 0, control.colours) else read orelse 0;
        }
        fetched.pixel = fetch.shiftOut(entry.palette, control.colours);
    }

    if (x % 8 == 7) {
        fetch.entry = null;
        if (map_fetch != .none) {
            const column: usize = (x +% 1) / 8;
            const row: usize = y / 8;
            var block: usize = control.map_block;
            if (control.size.wide) block += column / 32;
            if (control.size.tall) block += if (control.size.wide) 2 * (row / 32) else row / 32;
            const read = readBackground(video_ram, block * 0x800 + 2 * (32 * (row % 32) + column % 32));
            fetched.read_video_ram = read != null;
            if (map_fetch == .kept) fetch.entry = @fromBackingInt(read orelse 0);
        }
    }
    return fetched;
}

fn shiftOut(fetch: *TextFetch, palette: u4, colours: Ppu.BackgroundControl.Colours) Ppu.BackgroundPixel {
    switch (colours) {
        .sixteen_palettes_of_16 => {
            const index: u4 = @truncate(fetch.data);
            fetch.data >>= 4;
            return if (index == 0) .transparent else .{ .palette_index = @as(u8, palette) << 4 | index };
        },
        .one_palette_of_256 => {
            const index: u8 = @truncate(fetch.data);
            fetch.data >>= 8;
            return if (index == 0) .transparent else .{ .palette_index = index };
        },
    }
}

fn mirrored(data: u16, colours: Ppu.BackgroundControl.Colours) u16 {
    const swapped = @byteSwap(data);
    return switch (colours) {
        .sixteen_palettes_of_16 => (swapped & 0xF0F0) >> 4 | (swapped & 0x0F0F) << 4,
        .one_palette_of_256 => swapped,
    };
}

fn readBackground(video_ram: *const [0x1_8000]u8, address: usize) ?u16 {
    if (address >= background_video_ram_size) return null;
    return std.mem.readInt(u16, video_ram[address..][0..2], .little);
}

const expectEqual = std.testing.expectEqual;
const BackgroundPixel = Ppu.BackgroundPixel;
const BackgroundControl = Ppu.BackgroundControl;

const four_bit: BackgroundControl = .{
    .priority = 0,
    .tile_block = 0,
    .unused = 0,
    .mosaic = false,
    .colours = .sixteen_palettes_of_16,
    .map_block = 1,
    .unbuilt_bit_13 = 0,
    .size = .{ .wide = false, .tall = false },
};

const eight_bit: BackgroundControl = blk: {
    var control = four_bit;
    control.colours = .one_palette_of_256;
    break :blk control;
};

const map_start = 0x800;
const four_bit_tile_size = 0x20;
const eight_bit_tile_size = 0x40;

fn unscrolled(control: BackgroundControl) Ppu.Background {
    return scrolled(control, 0, 0);
}

fn scrolled(control: BackgroundControl, scroll_x: u9, scroll_y: u9) Ppu.Background {
    return .{ .control = control, .scroll_x = scroll_x, .scroll_y = scroll_y };
}

fn paletteIndex(palette_index: usize) BackgroundPixel {
    return .{ .palette_index = @intCast(palette_index) };
}

fn tile(number: u10) u16 {
    return @backingInt(MapEntry{ .tile = number, .flipped_horizontally = false, .flipped_vertically = false, .palette = 0 });
}

fn videoRamWith(halfwords: []const struct { usize, u16 }) [0x1_8000]u8 {
    var video_ram: [0x1_8000]u8 = @splat(0);
    for (halfwords) |entry| {
        const offset, const halfword = entry;
        std.mem.writeInt(u16, video_ram[offset..][0..2], halfword, .little);
    }
    return video_ram;
}

fn displayed(background: Ppu.Background, line: u8, video_ram: *const [0x1_8000]u8) [Ppu.width]BackgroundPixel {
    var fetch: TextFetch = .powerOn();
    var pixels: [Ppu.width]BackgroundPixel = undefined;
    for (0..first_displayed_slot + Ppu.width) |slot| {
        const fetched = fetch.fetchSlot(@intCast(slot), .kept, background, line, video_ram);
        if (slot >= first_displayed_slot) pixels[slot - first_displayed_slot] = fetched.pixel;
    }
    return pixels;
}

test "power-on leaves no map entry and no tile data" {
    const fetch: TextFetch = .powerOn();

    try expectEqual(.{ null, 0 }, .{ fetch.entry, fetch.data });
}

// NanoBoyAdvance hw-docs, "ppu/background".
test "a map entry is fetched as the tile before it ends, and a 4-bit row in two halfwords, each as its first pixel is shifted out" {
    const video_ram = videoRamWith(&.{ .{ map_start, tile(1) }, .{ four_bit_tile_size, 0x4321 }, .{ four_bit_tile_size + 2, 0x8765 } });
    var fetch: TextFetch = .powerOn();

    for (0..16) |slot| {
        const fetched = fetch.fetchSlot(@intCast(slot), .kept, unscrolled(four_bit), 0, &video_ram);
        try expectEqual(slot == 7 or slot == 8 or slot == 12 or slot == 15, fetched.read_video_ram);
        try expectEqual(if (slot < 8) BackgroundPixel.transparent else paletteIndex(slot - 7), fetched.pixel);
    }
}

// NanoBoyAdvance hw-docs, "ppu/background".
test "an 8-bit row is fetched in four halfwords, each as its first pixel is shifted out" {
    const video_ram = videoRamWith(&.{
        .{ map_start, tile(1) },
        .{ eight_bit_tile_size, 0x0201 },
        .{ eight_bit_tile_size + 2, 0x0403 },
        .{ eight_bit_tile_size + 4, 0x0605 },
        .{ eight_bit_tile_size + 6, 0x0807 },
    });
    var fetch: TextFetch = .powerOn();

    for (0..16) |slot| {
        const fetched = fetch.fetchSlot(@intCast(slot), .kept, unscrolled(eight_bit), 0, &video_ram);
        try expectEqual(slot == 7 or (slot >= 8 and slot % 2 == 0) or slot == 15, fetched.read_video_ram);
        try expectEqual(if (slot < 8) BackgroundPixel.transparent else paletteIndex(slot - 7), fetched.pixel);
    }
}

// GBATEK, "LCD VRAM BG Screen Data Format (BG Map)".
test "a 4-bit pixel joins the entry's palette, an 8-bit pixel is the index, and 0 is transparent at either depth" {
    const palette_5_tile_1: u16 = @backingInt(MapEntry{ .tile = 1, .flipped_horizontally = false, .flipped_vertically = false, .palette = 5 });

    var video_ram = videoRamWith(&.{ .{ map_start, palette_5_tile_1 }, .{ four_bit_tile_size, 0x0F03 } });
    var pixels = displayed(unscrolled(four_bit), 0, &video_ram);
    try expectEqual(.{ paletteIndex(0x53), .transparent, paletteIndex(0x5F), .transparent }, .{ pixels[0], pixels[1], pixels[2], pixels[3] });

    video_ram = videoRamWith(&.{ .{ map_start, palette_5_tile_1 }, .{ eight_bit_tile_size, 0x0003 }, .{ eight_bit_tile_size + 2, 0x00FF } });
    pixels = displayed(unscrolled(eight_bit), 0, &video_ram);
    try expectEqual(.{ paletteIndex(0x03), .transparent, paletteIndex(0xFF), .transparent }, .{ pixels[0], pixels[1], pixels[2], pixels[3] });
}

test "the horizontal scroll moves the picture left and every fetch earlier" {
    const video_ram = videoRamWith(&.{ .{ map_start, tile(1) }, .{ four_bit_tile_size, 0x4321 }, .{ four_bit_tile_size + 2, 0x8765 } });
    var fetch: TextFetch = .powerOn();

    for (0..13) |slot| {
        const fetched = fetch.fetchSlot(@intCast(slot), .kept, scrolled(four_bit, 3, 0), 0, &video_ram);
        try expectEqual(slot == 4 or slot == 5 or slot == 9 or slot == 12, fetched.read_video_ram);
        try expectEqual(if (slot < 5) BackgroundPixel.transparent else paletteIndex(slot - 4), fetched.pixel);
    }

    const pixels = displayed(scrolled(four_bit, 3, 0), 0, &video_ram);
    try expectEqual(.{ paletteIndex(4), paletteIndex(8), .transparent }, .{ pixels[0], pixels[4], pixels[5] });
}

test "the line and the vertical scroll choose the map row and the row of the tile" {
    const video_ram = videoRamWith(&.{ .{ map_start + 2 * (32 * 2), tile(1) }, .{ four_bit_tile_size + 4 * 1, 0x0007 } });

    try expectEqual(paletteIndex(7), displayed(scrolled(four_bit, 0, 7), 10, &video_ram)[0]);
    try expectEqual(paletteIndex(7), displayed(scrolled(four_bit, 0, 17), 0, &video_ram)[0]);
    try expectEqual(BackgroundPixel.transparent, displayed(scrolled(four_bit, 0, 7), 11, &video_ram)[0]);
}

// GBATEK, "LCD I/O BG Control".
test "the control register names the block of the map and the block of the tiles" {
    var control = four_bit;
    control.map_block = 5;
    control.tile_block = 2;
    const video_ram = videoRamWith(&.{ .{ 5 * 0x800, tile(1) }, .{ 2 * 0x4000 + four_bit_tile_size, 0x0007 } });

    try expectEqual(paletteIndex(7), displayed(unscrolled(control), 0, &video_ram)[0]);
}

// GBATEK, "LCD I/O BG Control".
test "a wide map continues in the next block, a tall one in the block after the row of blocks" {
    const video_ram = videoRamWith(&.{
        .{ 1 * 0x800, tile(1) },
        .{ 2 * 0x800, tile(2) },
        .{ 3 * 0x800, tile(3) },
        .{ 4 * 0x800, tile(4) },
        .{ 1 * four_bit_tile_size, 0x0001 },
        .{ 2 * four_bit_tile_size, 0x0002 },
        .{ 3 * four_bit_tile_size, 0x0003 },
        .{ 4 * four_bit_tile_size, 0x0004 },
    });

    for ([_]struct { bool, bool, [4]u8 }{
        .{ false, false, .{ 1, 1, 1, 1 } },
        .{ true, false, .{ 1, 2, 1, 2 } },
        .{ false, true, .{ 1, 1, 2, 2 } },
        .{ true, true, .{ 1, 2, 3, 4 } },
    }) |case| {
        const wide, const tall, const blocks = case;
        var control = four_bit;
        control.size = .{ .wide = wide, .tall = tall };

        try expectEqual(paletteIndex(blocks[0]), displayed(scrolled(control, 0, 0), 0, &video_ram)[0]);
        try expectEqual(paletteIndex(blocks[1]), displayed(scrolled(control, 256, 0), 0, &video_ram)[0]);
        try expectEqual(paletteIndex(blocks[2]), displayed(scrolled(control, 0, 256), 0, &video_ram)[0]);
        try expectEqual(paletteIndex(blocks[3]), displayed(scrolled(control, 256, 256), 0, &video_ram)[0]);
    }
}

test "the map wraps after 512 pixels each way" {
    var control = four_bit;
    control.size = .{ .wide = true, .tall = true };
    const video_ram = videoRamWith(&.{ .{ map_start, tile(1) }, .{ four_bit_tile_size, 0x0007 } });

    const pixels = displayed(scrolled(control, 511, 511), 1, &video_ram);
    try expectEqual(.{ .transparent, paletteIndex(7), .transparent }, .{ pixels[0], pixels[1], pixels[2] });
}

// GBATEK, "LCD VRAM BG Screen Data Format (BG Map)".
test "a tile flipped horizontally is drawn from its last pixel, at either depth" {
    const flipped: u16 = @backingInt(MapEntry{ .tile = 1, .flipped_horizontally = true, .flipped_vertically = false, .palette = 0 });

    var video_ram = videoRamWith(&.{ .{ map_start, flipped }, .{ four_bit_tile_size, 0x4321 }, .{ four_bit_tile_size + 2, 0x8765 } });
    var pixels = displayed(unscrolled(four_bit), 0, &video_ram);
    for (0..8) |x| try expectEqual(paletteIndex(8 - x), pixels[x]);

    video_ram = videoRamWith(&.{
        .{ map_start, flipped },
        .{ eight_bit_tile_size, 0x0201 },
        .{ eight_bit_tile_size + 2, 0x0403 },
        .{ eight_bit_tile_size + 4, 0x0605 },
        .{ eight_bit_tile_size + 6, 0x0807 },
    });
    pixels = displayed(unscrolled(eight_bit), 0, &video_ram);
    for (0..8) |x| try expectEqual(paletteIndex(8 - x), pixels[x]);
}

// GBATEK, "LCD VRAM BG Screen Data Format (BG Map)".
test "a tile flipped vertically is drawn from its last row, at either depth" {
    const flipped: u16 = @backingInt(MapEntry{ .tile = 1, .flipped_horizontally = false, .flipped_vertically = true, .palette = 0 });

    var video_ram = videoRamWith(&.{ .{ map_start, flipped }, .{ four_bit_tile_size + 4 * 7, 0x0007 } });
    try expectEqual(paletteIndex(7), displayed(unscrolled(four_bit), 0, &video_ram)[0]);
    try expectEqual(BackgroundPixel.transparent, displayed(unscrolled(four_bit), 7, &video_ram)[0]);

    video_ram = videoRamWith(&.{ .{ map_start, flipped }, .{ eight_bit_tile_size + 8 * 7, 0x0007 } });
    try expectEqual(paletteIndex(7), displayed(unscrolled(eight_bit), 0, &video_ram)[0]);
    try expectEqual(BackgroundPixel.transparent, displayed(unscrolled(eight_bit), 7, &video_ram)[0]);
}

test "until a map entry is kept, every pixel is transparent and nothing is read" {
    const video_ram: [0x1_8000]u8 = @splat(0xFF);
    var fetch: TextFetch = .powerOn();

    for (0..7) |slot| {
        try expectEqual(Fetched{ .pixel = .transparent, .read_video_ram = false }, fetch.fetchSlot(@intCast(slot), .kept, unscrolled(four_bit), 0, &video_ram));
    }
}

// NanoBoyAdvance, "src/nba/src/hw/ppu/background.inl".
test "a dropped map entry is read and no tile follows it" {
    const video_ram: [0x1_8000]u8 = @splat(0xFF);
    var fetch: TextFetch = .powerOn();

    try expectEqual(true, fetch.fetchSlot(7, .dropped, unscrolled(four_bit), 0, &video_ram).read_video_ram);
    for (8..15) |slot| {
        try expectEqual(Fetched{ .pixel = .transparent, .read_video_ram = false }, fetch.fetchSlot(@intCast(slot), .kept, unscrolled(four_bit), 0, &video_ram));
    }
}

// NanoBoyAdvance, "src/nba/src/hw/ppu/background.inl".
test "a map slot with no fetch reads nothing and ends the tile before it" {
    const video_ram: [0x1_8000]u8 = @splat(0xFF);
    var fetch: TextFetch = .powerOn();
    for (0..15) |slot| _ = fetch.fetchSlot(@intCast(slot), .kept, unscrolled(four_bit), 0, &video_ram);

    try expectEqual(Fetched{ .pixel = paletteIndex(0xFF), .read_video_ram = false }, fetch.fetchSlot(15, .none, unscrolled(four_bit), 0, &video_ram));
    for (16..23) |slot| {
        try expectEqual(Fetched{ .pixel = .transparent, .read_video_ram = false }, fetch.fetchSlot(@intCast(slot), .kept, unscrolled(four_bit), 0, &video_ram));
    }
}

// NanoBoyAdvance, "src/nba/src/hw/ppu/background.inl".
test "the tile of a kept map entry is fetched whatever the map slots after it do" {
    const video_ram = videoRamWith(&.{ .{ map_start, tile(1) }, .{ four_bit_tile_size, 0x4321 }, .{ four_bit_tile_size + 2, 0x8765 } });
    var fetch: TextFetch = .powerOn();
    _ = fetch.fetchSlot(7, .kept, unscrolled(four_bit), 0, &video_ram);

    for (8..16) |slot| {
        const fetched = fetch.fetchSlot(@intCast(slot), .none, unscrolled(four_bit), 0, &video_ram);
        try expectEqual(.{ paletteIndex(slot - 7), slot == 8 or slot == 12 }, .{ fetched.pixel, fetched.read_video_ram });
    }
}

test "a line begins with no map entry" {
    const video_ram: [0x1_8000]u8 = @splat(0xFF);
    var fetch: TextFetch = .powerOn();
    for (0..10) |slot| _ = fetch.fetchSlot(@intCast(slot), .kept, unscrolled(four_bit), 0, &video_ram);

    fetch.lineBegins();
    try expectEqual(Fetched{ .pixel = .transparent, .read_video_ram = false }, fetch.fetchSlot(0, .kept, unscrolled(four_bit), 0, &video_ram));
}

test "tile data at or past the object tiles is not read and is transparent" {
    var control = eight_bit;
    control.tile_block = 3;
    var video_ram = videoRamWith(&.{ .{ map_start, tile(255) }, .{ map_start + 2, tile(256) }, .{ 0xFFC0, 0x0007 } });
    @memset(video_ram[0x1_0000..], 0xFF);
    var fetch: TextFetch = .powerOn();

    for (0..24) |slot| {
        const fetched = fetch.fetchSlot(@intCast(slot), .kept, unscrolled(control), 0, &video_ram);
        if (slot == 8) try expectEqual(Fetched{ .pixel = paletteIndex(7), .read_video_ram = true }, fetched);
        if (slot >= 16 and slot != 23) try expectEqual(Fetched{ .pixel = .transparent, .read_video_ram = false }, fetched);
    }
}

test "a map entry at or past the object tiles is not read and is tile 0 unflipped in palette 0" {
    var control = four_bit;
    control.map_block = 31;
    control.size = .{ .wide = true, .tall = false };
    var video_ram = videoRamWith(&.{.{ 0, 0x0007 }});
    @memset(video_ram[0x1_0000..], 0xFF);
    var fetch: TextFetch = .powerOn();

    try expectEqual(false, fetch.fetchSlot(7, .kept, scrolled(control, 256, 0), 0, &video_ram).read_video_ram);
    try expectEqual(Fetched{ .pixel = paletteIndex(7), .read_video_ram = true }, fetch.fetchSlot(8, .kept, scrolled(control, 256, 0), 0, &video_ram));
}

test "each halfword of a tile is fetched with the vertical scroll and the control register of its own slot" {
    var other_tiles = four_bit;
    other_tiles.tile_block = 1;
    const video_ram = videoRamWith(&.{
        .{ map_start, tile(1) },
        .{ four_bit_tile_size, 0x0001 },
        .{ four_bit_tile_size + 4 * 1 + 2, 0x0002 },
        .{ 0x4000 + four_bit_tile_size + 2, 0x0003 },
    });

    var fetch: TextFetch = .powerOn();
    for (0..12) |slot| _ = fetch.fetchSlot(@intCast(slot), .kept, unscrolled(four_bit), 0, &video_ram);
    try expectEqual(paletteIndex(2), fetch.fetchSlot(12, .kept, scrolled(four_bit, 0, 1), 0, &video_ram).pixel);

    fetch = .powerOn();
    for (0..12) |slot| _ = fetch.fetchSlot(@intCast(slot), .kept, unscrolled(four_bit), 0, &video_ram);
    try expectEqual(paletteIndex(3), fetch.fetchSlot(12, .kept, unscrolled(other_tiles), 0, &video_ram).pixel);
}
