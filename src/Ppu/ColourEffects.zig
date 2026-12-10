const std = @import("std");
const Ppu = @import("../Ppu.zig");
const Colour = Ppu.Colour;
const ColourEffects = @This();

control: Control,
mix_weights: Weights,
brightness_coefficient: u5,

pub const Layer = enum(u3) { background_0, background_1, background_2, background_3, objects, backdrop };

// GBATEK, "LCD I/O Color Special Effects".
pub const Control = packed struct(u16) {
    first_targets: u6,
    effect: enum(u2) { none, mix, brighten, darken },
    second_targets: u6,
    unused: u2,
};

pub const Weights = packed struct(u16) {
    front: u5,
    unused_bits_5_to_7: u3,
    behind: u5,
    unused_bits_13_to_15: u3,
};

pub const Effect = union(enum) { none, mix: Weights, brighten: u5, darken: u5 };

pub fn powerOn() ColourEffects {
    return .{ .control = @fromBackingInt(0), .mix_weights = @fromBackingInt(0), .brightness_coefficient = 0 };
}

// GBATEK, "LCD I/O Color Special Effects" and "LCD OBJ - OAM Attributes"; NanoBoyAdvance, "src/nba/src/hw/ppu/merge.cc", for a semi-transparent object mixing where a window turns the effects off.
pub fn effectOn(effects: *const ColourEffects, front: Layer, front_is_semi_transparent: bool, behind: Layer, window_allows_effects: bool) Effect {
    const control = effects.control;
    const front_is_first_target = control.first_targets >> @backingInt(front) & 1 != 0;
    const behind_is_second_target = control.second_targets >> @backingInt(behind) & 1 != 0;
    const can_mix = front != .backdrop and behind_is_second_target;
    if (front_is_semi_transparent and can_mix) return .{ .mix = effects.mix_weights };
    if (!window_allows_effects or !front_is_first_target) return .none;
    return switch (control.effect) {
        .none => .none,
        .mix => if (can_mix) .{ .mix = effects.mix_weights } else .none,
        .brighten => .{ .brighten = effects.brightness_coefficient },
        .darken => .{ .darken = effects.brightness_coefficient },
    };
}

pub fn mixed(front: Colour, behind: Colour, weights: Weights) Colour {
    return .{
        .red = mixedChannel(front.red, behind.red, weights),
        .green = mixedChannel(front.green, behind.green, weights),
        .blue = mixedChannel(front.blue, behind.blue, weights),
    };
}

fn mixedChannel(front: u5, behind: u5, weights: Weights) u5 {
    return @intCast(@min(31, (front * sixteenths(weights.front) + behind * sixteenths(weights.behind)) >> 4));
}

pub fn brightened(colour: Colour, coefficient: u5) Colour {
    return .{
        .red = colour.red + scaled(31 - colour.red, coefficient),
        .green = colour.green + scaled(31 - colour.green, coefficient),
        .blue = colour.blue + scaled(31 - colour.blue, coefficient),
    };
}

pub fn darkened(colour: Colour, coefficient: u5) Colour {
    return .{
        .red = colour.red - scaled(colour.red, coefficient),
        .green = colour.green - scaled(colour.green, coefficient),
        .blue = colour.blue - scaled(colour.blue, coefficient),
    };
}

fn scaled(channel: u5, coefficient: u5) u5 {
    return @intCast((channel * sixteenths(coefficient)) >> 4);
}

// GBATEK, "LCD I/O Color Special Effects": a coefficient above 16 counts as 16.
fn sixteenths(coefficient: u5) u16 {
    return @min(16, coefficient);
}

pub fn writeControl(effects: *ColourEffects, value: u16, mask: u16) void {
    effects.control = @fromBackingInt(merged(@backingInt(effects.control), value, mask & 0x3FFF));
}

pub fn writeMixWeights(effects: *ColourEffects, value: u16, mask: u16) void {
    effects.mix_weights = @fromBackingInt(merged(@backingInt(effects.mix_weights), value, mask & 0x1F1F));
}

pub fn writeBrightnessCoefficient(effects: *ColourEffects, value: u16, mask: u16) void {
    effects.brightness_coefficient = @truncate(merged(effects.brightness_coefficient, value, mask));
}

fn merged(old: u16, value: u16, mask: u16) u16 {
    return (old & ~mask) | (value & mask);
}

const expectEqual = std.testing.expectEqual;

const mix = 0x0040;
const brighten = 0x0080;
const darken = 0x00C0;
const every_first_target = 0x003F;
const every_second_target = 0x3F00;
const layers = std.enums.values(Layer);
const test_weights: Weights = @fromBackingInt(0x0A06);

fn firstTarget(layer: Layer) u16 {
    return @as(u16, 1) << @backingInt(layer);
}

fn secondTarget(layer: Layer) u16 {
    return @as(u16, 0x0100) << @backingInt(layer);
}

fn withControl(control: u16) ColourEffects {
    var effects: ColourEffects = .powerOn();
    effects.writeControl(control, 0xFFFF);
    effects.writeMixWeights(@backingInt(test_weights), 0xFFFF);
    effects.writeBrightnessCoefficient(7, 0xFFFF);
    return effects;
}

