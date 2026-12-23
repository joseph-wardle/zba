const std = @import("std");
const Keypad = @This();

held: Keys,
interrupt_control: InterruptControl,
was_requesting: bool,

// GBATEK, "GBA Keypad Input".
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

const InterruptControl = packed struct(u16) {
    selected: Keys,
    unused: u4,
    enabled: bool,
    condition: enum(u1) { any_selected, all_selected },
};

pub fn powerOn() Keypad {
    return .{ .held = .{}, .interrupt_control = @fromBackingInt(0), .was_requesting = false };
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

pub fn tick(keypad: *Keypad) bool {
    const newly_requesting = keypad.requests() and !keypad.was_requesting;
    keypad.was_requesting = keypad.requests();
    return newly_requesting;
}

pub fn requests(keypad: *const Keypad) bool {
    const held = @backingInt(keypad.held);
    const selected = @backingInt(keypad.interrupt_control.selected);
    return keypad.interrupt_control.enabled and switch (keypad.interrupt_control.condition) {
        .any_selected => held & selected != 0,
        .all_selected => held & selected == selected,
    };
}

const expectEqual = std.testing.expectEqual;

fn raisedWith(control_written: u16, held: Keys) bool {
    var keypad: Keypad = .powerOn();
    keypad.held = held;
    keypad.writeControl(control_written, 0xFFFF);
    return keypad.tick();
}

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

test "the control register reads back its unused bits as zero" {
    var keypad: Keypad = .powerOn();

    keypad.writeControl(0xFFFF, 0xFFFF);

    try expectEqual(0xC3FF, keypad.control());
}

test "a control write changes only the lanes in its mask" {
    var keypad: Keypad = .powerOn();
    keypad.writeControl(0x4003, 0xFFFF);

    keypad.writeControl(0xFFFF, 0xFF00);
    try expectEqual(0xC303, keypad.control());
    keypad.writeControl(0x0080, 0x00FF);
    try expectEqual(0xC380, keypad.control());
}

test "with bit 15 clear the interrupt is raised by any selected key held" {
    try expectEqual(true, raisedWith(0x4003, .{ .a = true }));
    try expectEqual(false, raisedWith(0x4003, .{ .select = true }));
}

test "with bit 15 set the interrupt is raised by every selected key held, whatever else is held" {
    try expectEqual(true, raisedWith(0xC003, .{ .a = true, .b = true }));
    try expectEqual(true, raisedWith(0xC003, .{ .a = true, .b = true, .up = true }));
    try expectEqual(false, raisedWith(0xC003, .{ .a = true }));
}

// DenSinH/AGSTests, "interrupts".
test "with no key selected the interrupt is raised with bit 15 set and never with it clear" {
    try expectEqual(true, raisedWith(0xC000, .{}));
    try expectEqual(false, raisedWith(0x4000, .{ .a = true }));
}

test "no interrupt is raised with bit 14 clear" {
    try expectEqual(false, raisedWith(0x0001, .{ .a = true }));
    try expectEqual(false, raisedWith(0x8001, .{ .a = true }));
}

test "the keypad requests for as long as its condition is met, whether or not a tick has passed" {
    var keypad: Keypad = .powerOn();
    keypad.writeControl(0x4001, 0xFFFF);
    try expectEqual(false, keypad.requests());

    keypad.held = .{ .a = true };
    try expectEqual(true, keypad.requests());
    _ = keypad.tick();

    try expectEqual(true, keypad.requests());
}

test "the interrupt is raised as its condition becomes met, and not again until the condition has lapsed" {
    const cases = [_]struct { bool, bool }{
        .{ false, false },
        .{ true, true },
        .{ true, false },
        .{ false, false },
        .{ true, true },
        .{ true, false },
    };
    var keypad: Keypad = .powerOn();
    keypad.writeControl(0x4001, 0xFFFF);

    for (cases) |case| {
        const a_held, const raised = case;
        keypad.held = .{ .a = a_held };

        try expectEqual(raised, keypad.tick());
    }
}
