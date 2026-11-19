const std = @import("std");

pub const Shift = enum(u2) { logical_left, logical_right, arithmetic_right, rotate_right };

pub const Shifted = struct { value: u32, carry: bool };

pub fn shift(kind: Shift, value: u32, amount: u8, carry_in: bool) Shifted {
    if (amount == 0) return .{ .value = value, .carry = carry_in };

    switch (kind) {
        .logical_left => {
            if (amount > 32) return .{ .value = 0, .carry = false };
            const window = @as(u64, value) << @intCast(amount);
            return .{ .value = @truncate(window), .carry = window >> 32 & 1 != 0 };
        },
        .logical_right => {
            if (amount > 32) return .{ .value = 0, .carry = false };
            const window = @as(u64, value) << 32 >> @intCast(amount);
            return .{ .value = @intCast(window >> 32), .carry = window >> 31 & 1 != 0 };
        },
        .arithmetic_right => {
            const sign_extended: i32 = @bitCast(value);
            const window = @as(i64, sign_extended) << 32 >> @intCast(@min(amount, 32));
            return .{ .value = @bitCast(@as(i32, @intCast(window >> 32))), .carry = window >> 31 & 1 != 0 };
        },
        .rotate_right => {
            const rotated = std.math.rotr(u32, value, amount);
            return .{ .value = rotated, .carry = rotated >> 31 != 0 };
        },
    }
}

pub fn shiftByEncodedAmount(kind: Shift, value: u32, amount: u5, carry_in: bool) Shifted {
    if (amount != 0) return shift(kind, value, amount, carry_in);

    return switch (kind) {
        .logical_left => .{ .value = value, .carry = carry_in },
        .logical_right, .arithmetic_right => shift(kind, value, 32, carry_in),
        .rotate_right => .{ .value = @as(u32, @intFromBool(carry_in)) << 31 | value >> 1, .carry = value & 1 != 0 },
    };
}

pub const Sum = struct { value: u32, carry: bool, overflow: bool };

pub fn add(a: u32, b: u32, carry_in: bool) Sum {
    const unsigned = @as(u64, a) + b + @intFromBool(carry_in);
    const signed = @as(i64, @as(i32, @bitCast(a))) + @as(i32, @bitCast(b)) + @intFromBool(carry_in);
    const value: u32 = @truncate(unsigned);
    return .{
        .value = value,
        .carry = unsigned != value,
        .overflow = signed != @as(i32, @bitCast(value)),
    };
}

const expectEqual = std.testing.expectEqual;

const all_shifts = [_]Shift{ .logical_left, .logical_right, .arithmetic_right, .rotate_right };

fn expectShifts(kind: Shift, value: u32, expected_by_amount: []const struct { u8, Shifted }) !void {
    for (expected_by_amount) |row| {
        try expectEqual(row[1], shift(kind, value, row[0], false));
        try expectEqual(row[1], shift(kind, value, row[0], true));
    }
}

// ARM DDI 0029E, 4.5.2.
test "a shift by zero leaves the value and the carry as they were" {
    for (all_shifts) |kind| {
        try expectEqual(Shifted{ .value = 0xA000_0005, .carry = false }, shift(kind, 0xA000_0005, 0, false));
        try expectEqual(Shifted{ .value = 0xA000_0005, .carry = true }, shift(kind, 0xA000_0005, 0, true));
    }
}

// ARM DDI 0029E, 4.5.2.
test "a logical shift left carries out the last bit shifted past bit 31, and nothing beyond 32 places" {
    try expectShifts(.logical_left, 0xA000_0005, &.{
        .{ 1, .{ .value = 0x4000_000A, .carry = true } },
        .{ 2, .{ .value = 0x8000_0014, .carry = false } },
        .{ 31, .{ .value = 0x8000_0000, .carry = false } },
        .{ 32, .{ .value = 0, .carry = true } },
        .{ 33, .{ .value = 0, .carry = false } },
        .{ 255, .{ .value = 0, .carry = false } },
    });
    try expectShifts(.logical_left, 0x0000_0002, &.{
        .{ 31, .{ .value = 0, .carry = true } },
        .{ 32, .{ .value = 0, .carry = false } },
    });
}

