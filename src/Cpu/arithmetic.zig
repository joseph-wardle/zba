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

pub fn wordAsLoaded(address: u32, datum: u32) u32 {
    return std.math.rotr(u32, datum, 8 * (address & 3));
}

pub fn halfwordAsLoaded(address: u32, datum: u16) u32 {
    return std.math.rotr(u32, datum, 8 * (address & 1));
}

pub fn signedHalfwordAsLoaded(address: u32, datum: u16) u32 {
    const halfword: i16 = @bitCast(datum);
    const places: u4 = if (address & 1 != 0) 8 else 0;
    return @bitCast(@as(i32, halfword >> places));
}

pub fn signExtended(byte: u8) u32 {
    return @bitCast(@as(i32, @as(i8, @bitCast(byte))));
}

pub const Signedness = enum(u1) { unsigned, signed };

pub const Product = struct { value: u32, carry: bool, cycles: u3 };

pub fn multiply(multiplicand: u32, multiplier: u32, addend: u32) Product {
    const array = multiplierArray(.signed, multiplicand, multiplier, addend);
    return .{
        .value = multiplicand *% multiplier +% addend,
        .carry = array.carries >> 31 & 1 != 0,
        .cycles = array.cycles,
    };
}

pub const LongProduct = struct { value: u64, carry: bool, cycles: u3 };

pub fn multiplyLong(signedness: Signedness, multiplicand: u32, multiplier: u32, addend: u64) LongProduct {
    const array = multiplierArray(signedness, multiplicand, multiplier, addend);
    const product: u64 = @bitCast(widen(signedness, multiplicand) *% widen(signedness, multiplier));
    return .{
        .value = product +% addend,
        .carry = array.carries >> (if (array.cycles == 4) 63 else 31) & 1 != 0,
        .cycles = array.cycles,
    };
}

fn widen(signedness: Signedness, value: u32) i64 {
    return switch (signedness) {
        .unsigned => value,
        .signed => @as(i32, @bitCast(value)),
    };
}

