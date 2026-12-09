const std = @import("std");
const Windows = @This();

horizontal: [2]Span,
vertical: [2]Span,
layers_inside: LayersInside,
layers_outside: LayersOutside,

// GBATEK, "LCD I/O Window Feature".
pub const Layers = packed struct(u6) {
    backgrounds: u4,
    objects: bool,
    colour_effects: bool,

    const all: Layers = .{ .backgrounds = 0xF, .objects = true, .colour_effects = true };
};

pub const LayersInside = packed struct(u16) {
    window_0: Layers,
    unused_bits_6_to_7: u2,
    window_1: Layers,
    unused_bits_14_to_15: u2,
};

pub const LayersOutside = packed struct(u16) {
    outside: Layers,
    unused_bits_6_to_7: u2,
    object_window: Layers,
    unused_bits_14_to_15: u2,
};

pub const Enabled = packed struct(u3) {
    window_0: bool,
    window_1: bool,
    object_window: bool,
};

// NanoBoyAdvance, "src/nba/src/hw/ppu/window.cc": a window opens where the counter equals its start and closes where it equals its end.
pub const Span = struct {
    bounds: packed struct(u16) { end: u8, start: u8 },
    is_open: bool,

    const power_on: Span = .{ .bounds = @fromBackingInt(0), .is_open = false };

    pub fn write(span: *Span, value: u16, mask: u16) void {
        span.bounds = @fromBackingInt(merged(@backingInt(span.bounds), value, mask));
    }

    fn reach(span: *Span, position: usize) void {
        if (position == span.bounds.start) span.is_open = true;
        if (position == span.bounds.end) span.is_open = false;
    }
};

pub fn powerOn() Windows {
    return .{
        .horizontal = @splat(.power_on),
        .vertical = @splat(.power_on),
        .layers_inside = @fromBackingInt(0),
        .layers_outside = @fromBackingInt(0),
    };
}

pub fn lineBegins(windows: *Windows, line: usize) void {
    for (&windows.vertical) |*span| span.reach(line);
}

pub fn columnBegins(windows: *Windows, x: usize) void {
    for (&windows.horizontal) |*span| span.reach(x);
}

pub fn layersHere(windows: *const Windows, enabled: Enabled, is_in_object_window: bool) Layers {
    if (@backingInt(enabled) == 0) return .all;
    if (enabled.window_0 and windows.isOpen(0)) return windows.layers_inside.window_0;
    if (enabled.window_1 and windows.isOpen(1)) return windows.layers_inside.window_1;
    if (enabled.object_window and is_in_object_window) return windows.layers_outside.object_window;
    return windows.layers_outside.outside;
}

fn isOpen(windows: *const Windows, window: usize) bool {
    return windows.horizontal[window].is_open and windows.vertical[window].is_open;
}

pub fn writeLayersInside(windows: *Windows, value: u16, mask: u16) void {
    windows.layers_inside = @fromBackingInt(merged(@backingInt(windows.layers_inside), value, mask & 0x3F3F));
}

pub fn writeLayersOutside(windows: *Windows, value: u16, mask: u16) void {
    windows.layers_outside = @fromBackingInt(merged(@backingInt(windows.layers_outside), value, mask & 0x3F3F));
}

fn merged(old: u16, value: u16, mask: u16) u16 {
    return (old & ~mask) | (value & mask);
}

const expectEqual = std.testing.expectEqual;

const lines_per_frame = 228;
const columns_per_line = 297;
const only_window_0: Enabled = .{ .window_0 = true, .window_1 = false, .object_window = false };
const both_windows: Enabled = .{ .window_0 = true, .window_1 = true, .object_window = false };

fn withLayers(window_0: u6, window_1: u6, outside: u6) Windows {
    var windows: Windows = .powerOn();
    windows.writeLayersInside(@as(u16, window_1) << 8 | window_0, 0xFFFF);
    windows.writeLayersOutside(outside, 0xFFFF);
    return windows;
}

