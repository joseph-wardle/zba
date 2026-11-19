const std = @import("std");
const Cpu = @This();
const Registers = @import("Cpu/Registers.zig");

registers: Registers,
decoded: u32,
fetched: u32,
next_fetch: Access,

pub const Access = enum { nonsequential, sequential };

pub fn powerOn(bus: anytype) Cpu {
    var cpu: Cpu = .{
        .registers = .power_on,
        .decoded = undefined,
        .fetched = undefined,
        .next_fetch = .sequential,
    };
    cpu.registers.cpsr.mode = .supervisor;
    cpu.registers.cpsr.irq_disabled = true;
    cpu.registers.cpsr.fiq_disabled = true;
    cpu.jump(bus, 0);
    return cpu;
}

fn jump(cpu: *Cpu, bus: anytype, target: u32) void {
    cpu.decoded = bus.fetch(u32, target, .nonsequential);
    cpu.fetched = bus.fetch(u32, target +% 4, .sequential);
    cpu.registers.write(15, target +% 4);
}

const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;

const RecordingBus = struct {
    cycles: [8]Cycle = undefined,
    count: usize = 0,

    const Cycle = struct { address: u32, width: u16, access: Access };

    fn fetch(bus: *RecordingBus, comptime Word: type, address: u32, access: Access) Word {
        bus.cycles[bus.count] = .{ .address = address, .width = @bitSizeOf(Word), .access = access };
        bus.count += 1;
        return @truncate(~address);
    }

    fn recorded(bus: *const RecordingBus) []const Cycle {
        return bus.cycles[0..bus.count];
    }
};

// ARM DDI 0029G, 2.10.
test "power-on enters Supervisor mode in ARM state with both interrupts disabled" {
    var bus: RecordingBus = .{};
    const cpu: Cpu = .powerOn(&bus);

    var expected: Registers = .power_on;
    expected.cpsr = .fromWord(0b110_10011);
    expected.write(15, 4);
    try expectEqual(expected, cpu.registers);
}

// ARM DDI 0029G, Figure 3-22.
test "power-on fills the pipeline from addresses 0 and 4" {
    var bus: RecordingBus = .{};
    const cpu: Cpu = .powerOn(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .address = 0, .width = 32, .access = .nonsequential },
        .{ .address = 4, .width = 32, .access = .sequential },
    }, bus.recorded());
    try expectEqual(~@as(u32, 0), cpu.decoded);
    try expectEqual(~@as(u32, 4), cpu.fetched);
    try expectEqual(.sequential, cpu.next_fetch);
}