// GBATEK, "LCD I/O Color Special Effects".
test "two layers mix when the one in front is a first target and the one behind a second target" {
    for (layers[0..5]) |first| {
        for (layers) |second| {
            const effects = withControl(mix | firstTarget(first) | secondTarget(second));
            for (layers[0..5]) |front| {
                for (layers) |behind| {
                    const expected: Effect = if (front == first and behind == second) .{ .mix = test_weights } else .none;
                    try expectEqual(expected, effects.effectOn(front, false, behind, true));
                }
            }
        }
    }
}

// GBATEK, "LCD I/O Color Special Effects": "if only one target exists" there is no mixing; mGBA and Hades agree, and NanoBoyAdvance mixes the backdrop with itself.
test "the backdrop in front never mixes" {
    const effects = withControl(mix | every_first_target | every_second_target);

    try expectEqual(.none, effects.effectOn(.backdrop, false, .backdrop, true));
}

test "a first target in front is brightened or darkened by the brightness coefficient, whatever is behind" {
    for (layers) |first| {
        for (layers) |front| {
            const brightened_here: Effect = if (front == first) .{ .brighten = 7 } else .none;
            const darkened_here: Effect = if (front == first) .{ .darken = 7 } else .none;
            try expectEqual(brightened_here, withControl(brighten | firstTarget(first)).effectOn(front, false, .backdrop, true));
            try expectEqual(darkened_here, withControl(darken | firstTarget(first) | every_second_target).effectOn(front, false, .background_3, true));
        }
    }
}

test "with the effect off, or where a window does not allow effects, nothing is done" {
    try expectEqual(.none, withControl(every_first_target | every_second_target).effectOn(.background_0, false, .background_1, true));
    for ([_]u16{ mix, brighten, darken }) |effect| {
        try expectEqual(.none, withControl(effect | every_first_target | every_second_target).effectOn(.background_0, false, .background_1, false));
    }
}

// GBATEK, "LCD OBJ - OAM Attributes"; NanoBoyAdvance, "src/nba/src/hw/ppu/merge.cc", for the window.
test "a semi-transparent object mixes with a second target behind it, whatever the effect, the first targets and the window" {
    for ([_]u16{ 0, mix, brighten, darken }) |effect| {
        for ([_]u16{ 0, every_first_target }) |first_targets| {
            const effects = withControl(effect | first_targets | secondTarget(.background_1));
            try expectEqual(Effect{ .mix = test_weights }, effects.effectOn(.objects, true, .background_1, true));
            try expectEqual(Effect{ .mix = test_weights }, effects.effectOn(.objects, true, .background_1, false));
        }
    }
}

test "a semi-transparent object with no second target behind it is treated as any other object" {
    const effects = withControl(brighten | firstTarget(.objects) | secondTarget(.background_1));

    try expectEqual(Effect{ .brighten = 7 }, effects.effectOn(.objects, true, .background_0, true));
    try expectEqual(.none, effects.effectOn(.objects, true, .background_0, false));
}

fn rgb(red: u5, green: u5, blue: u5) Colour {
    return .{ .red = red, .green = green, .blue = blue };
}

// GBATEK, "LCD I/O Color Special Effects"; NanoBoyAdvance rounds to nearest instead.
test "a mixed channel is the two weighted in sixteenths and added, rounded down and held at 31" {
    try expectEqual(rgb(31, 6, 1), mixed(rgb(31, 10, 3), rgb(31, 5, 1), @fromBackingInt(0x0A06)));
    try expectEqual(rgb(31, 15, 4), mixed(rgb(31, 10, 3), rgb(31, 5, 1), @fromBackingInt(0x1010)));
    try expectEqual(rgb(0, 0, 0), mixed(rgb(31, 10, 3), rgb(31, 5, 1), @fromBackingInt(0x0000)));
}

test "brightening moves each channel towards 31, and darkening towards 0, by sixteenths of the way, rounded down" {
    try expectEqual(rgb(13, 19, 31), brightened(rgb(0, 10, 31), 7));
    try expectEqual(rgb(0, 6, 18), darkened(rgb(0, 10, 31), 7));
    try expectEqual(.{ rgb(0, 10, 31), rgb(0, 10, 31) }, .{ brightened(rgb(0, 10, 31), 0), darkened(rgb(0, 10, 31), 0) });
}

test "a coefficient above 16 counts as 16" {
    for ([_]u5{ 16, 17, 31 }) |coefficient| {
        try expectEqual(.{ Colour.white, Colour.black }, .{ brightened(rgb(0, 10, 31), coefficient), darkened(rgb(0, 10, 31), coefficient) });
    }
    try expectEqual(rgb(31, 10, 3), mixed(rgb(31, 10, 3), rgb(31, 5, 1), @fromBackingInt(0x001F)));
    try expectEqual(rgb(31, 5, 1), mixed(rgb(31, 10, 3), rgb(31, 5, 1), @fromBackingInt(0x1100)));
}

test "the brightness coefficient is the low five bits written, changing only the lanes in the mask" {
    var effects = withControl(brighten | every_first_target);

    effects.writeBrightnessCoefficient(0xFFE9, 0xFFFF);
    try expectEqual(Effect{ .brighten = 9 }, effects.effectOn(.background_0, false, .backdrop, true));
    effects.writeBrightnessCoefficient(0x0004, 0xFF00);
    try expectEqual(Effect{ .brighten = 9 }, effects.effectOn(.background_0, false, .backdrop, true));
}