// ARM DDI 0029E, 4.5.2.
test "a logical shift right carries out the last bit shifted past bit 0, and nothing beyond 32 places" {
    try expectShifts(.logical_right, 0xA000_0005, &.{
        .{ 1, .{ .value = 0x5000_0002, .carry = true } },
        .{ 2, .{ .value = 0x2800_0001, .carry = false } },
        .{ 31, .{ .value = 1, .carry = false } },
        .{ 32, .{ .value = 0, .carry = true } },
        .{ 33, .{ .value = 0, .carry = false } },
        .{ 255, .{ .value = 0, .carry = false } },
    });
    try expectShifts(.logical_right, 0x4000_0000, &.{
        .{ 31, .{ .value = 0, .carry = true } },
        .{ 32, .{ .value = 0, .carry = false } },
    });
}

// ARM DDI 0029E, 4.5.2.
test "an arithmetic shift right fills with the sign, which is all that remains from 32 places on" {
    try expectShifts(.arithmetic_right, 0xA000_0005, &.{
        .{ 1, .{ .value = 0xD000_0002, .carry = true } },
        .{ 2, .{ .value = 0xE800_0001, .carry = false } },
        .{ 31, .{ .value = 0xFFFF_FFFF, .carry = false } },
        .{ 32, .{ .value = 0xFFFF_FFFF, .carry = true } },
        .{ 33, .{ .value = 0xFFFF_FFFF, .carry = true } },
        .{ 255, .{ .value = 0xFFFF_FFFF, .carry = true } },
    });
    try expectShifts(.arithmetic_right, 0x4000_0001, &.{
        .{ 1, .{ .value = 0x2000_0000, .carry = true } },
        .{ 31, .{ .value = 0, .carry = true } },
        .{ 32, .{ .value = 0, .carry = false } },
        .{ 33, .{ .value = 0, .carry = false } },
        .{ 255, .{ .value = 0, .carry = false } },
    });
}

// ARM DDI 0029E, 4.5.2.
test "a rotate right carries out bit 31 of the result and repeats every 32 places" {
    try expectShifts(.rotate_right, 0xA000_0005, &.{
        .{ 1, .{ .value = 0xD000_0002, .carry = true } },
        .{ 2, .{ .value = 0x6800_0001, .carry = false } },
        .{ 31, .{ .value = 0x4000_000B, .carry = false } },
        .{ 32, .{ .value = 0xA000_0005, .carry = true } },
        .{ 33, .{ .value = 0xD000_0002, .carry = true } },
        .{ 64, .{ .value = 0xA000_0005, .carry = true } },
        .{ 255, .{ .value = 0x4000_000B, .carry = false } },
    });
    try expectShifts(.rotate_right, 0x0000_0002, &.{
        .{ 32, .{ .value = 0x0000_0002, .carry = false } },
    });
}

// ARM DDI 0029E, 4.5.2.
test "a nonzero encoded amount is the number of places" {
    for (all_shifts) |kind| {
        for ([_]u5{ 1, 31 }) |amount| {
            try expectEqual(shift(kind, 0xA000_0005, amount, false), shiftByEncodedAmount(kind, 0xA000_0005, amount, true));
        }
    }
}

// ARM DDI 0029E, 4.5.2.
test "an encoded amount of zero leaves a logical shift left's value and carry as they were" {
    try expectEqual(Shifted{ .value = 0xA000_0005, .carry = false }, shiftByEncodedAmount(.logical_left, 0xA000_0005, 0, false));
    try expectEqual(Shifted{ .value = 0xA000_0005, .carry = true }, shiftByEncodedAmount(.logical_left, 0xA000_0005, 0, true));
}

