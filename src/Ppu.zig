const std = @import("std");
const AffineFetch = @import("Ppu/AffineFetch.zig");
const TextFetch = @import("Ppu/TextFetch.zig");
const Ppu = @This();

display_control: DisplayControl,
display_status: DisplayStatus,
line: u8,
cycle: u11,
background_2_affine: AffineFetch,
background_2_line: [width]BackgroundPixel,
used: Used,
frame: [height][width]Colour,
palette: [0x400]u8,
video_ram: [0x1_8000]u8,
object_attributes: [0x400]u8,

// GBATEK, "LCD I/O Display Control".
const DisplayControl = packed struct(u16) {
    mode: u3,
    unbuilt_bit_3: u1,
    bitmap_frame: u1,
    unbuilt_bits_5_to_6: u2,
    forced_blank: bool,
    unbuilt_bits_8_to_9: u2,
    background_2_enabled: bool,
    unbuilt_bits_11_to_15: u5,
};

// GBATEK, "LCD I/O Interrupts and Status".
const DisplayStatus = packed struct(u16) {
    vertical_blank: bool,
    horizontal_blank: bool,
    vertical_count_match: bool,
    vertical_blank_interrupt: bool,
    horizontal_blank_interrupt: bool,
    vertical_count_match_interrupt: bool,
    unused: u2,
    compare: u8,
};

// GBATEK, "GBA I/O Map".
pub const Register = enum(u10) {
    display_control = 0x00,
    display_status = 0x04,
    vertical_count = 0x06,
    background_2_pa = 0x20,
    background_2_pb = 0x22,
    background_2_pc = 0x24,
    background_2_pd = 0x26,
    background_2_x_low = 0x28,
    background_2_x_high = 0x2A,
    background_2_y_low = 0x2C,
    background_2_y_high = 0x2E,
    _,

    pub fn at(aligned: u32) ?Register {
        const offset: u10 = @truncate(aligned);
        return if (offset < 0x58) @fromBackingInt(offset) else null;
    }
};

// GBATEK, "LCD Color Palettes".
pub const Colour = packed struct(u15) {
    red: u5,
    green: u5,
    blue: u5,

    pub const black: Colour = .{ .red = 0, .green = 0, .blue = 0 };
    pub const white: Colour = .{ .red = 31, .green = 31, .blue = 31 };

    pub fn fromHalfword(halfword: u16) Colour {
        return @fromBackingInt(@as(u15, @truncate(halfword)));
    }
};

pub const Background = struct {
    control: BackgroundControl,
    scroll_x: u9,
    scroll_y: u9,
};

// GBATEK, "LCD I/O BG Control".
pub const BackgroundControl = packed struct(u16) {
    priority: u2,
    tile_block: u2,
    unused: u2,
    mosaic: bool,
    colours: Colours,
    map_block: u5,
    unbuilt_bit_13: u1,
    size: packed struct(u2) { wide: bool, tall: bool },

    pub const Colours = enum(u1) { sixteen_palettes_of_16, one_palette_of_256 };
};

pub const BackgroundPixel = union(enum) {
    transparent,
    palette_index: u8,
    colour: Colour,
};

const Used = struct {
    palette: bool = false,
    background_video_ram: bool = false,
};

pub const Interrupts = struct {
    vertical_blank: bool = false,
    horizontal_blank: bool = false,
    vertical_count_match: bool = false,
};

pub const DmaSignal = enum { vertical_blank, horizontal_blank, capture_line, capture_boundary };

pub const Events = struct {
    interrupts: Interrupts = .{},
    dma_signal: ?DmaSignal = null,
};

// GBATEK, "LCD Dimensions and Timings".
pub const width = 240;
pub const height = 160;
const cycles_per_line = 1232;
const lines_per_frame = 228;

pub fn powerOn() Ppu {
    return .{
        .display_control = @fromBackingInt(0),
        .display_status = @fromBackingInt(0),
        .line = 0,
        .cycle = 0,
        .background_2_affine = .powerOn(),
        .background_2_line = @splat(.transparent),
        .used = .{},
        .frame = @splat(@splat(.black)),
        .palette = @splat(0),
        .video_ram = @splat(0),
        .object_attributes = @splat(0),
    };
}

