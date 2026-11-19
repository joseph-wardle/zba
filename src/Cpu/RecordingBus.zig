const Access = @import("../Cpu.zig").Access;
const RecordingBus = @This();

cycles: [8]Cycle = undefined,
count: usize = 0,

pub const Cycle = struct { address: u32, width: u16, access: Access };

pub fn fetch(bus: *RecordingBus, comptime Word: type, address: u32, access: Access) Word {
    bus.cycles[bus.count] = .{ .address = address, .width = @bitSizeOf(Word), .access = access };
    bus.count += 1;
    return @truncate(~address);
}

pub fn recorded(bus: *const RecordingBus) []const Cycle {
    return bus.cycles[0..bus.count];
}
