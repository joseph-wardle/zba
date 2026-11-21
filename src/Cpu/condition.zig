const std = @import("std");
const ProgramStatus = @import("Registers.zig").ProgramStatus;

pub const Condition = enum(u4) {
    equal,
    not_equal,
    unsigned_higher_or_same,
    unsigned_lower,
    negative,
    positive_or_zero,
    overflow,
    no_overflow,
    unsigned_higher,
    unsigned_lower_or_same,
    greater_or_equal,
    less_than,
    greater_than,
    less_than_or_equal,
    always,
    reserved,

    pub fn holds(condition: Condition, flags: ProgramStatus) bool {
        return switch (condition) {
            .equal => flags.zero,
            .not_equal => !flags.zero,
            .unsigned_higher_or_same => flags.carry,
            .unsigned_lower => !flags.carry,
            .negative => flags.negative,
            .positive_or_zero => !flags.negative,
            .overflow => flags.overflow,
            .no_overflow => !flags.overflow,
            .unsigned_higher => flags.carry and !flags.zero,
            .unsigned_lower_or_same => !flags.carry or flags.zero,
            .greater_or_equal => flags.negative == flags.overflow,
            .less_than => flags.negative != flags.overflow,
            .greater_than => !flags.zero and flags.negative == flags.overflow,
            .less_than_or_equal => flags.zero or flags.negative != flags.overflow,
            .always => true,
            .reserved => false,
        };
    }
};

const expectEqual = std.testing.expectEqual;

// ARM DDI 0029E, Table 4-2.
test "each documented condition holds for exactly the documented flag combinations" {
    const holds_for_nzcv_0000_to_1111 = [15]*const [16]u8{
        "....xxxx....xxxx",
        "xxxx....xxxx....",
        "..xx..xx..xx..xx",
        "xx..xx..xx..xx..",
        "........xxxxxxxx",
        "xxxxxxxx........",
        ".x.x.x.x.x.x.x.x",
        "x.x.x.x.x.x.x.x.",
        "..xx......xx....",
        "xx..xxxxxx..xxxx",
        "x.x.x.x..x.x.x.x",
        ".x.x.x.xx.x.x.x.",
        "x.x......x.x....",
        ".x.xxxxxx.x.xxxx",
        "xxxxxxxxxxxxxxxx",
    };

    for (holds_for_nzcv_0000_to_1111, 0..) |row, code| {
        const condition: Condition = @fromBackingInt(@as(u4, @intCast(code)));

        for (row, 0..) |mark, nzcv| {
            const flags: ProgramStatus = .fromWord(@as(u32, @intCast(nzcv)) << 28);
            try expectEqual(mark == 'x', condition.holds(flags));
        }
    }
}

test "the reserved condition holds for no flag combination" {
    for (0..16) |nzcv| {
        const flags: ProgramStatus = .fromWord(@as(u32, @intCast(nzcv)) << 28);
        try expectEqual(false, Condition.reserved.holds(flags));
    }
}