// NanoBoyAdvance hw-test, "ppu/status-irq-dma", for the line's events; NanoBoyAdvance hw-docs, "ppu/background" and "ppu/composite", for the pixels.
pub fn tick(ppu: *Ppu) Events {
    const ending_cycle = ppu.cycle;
    ppu.used = .{};
    if (ppu.line < height) {
        if (slotStartingAt(34, ending_cycle)) |slot| ppu.fetchBackground2(slot);
        if (slotStartingAt(46, ending_cycle)) |x| ppu.frame[ppu.line][x] = ppu.composite(x);
    }

    const status = &ppu.display_status;
    var events: Events = .{};
    ppu.cycle = if (ppu.cycle == cycles_per_line - 1) 0 else ppu.cycle + 1;
    switch (ppu.cycle) {
        0 => {
            if (ppu.line < height and ppu.background2IsAffine()) ppu.background_2_affine.lineEnds();
            ppu.line = if (ppu.line == lines_per_frame - 1) 0 else ppu.line + 1;
            if (ppu.line < height) {
                ppu.background_2_affine.lineBegins(ppu.line == 0);
                ppu.background_2_line = @splat(.transparent);
            }
            status.horizontal_blank = false;
            status.vertical_blank = ppu.line >= 160 and ppu.line < 227;
            events.dma_signal = switch (ppu.line) {
                160 => .vertical_blank,
                162 => .capture_boundary,
                else => null,
            };
        },
        1 => {
            status.vertical_count_match = ppu.line == status.compare;
            events.interrupts.vertical_blank = ppu.line == 160 and status.vertical_blank_interrupt;
        },
        2 => events.interrupts.vertical_count_match = status.vertical_count_match and status.vertical_count_match_interrupt,
        3 => if (ppu.line >= 2 and ppu.line < 162) {
            events.dma_signal = .capture_line;
        },
        1007 => {
            status.horizontal_blank = true;
            if (ppu.line < 160) events.dma_signal = .horizontal_blank;
        },
        1008 => events.interrupts.horizontal_blank = status.horizontal_blank_interrupt,
        else => {},
    }
    return events;
}

fn slotStartingAt(first: u11, cycle: u11) ?usize {
    if (cycle < first or cycle >= 1006 or (cycle - first) % 4 != 0) return null;
    return (cycle - first) / 4;
}

fn fetchBackground2(ppu: *Ppu, slot: usize) void {
    const control = ppu.display_control;
    if (!control.background_2_enabled) return;
    const bitmap: AffineFetch.Bitmap = switch (control.mode) {
        3 => .colours_240_by_160,
        4 => .palette_indices_240_by_160,
        5 => .colours_160_by_128,
        else => return,
    };
    const pixel = ppu.background_2_affine.fetchBitmap(bitmap, control.bitmap_frame, &ppu.video_ram);
    if (control.forced_blank) return;
    ppu.used.background_video_ram = true;
    if (slot < width) ppu.background_2_line[slot] = pixel;
}

fn background2IsAffine(ppu: *const Ppu) bool {
    const control = ppu.display_control;
    return control.background_2_enabled and control.mode >= 1 and control.mode <= 5;
}

fn composite(ppu: *Ppu, x: usize) Colour {
    const control = ppu.display_control;
    if (control.forced_blank) return .white;
    const pixel: BackgroundPixel = if (control.background_2_enabled) ppu.background_2_line[x] else .transparent;
    return switch (pixel) {
        .colour => |colour| colour,
        .palette_index => |index| ppu.paletteEntry(index),
        .transparent => ppu.paletteEntry(0),
    };
}

fn paletteEntry(ppu: *Ppu, index: u8) Colour {
    ppu.used.palette = true;
    return .fromHalfword(ppu.readPalette(u16, 2 * @as(u32, index)));
}

pub fn usedPalette(ppu: *const Ppu) bool {
    return ppu.used.palette;
}

pub fn usedVideoRam(ppu: *const Ppu, address: u32) bool {
    const index = ppu.videoRamIndex(address) orelse return false;
    return ppu.used.background_video_ram and index < ppu.objectTilesStart();
}

pub fn readRegister(ppu: *const Ppu, register: Register) ?u16 {
    return switch (register) {
        .display_control => @backingInt(ppu.display_control),
        .display_status => @backingInt(ppu.display_status),
        .vertical_count => ppu.line,
        else => null,
    };
}

pub fn writeRegister(ppu: *Ppu, register: Register, value: u16, mask: u16) void {
    const background_2 = &ppu.background_2_affine;
    switch (register) {
        .display_control => ppu.display_control = @fromBackingInt(merged(@backingInt(ppu.display_control), value, mask)),
        .display_status => ppu.display_status = @fromBackingInt(merged(@backingInt(ppu.display_status), value, mask & 0xFF38)),
        .background_2_pa => background_2.x.writeStepPerPixel(value, mask),
        .background_2_pb => background_2.x.writeStepPerLine(value, mask),
        .background_2_pc => background_2.y.writeStepPerPixel(value, mask),
        .background_2_pd => background_2.y.writeStepPerLine(value, mask),
        .background_2_x_low => background_2.x.writeReference(.low, value, mask),
        .background_2_x_high => background_2.x.writeReference(.high, value, mask),
        .background_2_y_low => background_2.y.writeReference(.low, value, mask),
        .background_2_y_high => background_2.y.writeReference(.high, value, mask),
        else => {},
    }
}