fn layersOfLine(windows: *Windows, line: usize, enabled: Enabled) [columns_per_line]Layers {
    var layers: [columns_per_line]Layers = undefined;
    windows.lineBegins(line);
    for (&layers, 0..) |*here, x| {
        windows.columnBegins(x);
        here.* = windows.layersHere(enabled, false);
    }
    return layers;
}

fn expectWindow0Columns(expected_open: []const [2]usize, windows: *Windows, line: usize) !void {
    const layers = layersOfLine(windows, line, only_window_0);
    for (layers, 0..) |here, x| {
        var is_expected = false;
        for (expected_open) |range| is_expected = is_expected or (x >= range[0] and x < range[1]);
        try expectEqual(.{ x, is_expected }, .{ x, here == windows.layers_inside.window_0 });
    }
}

fn window0LinesOfFrame(windows: *Windows) [lines_per_frame]bool {
    var is_open: [lines_per_frame]bool = undefined;
    for (&is_open, 0..) |*open, line| open.* = layersOfLine(windows, line, only_window_0)[0] == windows.layers_inside.window_0;
    return is_open;
}

fn expectWindow0Lines(expected_open: []const [2]usize, windows: *Windows) !void {
    for (window0LinesOfFrame(windows), 0..) |is_open, line| {
        var is_expected = false;
        for (expected_open) |range| is_expected = is_expected or (line >= range[0] and line < range[1]);
        try expectEqual(.{ line, is_expected }, .{ line, is_open });
    }
}

test "with no window enabled every layer shows, whatever the registers hold" {
    var windows = withLayers(0, 0, 0);
    windows.horizontal[0].write(0x00F0, 0xFFFF);
    windows.vertical[0].write(0x00A0, 0xFFFF);

    for (layersOfLine(&windows, 0, .{ .window_0 = false, .window_1 = false, .object_window = false })) |here| try expectEqual(Layers.all, here);
}

test "a window is open from its left column up to its right one, on the lines from its top up to its bottom" {
    var windows = withLayers(0x3F, 0, 0);
    windows.horizontal[0].write(0x0A14, 0xFFFF);
    windows.vertical[0].write(0x0508, 0xFFFF);

    for (0..lines_per_frame) |line| {
        const expected: []const [2]usize = if (line >= 5 and line < 8) &.{.{ 10, 20 }} else &.{};
        try expectWindow0Columns(expected, &windows, line);
    }
}

test "outside every enabled window the outside layers show, and with only the object window enabled they show everywhere" {
    var windows = withLayers(0x01, 0x02, 0x04);
    windows.horizontal[0].write(0x0A14, 0xFFFF);
    windows.vertical[0].write(0x00E4, 0xFFFF);

    const layers = layersOfLine(&windows, 0, only_window_0);
    try expectEqual(.{ 0x04, 0x01, 0x04 }, .{ @backingInt(layers[9]), @backingInt(layers[10]), @backingInt(layers[20]) });
    for (layersOfLine(&windows, 1, .{ .window_0 = false, .window_1 = false, .object_window = true })) |here| try expectEqual(0x04, @backingInt(here));
}

