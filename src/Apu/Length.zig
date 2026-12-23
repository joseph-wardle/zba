const std = @import("std");
const Length = @This();

steps_left: u9,
counted: bool,

pub fn powerOn() Length {
    return .{ .steps_left = 0, .counted = false };
}

pub fn write(length: *Length, longest: u9, value: u8) void {
    length.steps_left = longest - value;
}

pub fn restart(length: *Length, longest: u9) void {
    if (length.steps_left == 0) length.steps_left = longest;
}

pub fn stepRunsOut(length: *Length) bool {
    if (!length.counted or length.steps_left == 0) return false;
    length.steps_left -= 1;
    return length.steps_left == 0;
}

const expectEqual = std.testing.expectEqual;

test "a counted length written as n runs out on step longest − n and not again" {
    var length: Length = .powerOn();
    length.counted = true;

    length.write(64, 61);

    try expectEqual(.{ false, false, true, false }, .{ length.stepRunsOut(), length.stepRunsOut(), length.stepRunsOut(), length.stepRunsOut() });
}

test "a length not counted never runs out" {
    var length: Length = .powerOn();

    length.write(64, 63);

    try expectEqual(false, length.stepRunsOut());
}

test "a restart gives a length that has run out its longest, and leaves one that has not" {
    for ([_]struct { written: u8, steps_after: usize }{ .{ .written = 255, .steps_after = 256 }, .{ .written = 253, .steps_after = 2 } }) |row| {
        var length: Length = .powerOn();
        length.counted = true;
        length.write(256, row.written);
        _ = length.stepRunsOut();

        length.restart(256);

        for (1..row.steps_after) |_| try expectEqual(false, length.stepRunsOut());
        try expectEqual(true, length.stepRunsOut());
    }
}
