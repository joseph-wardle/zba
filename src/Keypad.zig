const std = @import("std");
const Keypad = @This();

held: Keys,
interrupt_control: InterruptControl,
condition_met: bool,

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

// GBATEK, "GBA Keypad Input".
const InterruptControl = packed struct(u16) {
    selected: Keys,
    unused: u4,
    enabled: bool,
    condition: enum(u1) { any_selected, all_selected },
};

pub fn powerOn() Keypad {
    return .{ .held = .{}, .interrupt_control = @fromBackingInt(0), .condition_met = false };
}

pub fn input(keypad: *const Keypad) u16 {
    return ~@backingInt(keypad.held);
}

pub fn control(keypad: *const Keypad) u16 {
    return @backingInt(keypad.interrupt_control);
}

pub fn writeControl(keypad: *Keypad, value: u16, mask: u16) void {
    keypad.interrupt_control = @fromBackingInt((@backingInt(keypad.interrupt_control) & ~mask) | (value & mask));
    keypad.interrupt_control.unused = 0;
}

// DenSinH/AGSTests, "interrupts": a write that makes the condition met raises the interrupt with no key changing.
pub fn tick(keypad: *Keypad) bool {
    const was_met = keypad.condition_met;
    const held = @backingInt(keypad.held);
    const selected = @backingInt(keypad.interrupt_control.selected);
    keypad.condition_met = keypad.interrupt_control.enabled and switch (keypad.interrupt_control.condition) {
        .any_selected => held & selected != 0,
        .all_selected => held & selected == selected,
    };
    return keypad.condition_met and !was_met;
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

fn raisedWith(control_written: u16, held: Keys) bool {
    var keypad: Keypad = .powerOn();
    keypad.held = held;
    keypad.writeControl(control_written, 0xFFFF);
    return keypad.tick();
}

test "the control register reads back all but bits 10 to 13, a write changing only the lanes in the mask" {
    var keypad: Keypad = .powerOn();

    keypad.writeControl(0xFFFF, 0xFFFF);
    try expectEqual(0xC3FF, keypad.control());

    keypad.writeControl(0x0000, 0x00FF);
    try expectEqual(0xC300, keypad.control());
}

test "with bit 15 clear the interrupt is raised by any selected key held" {
    try expectEqual(true, raisedWith(0x4003, .{ .a = true }));
    try expectEqual(false, raisedWith(0x4003, .{ .select = true }));
    try expectEqual(false, raisedWith(0x4000, .{ .a = true }));
}

test "with bit 15 set the interrupt is raised by every selected key held, whatever else is held" {
    try expectEqual(true, raisedWith(0xC003, .{ .a = true, .b = true }));
    try expectEqual(true, raisedWith(0xC003, .{ .a = true, .b = true, .up = true }));
    try expectEqual(false, raisedWith(0xC003, .{ .a = true }));
    try expectEqual(true, raisedWith(0xC000, .{}));
}

test "no interrupt is raised with bit 14 clear" {
    try expectEqual(false, raisedWith(0x0001, .{ .a = true }));
    try expectEqual(false, raisedWith(0x8001, .{ .a = true }));
}

test "the interrupt is raised as its condition becomes met, and not again until the condition has lapsed" {
    var keypad: Keypad = .powerOn();
    keypad.writeControl(0x4001, 0xFFFF);
    var raised: [6]bool = undefined;

    for (&raised, [6]bool{ false, true, true, false, true, true }) |*raised_this_cycle, a_held| {
        keypad.held = .{ .a = a_held };
        raised_this_cycle.* = keypad.tick();
    }

    try expectEqual([6]bool{ false, true, false, false, true, false }, raised);
}
