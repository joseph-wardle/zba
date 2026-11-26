const std = @import("std");
const Keypad = @This();

held: Keys,

pub const Keys = packed struct(u10) {
    a: bool = false,
    b: bool = false,
    select: bool = false,
    start: bool = false,
    right: bool = false,
    left: bool = false,
    up: bool = false,
    down: bool = false,
    r: bool = false,
    l: bool = false,
};

pub fn powerOn() Keypad {
    return .{ .held = .{} };
}

// GBATEK, "GBA Keypad Input".
pub fn input(keypad: *const Keypad) u16 {
    return ~@backingInt(keypad.held);
}

const expectEqual = std.testing.expectEqual;

test "with no key held the input register reads 0x03FF" {
    const keypad: Keypad = .powerOn();

    try expectEqual(0x03FF, keypad.input());
}

test "each held key clears its own bit of the input register" {
    const cases = [_]struct { Keys, u16 }{
        .{ .{ .a = true }, 0x03FE },
        .{ .{ .b = true }, 0x03FD },
        .{ .{ .select = true }, 0x03FB },
        .{ .{ .start = true }, 0x03F7 },
        .{ .{ .right = true }, 0x03EF },
        .{ .{ .left = true }, 0x03DF },
        .{ .{ .up = true }, 0x03BF },
        .{ .{ .down = true }, 0x037F },
        .{ .{ .r = true }, 0x02FF },
        .{ .{ .l = true }, 0x01FF },
    };
    for (cases) |case| {
        const held, const input_register = case;
        var keypad: Keypad = .powerOn();
        keypad.held = held;

        try expectEqual(input_register, keypad.input());
    }
}

test "keys held together clear all their bits" {
    var keypad: Keypad = .powerOn();
    keypad.held = .{ .a = true, .start = true, .l = true };

    try expectEqual(0x01F6, keypad.input());
}
