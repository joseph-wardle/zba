const std = @import("std");
const Access = @import("Cpu.zig").Access;
const Sources = @import("Interrupts.zig").Sources;
const Trace = @This();

records: []Record,
records_written: u64,

pub const Record = struct { cycle: u64, event: Event };

pub const Event = union(enum) {
    instruction: struct { address: u32, opcode: Opcode },
    interrupt_entered,
    bus_access: struct { by: Master, kind: Kind, address: u32, width: u8, value: u32, access: Access },
    interrupts_raised: Sources,
};

pub const Opcode = union(enum) { arm: u32, thumb: u16 };
pub const Master = union(enum) { cpu, transfer: u2 };
pub const Kind = enum { opcode_fetch, read, write };

pub fn init(records: []Record) Trace {
    std.debug.assert(records.len > 0);
    return .{ .records = records, .records_written = 0 };
}

pub fn record(trace: *Trace, cycle: u64, event: Event) void {
    trace.records[@intCast(trace.records_written % trace.records.len)] = .{ .cycle = cycle, .event = event };
    trace.records_written += 1;
}

pub fn written(trace: *const Trace) u64 {
    return trace.records_written;
}

pub fn count(trace: *const Trace) usize {
    return @intCast(@min(trace.records_written, trace.records.len));
}

pub fn at(trace: *const Trace, index: usize) Record {
    std.debug.assert(index < trace.count());
    return trace.records[@intCast((trace.records_written - trace.count() + index) % trace.records.len)];
}

const expectEqual = std.testing.expectEqual;

test "a trace holds its records oldest first" {
    var records: [4]Record = undefined;
    var trace: Trace = .init(&records);

    for (0..3) |cycle| trace.record(cycle, .interrupt_entered);

    try expectEqual(.{ 3, 3 }, .{ trace.count(), trace.written() });
    try expectEqual(.{ 0, 1, 2 }, .{ trace.at(0).cycle, trace.at(1).cycle, trace.at(2).cycle });
}

test "a full trace overwrites its oldest record" {
    var records: [2]Record = undefined;
    var trace: Trace = .init(&records);

    for (0..3) |cycle| trace.record(cycle, .interrupt_entered);

    try expectEqual(.{ 2, 3 }, .{ trace.count(), trace.written() });
    try expectEqual(.{ 1, 2 }, .{ trace.at(0).cycle, trace.at(1).cycle });
}