fn merged(old: u16, value: u16, mask: u16) u16 {
    return (old & ~mask) | (value & mask);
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
    ppu.writeRegister(.display_control, mode, 0xFFFF);
    return ppu;
}

const vertical_blank_flag = 0x0001;
const horizontal_blank_flag = 0x0002;
const vertical_count_match_flag = 0x0004;
const vertical_blank_interrupt_enable = 0x0008;
const horizontal_blank_interrupt_enable = 0x0010;
const vertical_count_match_interrupt_enable = 0x0020;

fn atStartOfLine(line: usize) Ppu {
    var ppu: Ppu = .powerOn();
    tickTimes(&ppu, line * 1232);
    return ppu;
}

fn tickTimes(ppu: *Ppu, count: usize) void {
    _ = raisedWhileTicking(ppu, count);
}

fn raisedWhileTicking(ppu: *Ppu, count: usize) Interrupts {
    var raised: Interrupts = .{};
    for (0..count) |_| {
        const interrupts = ppu.tick().interrupts;
        raised.vertical_blank = raised.vertical_blank or interrupts.vertical_blank;
        raised.horizontal_blank = raised.horizontal_blank or interrupts.horizontal_blank;
        raised.vertical_count_match = raised.vertical_count_match or interrupts.vertical_count_match;
    }
    return raised;
}

test {
    _ = TextFetch;
}

test "power-on leaves the display at the start of line 0 with its status zero" {
    var ppu: Ppu = .powerOn();

    try expectEqual(0, ppu.readRegister(.vertical_count).?);
    try expectEqual(0, ppu.readRegister(.display_status).?);
    tickTimes(&ppu, 1231);
    try expectEqual(0, ppu.readRegister(.vertical_count).?);
    tickTimes(&ppu, 1);
    try expectEqual(1, ppu.readRegister(.vertical_count).?);
}

test "the vertical count steps every 1232 cycles and returns to 0 after line 227" {
    var ppu = atStartOfLine(1);

    tickTimes(&ppu, 1231);
    try expectEqual(1, ppu.readRegister(.vertical_count).?);
    tickTimes(&ppu, 1);
    try expectEqual(2, ppu.readRegister(.vertical_count).?);
    tickTimes(&ppu, 225 * 1232);
    try expectEqual(227, ppu.readRegister(.vertical_count).?);
    tickTimes(&ppu, 1231);
    try expectEqual(227, ppu.readRegister(.vertical_count).?);
    tickTimes(&ppu, 1);
    try expectEqual(0, ppu.readRegister(.vertical_count).?);
}

// NanoBoyAdvance hw-test, "ppu/status-irq-dma".
test "the horizontal blank flag rises 1007 cycles into every line and falls when the line ends" {
    for ([_]usize{ 0, 159, 160, 226, 227 }) |line| {
        var ppu = atStartOfLine(line);

        tickTimes(&ppu, 1006);
        try expectEqual(0, ppu.readRegister(.display_status).? & horizontal_blank_flag);
        tickTimes(&ppu, 1);
        try expectEqual(horizontal_blank_flag, ppu.readRegister(.display_status).? & horizontal_blank_flag);
        tickTimes(&ppu, 224);
        try expectEqual(horizontal_blank_flag, ppu.readRegister(.display_status).? & horizontal_blank_flag);
        tickTimes(&ppu, 1);
        try expectEqual(0, ppu.readRegister(.display_status).? & horizontal_blank_flag);
    }
}

// NanoBoyAdvance hw-test, "ppu/status-irq-dma".
test "the vertical blank flag is set from the start of line 160 and clear from line 227" {
    var ppu = atStartOfLine(159);

    tickTimes(&ppu, 1231);
    try expectEqual(0, ppu.readRegister(.display_status).? & vertical_blank_flag);
    tickTimes(&ppu, 1);
    try expectEqual(vertical_blank_flag, ppu.readRegister(.display_status).? & vertical_blank_flag);
    tickTimes(&ppu, 67 * 1232 - 1);
    try expectEqual(vertical_blank_flag, ppu.readRegister(.display_status).? & vertical_blank_flag);
    tickTimes(&ppu, 1);
    try expectEqual(.{ 227, 0 }, .{ ppu.readRegister(.vertical_count).?, ppu.readRegister(.display_status).? & vertical_blank_flag });
    tickTimes(&ppu, 1232);
    try expectEqual(.{ 0, 0 }, .{ ppu.readRegister(.vertical_count).?, ppu.readRegister(.display_status).? & vertical_blank_flag });
}

