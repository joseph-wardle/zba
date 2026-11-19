const Access = @import("../Cpu.zig").Access;
const RecordingBus = @This();

cycles: [8]Cycle = undefined,
count: usize = 0,

pub const Cycle = union(enum) {
    fetch: struct { address: u32, width: u16, access: Access },
    internal,
};

pub fn fetch(bus: *RecordingBus, comptime Word: type, address: u32, access: Access) Word {
    bus.record(.{ .fetch = .{ .address = address, .width = @bitSizeOf(Word), .access = access } });
    return @truncate(~address);
}

pub fn internal(bus: *RecordingBus) void {
    bus.record(.internal);
}

fn record(bus: *RecordingBus, cycle: Cycle) void {
    bus.cycles[bus.count] = cycle;
    bus.count += 1;
}

pub fn recorded(bus: *const RecordingBus) []const Cycle {
    return bus.cycles[0..bus.count];
}
