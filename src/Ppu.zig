const std = @import("std");
const AffineFetch = @import("Ppu/AffineFetch.zig");
const ColourEffects = @import("Ppu/ColourEffects.zig");
const Mosaic = @import("Ppu/Mosaic.zig");
const Objects = @import("Ppu/Objects.zig");
const TextFetch = @import("Ppu/TextFetch.zig");
const Windows = @import("Ppu/Windows.zig");
const Layer = ColourEffects.Layer;
const Ppu = @This();

display_control: DisplayControl,
earlier_display_controls: [3]DisplayControl,
green_swap: bool,
display_status: DisplayStatus,
vertical_count_match_rose: bool,
line: u8,
cycle: u11,
backgrounds: [4]Background,
text_fetches: [4]TextFetch,
affine_fetches: [2]AffineFetch,
background_lines: [4][width]BackgroundPixel,
objects: Objects,
windows: Windows,
mosaic: Mosaic,
colour_effects: ColourEffects,
pending: ?Pending,
used: Used,
frame: Frame,
frames_finished: u64,
palette: [0x400]u8,
video_ram: [0x1_8000]u8,
object_attributes: [0x400]u8,

// GBATEK, "LCD I/O Display Control".
const DisplayControl = packed struct(u16) {
    mode: u3,
    unbuilt_bit_3: u1,
    bitmap_frame: u1,
    objects_free_in_horizontal_blank: bool,
    object_mapping: Objects.Mapping,
    forced_blank: bool,
    backgrounds_enabled: u4,
    objects_enabled: bool,
    windows_enabled: Windows.Enabled,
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
    green_swap = 0x02,
    display_status = 0x04,
    vertical_count = 0x06,
    background_0_control = 0x08,
    background_1_control = 0x0A,
    background_2_control = 0x0C,
    background_3_control = 0x0E,
    background_0_scroll_x = 0x10,
    background_0_scroll_y = 0x12,
    background_1_scroll_x = 0x14,
    background_1_scroll_y = 0x16,
    background_2_scroll_x = 0x18,
    background_2_scroll_y = 0x1A,
    background_3_scroll_x = 0x1C,
    background_3_scroll_y = 0x1E,
    background_2_pa = 0x20,
    background_2_pb = 0x22,
    background_2_pc = 0x24,
    background_2_pd = 0x26,
    background_2_x_low = 0x28,
    background_2_x_high = 0x2A,
    background_2_y_low = 0x2C,
    background_2_y_high = 0x2E,
    background_3_pa = 0x30,
    background_3_pb = 0x32,
    background_3_pc = 0x34,
    background_3_pd = 0x36,
    background_3_x_low = 0x38,
    background_3_x_high = 0x3A,
    background_3_y_low = 0x3C,
    background_3_y_high = 0x3E,
    window_0_horizontal = 0x40,
    window_1_horizontal = 0x42,
    window_0_vertical = 0x44,
    window_1_vertical = 0x46,
    layers_inside_windows = 0x48,
    layers_outside_windows = 0x4A,
    mosaic = 0x4C,
    colour_effects_control = 0x50,
    colour_mix_weights = 0x52,
    brightness_coefficient = 0x54,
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

    const power_on: Background = .{ .control = @fromBackingInt(0), .scroll_x = 0, .scroll_y = 0 };
};

// GBATEK, "LCD I/O BG Control".
pub const BackgroundControl = packed struct(u16) {
    priority: u2,
    tile_block: u2,
    unused: u2,
    mosaic: bool,
    colours: Colours,
    map_block: u5,
    wraps: bool,
    size: packed struct(u2) { wide: bool, tall: bool },

    pub const Colours = enum(u1) { sixteen_palettes_of_16, one_palette_of_256 };
};

pub const BackgroundPixel = union(enum) {
    transparent,
    palette_index: u8,
    colour: Colour,
};

const Source = union(enum) { palette_index: u9, colour: Colour };

const Visible = struct {
    layer: Layer,
    source: Source,
    is_semi_transparent: bool,

    const backdrop: Visible = .{ .layer = .backdrop, .source = .{ .palette_index = 0 }, .is_semi_transparent = false };
};

const Pending = struct {
    front: Layer,
    front_colour: Colour,
    front_is_semi_transparent: bool,
    behind: Layer,
    behind_source: Source,
};