// NanoBoyAdvance hw-test, "ppu/status-irq-dma".
test "the vertical count match flag changes one cycle after the vertical count" {
    var ppu: Ppu = .powerOn();
    ppu.writeRegister(.display_status, 0x0300, 0xFF00);

    tickTimes(&ppu, 3 * 1232);
    try expectEqual(.{ 3, 0 }, .{ ppu.readRegister(.vertical_count).?, ppu.readRegister(.display_status).? & vertical_count_match_flag });
    tickTimes(&ppu, 1);
    try expectEqual(vertical_count_match_flag, ppu.readRegister(.display_status).? & vertical_count_match_flag);
    tickTimes(&ppu, 1231);
    try expectEqual(.{ 4, vertical_count_match_flag }, .{ ppu.readRegister(.vertical_count).?, ppu.readRegister(.display_status).? & vertical_count_match_flag });
    tickTimes(&ppu, 1);
    try expectEqual(0, ppu.readRegister(.display_status).? & vertical_count_match_flag);
}

test "the vertical blank interrupt is raised once a frame, one cycle after its flag rises" {
    var ppu: Ppu = .powerOn();
    ppu.writeRegister(.display_status, 0xFF00 | vertical_blank_interrupt_enable, 0xFFFF);

    try expectEqual(Interrupts{}, raisedWhileTicking(&ppu, 160 * 1232));
    try expectEqual(vertical_blank_flag, ppu.readRegister(.display_status).? & vertical_blank_flag);
    try expectEqual(Interrupts{ .vertical_blank = true }, ppu.tick().interrupts);
    try expectEqual(Interrupts{}, raisedWhileTicking(&ppu, 228 * 1232 - 1));
    try expectEqual(Interrupts{ .vertical_blank = true }, ppu.tick().interrupts);
}

test "the horizontal blank interrupt is raised on every line, one cycle after its flag rises" {
    var ppu: Ppu = .powerOn();
    ppu.writeRegister(.display_status, 0xFF00 | horizontal_blank_interrupt_enable, 0xFFFF);

    for (0..228) |_| {
        try expectEqual(Interrupts{}, raisedWhileTicking(&ppu, 1007));
        try expectEqual(horizontal_blank_flag, ppu.readRegister(.display_status).? & horizontal_blank_flag);
        try expectEqual(Interrupts{ .horizontal_blank = true }, ppu.tick().interrupts);
        try expectEqual(Interrupts{}, raisedWhileTicking(&ppu, 224));
    }
}

test "the vertical count match interrupt is raised once a frame, one cycle after its flag rises" {
    var ppu: Ppu = .powerOn();
    ppu.writeRegister(.display_status, 0x0300 | vertical_count_match_interrupt_enable, 0xFFFF);

    try expectEqual(Interrupts{}, raisedWhileTicking(&ppu, 3 * 1232 + 1));
    try expectEqual(vertical_count_match_flag, ppu.readRegister(.display_status).? & vertical_count_match_flag);
    try expectEqual(Interrupts{ .vertical_count_match = true }, ppu.tick().interrupts);
    try expectEqual(Interrupts{}, raisedWhileTicking(&ppu, 228 * 1232 - 1));
    try expectEqual(Interrupts{ .vertical_count_match = true }, ppu.tick().interrupts);
}

test "no interrupt is raised with its enable clear" {
    var ppu: Ppu = .powerOn();

    try expectEqual(Interrupts{}, raisedWhileTicking(&ppu, 228 * 1232));
}

// NanoBoyAdvance hw-test, "ppu/status-irq-dma".
test "a line signals DMA at its cycles 0, 3 and 1007, by where it is in the frame" {
    for ([_]struct { line: usize, at_0: ?DmaSignal = null, at_3: ?DmaSignal = null, at_1007: ?DmaSignal = null }{
        .{ .line = 0, .at_1007 = .horizontal_blank },
        .{ .line = 1, .at_1007 = .horizontal_blank },
        .{ .line = 2, .at_3 = .capture_line, .at_1007 = .horizontal_blank },
        .{ .line = 159, .at_3 = .capture_line, .at_1007 = .horizontal_blank },
        .{ .line = 160, .at_0 = .vertical_blank, .at_3 = .capture_line },
        .{ .line = 161, .at_3 = .capture_line },
        .{ .line = 162, .at_0 = .capture_boundary },
        .{ .line = 163 },
        .{ .line = 227 },
    }) |row| {
        var ppu = atStartOfLine(row.line + 227);
        tickTimes(&ppu, 1231);

        for (0..1232) |cycle| {
            const expected = switch (cycle) {
                0 => row.at_0,
                3 => row.at_3,
                1007 => row.at_1007,
                else => null,
            };
            try expectEqual(expected, ppu.tick().dma_signal);
        }
    }
}