// ARM DDI 0029E, 4.5.2.
test "an encoded amount of zero shifts right by 32 places" {
    for ([_]bool{ false, true }) |carry_in| {
        try expectEqual(Shifted{ .value = 0, .carry = true }, shiftByEncodedAmount(.logical_right, 0xA000_0005, 0, carry_in));
        try expectEqual(Shifted{ .value = 0, .carry = false }, shiftByEncodedAmount(.logical_right, 0x4000_0001, 0, carry_in));
        try expectEqual(Shifted{ .value = 0xFFFF_FFFF, .carry = true }, shiftByEncodedAmount(.arithmetic_right, 0xA000_0005, 0, carry_in));
        try expectEqual(Shifted{ .value = 0, .carry = false }, shiftByEncodedAmount(.arithmetic_right, 0x4000_0001, 0, carry_in));
    }
}

// ARM DDI 0029E, 4.5.2.
test "an encoded amount of zero rotates right one place through the carry" {
    try expectEqual(Shifted{ .value = 0x5000_0002, .carry = true }, shiftByEncodedAmount(.rotate_right, 0xA000_0005, 0, false));
    try expectEqual(Shifted{ .value = 0xD000_0002, .carry = true }, shiftByEncodedAmount(.rotate_right, 0xA000_0005, 0, true));
    try expectEqual(Shifted{ .value = 0x8000_0001, .carry = false }, shiftByEncodedAmount(.rotate_right, 0x0000_0002, 0, true));
}

test "a sum carries out of bit 31 and overflows when its sign is not the sign of the true total" {
    for ([_]struct { a: u32, b: u32, carry_in: bool, sum: Sum }{
        .{ .a = 1, .b = 1, .carry_in = false, .sum = .{ .value = 2, .carry = false, .overflow = false } },
        .{ .a = 1, .b = 1, .carry_in = true, .sum = .{ .value = 3, .carry = false, .overflow = false } },
        .{ .a = 0xFFFF_FFFF, .b = 1, .carry_in = false, .sum = .{ .value = 0, .carry = true, .overflow = false } },
        .{ .a = 0xFFFF_FFFF, .b = 0, .carry_in = true, .sum = .{ .value = 0, .carry = true, .overflow = false } },
        .{ .a = 0xFFFF_FFFF, .b = 0xFFFF_FFFF, .carry_in = true, .sum = .{ .value = 0xFFFF_FFFF, .carry = true, .overflow = false } },
        .{ .a = 0x7FFF_FFFF, .b = 1, .carry_in = false, .sum = .{ .value = 0x8000_0000, .carry = false, .overflow = true } },
        .{ .a = 0x7FFF_FFFF, .b = 0, .carry_in = true, .sum = .{ .value = 0x8000_0000, .carry = false, .overflow = true } },
        .{ .a = 0x8000_0000, .b = 0x8000_0000, .carry_in = false, .sum = .{ .value = 0, .carry = true, .overflow = true } },
        .{ .a = 0x8000_0000, .b = 0xFFFF_FFFF, .carry_in = false, .sum = .{ .value = 0x7FFF_FFFF, .carry = true, .overflow = true } },
        .{ .a = 0x8000_0000, .b = 0xFFFF_FFFF, .carry_in = true, .sum = .{ .value = 0x8000_0000, .carry = true, .overflow = false } },
    }) |row| {
        try expectEqual(row.sum, add(row.a, row.b, row.carry_in));
    }
}

test "adding the complement with a carry in subtracts, and the carry out means no borrow" {
    try expectEqual(Sum{ .value = 2, .carry = true, .overflow = false }, add(5, ~@as(u32, 3), true));
    try expectEqual(Sum{ .value = 0, .carry = true, .overflow = false }, add(5, ~@as(u32, 5), true));
    try expectEqual(Sum{ .value = 0xFFFF_FFFE, .carry = false, .overflow = false }, add(3, ~@as(u32, 5), true));
    try expectEqual(Sum{ .value = 0x7FFF_FFFF, .carry = true, .overflow = true }, add(0x8000_0000, ~@as(u32, 1), true));
    try expectEqual(Sum{ .value = 1, .carry = true, .overflow = false }, add(5, ~@as(u32, 3), false));
}