test "window 0 is in front of window 1, and a window that is not enabled gives way" {
    var windows = withLayers(0x01, 0x02, 0x04);
    windows.horizontal[0].write(0x0A14, 0xFFFF);
    windows.horizontal[1].write(0x0F19, 0xFFFF);
    windows.vertical[0].write(0x00E4, 0xFFFF);
    windows.vertical[1].write(0x0002, 0xFFFF);

    const both = layersOfLine(&windows, 0, both_windows);
    try expectEqual(.{ 0x01, 0x01, 0x02, 0x02, 0x04 }, .{ @backingInt(both[10]), @backingInt(both[19]), @backingInt(both[20]), @backingInt(both[24]), @backingInt(both[25]) });
    const only_1 = layersOfLine(&windows, 1, .{ .window_0 = false, .window_1 = true, .object_window = false });
    try expectEqual(.{ 0x04, 0x02, 0x02, 0x04 }, .{ @backingInt(only_1[14]), @backingInt(only_1[15]), @backingInt(only_1[24]), @backingInt(only_1[25]) });
    const below_window_1 = layersOfLine(&windows, 2, both_windows);
    try expectEqual(.{ 0x04, 0x01, 0x01, 0x04 }, .{ @backingInt(below_window_1[9]), @backingInt(below_window_1[10]), @backingInt(below_window_1[19]), @backingInt(below_window_1[24]) });
    const only_0 = layersOfLine(&windows, 3, only_window_0);
    try expectEqual(.{ 0x04, 0x01, 0x01, 0x04 }, .{ @backingInt(only_0[9]), @backingInt(only_0[10]), @backingInt(only_0[19]), @backingInt(only_0[20]) });
}

// GBATEK, "LCD I/O Window Feature".
test "the object window is behind both windows and in front of outside, where it is enabled and a pixel is marked" {
    var windows = withLayers(0x01, 0x02, 0x04);
    windows.writeLayersOutside(0x0800, 0xFF00);
    windows.horizontal[0].write(0x0001, 0xFFFF);
    windows.horizontal[1].write(0x0102, 0xFFFF);
    windows.vertical[0].write(0x00E4, 0xFFFF);
    windows.vertical[1].write(0x00E4, 0xFFFF);
    windows.lineBegins(0);

    const every_window: Enabled = .{ .window_0 = true, .window_1 = true, .object_window = true };
    for ([3]u6{ 0x01, 0x02, 0x08 }, 0..) |layers, x| {
        windows.columnBegins(x);
        try expectEqual(layers, @backingInt(windows.layersHere(every_window, true)));
    }
    try expectEqual(0x04, @backingInt(windows.layersHere(every_window, false)));
    try expectEqual(0x04, @backingInt(windows.layersHere(both_windows, true)));
    try expectEqual(0x08, @backingInt(windows.layersHere(.{ .window_0 = false, .window_1 = false, .object_window = true }, true)));
    try expectEqual(Layers.all, windows.layersHere(.{ .window_0 = false, .window_1 = false, .object_window = false }, true));
}

test "a window whose two bounds are equal on either axis is never open" {
    var windows = withLayers(0x3F, 0, 0);
    windows.horizontal[0].write(0x0A0A, 0xFFFF);
    windows.vertical[0].write(0x00E4, 0xFFFF);
    try expectWindow0Columns(&.{}, &windows, 0);

    windows = withLayers(0x3F, 0, 0);
    windows.horizontal[0].write(0x00F0, 0xFFFF);
    windows.vertical[0].write(0x0505, 0xFFFF);
    try expectWindow0Lines(&.{}, &windows);
}

// NanoBoyAdvance, "src/nba/src/hw/ppu/window.cc".
test "a window whose left is past its right is open from its left to the end of a line and on to its right on the next" {
    var windows = withLayers(0x3F, 0, 0);
    windows.horizontal[0].write(0xC820, 0xFFFF);
    windows.vertical[0].write(0x00E4, 0xFFFF);

    try expectWindow0Columns(&.{.{ 200, columns_per_line }}, &windows, 0);
    try expectWindow0Columns(&.{ .{ 0, 32 }, .{ 200, columns_per_line } }, &windows, 1);
}

test "a column past 255 reaches no bound" {
    var windows = withLayers(0x3F, 0, 0);
    windows.vertical[0].write(0x00E4, 0xFFFF);
    windows.horizontal[0].write(0x0AFF, 0xFFFF);

    try expectWindow0Columns(&.{.{ 10, 255 }}, &windows, 0);
    try expectWindow0Columns(&.{.{ 10, 255 }}, &windows, 1);
}