test "the display status reads back its enables and compare value, writing only the masked lanes" {
    var ppu: Ppu = .powerOn();

    ppu.writeRegister(.display_status, 0xFFFF, 0xFFFF);
    try expectEqual(0xFF38, ppu.readRegister(.display_status).?);
    ppu.writeRegister(.display_status, 0x1200, 0xFF00);
    try expectEqual(0x1238, ppu.readRegister(.display_status).?);
    ppu.writeRegister(.display_status, 0x0000, 0x00FF);
    try expectEqual(0x1200, ppu.readRegister(.display_status).?);
}

test "a write changes none of the three status flags" {
    var ppu: Ppu = .powerOn();

    ppu.writeRegister(.display_status, 0xFF07, 0xFFFF);
    try expectEqual(0xFF00, ppu.readRegister(.display_status).?);

    ppu.writeRegister(.display_status, 0xA000, 0xFFFF);
    tickTimes(&ppu, 160 * 1232 + 1007);
    try expectEqual(0xA007, ppu.readRegister(.display_status).?);
    ppu.writeRegister(.display_status, 0x0000, 0x00FF);
    try expectEqual(0xA007, ppu.readRegister(.display_status).?);
}

test "power-on leaves the display control and all three memories zero" {
    const ppu: Ppu = .powerOn();

    try expectEqual(0, ppu.readRegister(.display_control).?);
    try expectEqual(@as([0x400]u8, @splat(0)), ppu.palette);
    try expectEqual(@as([0x1_8000]u8, @splat(0)), ppu.video_ram);
    try expectEqual(@as([0x400]u8, @splat(0)), ppu.object_attributes);
}