// The array is the one reconstructed in "Solving the Mystery of ARM7TDMI Multiply Carry Flag", bmchtech.github.io/post/multiply.
fn multiplierArray(signedness: Signedness, multiplicand: u32, multiplier: u32, addend: u64) struct { carries: u64, cycles: u3 } {
    const wide_multiplicand: u34 = @bitCast(@as(i34, @truncate(widen(signedness, multiplicand))));
    var remaining_multiplier: i34 = @truncate(widen(signedness, multiplier));

    const first_partial: u34 = if (multiplier & 1 != 0) ~wide_multiplicand else 0;
    var sum: u33 = @truncate(addend >> 1);
    var carries: u33 = @intCast(first_partial >> 1);
    var upper_addend: u30 = @intCast(addend >> 34);
    var retired_carries: u64 = first_partial & 1;
    var retired_count: u6 = 1;

    var cycles: u3 = 0;
    while (true) {
        for (0..4) |_| {
            const booth_digit: u3 = @truncate(@as(u34, @bitCast(remaining_multiplier)));
            const partial: u34, const negated: u1 = switch (booth_digit) {
                0b000, 0b111 => .{ 0, 0 },
                0b001, 0b010 => .{ wide_multiplicand, 0 },
                0b011 => .{ wide_multiplicand << 1, 0 },
                0b100 => .{ ~(wide_multiplicand << 1), 1 },
                0b101, 0b110 => .{ ~wide_multiplicand, 1 },
            };
            const row: u33 = @truncate(partial);
            const row_sum = sum ^ row ^ carries;
            const row_carries = @as(u34, (sum & row) | (row & carries) | (carries & sum)) << 1 | negated;

            retired_carries |= @as(u64, row_carries & 0b11) << retired_count;
            retired_count += 2;

            const sign_extension: u33 = (upper_addend & 1) + @intFromBool(carries >> 32 == 0) + @intFromBool(partial >> 33 == 0);
            sum = row_sum >> 2 | sign_extension << 31;
            carries = @as(u33, @intCast(row_carries >> 2)) | @as(u33, @intFromBool(upper_addend & 0b10 == 0)) << 32;
            upper_addend >>= 2;
            remaining_multiplier >>= 2;
        }
        cycles += 1;
        if (remaining_multiplier == 0 or remaining_multiplier == -1) break;
    }

    return .{ .carries = retired_carries | @as(u64, carries) << retired_count, .cycles = cycles };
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

// ARM DDI 0029E, 4.9.3.
test "a word loaded from an unaligned address is rotated so that the addressed byte is the lowest" {
    try expectEqual(0x4433_2211, wordAsLoaded(0x0300_0000, 0x4433_2211));
    try expectEqual(0x1144_3322, wordAsLoaded(0x0300_0001, 0x4433_2211));
    try expectEqual(0x2211_4433, wordAsLoaded(0x0300_0002, 0x4433_2211));
    try expectEqual(0x3322_1144, wordAsLoaded(0x0300_0003, 0x4433_2211));
    try expectEqual(0x1144_3322, wordAsLoaded(0xFFFF_FFFD, 0x4433_2211));
}

// ARM DDI 0029E, 4.10.4.
test "a halfword loaded from an even address is extended with zeros, or with its sign when signed" {
    for ([_]u32{ 0x0300_0000, 0x0300_0002 }) |address| {
        try expectEqual(0x0000_80F1, halfwordAsLoaded(address, 0x80F1));
        try expectEqual(0xFFFF_80F1, signedHalfwordAsLoaded(address, 0x80F1));
        try expectEqual(0x0000_7F81, signedHalfwordAsLoaded(address, 0x7F81));
    }
}

test "a halfword loaded from an odd address is rotated right eight places as a word" {
    try expectEqual(0xF100_0080, halfwordAsLoaded(0x0300_0001, 0x80F1));
    try expectEqual(0x8100_007F, halfwordAsLoaded(0x0300_0003, 0x7F81));
}

test "a signed halfword loaded from an odd address is the sign-extended high byte" {
    try expectEqual(0xFFFF_FF80, signedHalfwordAsLoaded(0x0300_0001, 0x80F1));
    try expectEqual(0x0000_007F, signedHalfwordAsLoaded(0x0300_0003, 0x7F81));
}

test "a byte is extended with its sign" {
    try expectEqual(0x0000_007F, signExtended(0x7F));
    try expectEqual(0xFFFF_FF80, signExtended(0x80));
}

// ARM DDI 0029E, 4.7.
test "a multiply keeps the low 32 bits of the product plus the addend" {
    try expectEqual(42, multiply(6, 7, 0).value);
    try expectEqual(47, multiply(6, 7, 5).value);
    try expectEqual(0xFFFF_FFFA, multiply(0xFFFF_FFFF, 6, 0).value);
    try expectEqual(1, multiply(0xFFFF_FFFF, 0xFFFF_FFFF, 0).value);
    try expectEqual(0, multiply(0x0001_0000, 0x0001_0000, 0).value);
    try expectEqual(0, multiply(0xFFFF_FFFF, 1, 1).value);
}

// ARM DDI 0029E, 4.8.
test "a long multiply reads its operands as unsigned or as two's complement and adds a 64-bit addend" {
    try expectEqual(0xFFFF_FFFE_0000_0001, multiplyLong(.unsigned, 0xFFFF_FFFF, 0xFFFF_FFFF, 0).value);
    try expectEqual(1, multiplyLong(.signed, 0xFFFF_FFFF, 0xFFFF_FFFF, 0).value);
    try expectEqual(0x0000_0001_FFFF_FFFE, multiplyLong(.unsigned, 0xFFFF_FFFF, 2, 0).value);
    try expectEqual(0xFFFF_FFFF_FFFF_FFFE, multiplyLong(.signed, 0xFFFF_FFFF, 2, 0).value);
    try expectEqual(0xFFFF_FFFF_FFFF_FFFE, multiplyLong(.signed, 2, 0xFFFF_FFFF, 0).value);
    try expectEqual(0x4000_0000_0000_0000, multiplyLong(.signed, 0x8000_0000, 0x8000_0000, 0).value);
    try expectEqual(0x0000_0001_0000_0006, multiplyLong(.unsigned, 2, 3, 0x0000_0001_0000_0000).value);
    try expectEqual(0xFFFF_FFFE_0000_0000, multiplyLong(.unsigned, 0xFFFF_FFFF, 0xFFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF).value);
    try expectEqual(0, multiplyLong(.signed, 0xFFFF_FFFF, 1, 1).value);
}

// ARM DDI 0029E, 4.7.3 and 4.8.3.
test "a multiply takes a cycle for each byte of the multiplier below the ones that only repeat zero, or the sign when signed" {
    for ([_]struct { multiplier: u32, signed: u3, unsigned: u3 }{
        .{ .multiplier = 0x0000_0000, .signed = 1, .unsigned = 1 },
        .{ .multiplier = 0x0000_00FF, .signed = 1, .unsigned = 1 },
        .{ .multiplier = 0x0000_0100, .signed = 2, .unsigned = 2 },
        .{ .multiplier = 0x0000_FFFF, .signed = 2, .unsigned = 2 },
        .{ .multiplier = 0x0001_0000, .signed = 3, .unsigned = 3 },
        .{ .multiplier = 0x00FF_FFFF, .signed = 3, .unsigned = 3 },
        .{ .multiplier = 0x0100_0000, .signed = 4, .unsigned = 4 },
        .{ .multiplier = 0x7FFF_FFFF, .signed = 4, .unsigned = 4 },
        .{ .multiplier = 0x8000_0000, .signed = 4, .unsigned = 4 },
        .{ .multiplier = 0xFEFF_FFFF, .signed = 4, .unsigned = 4 },
        .{ .multiplier = 0xFF00_0000, .signed = 3, .unsigned = 4 },
        .{ .multiplier = 0xFFFE_FFFF, .signed = 3, .unsigned = 4 },
        .{ .multiplier = 0xFFFF_0000, .signed = 2, .unsigned = 4 },
        .{ .multiplier = 0xFFFF_FEFF, .signed = 2, .unsigned = 4 },
        .{ .multiplier = 0xFFFF_FF00, .signed = 1, .unsigned = 4 },
        .{ .multiplier = 0xFFFF_FFFF, .signed = 1, .unsigned = 4 },
    }) |row| {
        try expectEqual(row.signed, multiply(0x1234_5678, row.multiplier, 0x9ABC_DEF0).cycles);
        try expectEqual(row.signed, multiplyLong(.signed, 0x1234_5678, row.multiplier, 0x9ABC_DEF0_1234_5678).cycles);
        try expectEqual(row.unsigned, multiplyLong(.unsigned, 0x1234_5678, row.multiplier, 0x9ABC_DEF0_1234_5678).cycles);
    }
}

// bmchtech.github.io/post/multiply.
test "a multiply takes its carry from bit 31 of the carries its multiplier array leaves" {
    for ([_]struct { multiplicand: u32, multiplier: u32, addend: u32, carry: bool }{
        .{ .multiplicand = 0x0000_0000, .multiplier = 0x0100_0000, .addend = 0x0000_0000, .carry = false },
        .{ .multiplicand = 0x0000_0000, .multiplier = 0x0100_0000, .addend = 0x0000_0001, .carry = false },
        .{ .multiplicand = 0x0000_0000, .multiplier = 0x7FFF_FFFF, .addend = 0x0000_0000, .carry = false },
        .{ .multiplicand = 0x0000_0000, .multiplier = 0x7FFF_FFFF, .addend = 0x0000_0001, .carry = false },
        .{ .multiplicand = 0x0000_0000, .multiplier = 0x8000_0000, .addend = 0x0000_0000, .carry = true },
        .{ .multiplicand = 0x0000_0000, .multiplier = 0xFFFF_FF00, .addend = 0x7FFF_FFFF, .carry = true },
        .{ .multiplicand = 0x0000_0000, .multiplier = 0xFFFF_FF00, .addend = 0xFFFF_FFFF, .carry = true },
        .{ .multiplicand = 0x0000_0000, .multiplier = 0xDEAD_BEEF, .addend = 0x0000_0000, .carry = false },
        .{ .multiplicand = 0x0000_0000, .multiplier = 0xDEAD_BEEF, .addend = 0x0000_0001, .carry = false },
        .{ .multiplicand = 0x8000_0000, .multiplier = 0x8000_0000, .addend = 0x0000_0000, .carry = true },
        .{ .multiplicand = 0xD418_ACA7, .multiplier = 0xFFDC_92AD, .addend = 0x0000_0000, .carry = true },
    }) |row| {
        try expectEqual(row.carry, multiply(row.multiplicand, row.multiplier, row.addend).carry);
    }
}

// bmchtech.github.io/post/multiply.
test "a long multiply takes its carry from bit 63 of the carries after four cycles, and from bit 31 after fewer" {
    for ([_]struct { signedness: Signedness, multiplicand: u32, multiplier: u32, addend: u64, carry: bool }{
        .{ .signedness = .signed, .multiplicand = 0x8000_0000, .multiplier = 0xAAAA_AAAA, .addend = 0x1234_5678_9ABC_DEF0, .carry = false },
        .{ .signedness = .signed, .multiplicand = 0x8000_0000, .multiplier = 0xAAAA_AAAA, .addend = 0x5555_5555_AAAA_AAAA, .carry = true },
        .{ .signedness = .signed, .multiplicand = 0x1234_5678, .multiplier = 0xFFFF_FF00, .addend = 0x1234_5678_9ABC_DEF0, .carry = false },
        .{ .signedness = .unsigned, .multiplicand = 0x0000_9A72, .multiplier = 0xFFFF_FF2C, .addend = 0x8908_4EF1_FFFF_780F, .carry = true },
        .{ .signedness = .unsigned, .multiplicand = 0x0006_B9DC, .multiplier = 0x76E8_CEA3, .addend = 0x1FAE_5826_FFFF_078B, .carry = true },
        .{ .signedness = .unsigned, .multiplicand = 0xFFFF_B307, .multiplier = 0x7088_0B71, .addend = 0xD273_C6C4_864C_21D9, .carry = false },
        .{ .signedness = .unsigned, .multiplicand = 0xFFFF_FF9E, .multiplier = 0x3727_5DE6, .addend = 0xFAAE_6C0C_0000_007B, .carry = true },
        .{ .signedness = .signed, .multiplicand = 0xB0E9_2127, .multiplier = 0x00B8_B7C1, .addend = 0x0000_84A3_CFB1_17BA, .carry = true },
        .{ .signedness = .unsigned, .multiplicand = 0xCDA8_F977, .multiplier = 0x0023_278C, .addend = 0xABE3_8D16_4E0D_9772, .carry = true },
    }) |row| {
        try expectEqual(row.carry, multiplyLong(row.signedness, row.multiplicand, row.multiplier, row.addend).carry);
    }
}