const Used = struct {
    palette: bool = false,
    background_video_ram: bool = false,
    object_video_ram: bool = false,
    object_attributes: bool = false,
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
pub const Frame = [height][width]Colour;
const cycles_per_line = 1232;
const lines_per_frame = 228;
const object_palette_start = 0x100;

pub fn powerOn() Ppu {
    return .{
        .display_control = @fromBackingInt(0),
        .earlier_display_controls = @splat(@fromBackingInt(0)),
        .green_swap = false,
        .display_status = @fromBackingInt(0),
        .vertical_count_match_rose = false,
        .line = 0,
        .cycle = 0,
        .backgrounds = @splat(.power_on),
        .text_fetches = @splat(.powerOn()),
        .affine_fetches = @splat(.powerOn()),
        .background_lines = @splat(@splat(.transparent)),
        .objects = .powerOn(),
        .windows = .powerOn(),
        .mosaic = .powerOn(),
        .colour_effects = .powerOn(),
        .pending = null,
        .used = .{},
        .frame = @splat(@splat(.black)),
        .frames_finished = 0,
        .palette = @splat(0),
        .video_ram = @splat(0),
        .object_attributes = @splat(0),
    };
}

// NanoBoyAdvance hw-test, "ppu/status-irq-dma", for the line's events; destoer gba_tests, "lyc_midline", for a written compare value; NanoBoyAdvance hw-docs, "ppu/background" and "ppu/composite", for the pixels; GBATEK, "Undocumented - Green Swap", and NanoBoyAdvance hw-test, "ppu/greenswap", for the greens exchanged.
pub fn tick(ppu: *Ppu) Events {
    const ending_cycle = ppu.cycle;
    ppu.used = .{};
    ppu.fetchObjects(ending_cycle);
    if (ppu.line < height) {
        ppu.fetchText(ending_cycle);
        ppu.fetchAffine(ending_cycle);
    }
    const first_pixel_cycle = 46;
    if (ending_cycle >= first_pixel_cycle) {
        const x = (ending_cycle - first_pixel_cycle) / 4;
        const is_drawn = x < width and ppu.line < height;
        switch ((ending_cycle - first_pixel_cycle) % 4) {
            0 => {
                ppu.windows.columnBegins(x);
                ppu.mosaic.columnBegins(x);
                if (is_drawn) {
                    ppu.objects.columnBegins(ppu.line, x, ppu.mosaic.objects.first_column == x);
                    ppu.pending = ppu.pickLayers(x);
                }
            },
            2 => if (is_drawn) {
                const row = &ppu.frame[ppu.line];
                row[x] = ppu.finishPixel(x);
                if (x % 2 == 1 and ppu.green_swap) {
                    const left_green = row[x - 1].green;
                    row[x - 1].green = row[x].green;
                    row[x].green = left_green;
                }
            },
            else => {},
        }
    }

    const status = &ppu.display_status;
    var events: Events = .{};
    const matches = ppu.line == status.compare;
    events.interrupts.vertical_count_match = ppu.vertical_count_match_rose and status.vertical_count_match_interrupt;
    ppu.vertical_count_match_rose = matches and !status.vertical_count_match;
    status.vertical_count_match = matches;
    ppu.cycle = if (ppu.cycle == cycles_per_line - 1) 0 else ppu.cycle + 1;
    switch (ppu.cycle) {
        0 => {
            for (affine_backgrounds) |background| {
                if (ppu.line >= height or !ppu.backgroundEnabled(background) or ppu.affineSource(background) == null) continue;
                const steps = if (ppu.backgrounds[background].control.mosaic) ppu.mosaic.backgroundStepsDue() else 1;
                ppu.affine_fetches[background - 2].lineEnds(steps);
            }
            ppu.earlier_display_controls[0] = ppu.earlier_display_controls[1];
            ppu.earlier_display_controls[1] = ppu.earlier_display_controls[2];
            ppu.line = if (ppu.line == lines_per_frame - 1) 0 else ppu.line + 1;
            ppu.windows.lineBegins(ppu.line);
            ppu.mosaic.backgroundLineBegins(ppu.line);
            if (ppu.line == height) ppu.frames_finished += 1;
            if (ppu.line < height) {
                for (&ppu.affine_fetches) |*fetch| fetch.lineBegins(ppu.line == 0);
                for (&ppu.text_fetches) |*fetch| fetch.lineBegins();
                ppu.background_lines = @splat(@splat(.transparent));
            }
            status.horizontal_blank = false;
            status.vertical_blank = ppu.line >= 160 and ppu.line < 227;
            events.dma_signal = switch (ppu.line) {
                160 => .vertical_blank,
                162 => .capture_boundary,
                else => null,
            };
        },
        1 => events.interrupts.vertical_blank = ppu.line == 160 and status.vertical_blank_interrupt,
        3 => if (ppu.line >= 2 and ppu.line < 162) {
            events.dma_signal = .capture_line;
        },
        40 => ppu.earlier_display_controls[2] = ppu.display_control,
        1007 => {
            status.horizontal_blank = true;
            if (ppu.line < 160) events.dma_signal = .horizontal_blank;
        },
        1008 => events.interrupts.horizontal_blank = status.horizontal_blank_interrupt,
        else => {},
    }
    return events;
}

fn fetchObjects(ppu: *Ppu, cycle: u11) void {
    const first_cycle = 40;
    const last_cycle_when_horizontal_blank_is_free = 998;
    const following_line = if (ppu.line == lines_per_frame - 1) 0 else ppu.line + 1;
    const evaluated_line = if (cycle >= first_cycle) following_line else ppu.line;
    if (evaluated_line >= height) return;
    if (cycle == first_cycle) {
        ppu.objects.lineBegins(evaluated_line);
        ppu.mosaic.objectLineBegins(evaluated_line);
    }

    const control = ppu.display_control;
    const in_budget = !control.objects_free_in_horizontal_blank or (cycle >= first_cycle and cycle <= last_cycle_when_horizontal_blank_is_free);
    if (!control.objects_enabled or cycle % 2 != 0 or !in_budget) return;
    const fetched = ppu.objects.fetchSlot(evaluated_line, ppu.mosaic.objects.first_line, control.object_mapping, ppu.objectTilesStart(), &ppu.object_attributes, &ppu.video_ram);
    ppu.used.object_attributes = fetched.read_object_attributes;
    ppu.used.object_video_ram = fetched.read_video_ram;
}

fn slotStartingAt(first: u11, cycle: u11) ?usize {
    if (cycle < first or cycle >= 1006 or (cycle - first) % 4 != 0) return null;
    return (cycle - first) / 4;
}

// NanoBoyAdvance hw-docs, "ppu/background"; NanoBoyAdvance, "src/nba/src/hw/ppu/background.inl", for the last map entries of a line.
fn fetchText(ppu: *Ppu, cycle: u11) void {
    if (cycle < 3) return;
    const background = (cycle - 3) % 4;
    const slot = (cycle - 3) / 4;
    const control = ppu.display_control;
    const is_text = control.mode == 0 or (control.mode == 1 and background < 2);
    if (!is_text or !ppu.backgroundEnabled(background) or ppu.isBlanked()) return;

    const map_fetch: TextFetch.MapFetch = if (cycle < 1003) .kept else if (cycle < 1006) .dropped else .none;
    const fetched_line = if (ppu.backgrounds[background].control.mosaic) ppu.mosaic.backgrounds.first_line else ppu.line;
    const fetched = ppu.text_fetches[background].fetchSlot(@intCast(slot), map_fetch, ppu.backgrounds[background], fetched_line, &ppu.video_ram);
    if (fetched.read_video_ram) ppu.used.background_video_ram = true;
    if (slot < TextFetch.first_displayed_slot) return;
    const x = slot - TextFetch.first_displayed_slot;
    if (x < width) ppu.background_lines[background][x] = fetched.pixel;
}

// NanoBoyAdvance hw-test, "ppu/dispcnt-latch"; mGBA suite, "Layer toggle" and "Layer toggle 2".
fn backgroundEnabled(ppu: *const Ppu, background: usize) bool {
    const enabled = ppu.display_control.backgrounds_enabled & ppu.earlier_display_controls[0].backgrounds_enabled;
    return enabled >> @intCast(background) & 1 != 0;
}

fn isBlanked(ppu: *const Ppu) bool {
    return ppu.display_control.forced_blank or ppu.earlier_display_controls[0].forced_blank;
}

const affine_backgrounds = [2]usize{ 2, 3 };

const AffineSource = union(enum) { tiles, bitmap: AffineFetch.Bitmap };

fn affineSource(ppu: *const Ppu, background: usize) ?AffineSource {
    return switch (ppu.display_control.mode) {
        1 => if (background == 2) .tiles else null,
        2 => .tiles,
        3 => if (background == 2) .{ .bitmap = .colours_240_by_160 } else null,
        4 => if (background == 2) .{ .bitmap = .palette_indices_240_by_160 } else null,
        5 => if (background == 2) .{ .bitmap = .colours_160_by_128 } else null,
        else => null,
    };
}

// NanoBoyAdvance hw-docs, "ppu/background": background 3's map entry in cycle 31 + 4x and its pixel in the next, background 2's two cycles later.
fn fetchAffine(ppu: *Ppu, cycle: u11) void {
    for (affine_backgrounds, [2]u11{ 33, 31 }) |background, first_map_cycle| {
        if (!ppu.backgroundEnabled(background)) continue;
        const source = ppu.affineSource(background) orelse continue;
        const fetch = &ppu.affine_fetches[background - 2];
        const control = ppu.backgrounds[background].control;

        if (slotStartingAt(first_map_cycle, cycle) != null and source == .tiles and !ppu.isBlanked()) {
            if (fetch.fetchMapEntry(control, &ppu.video_ram)) ppu.used.background_video_ram = true;
        }
        if (slotStartingAt(first_map_cycle + 1, cycle)) |x| {
            const pixel = switch (source) {
                .tiles => fetch.fetchTilePixel(control, &ppu.video_ram),
                .bitmap => |bitmap| fetch.fetchBitmap(bitmap, ppu.display_control.bitmap_frame, &ppu.video_ram),
            };
            if (ppu.isBlanked()) continue;
            ppu.used.background_video_ram = true;
            if (x < width) ppu.background_lines[background][x] = pixel;
        }
    }
}

// NanoBoyAdvance hw-docs, "ppu/composite": the front colour is read as cycle 46 + 4x ends, and the colour behind as cycle 48 + 4x ends and only to mix.
fn pickLayers(ppu: *Ppu, x: usize) ?Pending {
    if (ppu.isBlanked()) return null;
    const front, const behind = ppu.topTwoLayers(x);
    return .{
        .front = front.layer,
        .front_colour = ppu.colourFrom(front.source),
        .front_is_semi_transparent = front.is_semi_transparent,
        .behind = behind.layer,
        .behind_source = behind.source,
    };
}

fn finishPixel(ppu: *Ppu, x: usize) Colour {
    const pending = ppu.pending orelse return .white;
    const window_allows_effects = ppu.windowLayers(x).colour_effects;
    return switch (ppu.colour_effects.effectOn(pending.front, pending.front_is_semi_transparent, pending.behind, window_allows_effects)) {
        .none => pending.front_colour,
        .mix => |weights| ColourEffects.mixed(pending.front_colour, ppu.colourFrom(pending.behind_source), weights),
        .brighten => |coefficient| ColourEffects.brightened(pending.front_colour, coefficient),
        .darken => |coefficient| ColourEffects.darkened(pending.front_colour, coefficient),
    };
}

fn windowLayers(ppu: *const Ppu, x: usize) Windows.Layers {
    var windows_enabled = ppu.display_control.windows_enabled;
    windows_enabled.object_window = windows_enabled.object_window and ppu.objectsEnabled();
    return ppu.windows.layersHere(windows_enabled, ppu.objects.drawn(ppu.line, x).is_in_object_window);
}

// GBATEK, "LCD I/O BG Control": "in case of same priority, BG0 is in front"; "LCD OBJ - OAM Attributes", for an object in front of a background of its priority.
fn topTwoLayers(ppu: *const Ppu, x: usize) [2]Visible {
    var top: [2]Visible = @splat(.backdrop);
    var found: usize = 0;
    const object = ppu.objects.held;
    const layers = ppu.windowLayers(x);
    for (0..4) |priority| {
        if (ppu.objectsEnabled() and layers.objects and object.priority == priority) {
            if (object.palette_index) |index| {
                const source: Source = .{ .palette_index = object_palette_start + @as(u9, index) };
                top[found] = .{ .layer = .objects, .source = source, .is_semi_transparent = object.is_semi_transparent };
                found += 1;
                if (found == top.len) return top;
            }
        }
        for (0..4) |background| {
            const is_shown = ppu.backgroundEnabled(background) and layers.backgrounds >> @intCast(background) & 1 != 0;
            if (!is_shown or ppu.backgrounds[background].control.priority != priority) continue;
            const column = if (ppu.backgrounds[background].control.mosaic) ppu.mosaic.backgrounds.first_column else x;
            const source: Source = switch (ppu.background_lines[background][column]) {
                .transparent => continue,
                .palette_index => |index| .{ .palette_index = index },
                .colour => |colour| .{ .colour = colour },
            };
            top[found] = .{ .layer = @fromBackingInt(@intCast(background)), .source = source, .is_semi_transparent = false };
            found += 1;
            if (found == top.len) return top;
        }
    }
    return top;
}

fn colourFrom(ppu: *Ppu, source: Source) Colour {
    return switch (source) {
        .palette_index => |index| ppu.paletteEntry(index),
        .colour => |colour| colour,
    };
}

fn objectsEnabled(ppu: *const Ppu) bool {
    return ppu.display_control.objects_enabled and ppu.earlier_display_controls[0].objects_enabled;
}

fn paletteEntry(ppu: *Ppu, index: u9) Colour {
    ppu.used.palette = true;
    return .fromHalfword(ppu.readPalette(u16, 2 * @as(u32, index)));
}

pub fn usedPalette(ppu: *const Ppu) bool {
    return ppu.used.palette;
}

pub fn usedVideoRam(ppu: *const Ppu, address: u32) bool {
    const index = ppu.videoRamIndex(address) orelse return false;
    return if (index < ppu.objectTilesStart()) ppu.used.background_video_ram else ppu.used.object_video_ram;
}

pub fn usedObjectAttributes(ppu: *const Ppu) bool {
    return ppu.used.object_attributes;
}

pub fn readRegister(ppu: *const Ppu, register: Register) ?u16 {
    return switch (register) {
        .display_control => @backingInt(ppu.display_control),
        .green_swap => @intFromBool(ppu.green_swap),
        .display_status => @backingInt(ppu.display_status),
        .vertical_count => ppu.line,
        .background_0_control => @backingInt(ppu.backgrounds[0].control),
        .background_1_control => @backingInt(ppu.backgrounds[1].control),
        .background_2_control => @backingInt(ppu.backgrounds[2].control),
        .background_3_control => @backingInt(ppu.backgrounds[3].control),
        .layers_inside_windows => @backingInt(ppu.windows.layers_inside),
        .layers_outside_windows => @backingInt(ppu.windows.layers_outside),
        .colour_effects_control => @backingInt(ppu.colour_effects.control),
        .colour_mix_weights => @backingInt(ppu.colour_effects.mix_weights),
        else => null,
    };
}

pub fn writeRegister(ppu: *Ppu, register: Register, value: u16, mask: u16) void {
    const background_2 = &ppu.affine_fetches[0];
    const background_3 = &ppu.affine_fetches[1];
    switch (register) {
        .display_control => ppu.display_control = @fromBackingInt(merged(@backingInt(ppu.display_control), value, mask)),
        .green_swap => ppu.green_swap = merged(@intFromBool(ppu.green_swap), value, mask) & 1 != 0,
        .display_status => ppu.display_status = @fromBackingInt(merged(@backingInt(ppu.display_status), value, mask & 0xFF38)),
        .background_0_control => ppu.writeBackgroundControl(0, value, mask),
        .background_1_control => ppu.writeBackgroundControl(1, value, mask),
        .background_2_control => ppu.writeBackgroundControl(2, value, mask),
        .background_3_control => ppu.writeBackgroundControl(3, value, mask),
        .background_0_scroll_x => writeScroll(&ppu.backgrounds[0].scroll_x, value, mask),
        .background_0_scroll_y => writeScroll(&ppu.backgrounds[0].scroll_y, value, mask),
        .background_1_scroll_x => writeScroll(&ppu.backgrounds[1].scroll_x, value, mask),
        .background_1_scroll_y => writeScroll(&ppu.backgrounds[1].scroll_y, value, mask),
        .background_2_scroll_x => writeScroll(&ppu.backgrounds[2].scroll_x, value, mask),
        .background_2_scroll_y => writeScroll(&ppu.backgrounds[2].scroll_y, value, mask),
        .background_3_scroll_x => writeScroll(&ppu.backgrounds[3].scroll_x, value, mask),
        .background_3_scroll_y => writeScroll(&ppu.backgrounds[3].scroll_y, value, mask),
        .background_2_pa => background_2.x.writeStepPerPixel(value, mask),
        .background_2_pb => background_2.x.writeStepPerLine(value, mask),
        .background_2_pc => background_2.y.writeStepPerPixel(value, mask),
        .background_2_pd => background_2.y.writeStepPerLine(value, mask),
        .background_2_x_low => background_2.x.writeReference(.low, value, mask),
        .background_2_x_high => background_2.x.writeReference(.high, value, mask),
        .background_2_y_low => background_2.y.writeReference(.low, value, mask),
        .background_2_y_high => background_2.y.writeReference(.high, value, mask),
        .background_3_pa => background_3.x.writeStepPerPixel(value, mask),
        .background_3_pb => background_3.x.writeStepPerLine(value, mask),
        .background_3_pc => background_3.y.writeStepPerPixel(value, mask),
        .background_3_pd => background_3.y.writeStepPerLine(value, mask),
        .background_3_x_low => background_3.x.writeReference(.low, value, mask),
        .background_3_x_high => background_3.x.writeReference(.high, value, mask),
        .background_3_y_low => background_3.y.writeReference(.low, value, mask),
        .background_3_y_high => background_3.y.writeReference(.high, value, mask),
        .window_0_horizontal => ppu.windows.horizontal[0].write(value, mask),
        .window_1_horizontal => ppu.windows.horizontal[1].write(value, mask),
        .window_0_vertical => ppu.windows.vertical[0].write(value, mask),
        .window_1_vertical => ppu.windows.vertical[1].write(value, mask),
        .layers_inside_windows => ppu.windows.writeLayersInside(value, mask),
        .layers_outside_windows => ppu.windows.writeLayersOutside(value, mask),
        .mosaic => ppu.mosaic.write(value, mask),
        .colour_effects_control => ppu.colour_effects.writeControl(value, mask),
        .colour_mix_weights => ppu.colour_effects.writeMixWeights(value, mask),
        .brightness_coefficient => ppu.colour_effects.writeBrightnessCoefficient(value, mask),
        else => {},
    }
}

// GBATEK, "LCD I/O BG Control": bit 13 is "not used" on backgrounds 0 and 1.
fn writeBackgroundControl(ppu: *Ppu, background: usize, value: u16, mask: u16) void {
    const writable: u16 = if (background < 2) 0xDFFF else 0xFFFF;
    const control = &ppu.backgrounds[background].control;
    control.* = @fromBackingInt(merged(@backingInt(control.*), value, mask & writable));
}

fn writeScroll(scroll: *u9, value: u16, mask: u16) void {
    scroll.* = @truncate(merged(scroll.*, value, mask));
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

test "a frame is finished each time line 160 begins" {
    var ppu = atStartOfLine(159);

    tickTimes(&ppu, 1231);
    try expectEqual(0, ppu.frames_finished);
    tickTimes(&ppu, 1);
    try expectEqual(1, ppu.frames_finished);
    tickTimes(&ppu, 228 * 1232 - 1);
    try expectEqual(1, ppu.frames_finished);
    tickTimes(&ppu, 1);
    try expectEqual(2, ppu.frames_finished);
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

// destoer gba_tests, "lyc_midline".
test "a compare value written mid-line moves the match flag in the next cycle" {
    var ppu: Ppu = .powerOn();
    ppu.writeRegister(.display_status, 0xFF00, 0xFF00);
    tickTimes(&ppu, 3 * 1232 + 500);

    ppu.writeRegister(.display_status, 0x0300, 0xFF00);
    try expectEqual(0, ppu.readRegister(.display_status).? & vertical_count_match_flag);
    tickTimes(&ppu, 1);
    try expectEqual(vertical_count_match_flag, ppu.readRegister(.display_status).? & vertical_count_match_flag);

    ppu.writeRegister(.display_status, 0x0400, 0xFF00);
    try expectEqual(vertical_count_match_flag, ppu.readRegister(.display_status).? & vertical_count_match_flag);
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

// destoer gba_tests, "lyc_midline".
test "the vertical count match interrupt is raised each time a written compare value makes the flag rise" {
    var ppu: Ppu = .powerOn();
    ppu.writeRegister(.display_status, 0xFF00 | vertical_count_match_interrupt_enable, 0xFFFF);
    tickTimes(&ppu, 3 * 1232 + 500);

    for (0..2) |_| {
        ppu.writeRegister(.display_status, 0x0300, 0xFF00);
        try expectEqual(Interrupts{}, ppu.tick().interrupts);
        try expectEqual(Interrupts{ .vertical_count_match = true }, ppu.tick().interrupts);
        try expectEqual(Interrupts{}, ppu.tick().interrupts);
        ppu.writeRegister(.display_status, 0xFF00, 0xFF00);
        try expectEqual(Interrupts{}, raisedWhileTicking(&ppu, 3));
    }
}

test "setting the match interrupt enable while the flag is set raises nothing" {
    var ppu: Ppu = .powerOn();
    ppu.writeRegister(.display_status, 0x0300, 0xFF00);
    tickTimes(&ppu, 3 * 1232 + 500);

    ppu.writeRegister(.display_status, vertical_count_match_interrupt_enable, 0x00FF);
    try expectEqual(Interrupts{}, raisedWhileTicking(&ppu, 732));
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

test "green swap reads back bit 0 of what is written and no other, changing only the lanes in the mask" {
    var ppu: Ppu = .powerOn();

    ppu.writeRegister(.green_swap, 0xFFFF, 0xFFFF);
    try expectEqual(0x0001, ppu.readRegister(.green_swap).?);
    ppu.writeRegister(.green_swap, 0x0000, 0xFF00);
    try expectEqual(0x0001, ppu.readRegister(.green_swap).?);
    ppu.writeRegister(.green_swap, 0xFF00, 0x00FF);
    try expectEqual(0x0000, ppu.readRegister(.green_swap).?);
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

const background_enables = [4]u16{ 0x0100, 0x0200, 0x0400, 0x0800 };
const background_2_enable = 0x0400;
const background_3_enable = 0x0800;
const all_backgrounds = 0x0F00;
const forced_blank = 0x0080;
const second_bitmap_frame = 0x0010;

fn settledOn(control: u16) Ppu {
    var ppu: Ppu = .powerOn();
    ppu.writeRegister(.display_control, control, 0xFFFF);
    ppu.earlier_display_controls = @splat(ppu.display_control);
    return ppu;
}

fn showingBackground2Unscaled(control: u16) Ppu {
    var ppu = settledOn(background_2_enable | control);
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

    try expectEqual(@as(Frame, @splat(@splat(.black))), ppu.frame);
    try expectEqual(.{ false, false }, .{ ppu.usedPalette(), ppu.usedVideoRam(0) });
}

test "only the display control, green swap, the display status, the vertical count, the four background controls, the two window layer registers, the colour effects' control and the mix weights read back" {
    var ppu: Ppu = .powerOn();

    for (0..0x400) |offset| {
        const register: Register = @fromBackingInt(@as(u10, @intCast(offset)));
        ppu.writeRegister(register, 0xFFFF, 0xFFFF);
        const reads_back = switch (register) {
            .display_control, .green_swap, .display_status, .vertical_count => true,
            .background_0_control, .background_1_control, .background_2_control, .background_3_control => true,
            .layers_inside_windows, .layers_outside_windows => true,
            .colour_effects_control, .colour_mix_weights => true,
            else => false,
        };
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
    var expected: Frame = @splat(@splat(.black));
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
    var expected: Frame = @splat(@splat(.fromHalfword(0x001F)));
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
    var expected: Frame = @splat(@splat(.fromHalfword(0x001F)));
    for (0..128) |line| expected[line][0..160].* = @splat(.black);
    for ([_]struct { usize, usize, u16 }{ .{ 0, 0, 0x0001 }, .{ 0, 159, 0x0002 }, .{ 127, 0, 0x0003 }, .{ 127, 159, 0x0004 } }) |pixel| {
        const line, const x, const halfword = pixel;
        ppu.writeVideoRam(u16, @intCast(0xA000 + 2 * (160 * line + x)), halfword);
        expected[line][x] = .fromHalfword(halfword);
    }

    tickTimes(&ppu, 228 * 1232);

    try expectEqual(expected, ppu.frame);
}

test "with every background off, or on in a mode that does not draw it, the frame is palette entry 0 and video RAM is not used" {
    for ([_]u16{ 0, 3, background_3_enable | 1, background_enables[0] | background_enables[1] | 2, all_backgrounds & ~@as(u16, background_2_enable) | 3, all_backgrounds | 6, all_backgrounds | 7 }) |control| {
        var ppu = settledOn(control);
        ppu.writePalette(u16, 0, 0x001F);
        ppu.video_ram = @splat(0x22);

        const used = usedWhileTicking(&ppu, 228 * 1232);

        try expectEqual(@as(Frame, @splat(@splat(.fromHalfword(0x001F)))), ppu.frame);
        try expectEqual(MemoriesUsed{ .palette = 160 * 240, .video_ram = 0 }, used);
    }
}

test "forced blank draws white and uses neither memory" {
    for ([_]u16{ background_2_enable | 4, all_backgrounds | 0, all_backgrounds | 2 }) |control| {
        var ppu = settledOn(control | forced_blank);
        ppu.writePalette(u16, 0, 0x001F);

        const used = usedWhileTicking(&ppu, 228 * 1232);

        try expectEqual(@as(Frame, @splat(@splat(.white))), ppu.frame);
        try expectEqual(MemoriesUsed{}, used);
    }
}

const red = 0x001F;
const green = 0x03E0;
const blue = 0x7C00;

test "green swap gives each even column the green of the odd column after it, and that column the even one's" {
    var ppu = showingBackground2Unscaled(3);
    for ([4]u16{ red, green, green, blue }, 0..) |halfword, x| ppu.writeVideoRam(u16, @intCast(2 * x), halfword);
    ppu.writeRegister(.green_swap, 1, 0xFFFF);

    tickUntil(&ppu, 1, 0);

    const expected = [4]Colour{ .fromHalfword(red | green), .black, .black, .fromHalfword(blue | green) };
    try expectEqual(expected, ppu.frame[0][0..4].*);
}

test "green swap is read as cycle 48 + 4x ends for an odd x, whatever it was as the column before was drawn" {
    for ([_]struct { u11, u16, [2]u16 }{
        .{ 48 + 4 * 11, 1, .{ red | green, 0 } },
        .{ 48 + 4 * 11, 0, .{ red, green } },
        .{ 48 + 4 * 11 + 1, 1, .{ red, green } },
        .{ 48 + 4 * 11 + 1, 0, .{ red | green, 0 } },
    }) |case| {
        const cycle, const written, const expected = case;
        var ppu = showingBackground2Unscaled(3);
        ppu.writeVideoRam(u16, 2 * 10, red);
        ppu.writeVideoRam(u16, 2 * 11, green);
        ppu.writeRegister(.green_swap, written ^ 1, 0xFFFF);

        tickUntil(&ppu, 0, cycle);
        ppu.writeRegister(.green_swap, written, 0xFFFF);
        tickUntil(&ppu, 1, 0);

        try expectEqual([2]Colour{ .fromHalfword(expected[0]), .fromHalfword(expected[1]) }, ppu.frame[0][10..12].*);
    }
}

test "forced blank on and off again within a line blanks the pixels drawn between and leaves the rest in their columns" {
    var ppu = showingBackground2Unscaled(3);
    ppu.writeVideoRam(u16, 2 * 200, 0x1234);

    tickUntil(&ppu, 0, 46 + 4 * 50);
    ppu.writeRegister(.display_control, forced_blank, forced_blank);
    tickUntil(&ppu, 0, 46 + 4 * 100);
    ppu.writeRegister(.display_control, 0, forced_blank);
    tickUntil(&ppu, 1, 0);

    const drawn = ppu.frame[0];
    try expectEqual(.{ Colour.black, Colour.white, Colour.white, Colour.black }, .{ drawn[49], drawn[50], drawn[99], drawn[100] });
    try expectEqual(.{ Colour.black, Colour.fromHalfword(0x1234), Colour.black }, .{ drawn[199], drawn[200], drawn[201] });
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
test "pixel x of a line uses the palette as cycle 46 + 4x ends, unless it is a colour, and is drawn as cycle 48 + 4x ends" {
    var ppu = showingBackground2Unscaled(4);
    ppu.writeVideoRam(u16, 240 * 5 + 10, 0x0101);
    ppu.writePalette(u16, 2, 0x1111);
    tickTimes(&ppu, 5 * 1232);

    for (0..1232) |cycle| {
        _ = ppu.tick();
        if (cycle == 46 + 4 * 10) {
            try expectEqual(Colour.black, ppu.frame[5][10]);
            ppu.writePalette(u16, 2, 0x2222);
        }
        if (cycle == 48 + 4 * 10) try expectEqual(Colour.fromHalfword(0x1111), ppu.frame[5][10]);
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

test "the line start does not step on a line background 2 is not shown on, the two after it is turned on among them" {
    var ppu = showingNumberedRows();

    tickUntil(&ppu, 5, 0);
    ppu.writeRegister(.display_control, 0, background_2_enable);
    tickUntil(&ppu, 10, 0);
    ppu.writeRegister(.display_control, background_2_enable, background_2_enable);
    tickUntil(&ppu, 14, 0);

    try expectRowOnLine(&ppu, 5, 12);
    try expectRowOnLine(&ppu, 6, 13);
}

test "the line start does not step on a line that ends in mode 0, 6 or 7" {
    for ([_]struct { u16, u16 }{ .{ background_2_enable | 0, 5 }, .{ background_2_enable | 6, 5 }, .{ background_2_enable | 7, 5 }, .{ background_2_enable | 1, 10 }, .{ background_2_enable | 2, 10 }, .{ background_2_enable | 4, 10 }, .{ background_2_enable | 5, 10 } }) |case| {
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

const AffineRegisters = struct { pa: Register, pb: Register, pc: Register, pd: Register, x_low: Register, x_high: Register, y_low: Register, y_high: Register };

const affine_registers = [2]AffineRegisters{
    .{ .pa = .background_2_pa, .pb = .background_2_pb, .pc = .background_2_pc, .pd = .background_2_pd, .x_low = .background_2_x_low, .x_high = .background_2_x_high, .y_low = .background_2_y_low, .y_high = .background_2_y_high },
    .{ .pa = .background_3_pa, .pb = .background_3_pb, .pc = .background_3_pc, .pd = .background_3_pd, .x_low = .background_3_x_low, .x_high = .background_3_x_high, .y_low = .background_3_y_low, .y_high = .background_3_y_high },
};

fn showingAffineTilesUnscaled(mode: u16, background: usize) Ppu {
    var ppu = settledOn(background_enables[background] | mode);
    ppu.writeRegister(control_registers[background], map_block_1, 0xFFFF);
    ppu.writeRegister(affine_registers[background - 2].pa, 0x100, 0xFFFF);
    ppu.writeRegister(affine_registers[background - 2].pd, 0x100, 0xFFFF);
    return ppu;
}

// GBATEK, "LCD I/O BG Rotation/Scaling".
test "backgrounds 2 and 3 each have four steps and a reference point of two halves a coordinate" {
    var ppu: Ppu = .powerOn();
    for (affine_registers, [2]u16{ 0x0200, 0x0300 }) |registers, base| {
        ppu.writeRegister(registers.pa, base + 1, 0xFFFF);
        ppu.writeRegister(registers.pb, base + 2, 0xFFFF);
        ppu.writeRegister(registers.pc, base + 3, 0xFFFF);
        ppu.writeRegister(registers.pd, base + 4, 0xFFFF);
        ppu.writeRegister(registers.x_low, base + 5, 0xFFFF);
        ppu.writeRegister(registers.x_high, base + 6, 0xFFFF);
        ppu.writeRegister(registers.y_low, base + 7, 0xFFFF);
        ppu.writeRegister(registers.y_high, base + 8, 0xFFFF);
    }

    for (ppu.affine_fetches, [2]i16{ 0x0200, 0x0300 }) |fetch, base| {
        try expectEqual(.{ base + 1, base + 2, base + 3, base + 4 }, .{ fetch.x.step_per_pixel, fetch.x.step_per_line, fetch.y.step_per_pixel, fetch.y.step_per_line });
        const x: i28 = @as(i28, base + 6) << 16 | (base + 5);
        const y: i28 = @as(i28, base + 8) << 16 | (base + 7);
        try expectEqual(.{ x, y }, .{ fetch.x.reference, fetch.y.reference });
    }
}

// GBATEK, "LCD I/O Display Control", "LCD VRAM BG Screen Data Format (BG Map)".
test "mode 1 draws background 2's tiles and mode 2 backgrounds 2 and 3's where the map and the reference point put them" {
    for ([_]struct { u16, usize }{ .{ 1, 2 }, .{ 2, 2 }, .{ 2, 3 } }) |case| {
        const mode, const background = case;
        var ppu = showingAffineTilesUnscaled(mode, background);
        ppu.writePalette(u16, 0, 0x001F);
        ppu.writePalette(u16, 2 * 1, 0x7FFF);
        ppu.video_ram[map_block_1_start + 16 * 3 + 5] = 1;
        ppu.video_ram[64 + 8 * 2 + 6] = 1;
        var expected: Frame = @splat(@splat(.fromHalfword(0x001F)));
        expected[3 * 8 + 2][5 * 8 + 6] = .white;

        tickUntil(&ppu, 160, 0);
        try expectEqual(expected, ppu.frame);

        ppu.writeRegister(affine_registers[background - 2].x_low, 3 * 0x100, 0xFFFF);
        ppu.writeRegister(affine_registers[background - 2].y_low, 5 * 0x100, 0xFFFF);
        expected[3 * 8 + 2][5 * 8 + 6] = .fromHalfword(0x001F);
        expected[3 * 8 + 2 - 5][5 * 8 + 6 - 3] = .white;

        tickTimes(&ppu, 228 * 1232);
        try expectEqual(expected, ppu.frame);
    }
}

// NanoBoyAdvance hw-docs, "ppu/background".
test "an affine tile background reads a map entry and its tile in the cycle after, background 3 from cycle 31 and background 2 from 33, every four cycles to 1005" {
    for ([_]struct { u16, u11, usize }{
        .{ background_2_enable | 1, 33, 487 },
        .{ background_2_enable | 2, 33, 487 },
        .{ background_3_enable | 2, 31, 488 },
    }) |case| {
        const control, const first_cycle, const uses_in_a_line = case;
        var ppu = settledOn(control);
        tickTimes(&ppu, 5 * 1232);

        for (0..1232) |cycle| {
            _ = ppu.tick();
            const fetches = cycle >= first_cycle and cycle <= 1005 and (cycle - first_cycle) % 4 < 2;
            try expectEqual(fetches, ppu.usedVideoRam(0));
        }

        tickUntil(&ppu, 160, 0);
        try expectEqual(MemoriesUsed{}, usedWhileTicking(&ppu, 68 * 1232));
        try expectEqual(MemoriesUsed{ .palette = 240, .video_ram = uses_in_a_line }, usedWhileTicking(&ppu, 1232));
    }

    var both = settledOn(background_2_enable | background_3_enable | 2);
    try expectEqual(MemoriesUsed{ .palette = 240, .video_ram = 975 }, usedWhileTicking(&both, 1232));
}

// NanoBoyAdvance hw-docs, "ppu/background".
test "background 2's tiles are read for pixel x as cycle 34 + 4x ends, from the map entry read as the cycle before ends" {
    var ppu = showingAffineTilesUnscaled(2, 2);
    ppu.writePalette(u16, 2 * 1, 0x1111);
    ppu.writePalette(u16, 2 * 2, 0x2222);
    ppu.writePalette(u16, 2 * 3, 0x3333);
    const map_entry = map_block_1_start + 1;
    const pixel_in_tile = 8 * 5 + 2;
    ppu.video_ram[2 * 64 + pixel_in_tile] = 2;

    tickUntil(&ppu, 5, 33 + 4 * 10);
    ppu.video_ram[map_entry] = 1;
    tickTimes(&ppu, 1);
    ppu.video_ram[map_entry] = 2;
    ppu.video_ram[1 * 64 + pixel_in_tile] = 1;
    tickTimes(&ppu, 1);
    ppu.video_ram[1 * 64 + pixel_in_tile] = 3;
    tickUntil(&ppu, 6, 0);

    try expectEqual(Colour.fromHalfword(0x1111), ppu.frame[5][10]);
}

test "an affine map entry at or past 64 KB is not a use of video RAM, and its tile is" {
    var ppu = settledOn(background_2_enable | 2);
    ppu.writeRegister(.background_2_control, 0xDF00, 0xFFFF);
    ppu.writeRegister(.background_2_y_low, 128 * 0x100, 0xFFFF);
    tickTimes(&ppu, 5 * 1232);

    try expectEqual(MemoriesUsed{ .palette = 240, .video_ram = 243 }, usedWhileTicking(&ppu, 1232));
}

// NanoBoyAdvance, "src/nba/src/hw/ppu/background.cc".
test "background 3's line start steps only on a line it is shown on in mode 2" {
    for ([_]struct { u16, i28 }{
        .{ background_3_enable | 2, 10 * 0x100 },
        .{ background_3_enable | 1, 0 },
        .{ background_3_enable | 3, 0 },
        .{ background_2_enable | 2, 0 },
    }) |case| {
        const control, const line_start = case;
        var ppu = settledOn(control);
        ppu.writeRegister(.background_3_pd, 0x100, 0xFFFF);

        tickUntil(&ppu, 10, 0);

        try expectEqual(line_start, ppu.affine_fetches[1].y.line_start);
    }
}

const control_registers = [4]Register{ .background_0_control, .background_1_control, .background_2_control, .background_3_control };
const scroll_x_registers = [4]Register{ .background_0_scroll_x, .background_1_scroll_x, .background_2_scroll_x, .background_3_scroll_x };
const scroll_y_registers = [4]Register{ .background_0_scroll_y, .background_1_scroll_y, .background_2_scroll_y, .background_3_scroll_y };

const map_block_1 = 0x0100;
const map_block_1_start = 0x800;
const tile_size = 0x20;

fn showingText(background: usize) Ppu {
    var ppu = settledOn(background_enables[background]);
    ppu.writeRegister(control_registers[background], map_block_1, 0xFFFF);
    return ppu;
}

fn showingFourPlainBackgrounds() Ppu {
    var ppu = settledOn(all_backgrounds);
    ppu.writePalette(u16, 0, 0x7FFF);
    for (0..4) |background| {
        const number: u16 = @intCast(background + 1);
        ppu.writeRegister(control_registers[background], number << 8, 0xFFFF);
        ppu.writePalette(u16, 2 * number, number);
        for (0..8) |row| ppu.writeVideoRam(u32, @intCast(tile_size * number + 4 * row), 0x1111_1111 * @as(u32, number));
        for (0..0x400) |entry| ppu.writeVideoRam(u16, @intCast(0x800 * number + 2 * entry), number);
    }
    return ppu;
}

fn colourOfPlainBackground(background: u16) Colour {
    return .fromHalfword(background + 1);
}

test "power-on leaves every background's control and scroll zero" {
    const ppu: Ppu = .powerOn();

    for (ppu.backgrounds) |background| {
        try expectEqual(.{ 0, 0, 0 }, .{ @backingInt(background.control), background.scroll_x, background.scroll_y });
    }
}

// GBATEK, "LCD I/O BG Control".
test "a background control reads back what is written, less bit 13 on backgrounds 0 and 1, changing only the lanes in the mask" {
    var ppu: Ppu = .powerOn();

    for (control_registers, [_]u16{ 0xDFFF, 0xDFFF, 0xFFFF, 0xFFFF }) |register, every_bit| {
        ppu.writeRegister(register, 0xFFFF, 0xFFFF);
        try expectEqual(every_bit, ppu.readRegister(register).?);
        ppu.writeRegister(register, 0x1234, 0xFF00);
        try expectEqual(0x12FF, ppu.readRegister(register).?);
        ppu.writeRegister(register, 0x0000, 0x00FF);
        try expectEqual(0x1200, ppu.readRegister(register).?);
    }
}

// GBATEK, "LCD I/O BG Control".
test "a background control holds the tile block in bits 2 and 3, mosaic in bit 6, the colours in bit 7 and the map's size in bits 14 and 15" {
    var ppu: Ppu = .powerOn();
    const control = &ppu.backgrounds[0].control;

    ppu.writeRegister(.background_0_control, 0x0008, 0xFFFF);
    try expectEqual(2, control.tile_block);
    ppu.writeRegister(.background_0_control, 0x0040, 0xFFFF);
    try expectEqual(.{ true, .sixteen_palettes_of_16 }, .{ control.mosaic, control.colours });
    ppu.writeRegister(.background_0_control, 0x0080, 0xFFFF);
    try expectEqual(.{ false, .one_palette_of_256 }, .{ control.mosaic, control.colours });
    ppu.writeRegister(.background_0_control, 0x4000, 0xFFFF);
    try expectEqual(.{ true, false }, .{ control.size.wide, control.size.tall });
    ppu.writeRegister(.background_0_control, 0x8000, 0xFFFF);
    try expectEqual(.{ false, true }, .{ control.size.wide, control.size.tall });
}

// GBATEK, "LCD I/O BG Scrolling".
test "each background has a horizontal and a vertical scroll of 9 bits, changing only the lanes in the mask" {
    var ppu: Ppu = .powerOn();
    for (0..4) |background| {
        ppu.writeRegister(scroll_x_registers[background], @intCast(0xFE10 + background), 0xFFFF);
        ppu.writeRegister(scroll_y_registers[background], @intCast(0xFF20 + background), 0xFFFF);
    }

    for (ppu.backgrounds, 0..) |background, number| {
        try expectEqual(.{ 0x010 + number, 0x120 + number }, .{ background.scroll_x, background.scroll_y });
    }

    ppu.writeRegister(.background_0_scroll_x, 0xFFFF, 0xFF00);
    ppu.writeRegister(.background_0_scroll_y, 0x0000, 0xFF00);
    try expectEqual(.{ 0x110, 0x020 }, .{ ppu.backgrounds[0].scroll_x, ppu.backgrounds[0].scroll_y });
}

// GBATEK, "LCD I/O Display Control", "LCD VRAM BG Screen Data Format (BG Map)".
test "modes 0 and 1 draw a text background's tiles where its map and its scroll put them" {
    for ([_]struct { u16, usize }{ .{ 0, 0 }, .{ 0, 1 }, .{ 0, 2 }, .{ 0, 3 }, .{ 1, 0 }, .{ 1, 1 } }) |case| {
        const mode, const background = case;
        var ppu = showingText(background);
        ppu.writeRegister(.display_control, mode, 0x00FF);
        ppu.writePalette(u16, 0, 0x001F);
        ppu.writePalette(u16, 2 * 1, 0x7FFF);
        ppu.writeVideoRam(u16, map_block_1_start + 2 * (32 * 3 + 5), 1);
        ppu.writeVideoRam(u16, tile_size + 4 * 2 + 2, 0x0100);
        var expected: Frame = @splat(@splat(.fromHalfword(0x001F)));
        expected[3 * 8 + 2][5 * 8 + 6] = .white;

        tickTimes(&ppu, 228 * 1232);
        try expectEqual(expected, ppu.frame);

        ppu.writeRegister(scroll_x_registers[background], 3, 0xFFFF);
        ppu.writeRegister(scroll_y_registers[background], 5, 0xFFFF);
        expected[3 * 8 + 2][5 * 8 + 6] = .fromHalfword(0x001F);
        expected[3 * 8 + 2 - 5][5 * 8 + 6 - 3] = .white;

        tickTimes(&ppu, 228 * 1232);
        try expectEqual(expected, ppu.frame);
    }
}

// NanoBoyAdvance hw-docs, "ppu/background".
test "text background b reads its first map entry in cycle 31 + b of a drawn line and that tile's halfwords in cycles 35 + b and 51 + b" {
    for (0..4) |background| {
        var ppu = showingText(background);
        tickTimes(&ppu, 5 * 1232);

        for (0..63) |cycle| {
            _ = ppu.tick();
            const fetches = cycle == 31 + background or cycle == 35 + background or cycle == 51 + background;
            try expectEqual(fetches, ppu.usedVideoRam(0));
        }

        tickUntil(&ppu, 160, 0);
        try expectEqual(MemoriesUsed{}, usedWhileTicking(&ppu, 68 * 1232));
        try expectEqual(MemoriesUsed{ .palette = 240, .video_ram = 31 + 2 * 31 }, usedWhileTicking(&ppu, 1232));
    }
}

// NanoBoyAdvance hw-docs, "ppu/background".
test "text background 0 scrolled by 7 reads its first map entry in cycle 3 of a line" {
    var ppu = showingText(0);
    ppu.writeRegister(.background_0_scroll_x, 7, 0xFFFF);
    tickTimes(&ppu, 5 * 1232);

    try expectEqual(MemoriesUsed{}, usedWhileTicking(&ppu, 3));
    try expectEqual(MemoriesUsed{ .video_ram = 1 }, usedWhileTicking(&ppu, 1));
}

// NanoBoyAdvance, "src/nba/src/hw/ppu/background.inl".
test "a map entry is kept until cycle 1002, read and dropped until 1005 and not read after, and a kept entry's tile is read into horizontal blank" {
    for ([_]struct { usize, u16, []const usize }{
        .{ 0, 0, &.{ 995, 1011 } },
        .{ 0, 6, &.{ 999, 1003, 1019 } },
        .{ 3, 6, &.{ 1002, 1006, 1022 } },
        .{ 0, 5, &.{1003} },
        .{ 2, 5, &.{ 993, 1005 } },
        .{ 3, 5, &.{994} },
    }) |case| {
        const background, const scroll_x, const reads = case;
        var ppu = showingText(background);
        ppu.writeRegister(scroll_x_registers[background], scroll_x, 0xFFFF);
        tickTimes(&ppu, 992);

        for (992..1232) |cycle| {
            _ = ppu.tick();
            var reads_now = false;
            for (reads) |read| reads_now = reads_now or read == cycle;
            try expectEqual(reads_now, ppu.usedVideoRam(0));
        }
    }
}

// NanoBoyAdvance hw-docs, "ppu/background".
test "text background b reads the halfword that begins at pixel x as cycle 35 + b + 4x ends" {
    var ppu = showingText(1);
    ppu.writePalette(u16, 2 * 1, 0x1111);
    ppu.writePalette(u16, 2 * 2, 0x2222);
    const row_5_of_tile_0 = 4 * 5;

    tickUntil(&ppu, 5, 35 + 1 + 4 * 8);
    ppu.writeVideoRam(u16, row_5_of_tile_0, 0x0001);
    tickTimes(&ppu, 1);
    ppu.writeVideoRam(u16, row_5_of_tile_0, 0x0002);
    tickUntil(&ppu, 6, 0);

    try expectEqual(.{ Colour.fromHalfword(0x1111), Colour.fromHalfword(0x2222) }, .{ ppu.frame[5][8], ppu.frame[5][16] });
}

test "a text background turned off for a slot leaves that pixel transparent and goes on with the tile it had" {
    var ppu = showingText(0);
    ppu.writePalette(u16, 0, 0x7FFF);
    for (1..9) |index| ppu.writePalette(u16, @intCast(2 * index), @intCast(index));
    ppu.writeVideoRam(u32, 0, 0x8765_4321);

    tickUntil(&ppu, 0, 35 + 4 * 1);
    ppu.writeRegister(.display_control, 0, all_backgrounds);
    tickTimes(&ppu, 1);
    ppu.writeRegister(.display_control, background_enables[0], all_backgrounds);
    tickUntil(&ppu, 1, 0);

    const drawn = ppu.frame[0];
    try expectEqual(.{ Colour.fromHalfword(1), Colour.white, Colour.fromHalfword(2), Colour.fromHalfword(3), Colour.fromHalfword(5) }, .{ drawn[0], drawn[1], drawn[2], drawn[3], drawn[4] });
}

test "a text background turned on as a line begins has no tile from the line before" {
    var ppu = showingText(0);

    tickUntil(&ppu, 0, 500);
    ppu.writeRegister(.display_control, 0, all_backgrounds);
    tickUntil(&ppu, 1, 0);
    ppu.writeRegister(.display_control, background_enables[0], all_backgrounds);

    try expectEqual(MemoriesUsed{}, usedWhileTicking(&ppu, 31));
    try expectEqual(MemoriesUsed{ .video_ram = 1 }, usedWhileTicking(&ppu, 1));
}

// GBATEK, "LCD I/O BG Control".
test "the background in front has the lowest priority value, then the lowest number, of those that are on" {
    for ([_]struct { [4]u16, u16, ?u16 }{
        .{ .{ 0, 0, 0, 0 }, all_backgrounds, 0 },
        .{ .{ 3, 2, 1, 0 }, all_backgrounds, 3 },
        .{ .{ 1, 0, 0, 1 }, all_backgrounds, 1 },
        .{ .{ 2, 3, 1, 1 }, all_backgrounds, 2 },
        .{ .{ 0, 1, 2, 3 }, all_backgrounds & ~background_enables[0], 1 },
        .{ .{ 3, 3, 3, 0 }, all_backgrounds & ~background_enables[3], 0 },
        .{ .{ 0, 0, 0, 0 }, 0, null },
    }) |case| {
        const priorities, const enables, const in_front = case;
        var ppu = showingFourPlainBackgrounds();
        ppu.writeRegister(.display_control, enables, all_backgrounds);
        for (control_registers, priorities) |register, priority| ppu.writeRegister(register, priority, 0x0003);

        tickTimes(&ppu, 228 * 1232);

        const colour: Colour = if (in_front) |background| colourOfPlainBackground(background) else .white;
        try expectEqual(@as(Frame, @splat(@splat(colour))), ppu.frame);
    }
}

test "a transparent pixel shows the background behind it, and palette entry 0 behind them all" {
    const empty_map_block = 0x0500;
    var ppu = showingFourPlainBackgrounds();

    ppu.writeRegister(.background_0_control, empty_map_block, 0xFFFF);
    ppu.writeRegister(.background_1_control, empty_map_block, 0xFFFF);
    tickTimes(&ppu, 228 * 1232);
    try expectEqual(@as(Frame, @splat(@splat(colourOfPlainBackground(2)))), ppu.frame);

    ppu.writeRegister(.background_2_control, empty_map_block, 0xFFFF);
    ppu.writeRegister(.background_3_control, empty_map_block, 0xFFFF);
    tickTimes(&ppu, 228 * 1232);
    try expectEqual(@as(Frame, @splat(@splat(.white))), ppu.frame);
}

test "a priority written within a line orders the backgrounds from the next pixel drawn" {
    var ppu = showingFourPlainBackgrounds();

    tickUntil(&ppu, 1, 46 + 4 * 100);
    ppu.writeRegister(.background_0_control, 1, 0x0003);
    tickUntil(&ppu, 2, 0);

    try expectEqual(.{ colourOfPlainBackground(0), colourOfPlainBackground(1) }, .{ ppu.frame[1][99], ppu.frame[1][100] });
}

const WriteAndFirstLine = struct { u8, u11, usize };
const delayed_writes = [_]WriteAndFirstLine{ .{ 5, 0, 7 }, .{ 5, 39, 7 }, .{ 5, 40, 8 }, .{ 5, 1231, 8 }, .{ 200, 0, 0 }, .{ 227, 40, 2 } };

fn expectFrameChangesAtLine(ppu: *const Ppu, first_line: usize, before: Colour, from: Colour) !void {
    var expected: Frame = @splat(@splat(before));
    for (expected[first_line..]) |*line| line.* = @splat(from);
    try expectEqual(expected, ppu.frame);
}

fn withOneWhiteTextBackgroundOff() Ppu {
    var ppu: Ppu = .powerOn();
    ppu.writeRegister(.background_0_control, map_block_1, 0xFFFF);
    ppu.video_ram[0..tile_size].* = @splat(0x11);
    ppu.writePalette(u16, 2 * 1, 0x7FFF);
    return ppu;
}

// NanoBoyAdvance hw-test, "ppu/dispcnt-latch"; mGBA suite, "Layer toggle".
test "a background turned on before cycle 40 of a line is shown whole from the line two after, and turned on later, from the line three after" {
    for (delayed_writes) |write| {
        const line, const cycle, const first_line_shown = write;
        var ppu = withOneWhiteTextBackgroundOff();

        tickUntil(&ppu, line, cycle);
        ppu.writeRegister(.display_control, background_enables[0], all_backgrounds);
        tickUntil(&ppu, 160, 0);

        try expectFrameChangesAtLine(&ppu, first_line_shown, .black, .white);
    }
}

test "a background turned on reads no video RAM until the line it is shown on" {
    for ([_]struct { Ppu, u16, MemoriesUsed }{
        .{ withOneWhiteTextBackgroundOff(), background_enables[0], .{ .palette = 240, .video_ram = 31 + 2 * 31 } },
        .{ inMode(3), background_2_enable, .{ .video_ram = 243 } },
    }) |case| {
        var ppu, const enable, const used_once_shown = case;

        tickUntil(&ppu, 5, 0);
        ppu.writeRegister(.display_control, enable, all_backgrounds);

        try expectEqual(MemoriesUsed{ .palette = 2 * 240, .video_ram = 0 }, usedWhileTicking(&ppu, 2 * 1232));
        try expectEqual(used_once_shown, usedWhileTicking(&ppu, 1232));
    }
}

// mGBA suite, "Layer toggle 2".
test "a background off as cycle 40 of a line begins is not shown on the line two after, though it is on again" {
    var ppu = showingText(0);
    ppu.video_ram[0..tile_size].* = @splat(0x11);
    ppu.writePalette(u16, 2 * 1, 0x7FFF);

    tickUntil(&ppu, 5, 39);
    ppu.writeRegister(.display_control, 0, all_backgrounds);
    tickTimes(&ppu, 2);
    ppu.writeRegister(.display_control, background_enables[0], all_backgrounds);
    tickUntil(&ppu, 9, 0);

    for ([_]struct { usize, Colour }{ .{ 6, .white }, .{ 7, .black }, .{ 8, .white } }) |case| {
        const line, const colour = case;
        try expectEqual(@as([width]Colour, @splat(colour)), ppu.frame[line]);
    }
}

// NanoBoyAdvance hw-test, "ppu/dispcnt-latch".
test "forced blank ended before cycle 40 of a line blanks until the line two after, and ended later, until the line three after" {
    for (delayed_writes) |write| {
        const line, const cycle, const first_line_drawn = write;
        var ppu = settledOn(forced_blank);
        ppu.writePalette(u16, 0, 0x001F);

        tickUntil(&ppu, line, cycle);
        ppu.writeRegister(.display_control, 0, forced_blank);
        tickUntil(&ppu, 160, 0);

        try expectFrameChangesAtLine(&ppu, first_line_drawn, .white, .fromHalfword(0x001F));
    }
}

test "forced blank that has ended uses neither memory until the line it stops blanking" {
    for ([_]struct { u16, MemoriesUsed }{
        .{ all_backgrounds | 0, .{ .palette = 240, .video_ram = 4 * (31 + 2 * 31) } },
        .{ background_2_enable | 3, .{ .video_ram = 243 } },
    }) |case| {
        const control, const used_once_drawn = case;
        var ppu = settledOn(forced_blank | control);

        tickUntil(&ppu, 5, 0);
        ppu.writeRegister(.display_control, 0, forced_blank);

        try expectEqual(MemoriesUsed{}, usedWhileTicking(&ppu, 2 * 1232));
        try expectEqual(used_once_drawn, usedWhileTicking(&ppu, 1232));
    }
}

const objects_enable = 0x1000;
const objects_free_in_horizontal_blank = 0x0020;
const one_dimensional_objects = 0x0040;
const object_tiles = 0x1_0000;
const object_colour: Colour = .fromHalfword(0x001F);

const ObjectAttributes = struct { attribute_0: u16 = 0, attribute_1: u16 = 0, attribute_2: u16 = 0 };
const disabled_object: ObjectAttributes = .{ .attribute_0 = 0x0200 };
const object_64_by_64 = 0xC000;
const object_16_by_16 = 0x4000;

fn placeObject(ppu: *Ppu, entry: u32, attributes: ObjectAttributes) void {
    ppu.writeObjectAttributes(u16, 8 * entry, attributes.attribute_0);
    ppu.writeObjectAttributes(u16, 8 * entry + 2, attributes.attribute_1);
    ppu.writeObjectAttributes(u16, 8 * entry + 4, attributes.attribute_2);
}

fn giveOneColourToEveryObjectTile(ppu: *Ppu) void {
    for (0..128) |entry| placeObject(ppu, @intCast(entry), disabled_object);
    @memset(ppu.video_ram[object_tiles..], 0x11);
    ppu.writePalette(u16, 2 * (object_palette_start + 1), @as(u15, @backingInt(object_colour)));
}

fn showingObjects(control: u16) Ppu {
    var ppu = settledOn(objects_enable | control);
    giveOneColourToEveryObjectTile(&ppu);
    return ppu;
}

fn objectAt(x: u16, y: u16) ObjectAttributes {
    return .{ .attribute_0 = y, .attribute_1 = x };
}

fn cyclesObjectMemoryIsUsedOnLine(ppu: *Ppu, line: u8) usize {
    tickUntil(ppu, line, 0);
    var cycles: usize = 0;
    for (0..cycles_per_line) |_| {
        _ = ppu.tick();
        cycles += @intFromBool(ppu.used.object_attributes or ppu.used.object_video_ram);
    }
    return cycles;
}

test "an object is shown on the lines and columns its attributes give, in a colour of the palette's second half" {
    var ppu = showingObjects(0);
    ppu.writePalette(u16, 2 * 1, 0x03E0);
    placeObject(&ppu, 0, objectAt(10, 0));
    placeObject(&ppu, 1, objectAt(232, 152));

    tickTimes(&ppu, 2 * 228 * 1232);

    var expected: Frame = @splat(@splat(.black));
    for (expected[0..8]) |*line| line[10..18].* = @splat(object_colour);
    for (expected[152..160]) |*line| line[232..240].* = @splat(object_colour);
    try expectEqual(expected, ppu.frame);
}

// NanoBoyAdvance hw-docs, "ppu/sprite".
test "the objects of a line are read from cycle 40 of the line before, the first attribute read then and one every two cycles" {
    var ppu = showingObjects(0);

    tickUntil(&ppu, 4, 0);
    for (0..cycles_per_line) |cycle| {
        _ = ppu.tick();
        try expectEqual(.{ cycle >= 40 and cycle < 40 + 2 * 128 and cycle % 2 == 0, false }, .{ ppu.used.object_attributes, ppu.used.object_video_ram });
    }
}

// NanoBoyAdvance hw-docs, "ppu/sprite"; alyosha-tas gba-tests, "ppu/Sprite_Last_VRAM_Access_Free", for cycle 998.
test "a line's objects are read until cycle 38 of that line, or 998 of the line before with bit 5 set, for lines 0 to 159 only and under forced blank too" {
    for ([_]struct { u16, [4]usize }{
        .{ 0, .{ 616, 20, 0, 596 } },
        .{ objects_free_in_horizontal_blank, .{ 480, 0, 0, 480 } },
        .{ forced_blank, .{ 616, 20, 0, 596 } },
    }) |case| {
        const control, const cycles = case;
        var ppu = showingObjects(control);
        for (0..128) |entry| placeObject(&ppu, @intCast(entry), .{ .attribute_0 = @intCast(64 * (entry % 3)), .attribute_1 = object_64_by_64 });

        for ([_]u8{ 100, 159, 200, 227 }, cycles) |line, used| try expectEqual(used, cyclesObjectMemoryIsUsedOnLine(&ppu, line));
    }
}

test "bit 5 set while a line's objects are still being read in that line ends the reading at once" {
    var ppu = showingObjects(0);
    for (0..128) |entry| placeObject(&ppu, @intCast(entry), .{ .attribute_0 = 100, .attribute_1 = object_64_by_64 });

    tickUntil(&ppu, 100, 0);
    ppu.writeRegister(.display_control, objects_free_in_horizontal_blank, objects_free_in_horizontal_blank);
    for (0..40) |_| {
        _ = ppu.tick();
        try expectEqual(.{ false, false }, .{ ppu.used.object_attributes, ppu.used.object_video_ram });
    }
}

test "an attribute read uses the object attributes and a tile read the object tiles' part of video RAM, through its repeat" {
    var ppu = showingObjects(0);
    placeObject(&ppu, 0, objectAt(0, 0));

    tickUntil(&ppu, 4, 43);
    try expectEqual(.{ true, false }, .{ ppu.usedObjectAttributes(), ppu.usedVideoRam(0x1_0000) });
    tickUntil(&ppu, 4, 47);
    try expectEqual(.{ false, true, true, true }, .{ ppu.usedObjectAttributes(), ppu.usedVideoRam(0x1_0000), ppu.usedVideoRam(0x1_7FFE), ppu.usedVideoRam(0x1_8000) });
    try expectEqual(.{ false, false }, .{ ppu.usedVideoRam(0x0000), ppu.usedVideoRam(0x0_FFFE) });
}

test "in a bitmap mode a tile read uses the object tiles from tile 512 and not the part that reads zero, and the background's fetch uses neither" {
    var ppu = showingBackground2Unscaled(3 | objects_enable);
    giveOneColourToEveryObjectTile(&ppu);
    placeObject(&ppu, 0, .{ .attribute_2 = 512 });

    tickUntil(&ppu, 4, 43);
    try expectEqual(.{ true, false, false }, .{ ppu.usedVideoRam(0x1_3FFE), ppu.usedVideoRam(0x1_4000), ppu.usedVideoRam(0x1_8000) });
    tickUntil(&ppu, 4, 45);
    try expectEqual(.{ false, true, false }, .{ ppu.usedVideoRam(0x1_3FFE), ppu.usedVideoRam(0x1_4000), ppu.usedVideoRam(0x1_8000) });
}

test "an object's pixel uses the palette in the cycle it is drawn" {
    var ppu = showingBackground2Unscaled(3 | objects_enable);
    giveOneColourToEveryObjectTile(&ppu);
    placeObject(&ppu, 0, .{ .attribute_1 = 10, .attribute_2 = 512 });

    tickUntil(&ppu, 1, 0);
    for (0..1232) |cycle| {
        _ = ppu.tick();
        const draws_the_object = cycle >= 46 + 4 * 10 and cycle < 46 + 4 * 18 and (cycle - 46) % 4 == 0;
        try expectEqual(draws_the_object, ppu.usedPalette());
    }
}

test "object attributes written before cycle 40 of a line place the object on the next line, and written later, on the line after it" {
    for ([_]struct { u11, usize }{ .{ 39, 6 }, .{ 1007, 7 } }) |case| {
        const cycle, const first_line_moved = case;
        var ppu = showingObjects(0);
        placeObject(&ppu, 0, .{ .attribute_1 = object_64_by_64 });

        tickUntil(&ppu, 5, cycle);
        placeObject(&ppu, 0, .{ .attribute_1 = object_64_by_64 | 100 });
        tickUntil(&ppu, 9, 0);

        for (5..9) |line| {
            const moved = line >= first_line_moved;
            try expectEqual(.{ !moved, moved }, .{ ppu.frame[line][0] == object_colour, ppu.frame[line][100] == object_colour });
        }
    }
}

test "the objects' tile numbering is the display control's bit 6, one-dimensional when set" {
    for ([_]struct { u16, Colour }{ .{ 0, object_colour }, .{ one_dimensional_objects, .black } }) |case| {
        const control, const colour = case;
        var ppu = showingObjects(control);
        placeObject(&ppu, 0, .{ .attribute_1 = object_16_by_16 });
        ppu.video_ram[object_tiles + 2 * tile_size ..][0..tile_size].* = @splat(0);

        tickTimes(&ppu, 2 * 228 * 1232);

        try expectEqual(.{ object_colour, colour }, .{ ppu.frame[7][0], ppu.frame[8][0] });
    }
}

test "in a bitmap mode an object's tile below number 512 is transparent" {
    for ([_]struct { u16, u16, Colour }{ .{ 0, 511, object_colour }, .{ 3, 511, .black }, .{ 3, 512, object_colour } }) |case| {
        const mode, const tile, const colour = case;
        var ppu = showingObjects(mode);
        placeObject(&ppu, 0, .{ .attribute_2 = tile });

        tickTimes(&ppu, 2 * 228 * 1232);

        try expectEqual(colour, ppu.frame[0][0]);
    }
}

// GBATEK, "LCD OBJ - OAM Attributes".
test "an object is in front of the backgrounds of its priority value and higher, and behind those of a lower one" {
    for ([_]struct { u16, u16, bool }{
        .{ 0, 0, true },
        .{ 0, 3, true },
        .{ 1, 0, false },
        .{ 1, 1, true },
        .{ 2, 1, false },
        .{ 3, 3, true },
    }) |case| {
        const object_priority, const background_priority, const object_in_front = case;
        var ppu = showingFourPlainBackgrounds();
        giveOneColourToEveryObjectTile(&ppu);
        ppu.writeRegister(.display_control, background_enables[0] | objects_enable, 0xFFFF);
        ppu.earlier_display_controls = @splat(ppu.display_control);
        ppu.writeRegister(.background_0_control, background_priority, 0x0003);
        placeObject(&ppu, 0, .{ .attribute_2 = object_priority << 10 });

        tickTimes(&ppu, 2 * 228 * 1232);

        const in_front = if (object_in_front) object_colour else colourOfPlainBackground(0);
        try expectEqual(.{ in_front, colourOfPlainBackground(0) }, .{ ppu.frame[0][7], ppu.frame[0][8] });
    }
}

test "a transparent pixel of an object shows the background behind it" {
    var ppu = showingFourPlainBackgrounds();
    giveOneColourToEveryObjectTile(&ppu);
    ppu.writeRegister(.display_control, background_enables[0] | objects_enable, 0xFFFF);
    ppu.earlier_display_controls = @splat(ppu.display_control);
    placeObject(&ppu, 0, .{});
    ppu.video_ram[object_tiles..][0..2].* = @splat(0);

    tickTimes(&ppu, 2 * 228 * 1232);

    try expectEqual(.{ colourOfPlainBackground(0), object_colour }, .{ ppu.frame[0][3], ppu.frame[0][4] });
}

fn withObjectsDownTheLeftOff() Ppu {
    var ppu: Ppu = .powerOn();
    giveOneColourToEveryObjectTile(&ppu);
    for (0..3) |entry| placeObject(&ppu, @intCast(entry), .{ .attribute_0 = @intCast(64 * entry), .attribute_1 = object_64_by_64 });
    return ppu;
}

// NanoBoyAdvance hw-test, "ppu/dispcnt-latch".
test "objects turned on before cycle 40 of a line are shown from the line two after, and turned on later, from the line three after" {
    for (delayed_writes) |write| {
        const line, const cycle, const first_line_shown = write;
        var ppu = withObjectsDownTheLeftOff();

        tickUntil(&ppu, line, cycle);
        ppu.writeRegister(.display_control, objects_enable, objects_enable);
        tickUntil(&ppu, 160, 0);

        for (0..height) |shown_line| {
            try expectEqual(if (shown_line >= first_line_shown) object_colour else Colour.black, ppu.frame[shown_line][63]);
        }
    }
}

// NanoBoyAdvance hw-test, "ppu/dispcnt-latch".
test "objects turned off within a line are gone from the next pixel drawn" {
    var ppu = withObjectsDownTheLeftOff();
    ppu.writeRegister(.display_control, objects_enable, objects_enable);
    ppu.earlier_display_controls = @splat(ppu.display_control);

    tickUntil(&ppu, 1, 46 + 4 * 30);
    ppu.writeRegister(.display_control, 0, objects_enable);
    tickUntil(&ppu, 2, 0);

    try expectEqual(.{ object_colour, Colour.black }, .{ ppu.frame[1][29], ppu.frame[1][30] });
}

// NanoBoyAdvance hw-test, "ppu/ram-access-timing", in the comments of its Sprite entries.
test "while objects are off nothing of them is read, and turned on again they go on from the object they had reached" {
    var ppu = showingObjects(0);

    tickUntil(&ppu, 5, 0);
    var attribute_reads: usize = 0;
    for (0..cycles_per_line) |cycle| {
        if (cycle == 100) ppu.writeRegister(.display_control, 0, objects_enable);
        if (cycle == 300) ppu.writeRegister(.display_control, objects_enable, objects_enable);
        _ = ppu.tick();
        attribute_reads += @intFromBool(ppu.used.object_attributes);
        if (cycle >= 100 and cycle < 300) try expectEqual(false, ppu.used.object_attributes);
    }
    try expectEqual(128, attribute_reads);
}

test "objects off as cycle 40 of a line begins and on again within it are read afresh for the next line" {
    var ppu = showingObjects(0);
    placeObject(&ppu, 0, .{ .attribute_1 = object_64_by_64 });

    tickUntil(&ppu, 5, 0);
    placeObject(&ppu, 0, .{ .attribute_1 = object_64_by_64 | 100 });
    tickUntil(&ppu, 5, 40);
    ppu.writeRegister(.display_control, 0, objects_enable);
    _ = ppu.tick();
    ppu.writeRegister(.display_control, objects_enable, objects_enable);
    tickUntil(&ppu, 7, 0);

    try expectEqual(.{ Colour.black, object_colour }, .{ ppu.frame[6][0], ppu.frame[6][100] });
}

test "forced blank draws white over objects" {
    var ppu = showingObjects(forced_blank);
    placeObject(&ppu, 0, .{});

    tickTimes(&ppu, 2 * 228 * 1232);

    try expectEqual(@as(Frame, @splat(@splat(.white))), ppu.frame);
}

const window_enables = [2]u16{ 0x2000, 0x4000 };
const object_window_enable = 0x8000;
const object_window_mode = 0x0800;
const horizontal_registers = [2]Register{ .window_0_horizontal, .window_1_horizontal };
const vertical_registers = [2]Register{ .window_0_vertical, .window_1_vertical };

fn showingBackground1InsideWindow0AndBackground0Outside() Ppu {
    var ppu = showingFourPlainBackgrounds();
    ppu.writeRegister(.display_control, window_enables[0], window_enables[0]);
    ppu.writeRegister(.layers_inside_windows, 0x0002, 0xFFFF);
    ppu.writeRegister(.layers_outside_windows, 0x0001, 0xFFFF);
    return ppu;
}

// GBATEK, "LCD I/O Window Feature".
test "the two window layer registers read back six bits a byte, changing only the lanes in the mask" {
    var ppu: Ppu = .powerOn();

    ppu.writeRegister(.layers_inside_windows, 0xFFFF, 0xFFFF);
    ppu.writeRegister(.layers_outside_windows, 0xFFFF, 0x00FF);
    try expectEqual(.{ 0x3F3F, 0x003F }, .{ ppu.readRegister(.layers_inside_windows).?, ppu.readRegister(.layers_outside_windows).? });
}

// GBATEK, "LCD I/O Window Feature".
test "inside a window and outside it a background is shown only where the region's layer bit for it is set" {
    for ([_]struct { u16, u16, ?u16, ?u16 }{
        .{ 0x3F, 0x3F, 0, 0 },
        .{ 0x02, 0x01, 1, 0 },
        .{ 0x0C, 0x08, 2, 3 },
        .{ 0x30, 0x0E, null, 1 },
    }) |case| {
        const layers_inside, const layers_outside, const inside, const outside = case;
        for (0..2) |window| {
            var ppu = showingFourPlainBackgrounds();
            ppu.writeRegister(.display_control, window_enables[window], window_enables[window]);
            ppu.writeRegister(horizontal_registers[window], 0x0A14, 0xFFFF);
            ppu.writeRegister(vertical_registers[window], 0x0508, 0xFFFF);
            ppu.writeRegister(.layers_inside_windows, layers_inside << @intCast(8 * window), 0xFFFF);
            ppu.writeRegister(.layers_outside_windows, layers_outside, 0xFFFF);

            tickTimes(&ppu, 2 * 228 * 1232);

            const colour_outside: Colour = if (outside) |background| colourOfPlainBackground(background) else .white;
            var expected: Frame = @splat(@splat(colour_outside));
            for (expected[5..8]) |*line| line[10..20].* = @splat(if (inside) |background| colourOfPlainBackground(background) else .white);
            try expectEqual(expected, ppu.frame);
        }
    }
}

// GBATEK, "LCD I/O Window Feature"; NanoBoyAdvance, "src/nba/src/hw/ppu/merge.cc", for the object window needing the objects on.
test "inside the object window its layers show and outside it the outside layers, and with the objects off there is no object window" {
    var ppu = showingFourPlainBackgrounds();
    giveOneColourToEveryObjectTile(&ppu);
    ppu.writeRegister(.display_control, objects_enable | object_window_enable, objects_enable | object_window_enable);
    ppu.earlier_display_controls = @splat(ppu.display_control);
    placeObject(&ppu, 0, .{ .attribute_0 = object_window_mode });
    ppu.writeRegister(.layers_outside_windows, 0x0204, 0xFFFF);

    tickTimes(&ppu, 2 * 228 * 1232);
    var expected: Frame = @splat(@splat(colourOfPlainBackground(2)));
    for (expected[0..8]) |*line| line[0..8].* = @splat(colourOfPlainBackground(1));
    try expectEqual(expected, ppu.frame);

    ppu.writeRegister(.display_control, 0, objects_enable);
    tickTimes(&ppu, 228 * 1232);
    try expectEqual(@as(Frame, @splat(@splat(colourOfPlainBackground(0)))), ppu.frame);
}

test "the object window begins on the line that objects turned on are first shown on" {
    var ppu = showingFourPlainBackgrounds();
    giveOneColourToEveryObjectTile(&ppu);
    ppu.writeRegister(.display_control, object_window_enable, object_window_enable);
    placeObject(&ppu, 0, .{ .attribute_0 = object_window_mode, .attribute_1 = object_64_by_64 });
    ppu.writeRegister(.layers_outside_windows, 0x0204, 0xFFFF);

    tickUntil(&ppu, 5, 0);
    ppu.writeRegister(.display_control, objects_enable, objects_enable);
    tickUntil(&ppu, 160, 0);

    for (0..64) |line| {
        const expected: [2]Colour = if (line >= 7) .{ colourOfPlainBackground(1), colourOfPlainBackground(2) } else @splat(colourOfPlainBackground(0));
        try expectEqual(expected, .{ ppu.frame[line][0], ppu.frame[line][100] });
    }
}

test "an object-window object is not drawn, and an object under its mark is drawn if the object window's layers show objects" {
    for ([_]struct { u16, Colour }{ .{ 0x1100, object_colour }, .{ 0x0100, colourOfPlainBackground(0) } }) |case| {
        const layers, const under_both = case;
        var ppu = showingFourPlainBackgrounds();
        giveOneColourToEveryObjectTile(&ppu);
        ppu.writeRegister(.display_control, objects_enable | object_window_enable, objects_enable | object_window_enable);
        ppu.earlier_display_controls = @splat(ppu.display_control);
        placeObject(&ppu, 0, .{ .attribute_0 = object_window_mode });
        placeObject(&ppu, 1, objectAt(4, 0));
        ppu.writeRegister(.layers_outside_windows, layers | 0x0012, 0xFFFF);

        tickTimes(&ppu, 2 * 228 * 1232);

        try expectEqual(.{ colourOfPlainBackground(0), under_both, object_colour, colourOfPlainBackground(1) }, .{ ppu.frame[0][3], ppu.frame[0][4], ppu.frame[0][8], ppu.frame[0][12] });
    }
}

test "an object is shown only where the region's object bit is set" {
    var ppu = showingFourPlainBackgrounds();
    giveOneColourToEveryObjectTile(&ppu);
    ppu.writeRegister(.display_control, background_enables[0] | objects_enable | window_enables[0], 0xFFFF);
    ppu.earlier_display_controls = @splat(ppu.display_control);
    placeObject(&ppu, 0, .{});
    ppu.writeRegister(.window_0_horizontal, 0x0004, 0xFFFF);
    ppu.writeRegister(.window_0_vertical, 0x00A0, 0xFFFF);
    ppu.writeRegister(.layers_inside_windows, 0x0001, 0xFFFF);
    ppu.writeRegister(.layers_outside_windows, 0x0011, 0xFFFF);

    tickTimes(&ppu, 2 * 228 * 1232);

    try expectEqual(.{ colourOfPlainBackground(0), object_colour, colourOfPlainBackground(0) }, .{ ppu.frame[0][3], ppu.frame[0][4], ppu.frame[0][8] });
}

test "a window's bound is compared with column x as cycle 46 + 4x ends, and one written later waits for the next line" {
    for ([_]struct { u11, usize }{ .{ 46 + 4 * 100, 3 }, .{ 46 + 4 * 100 + 1, 4 } }) |case| {
        const cycle, const first_line_open = case;
        var ppu = showingBackground1InsideWindow0AndBackground0Outside();
        ppu.writeRegister(.window_0_horizontal, 0xFAFB, 0xFFFF);
        ppu.writeRegister(.window_0_vertical, 0x01E4, 0xFFFF);

        tickUntil(&ppu, 3, cycle);
        ppu.writeRegister(.window_0_horizontal, 0x6400, 0xFF00);
        tickUntil(&ppu, 5, 0);

        for (3..5) |line| {
            const at_bound = colourOfPlainBackground(if (line >= first_line_open) 1 else 0);
            try expectEqual(.{ colourOfPlainBackground(0), at_bound }, .{ ppu.frame[line][99], ppu.frame[line][100] });
        }
    }
}

// NanoBoyAdvance, "src/nba/src/hw/ppu/window.cc".
test "a window's bounds are compared on the lines of vertical blank too" {
    var ppu = showingBackground1InsideWindow0AndBackground0Outside();
    ppu.writeRegister(.window_0_horizontal, 0xFAFB, 0xFFFF);
    ppu.writeRegister(.window_0_vertical, 0xC80A, 0xFFFF);

    tickUntil(&ppu, 227, 0);
    ppu.writeRegister(.window_0_horizontal, 0xC832, 0xFFFF);
    tickUntil(&ppu, 160, 0);

    const inside = colourOfPlainBackground(1);
    const outside = colourOfPlainBackground(0);
    try expectEqual(.{ inside, outside, inside }, .{ ppu.frame[0][49], ppu.frame[0][50], ppu.frame[0][200] });
    try expectEqual(.{ inside, outside, outside }, .{ ppu.frame[9][0], ppu.frame[10][0], ppu.frame[159][200] });
}

test "a window enabled or disabled within a line acts from the next pixel drawn" {
    var ppu = showingBackground1InsideWindow0AndBackground0Outside();
    ppu.writeRegister(.display_control, 0, window_enables[0]);
    ppu.writeRegister(.window_0_horizontal, 0x00F0, 0xFFFF);
    ppu.writeRegister(.window_0_vertical, 0x01E4, 0xFFFF);

    tickUntil(&ppu, 3, 46 + 4 * 100);
    ppu.writeRegister(.display_control, window_enables[0], window_enables[0]);
    tickUntil(&ppu, 3, 46 + 4 * 200);
    ppu.writeRegister(.display_control, 0, window_enables[0]);
    tickUntil(&ppu, 4, 0);

    const inside = colourOfPlainBackground(1);
    const outside = colourOfPlainBackground(0);
    try expectEqual(.{ outside, inside, inside, outside }, .{ ppu.frame[3][99], ppu.frame[3][100], ppu.frame[3][199], ppu.frame[3][200] });
}

const mosaic_background = 0x0040;

fn showingNumberedColumns() Ppu {
    var ppu = showingBackground2Unscaled(3);
    for (0..width) |column| ppu.writeVideoRam(u16, @intCast(2 * column), @intCast(column + 1));
    return ppu;
}

fn colourOfColumn(column: u16) Colour {
    return .fromHalfword(column + 1);
}

// GBATEK, "LCD I/O Mosaic Function".
test "a mosaic background shows every column of a block as the block's first, and one without the bit set its own" {
    for ([_]struct { u16, [6]u16, u16 }{ .{ mosaic_background, .{ 0, 0, 0, 3, 3, 3 }, 237 }, .{ 0, .{ 0, 1, 2, 3, 4, 5 }, 239 } }) |case| {
        const control, const columns_shown, const column_shown_last = case;
        var ppu = showingNumberedColumns();
        ppu.writeRegister(.background_2_control, control, 0xFFFF);
        ppu.writeRegister(.mosaic, 0x0002, 0xFFFF);

        tickTimes(&ppu, 228 * 1232);

        for (columns_shown, 0..) |column, x| try expectEqual(colourOfColumn(column), ppu.frame[0][x]);
        try expectEqual(colourOfColumn(column_shown_last), ppu.frame[0][239]);
    }
}

// NanoBoyAdvance, "src/nba/src/hw/ppu/merge.cc".
test "a window shows a mosaic background by the column drawn, not the one the block began at" {
    var ppu = showingNumberedColumns();
    ppu.writePalette(u16, 0, 0x7FFF);
    ppu.writeRegister(.background_2_control, mosaic_background, 0xFFFF);
    ppu.writeRegister(.mosaic, 0x0003, 0xFFFF);
    ppu.writeRegister(.display_control, window_enables[0], window_enables[0]);
    ppu.writeRegister(.window_0_horizontal, 0x0206, 0xFFFF);
    ppu.writeRegister(.window_0_vertical, 0x00A0, 0xFFFF);
    ppu.writeRegister(.layers_inside_windows, 0x0004, 0xFFFF);

    tickTimes(&ppu, 2 * 228 * 1232);

    try expectEqual([8]Colour{ .white, .white, colourOfColumn(0), colourOfColumn(0), colourOfColumn(4), colourOfColumn(4), .white, .white }, ppu.frame[0][0..8].*);
}

test "a mosaic text background shows every line of a block as the block's first, and one without the bit set its own" {
    for ([_]struct { u16, [6]u16 }{ .{ mosaic_background, .{ 0, 0, 0, 3, 3, 3 } }, .{ 0, .{ 0, 1, 2, 3, 4, 5 } } }) |case| {
        const control, const tile_rows_shown = case;
        var ppu = showingText(0);
        ppu.writeRegister(.background_0_control, control, mosaic_background);
        ppu.writeRegister(.mosaic, 0x0020, 0xFFFF);
        for (0..8) |row| {
            ppu.writePalette(u16, @intCast(2 * (row + 1)), @intCast(row + 1));
            ppu.writeVideoRam(u32, @intCast(4 * row), 0x1111_1111 * @as(u32, @intCast(row + 1)));
        }

        tickTimes(&ppu, 228 * 1232);

        for (tile_rows_shown, 0..) |row, line| try expectEqual(Colour.fromHalfword(row + 1), ppu.frame[line][0]);
    }
}

// NanoBoyAdvance, "src/nba/src/hw/ppu/ppu.cc".
test "a mosaic affine background's line start holds within a block and moves by the block's height of steps after it" {
    var ppu = showingNumberedRows();
    ppu.writeRegister(.background_2_control, mosaic_background, 0xFFFF);
    ppu.writeRegister(.background_2_pd, 0x200, 0xFFFF);
    ppu.writeRegister(.mosaic, 0x0020, 0xFFFF);

    tickTimes(&ppu, 2 * 228 * 1232);

    for ([_]u16{ 0, 0, 0, 6, 6, 6, 12 }, 0..) |row, line| try expectRowOnLine(&ppu, row, line);
}

test "a background's mosaic bit cleared within a block lets its line start step every line again, from where it was held" {
    var ppu = showingNumberedRows();
    ppu.writeRegister(.background_2_control, mosaic_background, 0xFFFF);
    ppu.writeRegister(.mosaic, 0x0030, 0xFFFF);

    tickUntil(&ppu, 5, 500);
    ppu.writeRegister(.background_2_control, 0, 0xFFFF);
    tickUntil(&ppu, 160, 0);

    for ([_]u16{ 4, 4, 5, 6 }, 4..) |row, line| try expectRowOnLine(&ppu, row, line);
}

const mosaic_object = 0x1000;

fn colourOfObjectTexel(column_or_row: u16) Colour {
    return .fromHalfword(column_or_row + 1);
}

fn showingObjectsOfNumberedTexels(across_a_row: u32, down_by_a_row: u32) Ppu {
    var ppu = showingObjects(0);
    for (0..8) |index| ppu.writePalette(u16, @intCast(2 * (object_palette_start + index + 1)), @intCast(index + 1));
    for (0..8) |row| ppu.writeVideoRam(u32, @intCast(object_tiles + 4 * row), across_a_row + down_by_a_row * @as(u32, @intCast(row)));
    return ppu;
}

// NanoBoyAdvance hw-test, "ppu/sprite-hmosaic".
test "a mosaic object shows every column of a block as the block's first, or as its own first where the block began to its left, and one without the bit set its own" {
    for ([_]struct { u16, [8]u16 }{ .{ mosaic_object, .{ 0, 0, 2, 2, 2, 5, 5, 5 } }, .{ 0, .{ 0, 1, 2, 3, 4, 5, 6, 7 } } }) |case| {
        const attribute_0, const texels_shown = case;
        var ppu = showingObjectsOfNumberedTexels(0x8765_4321, 0);
        placeObject(&ppu, 0, .{ .attribute_0 = attribute_0, .attribute_1 = 1 });
        ppu.writeRegister(.mosaic, 0x0200, 0xFFFF);

        tickTimes(&ppu, 2 * 228 * 1232);

        for (texels_shown, 1..) |texel, x| try expectEqual(colourOfObjectTexel(texel), ppu.frame[0][x]);
        try expectEqual(.{ Colour.black, Colour.black }, .{ ppu.frame[0][0], ppu.frame[0][9] });
    }
}

// SkyEmu issue 316, "sprite-vmosaic".
test "a mosaic object shows every line of a block as the block's first, or as its own first where the block began above it" {
    var ppu = showingObjectsOfNumberedTexels(0x1111_1111, 0x1111_1111);
    placeObject(&ppu, 0, .{ .attribute_0 = mosaic_object | 1 });
    ppu.writeRegister(.mosaic, 0x2000, 0xFFFF);

    tickTimes(&ppu, 2 * 228 * 1232);

    try expectEqual(Colour.black, ppu.frame[0][0]);
    for ([_]u16{ 0, 0, 2, 2, 2, 5, 5, 5 }, 1..) |texel, line| try expectEqual(colourOfObjectTexel(texel), ppu.frame[line][0]);
}

// NanoBoyAdvance, "src/nba/src/hw/ppu/merge.cc".
test "the object window is where its object is drawn at a column, not where a mosaic block holds another column's pixel" {
    var ppu = showingFourPlainBackgrounds();
    giveOneColourToEveryObjectTile(&ppu);
    ppu.writeRegister(.display_control, objects_enable | object_window_enable, objects_enable | object_window_enable);
    ppu.earlier_display_controls = @splat(ppu.display_control);
    placeObject(&ppu, 0, .{ .attribute_0 = mosaic_object });
    placeObject(&ppu, 1, .{ .attribute_0 = object_window_mode, .attribute_1 = 2 });
    ppu.writeRegister(.layers_outside_windows, 0x0102, 0xFFFF);
    ppu.writeRegister(.mosaic, 0x0300, 0xFFFF);

    tickTimes(&ppu, 2 * 228 * 1232);

    try expectEqual([4]Colour{ colourOfPlainBackground(1), colourOfPlainBackground(1), colourOfPlainBackground(0), colourOfPlainBackground(0) }, ppu.frame[0][0..4].*);
}

const mix = 0x0040;
const brighten = 0x0080;
const darken = 0x00C0;
const first_targets = [4]u16{ 0x0001, 0x0002, 0x0004, 0x0008 };
const objects_first_target = 0x0010;
const backdrop_first_target = 0x0020;
const second_targets = [4]u16{ 0x0100, 0x0200, 0x0400, 0x0800 };
const objects_second_target = 0x1000;
const backdrop_second_target = 0x2000;
const semi_transparent_object = 0x0400;
const mix_weights: ColourEffects.Weights = @fromBackingInt(0x080C);
const vivid_colours = [4]Colour{ .fromHalfword(0x0195), .fromHalfword(0x03E0), .fromHalfword(0x7C00), .fromHalfword(0x0C63) };

fn showingFourVividBackgrounds(effects_control: u16) Ppu {
    var ppu = showingFourPlainBackgrounds();
    for (vivid_colours, 1..) |colour, entry| ppu.writePalette(u16, @intCast(2 * entry), @as(u15, @backingInt(colour)));
    ppu.writeRegister(.colour_effects_control, effects_control, 0xFFFF);
    ppu.writeRegister(.colour_mix_weights, @backingInt(mix_weights), 0xFFFF);
    ppu.writeRegister(.brightness_coefficient, 8, 0xFFFF);
    return ppu;
}

// mGBA suite, I/O read test, for the bits that read back.
test "the colour effects' control reads back 14 bits and the mix weights five bits a byte, changing only the lanes in the mask" {
    var ppu: Ppu = .powerOn();

    ppu.writeRegister(.colour_effects_control, 0xFFFF, 0xFFFF);
    ppu.writeRegister(.colour_mix_weights, 0xFFFF, 0xFFFF);
    try expectEqual(.{ 0x3FFF, 0x1F1F }, .{ ppu.readRegister(.colour_effects_control).?, ppu.readRegister(.colour_mix_weights).? });

    ppu.writeRegister(.colour_effects_control, 0x0000, 0x00FF);
    ppu.writeRegister(.colour_mix_weights, 0x0000, 0xFF00);
    try expectEqual(.{ 0x3F00, 0x001F }, .{ ppu.readRegister(.colour_effects_control).?, ppu.readRegister(.colour_mix_weights).? });
}

// GBATEK, "LCD I/O Color Special Effects".
test "the layer in front mixes with the one next behind it, and with no other" {
    const front_over_next = ColourEffects.mixed(vivid_colours[0], vivid_colours[1], mix_weights);
    for ([_]struct { u16, Colour }{
        .{ first_targets[0] | second_targets[1], front_over_next },
        .{ first_targets[0] | second_targets[2] | second_targets[3] | backdrop_second_target, vivid_colours[0] },
        .{ first_targets[1] | second_targets[2], vivid_colours[0] },
        .{ first_targets[1] | second_targets[0], vivid_colours[0] },
    }) |case| {
        const targets, const colour = case;
        var ppu = showingFourVividBackgrounds(mix | targets);

        tickTimes(&ppu, 228 * 1232);

        try expectEqual(@as(Frame, @splat(@splat(colour))), ppu.frame);
    }
}

test "a layer with nothing behind it mixes with the backdrop, and the backdrop in front does not mix" {
    const backdrop: Colour = .fromHalfword(0x2108);
    var ppu = showingFourVividBackgrounds(mix | first_targets[0] | backdrop_first_target | backdrop_second_target);
    ppu.writePalette(u16, 0, @as(u15, @backingInt(backdrop)));
    ppu.writeRegister(.display_control, background_enables[0], all_backgrounds);

    tickTimes(&ppu, 228 * 1232);
    try expectEqual(@as(Frame, @splat(@splat(ColourEffects.mixed(vivid_colours[0], backdrop, mix_weights)))), ppu.frame);

    ppu.writeRegister(.display_control, 0, all_backgrounds);
    tickTimes(&ppu, 228 * 1232);
    try expectEqual(@as(Frame, @splat(@splat(backdrop))), ppu.frame);
}

test "a first target in front is brightened or darkened, the backdrop too" {
    for ([_]struct { u16, u16, Colour }{
        .{ brighten | first_targets[0], all_backgrounds, ColourEffects.brightened(vivid_colours[0], 8) },
        .{ darken | first_targets[0], all_backgrounds, ColourEffects.darkened(vivid_colours[0], 8) },
        .{ darken | first_targets[1], all_backgrounds, vivid_colours[0] },
        .{ darken | backdrop_first_target, 0, ColourEffects.darkened(.white, 8) },
    }) |case| {
        const effects_control, const enables, const colour = case;
        var ppu = showingFourVividBackgrounds(effects_control);
        ppu.writeRegister(.display_control, enables, all_backgrounds);

        tickTimes(&ppu, 228 * 1232);

        try expectEqual(@as(Frame, @splat(@splat(colour))), ppu.frame);
    }
}

// GBATEK, "LCD OBJ - OAM Attributes".
test "a semi-transparent object mixes with a second target behind it with the effect off, and another object only as a first target that mixes" {
    for ([_]struct { u16, u16, Colour }{
        .{ semi_transparent_object, second_targets[0], ColourEffects.mixed(object_colour, vivid_colours[0], mix_weights) },
        .{ semi_transparent_object, second_targets[1], object_colour },
        .{ 0, second_targets[0], object_colour },
        .{ 0, mix | objects_first_target | second_targets[0], ColourEffects.mixed(object_colour, vivid_colours[0], mix_weights) },
    }) |case| {
        const attribute_0, const effects_control, const colour = case;
        var ppu = showingFourVividBackgrounds(effects_control);
        giveOneColourToEveryObjectTile(&ppu);
        ppu.writeRegister(.display_control, all_backgrounds | objects_enable, 0xFFFF);
        ppu.earlier_display_controls = @splat(ppu.display_control);
        placeObject(&ppu, 0, .{ .attribute_0 = attribute_0 });

        tickTimes(&ppu, 2 * 228 * 1232);

        try expectEqual(.{ colour, vivid_colours[0] }, .{ ppu.frame[0][7], ppu.frame[0][8] });
    }
}

test "a background mixes with an object next behind it" {
    var ppu = showingFourVividBackgrounds(mix | first_targets[0] | objects_second_target);
    giveOneColourToEveryObjectTile(&ppu);
    ppu.writeRegister(.display_control, background_enables[0] | objects_enable, 0xFFFF);
    ppu.earlier_display_controls = @splat(ppu.display_control);
    placeObject(&ppu, 0, .{ .attribute_2 = 0x0400 });

    tickTimes(&ppu, 2 * 228 * 1232);

    try expectEqual(.{ ColourEffects.mixed(vivid_colours[0], object_colour, mix_weights), vivid_colours[0] }, .{ ppu.frame[0][7], ppu.frame[0][8] });
}

// GBATEK, "LCD I/O Window Feature".
test "the effects are applied only where the region's colour effects bit is set" {
    var ppu = showingFourVividBackgrounds(darken | first_targets[0]);
    ppu.writeRegister(.display_control, window_enables[0], window_enables[0]);
    ppu.writeRegister(.window_0_horizontal, 0x0A14, 0xFFFF);
    ppu.writeRegister(.window_0_vertical, 0x0508, 0xFFFF);
    ppu.writeRegister(.layers_inside_windows, 0x001F, 0xFFFF);
    ppu.writeRegister(.layers_outside_windows, 0x003F, 0xFFFF);

    tickTimes(&ppu, 2 * 228 * 1232);

    var expected: Frame = @splat(@splat(ColourEffects.darkened(vivid_colours[0], 8)));
    for (expected[5..8]) |*line| line[10..20].* = @splat(vivid_colours[0]);
    try expectEqual(expected, ppu.frame);
}

// NanoBoyAdvance, "src/nba/src/hw/ppu/merge.cc".
test "the effect registers act on pixel x if written before cycle 48 + 4x ends" {
    var ppu = showingFourVividBackgrounds(0);

    tickUntil(&ppu, 1, 48 + 4 * 100);
    ppu.writeRegister(.colour_effects_control, brighten | first_targets[0], 0xFFFF);
    tickUntil(&ppu, 1, 48 + 4 * 200);
    ppu.writeRegister(.brightness_coefficient, 16, 0xFFFF);
    tickUntil(&ppu, 2, 0);

    const brightened = ColourEffects.brightened(vivid_colours[0], 8);
    try expectEqual(.{ vivid_colours[0], brightened, brightened, Colour.white }, .{ ppu.frame[1][99], ppu.frame[1][100], ppu.frame[1][199], ppu.frame[1][200] });
}

// NanoBoyAdvance, "src/nba/src/hw/ppu/merge.cc".
test "a region's colour effects bit acts on pixel x if written before cycle 48 + 4x ends" {
    var ppu = showingFourVividBackgrounds(darken | first_targets[0]);
    ppu.writeRegister(.display_control, window_enables[0], window_enables[0]);
    ppu.writeRegister(.layers_outside_windows, 0x003F, 0xFFFF);

    tickUntil(&ppu, 1, 48 + 4 * 100);
    ppu.writeRegister(.layers_outside_windows, 0x001F, 0xFFFF);
    tickUntil(&ppu, 2, 0);

    try expectEqual(.{ ColourEffects.darkened(vivid_colours[0], 8), vivid_colours[0] }, .{ ppu.frame[1][99], ppu.frame[1][100] });
}

// NanoBoyAdvance hw-docs, "ppu/composite".
test "a pixel that mixes uses the palette again as cycle 48 + 4x ends, for the colour behind as it is then" {
    var ppu = showingFourVividBackgrounds(mix | first_targets[0] | second_targets[1]);

    tickUntil(&ppu, 1, 0);
    for (0..1232) |cycle| {
        _ = ppu.tick();
        if (cycle == 46 + 4 * 10) ppu.writePalette(u16, 2 * 2, 0x7FFF);
        const uses = cycle >= 46 and cycle <= 1004 and cycle % 2 == 0;
        try expectEqual(uses, ppu.usedPalette());
    }

    const before = ColourEffects.mixed(vivid_colours[0], vivid_colours[1], mix_weights);
    const after = ColourEffects.mixed(vivid_colours[0], .white, mix_weights);
    try expectEqual(.{ before, after }, .{ ppu.frame[1][9], ppu.frame[1][10] });
}

test "a colour behind a mixing pixel is not a use of the palette" {
    var ppu = showingBackground2Unscaled(3 | objects_enable);
    giveOneColourToEveryObjectTile(&ppu);
    placeObject(&ppu, 0, .{ .attribute_0 = semi_transparent_object, .attribute_1 = 10, .attribute_2 = 512 });
    ppu.writeVideoRam(u16, 2 * (width + 10), 0x7FFF);
    ppu.writeRegister(.colour_effects_control, second_targets[2], 0xFFFF);
    ppu.writeRegister(.colour_mix_weights, @backingInt(mix_weights), 0xFFFF);

    tickUntil(&ppu, 1, 0);
    for (0..1232) |cycle| {
        _ = ppu.tick();
        const draws_the_object = cycle >= 46 + 4 * 10 and cycle < 46 + 4 * 18 and (cycle - 46) % 4 == 0;
        try expectEqual(draws_the_object, ppu.usedPalette());
    }

    try expectEqual(ColourEffects.mixed(object_colour, .white, mix_weights), ppu.frame[1][10]);
}
