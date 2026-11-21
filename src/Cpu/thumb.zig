const std = @import("std");
const Cpu = @import("../Cpu.zig");

pub fn execute(cpu: *Cpu, bus: anytype, opcode: u16) void {
    switch (decode(opcode)) {
        .branch_exchange => |instruction| branchExchange(cpu, bus, instruction),
        .not_implemented => std.debug.panic("Thumb encoding 0x{x:0>4} is not implemented", .{opcode}),
    }
}

const Instruction = union(enum) {
    branch_exchange: BranchExchange,
    not_implemented,
};

fn decode(opcode: u16) Instruction {
    switch (@as(u5, @truncate(opcode >> 11))) {
        0b01000 => {
            if (opcode & 0xFF00 == 0x4700) return .{ .branch_exchange = @fromBackingInt(opcode) };
            return .not_implemented;
        },
        else => return .not_implemented,
    }
}

const BranchExchange = packed struct(u16) {
    ignored_low: u3,
    register: u4,
    ignored_high: u1,
    format: u8,
};

// ARM DDI 0029E, 5.5.3.
fn branchExchange(cpu: *Cpu, bus: anytype, instruction: BranchExchange) void {
    const target = cpu.registers.read(instruction.register);
    cpu.registers.cpsr.thumb = target & 1 != 0;
    cpu.jump(bus, target);
}

const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const RecordingBus = @import("RecordingBus.zig");

fn aboutToExecute(opcode: u16, address: u32) Cpu {
    var cpu: Cpu = .{
        .registers = .power_on,
        .decoded = opcode,
        .decoded_is_interruptible = true,
        .fetched = @as(u16, @truncate(~(address +% 2))),
        .next_fetch = .sequential,
    };
    cpu.registers.cpsr.thumb = true;
    cpu.registers.write(15, address +% 2);
    return cpu;
}

const InstructionClass = std.meta.Tag(Instruction);

const classes_by_bits_15_to_8 = [_]struct { *const [8]u8, InstructionClass }{
    .{ "01000111", .branch_exchange },
};

fn selects(pattern: *const [8]u8, bits: u8) bool {
    for (pattern, 0..) |mark, index| {
        const bit: u8 = if (bits >> @intCast(7 - index) & 1 == 1) '1' else '0';
        if (mark != 'x' and mark != bit) return false;
    }
    return true;
}

// ARM DDI 0029E, Figure 5-1.
test "every encoding decodes to the first class whose pattern selects it, or to none" {
    for (0..0x100) |index| {
        const bits: u8 = @intCast(index);
        const opcode = @as(u16, bits) << 8;

        const expected: InstructionClass = for (classes_by_bits_15_to_8) |class| {
            if (selects(class[0], bits)) break class[1];
        } else .not_implemented;
        try expectEqual(expected, @as(InstructionClass, decode(opcode)));
    }
}

const bx_r0: u16 = 0x4700;
const bx_r14: u16 = 0x4770;
const bx_pc: u16 = 0x4778;
const bx_r0_with_ignored_bits_set: u16 = 0x4787;

// ARM DDI 0029G, Table 6-3.
test "a branch and exchange to an even address enters ARM state and refills the pipeline with words" {
    var cpu = aboutToExecute(bx_r0, 0x100);
    cpu.registers.cpsr = .fromWord(0x6000_00B3);
    cpu.registers.write(0, 0x200);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x6000_0093, @backingInt(cpu.registers.cpsr));
    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
        .{ .fetch = .{ .address = 0x200, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x204, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x204, cpu.registers.read(15));
    try expectEqual(0, cpu.registers.read(14));
}

test "a branch and exchange to an odd address stays in Thumb state and goes to the address less bit 0" {
    var cpu = aboutToExecute(bx_r0, 0x100);
    cpu.registers.write(0, 0x201);
    const cpsr_before = cpu.registers.cpsr;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(cpsr_before, cpu.registers.cpsr);
    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
        .{ .fetch = .{ .address = 0x200, .width = 16, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x202, .width = 16, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x202, cpu.registers.read(15));
}

test "a branch and exchange takes its target from a high register" {
    var cpu = aboutToExecute(bx_r14, 0x100);
    cpu.registers.write(6, 0x301);
    cpu.registers.write(14, 0x201);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x200, bus.recorded()[1].fetch.address);
}

test "a branch and exchange through r15 enters ARM state two instructions ahead, keeping bit 1 in r15" {
    var cpu = aboutToExecute(bx_pc, 0x102);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x106, .width = 16, .access = .sequential } },
        .{ .fetch = .{ .address = 0x104, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(false, cpu.registers.cpsr.thumb);
    try expectEqual(0x10A, cpu.registers.read(15));
}

test "a branch and exchange ignores bit 7 and bits 2 to 0" {
    var cpu = aboutToExecute(bx_r0_with_ignored_bits_set, 0x100);
    cpu.registers.write(0, 0x200);
    cpu.registers.write(7, 0x300);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x200, bus.recorded()[1].fetch.address);
    try expectEqual(0, cpu.registers.read(14));
}
