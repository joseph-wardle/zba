const std = @import("std");
const Cpu = @import("../Cpu.zig");
const Condition = @import("condition.zig").Condition;

pub fn execute(cpu: *Cpu, bus: anytype, opcode: u16) void {
    switch (decode(opcode)) {
        .branch_exchange => |instruction| branchExchange(cpu, bus, instruction),
        .conditional_branch => |instruction| conditionalBranch(cpu, bus, instruction),
        .branch => |instruction| branch(cpu, bus, instruction),
        .long_branch_prefix => |instruction| longBranchPrefix(cpu, instruction),
        .long_branch_suffix => |instruction| longBranchSuffix(cpu, bus, instruction),
        .not_implemented => std.debug.panic("Thumb encoding 0x{x:0>4} is not implemented", .{opcode}),
    }
}

const Instruction = union(enum) {
    branch_exchange: BranchExchange,
    conditional_branch: ConditionalBranch,
    branch: Branch,
    long_branch_prefix: LongBranchPrefix,
    long_branch_suffix: LongBranchSuffix,
    not_implemented,
};

fn decode(opcode: u16) Instruction {
    switch (@as(u5, @truncate(opcode >> 11))) {
        0b01000 => {
            if (opcode & 0xFF00 == 0x4700) return .{ .branch_exchange = @fromBackingInt(opcode) };
            return .not_implemented;
        },
        0b11010, 0b11011 => {
            const instruction: ConditionalBranch = @fromBackingInt(opcode);
            return switch (instruction.condition) {
                .always, .reserved => .not_implemented,
                else => .{ .conditional_branch = instruction },
            };
        },
        0b11100 => return .{ .branch = @fromBackingInt(opcode) },
        0b11110 => return .{ .long_branch_prefix = @fromBackingInt(opcode) },
        0b11111 => return .{ .long_branch_suffix = @fromBackingInt(opcode) },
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

const ConditionalBranch = packed struct(u16) {
    offset: i8,
    condition: Condition,
    format: u4,
};

// ARM DDI 0029E, 5.16.
fn conditionalBranch(cpu: *Cpu, bus: anytype, instruction: ConditionalBranch) void {
    if (!instruction.condition.holds(cpu.registers.cpsr)) return;
    cpu.jump(bus, cpu.registers.read(15) +% @as(u32, @bitCast(@as(i32, instruction.offset) << 1)));
}

const Branch = packed struct(u16) {
    offset: i11,
    format: u5,
};

// ARM DDI 0029E, 5.18.
fn branch(cpu: *Cpu, bus: anytype, instruction: Branch) void {
    cpu.jump(bus, cpu.registers.read(15) +% @as(u32, @bitCast(@as(i32, instruction.offset) << 1)));
}

const LongBranchPrefix = packed struct(u16) {
    offset: i11,
    format: u5,
};

// ARM DDI 0029E, 5.19.
fn longBranchPrefix(cpu: *Cpu, instruction: LongBranchPrefix) void {
    cpu.registers.write(14, cpu.registers.read(15) +% @as(u32, @bitCast(@as(i32, instruction.offset) << 12)));
}

const LongBranchSuffix = packed struct(u16) {
    offset: u11,
    format: u5,
};

// ARM DDI 0029E, 5.19.
fn longBranchSuffix(cpu: *Cpu, bus: anytype, instruction: LongBranchSuffix) void {
    const return_address = cpu.registers.read(15) -% 2;
    const target = cpu.registers.read(14) +% (@as(u32, instruction.offset) << 1);
    cpu.registers.write(14, return_address | 1);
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
    .{ "1101111x", .not_implemented },
    .{ "1101xxxx", .conditional_branch },
    .{ "11100xxx", .branch },
    .{ "11110xxx", .long_branch_prefix },
    .{ "11111xxx", .long_branch_suffix },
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

fn expectBranchTarget(target: u32, branch_at: struct { opcode: u16, address: u32 }) !void {
    var cpu = aboutToExecute(branch_at.opcode, branch_at.address);
    cpu.registers.cpsr.zero = true;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(target, bus.recorded()[1].fetch.address);
}

const beq_0x120_from_0x100: u16 = 0xD00E;
const bcs_0x120_from_0x100: u16 = 0xD20E;

// ARM DDI 0029G, Table 6-1.
test "a conditional branch whose condition holds fetches once more, then refills the pipeline from its target" {
    var cpu = aboutToExecute(beq_0x120_from_0x100, 0x100);
    cpu.registers.cpsr.zero = true;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
        .{ .fetch = .{ .address = 0x120, .width = 16, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x122, .width = 16, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x122, cpu.registers.read(15));
    try expectEqual(0, cpu.registers.read(14));
}

// ARM DDI 0029E, 5.16.
test "a conditional branch whose condition fails takes one sequential fetch" {
    var cpu = aboutToExecute(bcs_0x120_from_0x100, 0x100);
    cpu.registers.cpsr.zero = true;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x104, cpu.registers.read(15));
}

test "a conditional branch offset is a signed count of halfwords from two instructions ahead" {
    try expectBranchTarget(0x100, .{ .opcode = 0xD0FE, .address = 0x100 });
    try expectBranchTarget(0x202, .{ .opcode = 0xD07F, .address = 0x100 });
    try expectBranchTarget(0x204, .{ .opcode = 0xD080, .address = 0x300 });
}

const b_0x120_from_0x100: u16 = 0xE00E;

// ARM DDI 0029G, Table 6-1.
test "a branch fetches once more, then refills the pipeline from its target" {
    var cpu = aboutToExecute(b_0x120_from_0x100, 0x100);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
        .{ .fetch = .{ .address = 0x120, .width = 16, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x122, .width = 16, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x122, cpu.registers.read(15));
    try expectEqual(0, cpu.registers.read(14));
}

test "a branch offset is a signed count of halfwords from two instructions ahead" {
    try expectBranchTarget(0x100, .{ .opcode = 0xE7FE, .address = 0x100 });
    try expectBranchTarget(0x902, .{ .opcode = 0xE3FF, .address = 0x100 });
    try expectBranchTarget(0x804, .{ .opcode = 0xE400, .address = 0x1000 });
}

test "a branch target wraps around the address space in both directions" {
    try expectBranchTarget(0xFFFF_FFEC, .{ .opcode = 0xE7F0, .address = 0x8 });
    try expectBranchTarget(0, .{ .opcode = 0xE006, .address = 0xFFFF_FFF0 });
}

const bl_prefix_0x1000: u16 = 0xF001;
const bl_prefix_minus_0x1000: u16 = 0xF7FF;
const bl_suffix_0x1c: u16 = 0xF80E;
const bl_suffix_0xffe: u16 = 0xFFFF;

// ARM DDI 0029G, Table 6-2.
test "a long branch prefix takes one sequential fetch, leaving its offset from two instructions ahead in r14" {
    var cpu = aboutToExecute(bl_prefix_0x1000, 0x100);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x1104, cpu.registers.read(14));
    try expectEqual(0x104, cpu.registers.read(15));
}

test "a long branch prefix offset is a signed count of 4096 bytes" {
    var cpu = aboutToExecute(bl_prefix_minus_0x1000, 0x100);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0xFFFF_F104, cpu.registers.read(14));
}

// ARM DDI 0029G, Table 6-2.
test "a long branch suffix refills the pipeline from r14 plus its offset, leaving the following instruction's address with bit 0 set in the current mode's r14" {
    var cpu = aboutToExecute(bl_suffix_0x1c, 0x102);
    cpu.registers.cpsr.mode = .irq;
    cpu.registers.write(14, 0x1104);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x106, .width = 16, .access = .sequential } },
        .{ .fetch = .{ .address = 0x1120, .width = 16, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x1122, .width = 16, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x1122, cpu.registers.read(15));
    try expectEqual(0x105, cpu.registers.read(14));
    try expectEqual(0, cpu.registers.readIn(.user, 14));
}

test "a long branch suffix offset is an unsigned count of halfwords" {
    var cpu = aboutToExecute(bl_suffix_0xffe, 0x102);
    cpu.registers.write(14, 0x1000);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x1FFE, bus.recorded()[1].fetch.address);
}

// ARM DDI 0029E, 5.19.
test "a long branch prefix and its suffix together branch with link" {
    var cpu = aboutToExecute(bl_prefix_0x1000, 0x100);
    cpu.fetched = bl_suffix_0x1c;

    var bus: RecordingBus = .{};
    cpu.step(&bus);
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
        .{ .fetch = .{ .address = 0x106, .width = 16, .access = .sequential } },
        .{ .fetch = .{ .address = 0x1120, .width = 16, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x1122, .width = 16, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x105, cpu.registers.read(14));
}