test "a window whose top is past its bottom is open from its top to the end of a frame and on to its bottom in the next" {
    var windows = withLayers(0x3F, 0, 0);
    windows.horizontal[0].write(0x00F0, 0xFFFF);
    windows.vertical[0].write(0xC80A, 0xFFFF);

    try expectWindow0Lines(&.{.{ 200, lines_per_frame }}, &windows);
    try expectWindow0Lines(&.{ .{ 0, 10 }, .{ 200, lines_per_frame } }, &windows);
}

// mGBA suite, video test "Window offscreen reset".
test "a window whose bottom is past the last line stays open through every later frame, and one whose top is never opens" {
    var windows = withLayers(0x3F, 0, 0);
    windows.horizontal[0].write(0x00F0, 0xFFFF);
    windows.vertical[0].write(0x50E4, 0xFFFF);

    try expectWindow0Lines(&.{.{ 80, lines_per_frame }}, &windows);
    try expectWindow0Lines(&.{.{ 0, lines_per_frame }}, &windows);

    windows.vertical[0].write(0xE450, 0xFFFF);
    try expectWindow0Lines(&.{.{ 0, 80 }}, &windows);
    try expectWindow0Lines(&.{}, &windows);
}

test "a bound written after the counter passed it waits for the counter to come round" {
    var windows = withLayers(0x3F, 0, 0);
    windows.horizontal[0].write(0x0A14, 0xFFFF);
    windows.vertical[0].write(0x00E4, 0xFFFF);
    windows.lineBegins(0);
    for (0..15) |x| windows.columnBegins(x);

    windows.horizontal[0].write(0x000C, 0x00FF);
    for (15..columns_per_line) |x| {
        windows.columnBegins(x);
        try expectEqual(Layers.all, windows.layersHere(only_window_0, false));
    }
    try expectWindow0Columns(&.{.{ 0, 12 }}, &windows, 1);
    try expectWindow0Columns(&.{.{ 10, 12 }}, &windows, 2);
}

// GBATEK, "LCD I/O Window Feature".
test "a bounds register holds the start in its high byte and the end in its low byte, written by lane" {
    var windows: Windows = .powerOn();

    windows.horizontal[1].write(0x1234, 0xFFFF);
    try expectEqual(.{ 0x12, 0x34 }, .{ windows.horizontal[1].bounds.start, windows.horizontal[1].bounds.end });
    windows.horizontal[1].write(0xABCD, 0xFF00);
    try expectEqual(.{ 0xAB, 0x34 }, .{ windows.horizontal[1].bounds.start, windows.horizontal[1].bounds.end });
    windows.vertical[1].write(0xABCD, 0x00FF);
    try expectEqual(.{ 0x00, 0xCD }, .{ windows.vertical[1].bounds.start, windows.vertical[1].bounds.end });
    try expectEqual(Span.power_on, windows.horizontal[0]);
}

// GBATEK, "LCD I/O Window Feature".
test "the layer registers keep six bits a byte, window 0 and outside in the low bytes" {
    var windows: Windows = .powerOn();

    windows.writeLayersInside(0xFFFF, 0xFFFF);
    windows.writeLayersOutside(0xFFFF, 0xFFFF);
    try expectEqual(.{ 0x3F3F, 0x3F3F }, .{ @backingInt(windows.layers_inside), @backingInt(windows.layers_outside) });

    windows.writeLayersInside(0x2100, 0xFF00);
    windows.writeLayersOutside(0x0012, 0x00FF);
    try expectEqual(.{ 0x3F, 0x21 }, .{ @backingInt(windows.layers_inside.window_0), @backingInt(windows.layers_inside.window_1) });
    try expectEqual(.{ 0x12, 0x3F }, .{ @backingInt(windows.layers_outside.outside), @backingInt(windows.layers_outside.object_window) });
    try expectEqual(Layers{ .backgrounds = 0x2, .objects = true, .colour_effects = false }, windows.layers_outside.outside);
}