test "the display control reads back every bit written, changing only the lanes in the mask" {
    var ppu: Ppu = .powerOn();

    ppu.writeRegister(.display_control, 0xFFFF, 0xFFFF);
    try expectEqual(0xFFFF, ppu.readRegister(.display_control).?);
    ppu.writeRegister(.display_control, 0x1234, 0xFF00);
    try expectEqual(0x12FF, ppu.readRegister(.display_control).?);
    ppu.writeRegister(.display_control, 0xFF00, 0x00FF);
    try expectEqual(0x1200, ppu.readRegister(.display_control).?);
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
test "in a bitmap mode the first 0x4000 of video RAM's last 0x8000 reads zero and drops writes" {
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

const background_2_enable = 0x0400;
const forced_blank = 0x0080;
const second_bitmap_frame = 0x0010;

fn showingBackground2Unscaled(control: u16) Ppu {
    var ppu: Ppu = .powerOn();
    ppu.writeRegister(.display_control, background_2_enable | control, 0xFFFF);
    ppu.writeRegister(.background_2_pa, 0x100, 0xFFFF);
    ppu.writeRegister(.background_2_pd, 0x100, 0xFFFF);
    return ppu;
}

fn showingNumberedRows() Ppu {
    var ppu = showingBackground2Unscaled(3);
    for (0..height) |row| ppu.writeVideoRam(u16, @intCast(2 * width * row), @intCast(row + 1));
    return ppu;
}

fn expectRowOnLine(ppu: *const Ppu, row: u16, line: usize) !void {
    try expectEqual(Colour.fromHalfword(row + 1), ppu.frame[line][0]);
}

fn tickUntil(ppu: *Ppu, line: u8, cycle: u11) void {
    while (ppu.line != line or ppu.cycle != cycle) _ = ppu.tick();
}

const MemoriesUsed = struct { palette: usize = 0, video_ram: usize = 0 };

fn usedWhileTicking(ppu: *Ppu, count: usize) MemoriesUsed {
    var used: MemoriesUsed = .{};
    for (0..count) |_| {
        _ = ppu.tick();
        used.palette += @intFromBool(ppu.usedPalette());
        used.video_ram += @intFromBool(ppu.usedVideoRam(0));
    }
    return used;
}

test "power-on leaves the frame black and neither memory used" {
    const ppu: Ppu = .powerOn();

    try expectEqual(@as([height][width]Colour, @splat(@splat(.black))), ppu.frame);
    try expectEqual(.{ false, false }, .{ ppu.usedPalette(), ppu.usedVideoRam(0) });
}

test "only the display control, the display status and the vertical count read back" {
    var ppu: Ppu = .powerOn();

    for (0..0x400) |offset| {
        const register: Register = @fromBackingInt(@as(u10, @intCast(offset)));
        ppu.writeRegister(register, 0xFFFF, 0xFFFF);
        const reads_back = register == .display_control or register == .display_status or register == .vertical_count;
        try expectEqual(reads_back, ppu.readRegister(register) != null);
    }
    try expectEqual(0, ppu.readRegister(.vertical_count).?);
}

test "a colour is the low 15 bits of its halfword, red lowest" {
    try expectEqual(Colour{ .red = 0x1F, .green = 0, .blue = 0 }, Colour.fromHalfword(0x801F));
    try expectEqual(Colour{ .red = 0, .green = 0x1F, .blue = 0 }, Colour.fromHalfword(0x03E0));
    try expectEqual(Colour{ .red = 0, .green = 0, .blue = 0x1F }, Colour.fromHalfword(0x7C00));
    try expectEqual(.{ Colour.black, Colour.white }, .{ Colour.fromHalfword(0x8000), Colour.fromHalfword(0xFFFF) });
}

// GBATEK, "LCD VRAM Bitmap BG Modes".
test "mode 3 draws background 2's bitmap of colours over the whole frame and never uses the palette" {
    var ppu = showingBackground2Unscaled(3);
    ppu.writePalette(u16, 0, 0x7FFF);
    var expected: [height][width]Colour = @splat(@splat(.black));
    for ([_]struct { usize, usize, u16 }{ .{ 0, 0, 0x0001 }, .{ 0, 239, 0x0002 }, .{ 77, 123, 0x0003 }, .{ 159, 0, 0x0004 }, .{ 159, 239, 0x0005 } }) |pixel| {
        const line, const x, const halfword = pixel;
        ppu.writeVideoRam(u16, @intCast(2 * (width * line + x)), halfword);
        expected[line][x] = .fromHalfword(halfword);
    }

    const used = usedWhileTicking(&ppu, 228 * 1232);

    try expectEqual(expected, ppu.frame);
    try expectEqual(0, used.palette);
}

// GBATEK, "LCD VRAM Bitmap BG Modes".
test "mode 4 draws the palette entry of each index in the frame selected, and entry 0 for index 0" {
    var ppu = showingBackground2Unscaled(4 | second_bitmap_frame);
    ppu.writePalette(u16, 0, 0x001F);
    ppu.writePalette(u16, 2 * 7, 0x03E0);
    ppu.writePalette(u16, 2 * 255, 0x7C00);
    ppu.writeVideoRam(u8, 240 * 77 + 123, 0xFF);
    var expected: [height][width]Colour = @splat(@splat(.fromHalfword(0x001F)));
    for ([_]struct { usize, usize, u8, u16 }{ .{ 0, 0, 7, 0x03E0 }, .{ 77, 122, 255, 0x7C00 }, .{ 159, 238, 7, 0x03E0 } }) |pixel| {
        const line, const x, const index, const halfword = pixel;
        ppu.writeVideoRam(u16, @intCast(0xA000 + width * line + x), index);
        expected[line][x] = .fromHalfword(halfword);
    }

    tickTimes(&ppu, 228 * 1232);

    try expectEqual(expected, ppu.frame);
}

// GBATEK, "LCD VRAM Bitmap BG Modes".
test "mode 5 draws a 160 by 128 bitmap of colours in the frame selected, with palette entry 0 around it" {
    var ppu = showingBackground2Unscaled(5 | second_bitmap_frame);
    ppu.writePalette(u16, 0, 0x001F);
    ppu.writeVideoRam(u16, 0, 0x7FFF);
    var expected: [height][width]Colour = @splat(@splat(.fromHalfword(0x001F)));
    for (0..128) |line| expected[line][0..160].* = @splat(.black);
    for ([_]struct { usize, usize, u16 }{ .{ 0, 0, 0x0001 }, .{ 0, 159, 0x0002 }, .{ 127, 0, 0x0003 }, .{ 127, 159, 0x0004 } }) |pixel| {
        const line, const x, const halfword = pixel;
        ppu.writeVideoRam(u16, @intCast(0xA000 + 2 * (160 * line + x)), halfword);
        expected[line][x] = .fromHalfword(halfword);
    }

    tickTimes(&ppu, 228 * 1232);

    try expectEqual(expected, ppu.frame);
}

test "with background 2 off, or in a mode with no bitmap, the frame is palette entry 0 and video RAM is not used" {
    for ([_]u16{ 3, background_2_enable | 0, background_2_enable | 1, background_2_enable | 2, background_2_enable | 6, background_2_enable | 7 }) |control| {
        var ppu: Ppu = .powerOn();
        ppu.writeRegister(.display_control, control, 0xFFFF);
        ppu.writePalette(u16, 0, 0x001F);
        ppu.video_ram = @splat(0x22);

        const used = usedWhileTicking(&ppu, 228 * 1232);

        try expectEqual(@as([height][width]Colour, @splat(@splat(.fromHalfword(0x001F)))), ppu.frame);
        try expectEqual(MemoriesUsed{ .palette = 160 * 240, .video_ram = 0 }, used);
    }
}

test "forced blank draws white and uses neither memory" {
    var ppu = showingBackground2Unscaled(4 | forced_blank);
    ppu.writePalette(u16, 0, 0x001F);

    const used = usedWhileTicking(&ppu, 228 * 1232);

    try expectEqual(@as([height][width]Colour, @splat(@splat(.white))), ppu.frame);
    try expectEqual(MemoriesUsed{}, used);
}

test "forced blank ending within a line leaves the rest of the line's pixels in their columns" {
    var ppu = showingBackground2Unscaled(3 | forced_blank);
    ppu.writeVideoRam(u16, 2 * 200, 0x1234);

    tickUntil(&ppu, 0, 500);
    ppu.writeRegister(.display_control, 0, forced_blank);
    tickUntil(&ppu, 1, 0);

    try expectEqual(.{ Colour.white, Colour.black, Colour.fromHalfword(0x1234), Colour.black }, .{ ppu.frame[0][0], ppu.frame[0][199], ppu.frame[0][200], ppu.frame[0][201] });
}

// NanoBoyAdvance hw-docs, "ppu/background".
test "background 2 uses video RAM in cycles 34, 38 and so on to 1002 of each drawn line" {
    var ppu = showingBackground2Unscaled(3);
    tickTimes(&ppu, 5 * 1232);

    for (0..1232) |cycle| {
        _ = ppu.tick();
        const fetches = cycle >= 34 and cycle <= 1002 and (cycle - 34) % 4 == 0;
        try expectEqual(fetches, ppu.usedVideoRam(0));
    }

    tickUntil(&ppu, 160, 0);
    try expectEqual(MemoriesUsed{}, usedWhileTicking(&ppu, 68 * 1232));
    try expectEqual(MemoriesUsed{ .video_ram = 243 }, usedWhileTicking(&ppu, 1232));
}

// NanoBoyAdvance hw-docs, "ppu/background".
test "background 2 reads pixel x of a line as cycle 34 + 4x ends" {
    var ppu = showingBackground2Unscaled(3);
    const pixel = 2 * (240 * 5 + 10);

    tickUntil(&ppu, 5, 34 + 4 * 10);
    ppu.writeVideoRam(u16, pixel, 0x1111);
    tickTimes(&ppu, 1);
    ppu.writeVideoRam(u16, pixel, 0x2222);
    tickUntil(&ppu, 6, 0);

    try expectEqual(Colour.fromHalfword(0x1111), ppu.frame[5][10]);
}

test "the background's video RAM is the part below the object tiles, through its repeat" {
    var ppu = showingBackground2Unscaled(3);
    tickTimes(&ppu, 35);

    try expectEqual(.{ true, true, false, false }, .{ ppu.usedVideoRam(0x0000), ppu.usedVideoRam(0x1_3FFE), ppu.usedVideoRam(0x1_4000), ppu.usedVideoRam(0x1_7FFE) });
    try expectEqual(.{ false, false, true }, .{ ppu.usedVideoRam(0x1_8000), ppu.usedVideoRam(0x1_C000), ppu.usedVideoRam(0x0602_0000) });
}

// NanoBoyAdvance hw-docs, "ppu/composite".
test "pixel x of a line is drawn as cycle 46 + 4x ends, using the palette then unless it is a colour" {
    var ppu = showingBackground2Unscaled(4);
    ppu.writeVideoRam(u16, 240 * 5 + 10, 0x0101);
    ppu.writePalette(u16, 2, 0x1111);
    tickTimes(&ppu, 5 * 1232);

    for (0..1232) |cycle| {
        if (cycle == 46 + 4 * 10) try expectEqual(Colour.black, ppu.frame[5][10]);
        _ = ppu.tick();
        if (cycle == 46 + 4 * 10) try expectEqual(Colour.fromHalfword(0x1111), ppu.frame[5][10]);
        if (cycle == 46 + 4 * 10) ppu.writePalette(u16, 2, 0x2222);
        const draws = cycle >= 46 and cycle <= 1002 and (cycle - 46) % 4 == 0;
        try expectEqual(draws, ppu.usedPalette());
    }

    try expectEqual(.{ Colour.fromHalfword(0x1111), Colour.fromHalfword(0x2222) }, .{ ppu.frame[5][10], ppu.frame[5][11] });
    tickUntil(&ppu, 160, 0);
    try expectEqual(MemoriesUsed{}, usedWhileTicking(&ppu, 68 * 1232));
    try expectEqual(MemoriesUsed{ .palette = 240, .video_ram = 243 }, usedWhileTicking(&ppu, 1232));
}

test "a pixel not fetched on its line is transparent, whatever the line before held" {
    var ppu = showingBackground2Unscaled(3);
    ppu.video_ram = @splat(0x11);
    ppu.writePalette(u16, 0, 0x001F);

    tickUntil(&ppu, 1, 0);
    ppu.writeRegister(.display_control, 0, background_2_enable);
    tickUntil(&ppu, 1, 34 + 4 * 100);
    ppu.writeRegister(.display_control, background_2_enable, background_2_enable);
    tickUntil(&ppu, 2, 0);

    try expectEqual(.{ Colour.fromHalfword(0x001F), Colour.fromHalfword(0x001F), Colour.fromHalfword(0x1111) }, .{ ppu.frame[1][97], ppu.frame[1][99], ppu.frame[1][100] });
}

test "background 2 turned off within a line shows palette entry 0 from the next pixel drawn" {
    var ppu = showingBackground2Unscaled(3);
    ppu.video_ram = @splat(0x11);
    ppu.writePalette(u16, 0, 0x001F);

    tickUntil(&ppu, 1, 46 + 4 * 100);
    ppu.writeRegister(.display_control, 0, background_2_enable);
    tickUntil(&ppu, 2, 0);

    try expectEqual(.{ Colour.fromHalfword(0x1111), Colour.fromHalfword(0x001F) }, .{ ppu.frame[1][99], ppu.frame[1][100] });
}

test "each line shows the row one step per line after the last, from the reference point on line 0" {
    var ppu = showingNumberedRows();
    ppu.writeRegister(.background_2_pd, 0x200, 0xFFFF);
    ppu.writeRegister(.background_2_y_low, 0x0A00, 0xFFFF);

    tickTimes(&ppu, 2 * 228 * 1232);

    for ([_]u16{ 0, 1, 50, 74 }) |line| try expectRowOnLine(&ppu, 10 + 2 * line, line);
}

// NanoBoyAdvance hw-test, "ppu/bgx".
test "a reference point written during a frame moves the lines after the one it is written on" {
    var ppu = showingNumberedRows();

    tickUntil(&ppu, 10, 500);
    ppu.writeRegister(.background_2_y_low, 0x3200, 0xFFFF);
    tickUntil(&ppu, 11, 1231);
    ppu.writeRegister(.background_2_y_high, 0x0000, 0xFFFF);
    tickUntil(&ppu, 160, 0);

    for ([_]struct { u16, usize }{ .{ 9, 9 }, .{ 10, 10 }, .{ 50, 11 }, .{ 50, 12 }, .{ 51, 13 }, .{ 100, 62 } }) |case| {
        const row, const line = case;
        try expectRowOnLine(&ppu, row, line);
    }
}

test "the line start does not step on a line that ends with background 2 off or in mode 0, 6 or 7" {
    for ([_]struct { u16, u16 }{ .{ 3, 5 }, .{ background_2_enable | 0, 5 }, .{ background_2_enable | 6, 5 }, .{ background_2_enable | 7, 5 }, .{ background_2_enable | 1, 10 }, .{ background_2_enable | 2, 10 }, .{ background_2_enable | 4, 10 }, .{ background_2_enable | 5, 10 } }) |case| {
        const control_for_five_lines, const row_on_line_10 = case;
        var ppu = showingNumberedRows();

        tickUntil(&ppu, 5, 0);
        ppu.writeRegister(.display_control, control_for_five_lines, 0xFFFF);
        tickUntil(&ppu, 10, 0);
        ppu.writeRegister(.display_control, background_2_enable | 3, 0xFFFF);
        tickUntil(&ppu, 11, 0);

        try expectRowOnLine(&ppu, row_on_line_10, 10);
    }
}
