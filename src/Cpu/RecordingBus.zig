const Access = @import("../Cpu.zig").Access;
const RecordingBus = @This();

read_data: []const u32 = &.{},
reads: usize = 0,
interrupt_requested_from_cycle: ?usize = null,
cycles: [8]Cycle = undefined,
count: usize = 0,

pub const Cycle = union(enum) {
    fetch: struct { address: u32, width: u16, access: Access },
    read: struct { address: u32, width: u16, access: Access },
    write: struct { address: u32, width: u16, access: Access, value: u32 },
    lock,
    unlock,
    internal,
};

pub fn fetch(bus: *RecordingBus, comptime Word: type, address: u32, access: Access) Word {
    bus.record(.{ .fetch = .{ .address = address, .width = @bitSizeOf(Word), .access = access } });
    return @truncate(~(address & ~@as(u32, @sizeOf(Word) - 1)));
}

pub fn read(bus: *RecordingBus, comptime Data: type, address: u32, access: Access) Data {
    bus.record(.{ .read = .{ .address = address, .width = @bitSizeOf(Data), .access = access } });
    defer bus.reads += 1;
    return @truncate(bus.read_data[bus.reads]);
}

pub fn write(bus: *RecordingBus, comptime Data: type, address: u32, access: Access, value: Data) void {
    bus.record(.{ .write = .{ .address = address, .width = @bitSizeOf(Data), .access = access, .value = value } });
}

pub fn lock(bus: *RecordingBus) void {
    bus.record(.lock);
}

pub fn unlock(bus: *RecordingBus) void {
    bus.record(.unlock);
}

pub fn internal(bus: *RecordingBus) void {
    bus.record(.internal);
}

pub fn interruptRequested(bus: *const RecordingBus) bool {
    return if (bus.interrupt_requested_from_cycle) |first| bus.count >= first else false;
}

fn record(bus: *RecordingBus, cycle: Cycle) void {
    bus.cycles[bus.count] = cycle;
    bus.count += 1;
}

pub fn recorded(bus: *const RecordingBus) []const Cycle {
    return bus.cycles[0..bus.count];
}
