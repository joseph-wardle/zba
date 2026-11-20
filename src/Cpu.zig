const std = @import("std");
const Cpu = @This();
const Registers = @import("Cpu/Registers.zig");
const arm = @import("Cpu/arm.zig");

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
    bus.internal();
    bus.internal();
    cpu.jump(bus, 0);
    return cpu;
}

pub fn step(cpu: *Cpu, bus: anytype) void {
    const opcode = cpu.decoded;
    cpu.decoded = cpu.fetched;
    const fetch_address = cpu.registers.read(15) +% 4;
    cpu.registers.write(15, fetch_address);
    cpu.fetched = cpu.fetchOpcode(bus, fetch_address, cpu.next_fetch);
    cpu.next_fetch = .sequential;

    arm.execute(cpu, bus, opcode);
}

pub fn jump(cpu: *Cpu, bus: anytype, target: u32) void {
    cpu.decoded = cpu.fetchOpcode(bus, target, .nonsequential);
    cpu.fetched = cpu.fetchOpcode(bus, target +% 4, .sequential);
    cpu.registers.write(15, target +% 4);
}

pub const Exception = enum { undefined_instruction, software_interrupt };

// ARM DDI 0029G, 2.8.2.
pub fn enterException(cpu: *Cpu, bus: anytype, exception: Exception) void {
    const entry: struct { mode: Registers.ProgramStatus.Mode, vector: u32 } = switch (exception) {
        .undefined_instruction => .{ .mode = .undefined, .vector = 0x04 },
        .software_interrupt => .{ .mode = .supervisor, .vector = 0x08 },
    };
    const return_address = cpu.registers.read(15) -% 4;
    const interrupted = cpu.registers.cpsr;

    cpu.registers.cpsr.mode = entry.mode;
    cpu.registers.cpsr.thumb = false;
    cpu.registers.cpsr.irq_disabled = true;
    cpu.registers.writeSpsr(interrupted);
    cpu.registers.write(14, return_address);
    cpu.jump(bus, entry.vector);
}

fn fetchOpcode(cpu: *const Cpu, bus: anytype, address: u32, access: Access) u32 {
    if (cpu.registers.cpsr.thumb) @panic("Thumb state is not implemented");
    return bus.fetch(u32, address & ~@as(u32, 0b11), access);
}

const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const RecordingBus = @import("Cpu/RecordingBus.zig");

// ARM DDI 0029G, 2.10.
test "power-on enters Supervisor mode in ARM state with both interrupts disabled" {
    var bus: RecordingBus = .{};
    const cpu: Cpu = .powerOn(&bus);

    var expected: Registers = .power_on;
    expected.cpsr = .fromWord(0b110_10011);
    expected.write(15, 4);
    try expectEqual(expected, cpu.registers);
}

// ARM DDI 0029G, 3.10.
test "power-on spends two internal cycles, then fills the pipeline from addresses 0 and 4" {
    var bus: RecordingBus = .{};
    const cpu: Cpu = .powerOn(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .internal,
        .internal,
        .{ .fetch = .{ .address = 0, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 4, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(~@as(u32, 0), cpu.decoded);
    try expectEqual(~@as(u32, 4), cpu.fetched);
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029G, Figure 3-22.
test "the first step after power-on fetches sequentially from address 8" {
    var bus: RecordingBus = .{};
    var cpu: Cpu = .powerOn(&bus);
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 8, .width = 32, .access = .sequential } },
    }, bus.recorded()[4..]);
    try expectEqual(8, cpu.registers.read(15));
}

test "a pending nonsequential fetch type applies to one fetch only" {
    var bus: RecordingBus = .{};
    var cpu: Cpu = .powerOn(&bus);
    cpu.next_fetch = .nonsequential;
    cpu.step(&bus);
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x8, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0xC, .width = 32, .access = .sequential } },
    }, bus.recorded()[4..]);
}

test "an opcode is fetched from the word address while r15 keeps its low bits" {
    var bus: RecordingBus = .{};
    var cpu: Cpu = .powerOn(&bus);
    cpu.registers.write(15, 0x203);
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x204, .width = 32, .access = .sequential } },
    }, bus.recorded()[4..]);
    try expectEqual(0x207, cpu.registers.read(15));
}

test "the program counter wraps at the top of the address space" {
    var bus: RecordingBus = .{};
    var cpu: Cpu = .powerOn(&bus);
    cpu.registers.write(15, 0xFFFF_FFFC);
    cpu.step(&bus);

    try expectEqual(0, cpu.registers.read(15));
}
