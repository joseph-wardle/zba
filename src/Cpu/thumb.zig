const std = @import("std");
const Cpu = @import("../Cpu.zig");
const arithmetic = @import("arithmetic.zig");
const arm = @import("arm.zig");
const Condition = @import("condition.zig").Condition;
const ProgramStatus = @import("Registers.zig").ProgramStatus;

pub fn execute(cpu: *Cpu, bus: anytype, opcode: u16) void {
    switch (decode(opcode)) {
        .shift_by_immediate => |instruction| shiftByImmediate(cpu, instruction),
        .add_subtract => |instruction| addSubtract(cpu, instruction),
        .immediate_operation => |instruction| immediateOperation(cpu, instruction),
        .alu_operation => |instruction| aluOperation(cpu, bus, instruction),
        .high_register_operation => |instruction| highRegisterOperation(cpu, bus, instruction),
        .pc_relative_load => |instruction| pcRelativeLoad(cpu, bus, instruction),
        .register_offset_transfer => |instruction| registerOffsetTransfer(cpu, bus, instruction),
        .immediate_offset_transfer => |instruction| immediateOffsetTransfer(cpu, bus, instruction),
        .halfword_transfer => |instruction| halfwordTransfer(cpu, bus, instruction),
        .sp_relative_transfer => |instruction| spRelativeTransfer(cpu, bus, instruction),
        .load_address => |instruction| loadAddress(cpu, instruction),
        .adjust_stack_pointer => |instruction| adjustStackPointer(cpu, instruction),
        .push_pop => |instruction| pushPop(cpu, bus, instruction),
        .multiple_transfer => |instruction| multipleTransfer(cpu, bus, instruction),
        .conditional_branch => |instruction| conditionalBranch(cpu, bus, instruction),
        .software_interrupt => cpu.enterException(bus, .software_interrupt),
        .branch => |instruction| branch(cpu, bus, instruction),
        .long_branch_prefix => |instruction| longBranchPrefix(cpu, instruction),
        .long_branch_suffix => |instruction| longBranchSuffix(cpu, bus, instruction),
        .undefined => undefinedInstruction(cpu, bus),
    }
}

const Instruction = union(enum) {
    shift_by_immediate: ShiftByImmediate,
    add_subtract: AddSubtract,
    immediate_operation: ImmediateOperation,
    alu_operation: AluOperation,
    high_register_operation: HighRegisterOperation,
    pc_relative_load: PcRelativeLoad,
    register_offset_transfer: RegisterOffsetTransfer,
    immediate_offset_transfer: ImmediateOffsetTransfer,
    halfword_transfer: HalfwordTransfer,
    sp_relative_transfer: SpRelativeTransfer,
    load_address: LoadAddress,
    adjust_stack_pointer: AdjustStackPointer,
    push_pop: PushPop,
    multiple_transfer: MultipleTransfer,
    conditional_branch: ConditionalBranch,
    software_interrupt,
    branch: Branch,
    long_branch_prefix: LongBranchPrefix,
    long_branch_suffix: LongBranchSuffix,
    undefined,
};

fn decode(opcode: u16) Instruction {
    switch (@as(u5, @truncate(opcode >> 11))) {
        0b00000, 0b00001, 0b00010 => return .{ .shift_by_immediate = @fromBackingInt(opcode) },
        0b00011 => return .{ .add_subtract = @fromBackingInt(opcode) },
        0b00100, 0b00101, 0b00110, 0b00111 => return .{ .immediate_operation = @fromBackingInt(opcode) },
        0b01000 => {
            if (opcode & 0x0400 == 0) return .{ .alu_operation = @fromBackingInt(opcode) };
            return .{ .high_register_operation = @fromBackingInt(opcode) };
        },
        0b01001 => return .{ .pc_relative_load = @fromBackingInt(opcode) },
        0b01010, 0b01011 => return .{ .register_offset_transfer = @fromBackingInt(opcode) },
        0b01100, 0b01101, 0b01110, 0b01111 => return .{ .immediate_offset_transfer = @fromBackingInt(opcode) },
        0b10000, 0b10001 => return .{ .halfword_transfer = @fromBackingInt(opcode) },
        0b10010, 0b10011 => return .{ .sp_relative_transfer = @fromBackingInt(opcode) },
        0b10100, 0b10101 => return .{ .load_address = @fromBackingInt(opcode) },
        0b10110, 0b10111 => {
            if (opcode & 0xFF00 == 0xB000) return .{ .adjust_stack_pointer = @fromBackingInt(opcode) };
            if (opcode & 0x0600 == 0x0400) return .{ .push_pop = @fromBackingInt(opcode) };
            return .undefined;
        },
        0b11000, 0b11001 => return .{ .multiple_transfer = @fromBackingInt(opcode) },
        0b11010, 0b11011 => {
            const instruction: ConditionalBranch = @fromBackingInt(opcode);
            return switch (instruction.condition) {
                .always => .undefined,
                .reserved => .software_interrupt,
                else => .{ .conditional_branch = instruction },
            };
        },
        0b11100 => return .{ .branch = @fromBackingInt(opcode) },
        0b11101 => return .undefined,
        0b11110 => return .{ .long_branch_prefix = @fromBackingInt(opcode) },
        0b11111 => return .{ .long_branch_suffix = @fromBackingInt(opcode) },
    }
}

const ShiftByImmediate = packed struct(u16) {
    destination: u3,
    source: u3,
    amount: u5,
    kind: arithmetic.Shift,
    format: u3,
};

// ARM DDI 0029E, 5.1.
fn shiftByImmediate(cpu: *Cpu, instruction: ShiftByImmediate) void {
    const flags = cpu.registers.cpsr;
    const source = cpu.registers.read(instruction.source);
    const shifted = arithmetic.shiftByEncodedAmount(instruction.kind, source, instruction.amount, flags.carry);
    writeConditionFlags(cpu, .{ .value = shifted.value, .carry = shifted.carry, .overflow = flags.overflow });
    cpu.registers.write(instruction.destination, shifted.value);
}

fn writeConditionFlags(cpu: *Cpu, result: arithmetic.Sum) void {
    cpu.registers.cpsr.negative = result.value >> 31 != 0;
    cpu.registers.cpsr.zero = result.value == 0;
    cpu.registers.cpsr.carry = result.carry;
    cpu.registers.cpsr.overflow = result.overflow;
}

const AddSubtract = packed struct(u16) {
    destination: u3,
    first_operand: u3,
    operand: u3,
    subtract: bool,
    immediate: bool,
    format: u5,
};

// ARM DDI 0029E, 5.2.
fn addSubtract(cpu: *Cpu, instruction: AddSubtract) void {
    const first = cpu.registers.read(instruction.first_operand);
    const second: u32 = if (instruction.immediate) instruction.operand else cpu.registers.read(instruction.operand);
    const sum = if (instruction.subtract) arithmetic.add(first, ~second, true) else arithmetic.add(first, second, false);
    writeConditionFlags(cpu, sum);
    cpu.registers.write(instruction.destination, sum.value);
}

const ImmediateOperation = packed struct(u16) {
    operand: u8,
    destination: u3,
    operation: enum(u2) { move, compare, add, subtract },
    format: u3,
};

// ARM DDI 0029E, 5.3.
fn immediateOperation(cpu: *Cpu, instruction: ImmediateOperation) void {
    const flags = cpu.registers.cpsr;
    const first = cpu.registers.read(instruction.destination);
    const second: u32 = instruction.operand;

    const result: arithmetic.Sum = switch (instruction.operation) {
        .move => .{ .value = second, .carry = flags.carry, .overflow = flags.overflow },
        .compare, .subtract => arithmetic.add(first, ~second, true),
        .add => arithmetic.add(first, second, false),
    };

    writeConditionFlags(cpu, result);
    if (instruction.operation != .compare) cpu.registers.write(instruction.destination, result.value);
}

const AluOperation = packed struct(u16) {
    destination: u3,
    source: u3,
    operation: Operation,
    format: u6,

    const Operation = enum(u4) {
        bitwise_and,
        exclusive_or,
        logical_shift_left,
        logical_shift_right,
        arithmetic_shift_right,
        add_with_carry,
        subtract_with_carry,
        rotate_right,
        test_bits,
        negate,
        compare,
        compare_negative,
        bitwise_or,
        multiply,
        bit_clear,
        move_not,

        fn discardsResult(operation: Operation) bool {
            return switch (operation) {
                .test_bits, .compare, .compare_negative => true,
                else => false,
            };
        }
    };
};

// ARM DDI 0029E, 5.4.
fn aluOperation(cpu: *Cpu, bus: anytype, instruction: AluOperation) void {
    const flags = cpu.registers.cpsr;
    const first = cpu.registers.read(instruction.destination);
    const second = cpu.registers.read(instruction.source);

    var result: arithmetic.Sum = .{ .value = undefined, .carry = flags.carry, .overflow = flags.overflow };
    switch (instruction.operation) {
        .bitwise_and, .test_bits => result.value = first & second,
        .exclusive_or => result.value = first ^ second,
        .logical_shift_left => result = shiftByRegisterAmount(bus, .logical_left, first, second, flags),
        .logical_shift_right => result = shiftByRegisterAmount(bus, .logical_right, first, second, flags),
        .arithmetic_shift_right => result = shiftByRegisterAmount(bus, .arithmetic_right, first, second, flags),
        .add_with_carry => result = arithmetic.add(first, second, flags.carry),
        .subtract_with_carry => result = arithmetic.add(first, ~second, flags.carry),
        .rotate_right => result = shiftByRegisterAmount(bus, .rotate_right, first, second, flags),
        .negate => result = arithmetic.add(0, ~second, true),
        .compare => result = arithmetic.add(first, ~second, true),
        .compare_negative => result = arithmetic.add(first, second, false),
        .bitwise_or => result.value = first | second,
        .multiply => {
            const multiplier = first;
            const product = arithmetic.multiply(second, multiplier, 0);
            for (0..product.cycles) |_| bus.internal();
            result.value = product.value;
            result.carry = product.carry;
        },
        .bit_clear => result.value = first & ~second,
        .move_not => result.value = ~second,
    }

    writeConditionFlags(cpu, result);
    if (!instruction.operation.discardsResult()) cpu.registers.write(instruction.destination, result.value);
}

fn shiftByRegisterAmount(bus: anytype, kind: arithmetic.Shift, value: u32, amount: u32, flags: ProgramStatus) arithmetic.Sum {
    bus.internal();
    const shifted = arithmetic.shift(kind, value, @truncate(amount), flags.carry);
    return .{ .value = shifted.value, .carry = shifted.carry, .overflow = flags.overflow };
}

const HighRegisterOperation = packed struct(u16) {
    destination_low_bits: u3,
    source: u4,
    destination_high_bit: u1,
    operation: enum(u2) { add, compare, move, branch_exchange },
    format: u6,
};

// ARM DDI 0029E, 5.5.
fn highRegisterOperation(cpu: *Cpu, bus: anytype, instruction: HighRegisterOperation) void {
    const destination = @as(u4, instruction.destination_high_bit) << 3 | instruction.destination_low_bits;
    const first = cpu.registers.read(destination);
    const source = cpu.registers.read(instruction.source);

    switch (instruction.operation) {
        .add => {
            const sum = first +% source;
            if (destination == 15) cpu.jump(bus, sum) else cpu.registers.write(destination, sum);
        },
        .compare => writeConditionFlags(cpu, arithmetic.add(first, ~source, true)),
        .move => if (destination == 15) cpu.jump(bus, source) else cpu.registers.write(destination, source),
        .branch_exchange => {
            cpu.registers.cpsr.thumb = source & 1 != 0;
            cpu.jump(bus, source);
        },
    }
}

const PcRelativeLoad = packed struct(u16) {
    offset: u8,
    destination: u3,
    format: u5,
};

// ARM DDI 0029E, 5.6.
fn pcRelativeLoad(cpu: *Cpu, bus: anytype, instruction: PcRelativeLoad) void {
    const base = cpu.registers.read(15) & ~@as(u32, 2);
    load(cpu, bus, .word, base +% (@as(u32, instruction.offset) << 2), instruction.destination);
}

const RegisterOffsetTransfer = packed struct(u16) {
    register: u3,
    base: u3,
    offset: u3,
    operation: enum(u3) {
        store_word,
        store_halfword,
        store_byte,
        load_signed_byte,
        load_word,
        load_halfword,
        load_byte,
        load_signed_halfword,
    },
    format: u4,
};

// ARM DDI 0029E, 5.7 and 5.8.
fn registerOffsetTransfer(cpu: *Cpu, bus: anytype, instruction: RegisterOffsetTransfer) void {
    const address = cpu.registers.read(instruction.base) +% cpu.registers.read(instruction.offset);
    switch (instruction.operation) {
        .store_word => store(cpu, bus, u32, address, instruction.register),
        .store_halfword => store(cpu, bus, u16, address, instruction.register),
        .store_byte => store(cpu, bus, u8, address, instruction.register),
        .load_signed_byte => load(cpu, bus, .signed_byte, address, instruction.register),
        .load_word => load(cpu, bus, .word, address, instruction.register),
        .load_halfword => load(cpu, bus, .halfword, address, instruction.register),
        .load_byte => load(cpu, bus, .byte, address, instruction.register),
        .load_signed_halfword => load(cpu, bus, .signed_halfword, address, instruction.register),
    }
}

const ImmediateOffsetTransfer = packed struct(u16) {
    register: u3,
    base: u3,
    offset: u5,
    load: bool,
    byte: bool,
    format: u3,
};

// ARM DDI 0029E, 5.9.
fn immediateOffsetTransfer(cpu: *Cpu, bus: anytype, instruction: ImmediateOffsetTransfer) void {
    const offset = if (instruction.byte) instruction.offset else @as(u32, instruction.offset) << 2;
    const address = cpu.registers.read(instruction.base) +% offset;
    if (instruction.load) {
        load(cpu, bus, if (instruction.byte) .byte else .word, address, instruction.register);
    } else if (instruction.byte) {
        store(cpu, bus, u8, address, instruction.register);
    } else {
        store(cpu, bus, u32, address, instruction.register);
    }
}

const HalfwordTransfer = packed struct(u16) {
    register: u3,
    base: u3,
    offset: u5,
    load: bool,
    format: u4,
};

// ARM DDI 0029E, 5.10.
fn halfwordTransfer(cpu: *Cpu, bus: anytype, instruction: HalfwordTransfer) void {
    const address = cpu.registers.read(instruction.base) +% (@as(u32, instruction.offset) << 1);
    if (instruction.load) {
        load(cpu, bus, .halfword, address, instruction.register);
    } else {
        store(cpu, bus, u16, address, instruction.register);
    }
}

const SpRelativeTransfer = packed struct(u16) {
    offset: u8,
    register: u3,
    load: bool,
    format: u4,
};

// ARM DDI 0029E, 5.11.
fn spRelativeTransfer(cpu: *Cpu, bus: anytype, instruction: SpRelativeTransfer) void {
    const address = cpu.registers.read(13) +% (@as(u32, instruction.offset) << 2);
    if (instruction.load) {
        load(cpu, bus, .word, address, instruction.register);
    } else {
        store(cpu, bus, u32, address, instruction.register);
    }
}

const Loaded = enum { word, halfword, byte, signed_halfword, signed_byte };

fn load(cpu: *Cpu, bus: anytype, kind: Loaded, address: u32, destination: u4) void {
    const value = switch (kind) {
        .word => arithmetic.wordAsLoaded(address, bus.read(u32, address, .nonsequential)),
        .halfword => arithmetic.halfwordAsLoaded(address, bus.read(u16, address, .nonsequential)),
        .byte => bus.read(u8, address, .nonsequential),
        .signed_halfword => arithmetic.signedHalfwordAsLoaded(address, bus.read(u16, address, .nonsequential)),
        .signed_byte => arithmetic.signExtended(bus.read(u8, address, .nonsequential)),
    };
    bus.internal();
    cpu.registers.write(destination, value);
}

fn store(cpu: *Cpu, bus: anytype, comptime Data: type, address: u32, source: u4) void {
    bus.write(Data, address, .nonsequential, @truncate(cpu.registers.read(source)));
    cpu.next_fetch = .nonsequential;
}

const LoadAddress = packed struct(u16) {
    offset: u8,
    destination: u3,
    base: enum(u1) { program_counter, stack_pointer },
    format: u4,
};

// ARM DDI 0029E, 5.12.
fn loadAddress(cpu: *Cpu, instruction: LoadAddress) void {
    const base = switch (instruction.base) {
        .program_counter => cpu.registers.read(15) & ~@as(u32, 2),
        .stack_pointer => cpu.registers.read(13),
    };
    cpu.registers.write(instruction.destination, base +% (@as(u32, instruction.offset) << 2));
}

const AdjustStackPointer = packed struct(u16) {
    offset: u7,
    subtract: bool,
    format: u8,
};

// ARM DDI 0029E, 5.13.
fn adjustStackPointer(cpu: *Cpu, instruction: AdjustStackPointer) void {
    const stack_pointer = cpu.registers.read(13);
    const offset = @as(u32, instruction.offset) << 2;
    cpu.registers.write(13, if (instruction.subtract) stack_pointer -% offset else stack_pointer +% offset);
}

const PushPop = packed struct(u16) {
    register_list: u8,
    with_link_or_program_counter: bool,
    format_low: u2,
    load: bool,
    format: u4,
};

// ARM DDI 0029E, 5.14.
fn pushPop(cpu: *Cpu, bus: anytype, instruction: PushPop) void {
    const link_or_program_counter: u16 = if (instruction.load) 1 << 15 else 1 << 14;
    arm.blockTransfer(cpu, bus, .{
        .register_list = if (instruction.with_link_or_program_counter)
            instruction.register_list | link_or_program_counter
        else
            instruction.register_list,
        .base = 13,
        .load = instruction.load,
        .write_back = true,
        .restore_status_or_user_bank = false,
        .ascending = instruction.load,
        .pre_indexed = !instruction.load,
    });
}

const MultipleTransfer = packed struct(u16) {
    register_list: u8,
    base: u3,
    load: bool,
    format: u4,
};

// ARM DDI 0029E, 5.15.
fn multipleTransfer(cpu: *Cpu, bus: anytype, instruction: MultipleTransfer) void {
    arm.blockTransfer(cpu, bus, .{
        .register_list = instruction.register_list,
        .base = instruction.base,
        .load = instruction.load,
        .write_back = true,
        .restore_status_or_user_bank = false,
        .ascending = true,
        .pre_indexed = false,
    });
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

// ARM DDI 0029G, Table 6-21.
fn undefinedInstruction(cpu: *Cpu, bus: anytype) void {
    bus.internal();
    cpu.enterException(bus, .undefined_instruction);
}

const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const RecordingBus = @import("RecordingBus.zig");

fn aboutToExecute(opcode: u16, address: u32) Cpu {
    var cpu: Cpu = .{
        .registers = .power_on,
        .decoded = opcode,
        .decoded_is_interruptible = true,
        .interrupt_requested = false,
        .fetched = @as(u16, @truncate(~(address +% 2))),
        .next_fetch = .sequential,
    };
    cpu.registers.cpsr.thumb = true;
    cpu.registers.write(15, address +% 2);
    return cpu;
}

const InstructionClass = std.meta.Tag(Instruction);

const classes_by_bits_15_to_8 = [_]struct { *const [8]u8, InstructionClass }{
    .{ "00011xxx", .add_subtract },
    .{ "000xxxxx", .shift_by_immediate },
    .{ "001xxxxx", .immediate_operation },
    .{ "010000xx", .alu_operation },
    .{ "010001xx", .high_register_operation },
    .{ "01001xxx", .pc_relative_load },
    .{ "0101xxxx", .register_offset_transfer },
    .{ "011xxxxx", .immediate_offset_transfer },
    .{ "1000xxxx", .halfword_transfer },
    .{ "1001xxxx", .sp_relative_transfer },
    .{ "1010xxxx", .load_address },
    .{ "10110000", .adjust_stack_pointer },
    .{ "1011x10x", .push_pop },
    .{ "10110001", .undefined },
    .{ "1011001x", .undefined },
    .{ "1011011x", .undefined },
    .{ "101110xx", .undefined },
    .{ "1011111x", .undefined },
    .{ "1100xxxx", .multiple_transfer },
    .{ "11011110", .undefined },
    .{ "11011111", .software_interrupt },
    .{ "1101xxxx", .conditional_branch },
    .{ "11100xxx", .branch },
    .{ "11101xxx", .undefined },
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
test "every encoding decodes to the first class whose pattern selects it" {
    for (0..0x100) |index| {
        const bits: u8 = @intCast(index);
        const opcode = @as(u16, bits) << 8;

        const expected: InstructionClass = for (classes_by_bits_15_to_8) |class| {
            if (selects(class[0], bits)) break class[1];
        } else unreachable;
        try expectEqual(expected, @as(InstructionClass, decode(opcode)));
    }
}

fn flagsOf(status: ProgramStatus) u4 {
    return @intCast(@backingInt(status) >> 28);
}

const lsl_r0_r2_0: u16 = 0x0010;
const lsl_r0_r2_4: u16 = 0x0110;
const lsr_r0_r2_32: u16 = 0x0810;
const lsr_r0_r2_4: u16 = 0x0910;
const asr_r0_r2_32: u16 = 0x1010;
const asr_r0_r2_4: u16 = 0x1110;

// ARM DDI 0029G, Table 6-4.
test "a shift by an immediate takes one sequential fetch" {
    var cpu = aboutToExecute(lsl_r0_r2_4, 0x100);
    cpu.registers.write(2, 0x34);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x340, cpu.registers.read(0));
    try expectEqual(0x104, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029E, 5.1 and 4.5.2.
test "each shift by an encoded amount sets negative, zero and carry from its result" {
    for ([_]struct { opcode: u16, r2: u32, r0: u32, nzcv: u4 }{
        .{ .opcode = lsl_r0_r2_4, .r2 = 0x1000_0012, .r0 = 0x0000_0120, .nzcv = 0b0010 },
        .{ .opcode = lsr_r0_r2_4, .r2 = 0x8000_0010, .r0 = 0x0800_0001, .nzcv = 0b0000 },
        .{ .opcode = asr_r0_r2_4, .r2 = 0x8000_0018, .r0 = 0xF800_0001, .nzcv = 0b1010 },
        .{ .opcode = lsl_r0_r2_0, .r2 = 0x0000_0000, .r0 = 0x0000_0000, .nzcv = 0b0110 },
        .{ .opcode = lsr_r0_r2_32, .r2 = 0x8000_0000, .r0 = 0x0000_0000, .nzcv = 0b0110 },
        .{ .opcode = asr_r0_r2_32, .r2 = 0x8000_0000, .r0 = 0xFFFF_FFFF, .nzcv = 0b1010 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(2, row.r2);
        cpu.registers.cpsr.carry = true;

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.r0, cpu.registers.read(0));
        try expectEqual(row.nzcv, flagsOf(cpu.registers.cpsr));
    }
}

test "a shift by an immediate leaves the overflow flag as it was" {
    var cpu = aboutToExecute(lsl_r0_r2_4, 0x100);
    cpu.registers.cpsr.overflow = true;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0b0101, flagsOf(cpu.registers.cpsr));
}

const add_r0_r1_r2: u16 = 0x1888;
const sub_r0_r1_r2: u16 = 0x1A88;
const add_r0_r1_2: u16 = 0x1C88;
const sub_r0_r1_2: u16 = 0x1E88;

// ARM DDI 0029E, 5.2.
test "each add or subtract combines r1 with r2 or a three-bit immediate into r0 and all four flags, taking no carry in" {
    for ([_]struct { opcode: u16, carry_in: bool, r1: u32, r2: u32, r0: u32, nzcv: u4 }{
        .{ .opcode = add_r0_r1_r2, .carry_in = true, .r1 = 5, .r2 = 3, .r0 = 8, .nzcv = 0b0000 },
        .{ .opcode = add_r0_r1_r2, .carry_in = true, .r1 = 0x7FFF_FFFF, .r2 = 1, .r0 = 0x8000_0000, .nzcv = 0b1001 },
        .{ .opcode = add_r0_r1_r2, .carry_in = true, .r1 = 0xFFFF_FFFF, .r2 = 1, .r0 = 0, .nzcv = 0b0110 },
        .{ .opcode = sub_r0_r1_r2, .carry_in = false, .r1 = 5, .r2 = 3, .r0 = 2, .nzcv = 0b0010 },
        .{ .opcode = sub_r0_r1_r2, .carry_in = false, .r1 = 3, .r2 = 5, .r0 = 0xFFFF_FFFE, .nzcv = 0b1000 },
        .{ .opcode = sub_r0_r1_r2, .carry_in = false, .r1 = 0x8000_0000, .r2 = 1, .r0 = 0x7FFF_FFFF, .nzcv = 0b0011 },
        .{ .opcode = add_r0_r1_2, .carry_in = true, .r1 = 5, .r2 = 0x100, .r0 = 7, .nzcv = 0b0000 },
        .{ .opcode = sub_r0_r1_2, .carry_in = false, .r1 = 5, .r2 = 0x100, .r0 = 3, .nzcv = 0b0010 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(1, row.r1);
        cpu.registers.write(2, row.r2);
        cpu.registers.cpsr.carry = row.carry_in;

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.r0, cpu.registers.read(0));
        try expectEqual(row.nzcv, flagsOf(cpu.registers.cpsr));
    }
}

const mov_r0_0: u16 = 0x2000;
const mov_r0_255: u16 = 0x20FF;
const cmp_r0_5: u16 = 0x2805;
const add_r0_5: u16 = 0x3005;
const sub_r0_5: u16 = 0x3805;

// ARM DDI 0029E, 5.3.
test "each operation combines r0 with an eight-bit immediate and no carry in, a compare leaving r0 and a move leaving carry and overflow" {
    for ([_]struct { opcode: u16, carry_in: bool, r0_before: u32, r0: u32, nzcv: u4 }{
        .{ .opcode = mov_r0_255, .carry_in = true, .r0_before = 9, .r0 = 0xFF, .nzcv = 0b0011 },
        .{ .opcode = mov_r0_0, .carry_in = true, .r0_before = 9, .r0 = 0, .nzcv = 0b0111 },
        .{ .opcode = cmp_r0_5, .carry_in = false, .r0_before = 5, .r0 = 5, .nzcv = 0b0110 },
        .{ .opcode = cmp_r0_5, .carry_in = false, .r0_before = 3, .r0 = 3, .nzcv = 0b1000 },
        .{ .opcode = add_r0_5, .carry_in = true, .r0_before = 3, .r0 = 8, .nzcv = 0b0000 },
        .{ .opcode = add_r0_5, .carry_in = true, .r0_before = 0xFFFF_FFFB, .r0 = 0, .nzcv = 0b0110 },
        .{ .opcode = sub_r0_5, .carry_in = false, .r0_before = 8, .r0 = 3, .nzcv = 0b0010 },
        .{ .opcode = sub_r0_5, .carry_in = false, .r0_before = 0x8000_0000, .r0 = 0x7FFF_FFFB, .nzcv = 0b0011 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, row.r0_before);
        cpu.registers.cpsr.carry = row.carry_in;
        cpu.registers.cpsr.overflow = true;

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.r0, cpu.registers.read(0));
        try expectEqual(row.nzcv, flagsOf(cpu.registers.cpsr));
    }
}

const and_r0_r1: u16 = 0x4008;
const eor_r0_r1: u16 = 0x4048;
const lsl_r0_r1: u16 = 0x4088;
const lsr_r0_r1: u16 = 0x40C8;
const asr_r0_r1: u16 = 0x4108;
const adc_r0_r1: u16 = 0x4148;
const sbc_r0_r1: u16 = 0x4188;
const ror_r0_r1: u16 = 0x41C8;
const tst_r0_r1: u16 = 0x4208;
const neg_r0_r1: u16 = 0x4248;
const cmp_r0_r1: u16 = 0x4288;
const cmn_r0_r1: u16 = 0x42C8;
const orr_r0_r1: u16 = 0x4308;
const mul_r0_r1: u16 = 0x4348;
const bic_r0_r1: u16 = 0x4388;
const mvn_r0_r1: u16 = 0x43C8;

// ARM DDI 0029E, 5.4.
test "each ALU operation combines r0 = 5 and r1 = 3 into its documented result and flags" {
    for ([_]struct { opcode: u16, carry_in: bool, r0: u32, nzcv: u4 }{
        .{ .opcode = and_r0_r1, .carry_in = false, .r0 = 1, .nzcv = 0b0001 },
        .{ .opcode = eor_r0_r1, .carry_in = false, .r0 = 6, .nzcv = 0b0001 },
        .{ .opcode = lsl_r0_r1, .carry_in = true, .r0 = 40, .nzcv = 0b0001 },
        .{ .opcode = lsr_r0_r1, .carry_in = false, .r0 = 0, .nzcv = 0b0111 },
        .{ .opcode = asr_r0_r1, .carry_in = false, .r0 = 0, .nzcv = 0b0111 },
        .{ .opcode = adc_r0_r1, .carry_in = false, .r0 = 8, .nzcv = 0b0000 },
        .{ .opcode = adc_r0_r1, .carry_in = true, .r0 = 9, .nzcv = 0b0000 },
        .{ .opcode = sbc_r0_r1, .carry_in = false, .r0 = 1, .nzcv = 0b0010 },
        .{ .opcode = sbc_r0_r1, .carry_in = true, .r0 = 2, .nzcv = 0b0010 },
        .{ .opcode = ror_r0_r1, .carry_in = false, .r0 = 0xA000_0000, .nzcv = 0b1011 },
        .{ .opcode = tst_r0_r1, .carry_in = true, .r0 = 5, .nzcv = 0b0011 },
        .{ .opcode = neg_r0_r1, .carry_in = false, .r0 = 0xFFFF_FFFD, .nzcv = 0b1000 },
        .{ .opcode = cmp_r0_r1, .carry_in = false, .r0 = 5, .nzcv = 0b0010 },
        .{ .opcode = cmn_r0_r1, .carry_in = true, .r0 = 5, .nzcv = 0b0000 },
        .{ .opcode = orr_r0_r1, .carry_in = false, .r0 = 7, .nzcv = 0b0001 },
        .{ .opcode = mul_r0_r1, .carry_in = true, .r0 = 15, .nzcv = 0b0001 },
        .{ .opcode = bic_r0_r1, .carry_in = false, .r0 = 4, .nzcv = 0b0001 },
        .{ .opcode = mvn_r0_r1, .carry_in = true, .r0 = 0xFFFF_FFFC, .nzcv = 0b1011 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, 5);
        cpu.registers.write(1, 3);
        cpu.registers.cpsr.carry = row.carry_in;
        cpu.registers.cpsr.overflow = true;

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.r0, cpu.registers.read(0));
        try expectEqual(row.nzcv, flagsOf(cpu.registers.cpsr));
    }
}

// ARM DDI 0029G, Table 6-4.
test "an ALU operation that neither shifts nor multiplies takes one sequential fetch" {
    for ([_]u16{
        and_r0_r1, eor_r0_r1, adc_r0_r1, sbc_r0_r1, tst_r0_r1, neg_r0_r1,
        cmp_r0_r1, cmn_r0_r1, orr_r0_r1, bic_r0_r1, mvn_r0_r1,
    }) |opcode| {
        var cpu = aboutToExecute(opcode, 0x100);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
        }, bus.recorded());
    }
}

// ARM DDI 0029G, Table 6-4.
test "an ALU operation that shifts adds an internal cycle after the fetch" {
    for ([_]u16{ lsl_r0_r1, lsr_r0_r1, asr_r0_r1, ror_r0_r1 }) |opcode| {
        var cpu = aboutToExecute(opcode, 0x100);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
            .internal,
        }, bus.recorded());
        try expectEqual(0x104, cpu.registers.read(15));
        try expectEqual(.sequential, cpu.next_fetch);
    }
}

// ARM DDI 0029E, 4.5.2.
test "an ALU shift amount is the number of places in the low byte of the source register" {
    for ([_]struct { opcode: u16, r0_before: u32, r1: u32, r0: u32, carry: bool }{
        .{ .opcode = lsl_r0_r1, .r0_before = 0x0000_0001, .r1 = 32, .r0 = 0, .carry = true },
        .{ .opcode = lsl_r0_r1, .r0_before = 0x0000_0001, .r1 = 33, .r0 = 0, .carry = false },
        .{ .opcode = lsr_r0_r1, .r0_before = 0x8000_0000, .r1 = 32, .r0 = 0, .carry = true },
        .{ .opcode = asr_r0_r1, .r0_before = 0x8000_0000, .r1 = 64, .r0 = 0xFFFF_FFFF, .carry = true },
        .{ .opcode = ror_r0_r1, .r0_before = 0x8000_0001, .r1 = 33, .r0 = 0xC000_0000, .carry = true },
        .{ .opcode = lsl_r0_r1, .r0_before = 0x0000_0001, .r1 = 0x100, .r0 = 1, .carry = true },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, row.r0_before);
        cpu.registers.write(1, row.r1);
        cpu.registers.cpsr.carry = true;

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.r0, cpu.registers.read(0));
        try expectEqual(row.carry, cpu.registers.cpsr.carry);
    }
}

// ARM DDI 0029E, 5.4.
test "an ALU compare or compare negative takes no carry in" {
    for ([_]struct { opcode: u16, carry_in: bool, r1: u32, nzcv: u4 }{
        .{ .opcode = cmp_r0_r1, .carry_in = false, .r1 = 5, .nzcv = 0b0110 },
        .{ .opcode = cmn_r0_r1, .carry_in = true, .r1 = 0xFFFF_FFFB, .nzcv = 0b0110 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, 5);
        cpu.registers.write(1, row.r1);
        cpu.registers.cpsr.carry = row.carry_in;

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.nzcv, flagsOf(cpu.registers.cpsr));
    }
}

// ARM DDI 0029G, Table 6-5.
test "an ALU multiply follows its fetch with an internal cycle for each cycle the destination's old value takes as the multiplier" {
    for ([_]struct { r0: u32, internal_cycles: usize }{
        .{ .r0 = 0x12, .internal_cycles = 1 },
        .{ .r0 = 0x1234, .internal_cycles = 2 },
        .{ .r0 = 0x12_3456, .internal_cycles = 3 },
        .{ .r0 = 0x1234_5678, .internal_cycles = 4 },
    }) |row| {
        var cpu = aboutToExecute(mul_r0_r1, 0x100);
        cpu.registers.write(0, row.r0);
        cpu.registers.write(1, 3);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        const cycles = bus.recorded();
        try expectEqual(RecordingBus.Cycle{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } }, cycles[0]);
        try expectEqual(row.internal_cycles, cycles.len - 1);
        for (cycles[1..]) |cycle| try expectEqual(.internal, cycle);
        try expectEqual(3 * row.r0, cpu.registers.read(0));
        try expectEqual(.sequential, cpu.next_fetch);
    }
}

// bmchtech.github.io/post/multiply.
test "an ALU multiply takes its carry from the multiplier array, with the destination's old value as the multiplier" {
    for ([_]struct { r0_before: u32, r1: u32, nzcv: u4 }{
        .{ .r0_before = 0x8000_0000, .r1 = 1, .nzcv = 0b1010 },
        .{ .r0_before = 1, .r1 = 0x8000_0000, .nzcv = 0b1000 },
    }) |row| {
        var cpu = aboutToExecute(mul_r0_r1, 0x100);
        cpu.registers.write(0, row.r0_before);
        cpu.registers.write(1, row.r1);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(0x8000_0000, cpu.registers.read(0));
        try expectEqual(row.nzcv, flagsOf(cpu.registers.cpsr));
    }
}

const add_r0_r9: u16 = 0x4448;
const add_r8_r1: u16 = 0x4488;
const add_r8_r9: u16 = 0x44C8;
const cmp_r0_r9: u16 = 0x4548;
const cmp_r8_r1: u16 = 0x4588;
const mov_r0_r9: u16 = 0x4648;
const mov_r8_r1: u16 = 0x4688;

// ARM DDI 0029E, 5.5.
test "each high register operation combines two registers of which at least one is high, only a compare setting the flags" {
    for ([_]struct { opcode: u16, r0: u32, r8: u32, nzcv: u4 }{
        .{ .opcode = add_r0_r9, .r0 = 0x35, .r8 = 0x50, .nzcv = 0b0011 },
        .{ .opcode = add_r8_r1, .r0 = 0x05, .r8 = 0x53, .nzcv = 0b0011 },
        .{ .opcode = add_r8_r9, .r0 = 0x05, .r8 = 0x80, .nzcv = 0b0011 },
        .{ .opcode = cmp_r0_r9, .r0 = 0x05, .r8 = 0x50, .nzcv = 0b1000 },
        .{ .opcode = cmp_r8_r1, .r0 = 0x05, .r8 = 0x50, .nzcv = 0b0010 },
        .{ .opcode = mov_r0_r9, .r0 = 0x30, .r8 = 0x50, .nzcv = 0b0011 },
        .{ .opcode = mov_r8_r1, .r0 = 0x05, .r8 = 0x03, .nzcv = 0b0011 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, 0x05);
        cpu.registers.write(1, 0x03);
        cpu.registers.write(8, 0x50);
        cpu.registers.write(9, 0x30);
        cpu.registers.cpsr.carry = true;
        cpu.registers.cpsr.overflow = true;

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(1, bus.recorded().len);
        try expectEqual(row.r0, cpu.registers.read(0));
        try expectEqual(row.r8, cpu.registers.read(8));
        try expectEqual(row.nzcv, flagsOf(cpu.registers.cpsr));
    }
}

const add_r0_r1_as_high_register_operation: u16 = 0x4408;
const cmp_r0_r1_as_high_register_operation: u16 = 0x4508;
const mov_r0_r1_as_high_register_operation: u16 = 0x4608;

test "with both high bits clear, a high register operation combines two low registers" {
    for ([_]struct { opcode: u16, r0: u32, nzcv: u4 }{
        .{ .opcode = add_r0_r1_as_high_register_operation, .r0 = 8, .nzcv = 0b0011 },
        .{ .opcode = cmp_r0_r1_as_high_register_operation, .r0 = 5, .nzcv = 0b0010 },
        .{ .opcode = mov_r0_r1_as_high_register_operation, .r0 = 3, .nzcv = 0b0011 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, 5);
        cpu.registers.write(1, 3);
        cpu.registers.cpsr.carry = true;
        cpu.registers.cpsr.overflow = true;

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.r0, cpu.registers.read(0));
        try expectEqual(row.nzcv, flagsOf(cpu.registers.cpsr));
    }
}

const add_pc_r1: u16 = 0x448F;
const cmp_pc_r1: u16 = 0x458F;
const mov_pc_r1: u16 = 0x468F;
const mov_r0_pc: u16 = 0x4678;

// ARM DDI 0029G, Table 6-4.
test "an add or move whose destination is r15 refills the pipeline from its result less bit 0, staying in Thumb state" {
    for ([_]struct { opcode: u16, r1: u32, target: u32 }{
        .{ .opcode = add_pc_r1, .r1 = 0x100, .target = 0x204 },
        .{ .opcode = add_pc_r1, .r1 = 0x101, .target = 0x204 },
        .{ .opcode = mov_pc_r1, .r1 = 0x200, .target = 0x200 },
        .{ .opcode = mov_pc_r1, .r1 = 0x201, .target = 0x200 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(1, row.r1);
        const cpsr_before = cpu.registers.cpsr;

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
            .{ .fetch = .{ .address = row.target, .width = 16, .access = .nonsequential } },
            .{ .fetch = .{ .address = row.target + 2, .width = 16, .access = .sequential } },
        }, bus.recorded());
        try expectEqual(cpsr_before, cpu.registers.cpsr);
    }
}

// ARM DDI 0029E, 5.5.
test "r15 as the source of a high register operation reads as the instruction's address plus 4" {
    var cpu = aboutToExecute(mov_r0_pc, 0x102);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x106, cpu.registers.read(0));
}

test "a compare whose first operand is r15 sets the flags and leaves the rest of the CPSR, whatever the SPSR holds" {
    var cpu = aboutToExecute(cmp_pc_r1, 0x100);
    cpu.registers.cpsr.mode = .irq;
    cpu.registers.writeSpsr(.fromWord(0x10));
    cpu.registers.write(1, 0x104);
    var cpsr_expected = cpu.registers.cpsr;
    cpsr_expected.zero = true;
    cpsr_expected.carry = true;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(cpsr_expected, cpu.registers.cpsr);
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
        .{ .fetch = .{ .address = 0x106, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x10A, .width = 32, .access = .sequential } },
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

const ldr_r3_pc_0x10: u16 = 0x4B04;
const ldr_r3_pc_0x3fc: u16 = 0x4BFF;

// ARM DDI 0029G, Table 6-9.
test "a PC-relative load follows its fetch with a nonsequential read and an internal cycle" {
    var cpu = aboutToExecute(ldr_r3_pc_0x10, 0x100);

    var bus: RecordingBus = .{ .read_data = &.{0x1234_5678} };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
        .{ .read = .{ .address = 0x114, .width = 32, .access = .nonsequential } },
        .internal,
    }, bus.recorded());
    try expectEqual(0x1234_5678, cpu.registers.read(3));
    try expectEqual(0x104, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029E, 5.6.
test "a PC-relative load reads the word at its offset in words from r15 with bit 1 clear" {
    for ([_]struct { opcode: u16, address: u32, read_from: u32 }{
        .{ .opcode = ldr_r3_pc_0x10, .address = 0x100, .read_from = 0x114 },
        .{ .opcode = ldr_r3_pc_0x10, .address = 0x102, .read_from = 0x114 },
        .{ .opcode = ldr_r3_pc_0x3fc, .address = 0x100, .read_from = 0x500 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, row.address);

        var bus: RecordingBus = .{ .read_data = &.{0x1234_5678} };
        cpu.step(&bus);

        try expectEqual(row.read_from, bus.recorded()[1].read.address);
        try expectEqual(0x1234_5678, cpu.registers.read(3));
    }
}

const str_r0_r1_r2: u16 = 0x5088;
const strh_r0_r1_r2: u16 = 0x5288;
const strb_r0_r1_r2: u16 = 0x5488;
const ldsb_r0_r1_r2: u16 = 0x5688;
const ldr_r0_r1_r2: u16 = 0x5888;
const ldrh_r0_r1_r2: u16 = 0x5A88;
const ldrb_r0_r1_r2: u16 = 0x5C88;
const ldsh_r0_r1_r2: u16 = 0x5E88;

// ARM DDI 0029G, Table 6-10.
test "each store with a register offset follows its fetch with a nonsequential write of the low bits of r0 at r1 plus r2, and the next fetch is nonsequential" {
    for ([_]struct { opcode: u16, width: u16, value: u32 }{
        .{ .opcode = str_r0_r1_r2, .width = 32, .value = 0x1234_5678 },
        .{ .opcode = strh_r0_r1_r2, .width = 16, .value = 0x5678 },
        .{ .opcode = strb_r0_r1_r2, .width = 8, .value = 0x78 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, 0x1234_5678);
        cpu.registers.write(1, 0x0300_0000);
        cpu.registers.write(2, 5);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
            .{ .write = .{ .address = 0x0300_0005, .width = row.width, .access = .nonsequential, .value = row.value } },
        }, bus.recorded());
        try expectEqual(.nonsequential, cpu.next_fetch);
    }
}

// ARM DDI 0029E, 5.7, 5.8, 4.9.3 and 4.10.4.
test "each load with a register offset reads at r1 plus r2 and extends or rotates what it read as the ARM load of that kind does" {
    for ([_]struct { opcode: u16, r2: u32, width: u16, datum: u32, r0: u32 }{
        .{ .opcode = ldr_r0_r1_r2, .r2 = 4, .width = 32, .datum = 0x4433_2211, .r0 = 0x4433_2211 },
        .{ .opcode = ldr_r0_r1_r2, .r2 = 5, .width = 32, .datum = 0x4433_2211, .r0 = 0x1144_3322 },
        .{ .opcode = ldrh_r0_r1_r2, .r2 = 4, .width = 16, .datum = 0x80F1, .r0 = 0x0000_80F1 },
        .{ .opcode = ldrh_r0_r1_r2, .r2 = 5, .width = 16, .datum = 0x80F1, .r0 = 0xF100_0080 },
        .{ .opcode = ldrb_r0_r1_r2, .r2 = 5, .width = 8, .datum = 0xF1, .r0 = 0x0000_00F1 },
        .{ .opcode = ldsb_r0_r1_r2, .r2 = 5, .width = 8, .datum = 0xF1, .r0 = 0xFFFF_FFF1 },
        .{ .opcode = ldsb_r0_r1_r2, .r2 = 5, .width = 8, .datum = 0x71, .r0 = 0x0000_0071 },
        .{ .opcode = ldsh_r0_r1_r2, .r2 = 4, .width = 16, .datum = 0x80F1, .r0 = 0xFFFF_80F1 },
        .{ .opcode = ldsh_r0_r1_r2, .r2 = 5, .width = 16, .datum = 0x80F1, .r0 = 0xFFFF_FF80 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(1, 0x0300_0000);
        cpu.registers.write(2, row.r2);

        var bus: RecordingBus = .{ .read_data = &.{row.datum} };
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
            .{ .read = .{ .address = 0x0300_0000 + row.r2, .width = row.width, .access = .nonsequential } },
            .internal,
        }, bus.recorded());
        try expectEqual(row.r0, cpu.registers.read(0));
        try expectEqual(.sequential, cpu.next_fetch);
    }
}

const str_r0_r1_5: u16 = 0x6148;
const ldr_r0_r1_5: u16 = 0x6948;
const ldr_r0_r1_31: u16 = 0x6FC8;
const strb_r0_r1_5: u16 = 0x7148;
const ldrb_r0_r1_5: u16 = 0x7948;
const ldrb_r0_r1_31: u16 = 0x7FC8;

// ARM DDI 0029E, 5.9.
test "a transfer with an immediate offset counts the offset from r1 in words for a word and in bytes for a byte, which loads extended with zeros" {
    for ([_]struct { opcode: u16, access: RecordingBus.Cycle, r0: u32 }{
        .{ .opcode = str_r0_r1_5, .access = .{ .write = .{ .address = 0x0300_0014, .width = 32, .access = .nonsequential, .value = 0x1234_5678 } }, .r0 = 0x1234_5678 },
        .{ .opcode = ldr_r0_r1_5, .access = .{ .read = .{ .address = 0x0300_0014, .width = 32, .access = .nonsequential } }, .r0 = 0x4433_22F1 },
        .{ .opcode = ldr_r0_r1_31, .access = .{ .read = .{ .address = 0x0300_007C, .width = 32, .access = .nonsequential } }, .r0 = 0x4433_22F1 },
        .{ .opcode = strb_r0_r1_5, .access = .{ .write = .{ .address = 0x0300_0005, .width = 8, .access = .nonsequential, .value = 0x78 } }, .r0 = 0x1234_5678 },
        .{ .opcode = ldrb_r0_r1_5, .access = .{ .read = .{ .address = 0x0300_0005, .width = 8, .access = .nonsequential } }, .r0 = 0xF1 },
        .{ .opcode = ldrb_r0_r1_31, .access = .{ .read = .{ .address = 0x0300_001F, .width = 8, .access = .nonsequential } }, .r0 = 0xF1 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, 0x1234_5678);
        cpu.registers.write(1, 0x0300_0000);

        var bus: RecordingBus = .{ .read_data = &.{0x4433_22F1} };
        cpu.step(&bus);

        try expectEqual(row.access, bus.recorded()[1]);
        try expectEqual(row.r0, cpu.registers.read(0));
    }
}

const strh_r0_r1_5: u16 = 0x8148;
const ldrh_r0_r1_5: u16 = 0x8948;
const ldrh_r0_r1_31: u16 = 0x8FC8;

// ARM DDI 0029E, 5.10.
test "a halfword transfer counts its offset from r1 in halfwords and loads a halfword extended with zeros" {
    for ([_]struct { opcode: u16, access: RecordingBus.Cycle, r0: u32 }{
        .{ .opcode = strh_r0_r1_5, .access = .{ .write = .{ .address = 0x0300_000A, .width = 16, .access = .nonsequential, .value = 0x5678 } }, .r0 = 0x1234_5678 },
        .{ .opcode = ldrh_r0_r1_5, .access = .{ .read = .{ .address = 0x0300_000A, .width = 16, .access = .nonsequential } }, .r0 = 0x80F1 },
        .{ .opcode = ldrh_r0_r1_31, .access = .{ .read = .{ .address = 0x0300_003E, .width = 16, .access = .nonsequential } }, .r0 = 0x80F1 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, 0x1234_5678);
        cpu.registers.write(1, 0x0300_0000);

        var bus: RecordingBus = .{ .read_data = &.{0x80F1} };
        cpu.step(&bus);

        try expectEqual(row.access, bus.recorded()[1]);
        try expectEqual(row.r0, cpu.registers.read(0));
    }
}

const str_r3_sp_0x10: u16 = 0x9304;
const ldr_r3_sp_0x10: u16 = 0x9B04;
const ldr_r3_sp_0x3fc: u16 = 0x9BFF;

// ARM DDI 0029E, 5.11.
test "an SP-relative transfer counts its offset in words from the current mode's r13" {
    for ([_]struct { opcode: u16, access: RecordingBus.Cycle, r3: u32 }{
        .{ .opcode = str_r3_sp_0x10, .access = .{ .write = .{ .address = 0x0300_7F10, .width = 32, .access = .nonsequential, .value = 0x1234_5678 } }, .r3 = 0x1234_5678 },
        .{ .opcode = ldr_r3_sp_0x10, .access = .{ .read = .{ .address = 0x0300_7F10, .width = 32, .access = .nonsequential } }, .r3 = 0x4433_2211 },
        .{ .opcode = ldr_r3_sp_0x3fc, .access = .{ .read = .{ .address = 0x0300_82FC, .width = 32, .access = .nonsequential } }, .r3 = 0x4433_2211 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.cpsr = .fromWord(0x0000_0030);
        cpu.registers.write(13, 0x0300_0000);
        cpu.registers.cpsr = .fromWord(0x0000_0032);
        cpu.registers.write(3, 0x1234_5678);
        cpu.registers.write(13, 0x0300_7F00);

        var bus: RecordingBus = .{ .read_data = &.{0x4433_2211} };
        cpu.step(&bus);

        try expectEqual(row.access, bus.recorded()[1]);
        try expectEqual(row.r3, cpu.registers.read(3));
    }
}

const add_r0_pc_0x10: u16 = 0xA004;
const add_r0_pc_0x3fc: u16 = 0xA0FF;
const add_r0_sp_0x10: u16 = 0xA804;
const add_r0_sp_0x3fc: u16 = 0xA8FF;

// ARM DDI 0029E, 5.12.
test "a load address adds its offset in words to the current mode's r13, or to r15 with bit 1 clear, leaving the flags as they were" {
    for ([_]struct { opcode: u16, address: u32, r0: u32 }{
        .{ .opcode = add_r0_pc_0x10, .address = 0x100, .r0 = 0x114 },
        .{ .opcode = add_r0_pc_0x10, .address = 0x102, .r0 = 0x114 },
        .{ .opcode = add_r0_pc_0x3fc, .address = 0x100, .r0 = 0x500 },
        .{ .opcode = add_r0_sp_0x10, .address = 0x100, .r0 = 0x0300_7F12 },
        .{ .opcode = add_r0_sp_0x3fc, .address = 0x100, .r0 = 0x0300_82FE },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, row.address);
        cpu.registers.cpsr = .fromWord(0xF000_0032);
        cpu.registers.write(13, 0x0300_7F02);
        const cpsr_before = cpu.registers.cpsr;

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.r0, cpu.registers.read(0));
        try expectEqual(cpsr_before, cpu.registers.cpsr);
    }
}

const add_sp_8: u16 = 0xB002;
const add_sp_0x1fc: u16 = 0xB07F;
const sub_sp_8: u16 = 0xB082;
const sub_sp_0x1fc: u16 = 0xB0FF;

// ARM DDI 0029E, 5.13.
test "a stack pointer adjustment adds or subtracts its offset in words on the current mode's r13, leaving the flags as they were" {
    for ([_]struct { opcode: u16, r13_before: u32, r13: u32 }{
        .{ .opcode = add_sp_8, .r13_before = 0x0300_7F00, .r13 = 0x0300_7F08 },
        .{ .opcode = add_sp_0x1fc, .r13_before = 0x0300_7F00, .r13 = 0x0300_80FC },
        .{ .opcode = sub_sp_8, .r13_before = 0x0300_7F00, .r13 = 0x0300_7EF8 },
        .{ .opcode = sub_sp_0x1fc, .r13_before = 0x0000_0100, .r13 = 0xFFFF_FF04 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.cpsr = .fromWord(0xF000_0032);
        cpu.registers.write(13, row.r13_before);
        const cpsr_before = cpu.registers.cpsr;

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.r13, cpu.registers.read(13));
        try expectEqual(cpsr_before, cpu.registers.cpsr);
    }
}

const push_r0: u16 = 0xB401;
const push_r0_lr: u16 = 0xB501;
const pop_r0: u16 = 0xBC01;
const pop_r0_pc: u16 = 0xBD01;

// ARM DDI 0029E, 5.14, and ARM DDI 0029G, Table 6-13.
test "a push stores its list, then r14 if asked, below the current mode's r13 and moves r13 down to the block" {
    for ([_]struct { opcode: u16, r13: u32, writes: []const RecordingBus.Cycle }{
        .{ .opcode = push_r0, .r13 = 0x0300_7EFC, .writes = &.{
            .{ .write = .{ .address = 0x0300_7EFC, .width = 32, .access = .nonsequential, .value = 0x11 } },
        } },
        .{ .opcode = push_r0_lr, .r13 = 0x0300_7EF8, .writes = &.{
            .{ .write = .{ .address = 0x0300_7EF8, .width = 32, .access = .nonsequential, .value = 0x11 } },
            .{ .write = .{ .address = 0x0300_7EFC, .width = 32, .access = .sequential, .value = 0x22 } },
        } },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.cpsr = .fromWord(0x0000_0030);
        cpu.registers.write(13, 0x0300_0000);
        cpu.registers.cpsr = .fromWord(0x0000_0032);
        cpu.registers.write(0, 0x11);
        cpu.registers.write(13, 0x0300_7F00);
        cpu.registers.write(14, 0x22);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(RecordingBus.Cycle{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } }, bus.recorded()[0]);
        try expectEqualSlices(RecordingBus.Cycle, row.writes, bus.recorded()[1..]);
        try expectEqual(row.r13, cpu.registers.read(13));
        try expectEqual(.nonsequential, cpu.next_fetch);
    }
}

// ARM DDI 0029E, 5.14, and ARM DDI 0029G, Table 6-12.
test "a pop loads its list from the current mode's r13 upwards and moves r13 past the block" {
    var cpu = aboutToExecute(pop_r0, 0x100);
    cpu.registers.cpsr = .fromWord(0x0000_0030);
    cpu.registers.write(13, 0x0300_0000);
    cpu.registers.cpsr = .fromWord(0x0000_0032);
    cpu.registers.write(13, 0x0300_7EFC);

    var bus: RecordingBus = .{ .read_data = &.{0x11} };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
        .{ .read = .{ .address = 0x0300_7EFC, .width = 32, .access = .nonsequential } },
        .internal,
    }, bus.recorded());
    try expectEqual(0x11, cpu.registers.read(0));
    try expectEqual(0x0300_7F00, cpu.registers.read(13));
    try expectEqual(0x104, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029E, 5.14.
test "a pop of r15 refills the pipeline from the loaded value less bit 0, staying in Thumb state whatever bit 0 was" {
    for ([_]u32{ 0x200, 0x201 }) |loaded| {
        var cpu = aboutToExecute(pop_r0_pc, 0x100);
        cpu.registers.write(13, 0x0300_7EF8);

        var bus: RecordingBus = .{ .read_data = &.{ 0x11, loaded } };
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
            .{ .read = .{ .address = 0x0300_7EF8, .width = 32, .access = .nonsequential } },
            .{ .read = .{ .address = 0x0300_7EFC, .width = 32, .access = .sequential } },
            .internal,
            .{ .fetch = .{ .address = 0x200, .width = 16, .access = .nonsequential } },
            .{ .fetch = .{ .address = 0x202, .width = 16, .access = .sequential } },
        }, bus.recorded());
        try expectEqual(0x11, cpu.registers.read(0));
        try expectEqual(0x0300_7F00, cpu.registers.read(13));
        try expectEqual(true, cpu.registers.cpsr.thumb);
    }
}

const stmia_r1_list_r0_r1: u16 = 0xC103;
const stmia_r1_list_r1_r2: u16 = 0xC106;
const ldmia_r1_list_r0: u16 = 0xC901;
const ldmia_r1_list_r0_r1: u16 = 0xC903;

// ARM DDI 0029E, 5.15 and 4.11.6.
test "a multiple store writes its list from the base upwards and the base past the block, storing the base unchanged only when it is first in the list" {
    for ([_]struct { opcode: u16, stored: [2]u32 }{
        .{ .opcode = stmia_r1_list_r0_r1, .stored = .{ 0x11, 0x0300_0008 } },
        .{ .opcode = stmia_r1_list_r1_r2, .stored = .{ 0x0300_0000, 0x22 } },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, 0x11);
        cpu.registers.write(1, 0x0300_0000);
        cpu.registers.write(2, 0x22);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
            .{ .write = .{ .address = 0x0300_0000, .width = 32, .access = .nonsequential, .value = row.stored[0] } },
            .{ .write = .{ .address = 0x0300_0004, .width = 32, .access = .sequential, .value = row.stored[1] } },
        }, bus.recorded());
        try expectEqual(0x0300_0008, cpu.registers.read(1));
        try expectEqual(.nonsequential, cpu.next_fetch);
    }
}

// ARM DDI 0029E, 5.15 and 4.11.6.
test "a multiple load reads its list from the base upwards and writes the base past the block, unless the base is in the list" {
    for ([_]struct { opcode: u16, read_data: []const u32, cycles: []const RecordingBus.Cycle, r1: u32 }{
        .{ .opcode = ldmia_r1_list_r0, .read_data = &.{0x11}, .r1 = 0x0300_0004, .cycles = &.{
            .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
            .{ .read = .{ .address = 0x0300_0000, .width = 32, .access = .nonsequential } },
            .internal,
        } },
        .{ .opcode = ldmia_r1_list_r0_r1, .read_data = &.{ 0x11, 0x22 }, .r1 = 0x22, .cycles = &.{
            .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
            .{ .read = .{ .address = 0x0300_0000, .width = 32, .access = .nonsequential } },
            .{ .read = .{ .address = 0x0300_0004, .width = 32, .access = .sequential } },
            .internal,
        } },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(1, 0x0300_0000);

        var bus: RecordingBus = .{ .read_data = row.read_data };
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, row.cycles, bus.recorded());
        try expectEqual(0x11, cpu.registers.read(0));
        try expectEqual(row.r1, cpu.registers.read(1));
        try expectEqual(.sequential, cpu.next_fetch);
    }
}

const push_empty_list: u16 = 0xB400;
const pop_empty_list: u16 = 0xBC00;
const stmia_r1_empty_list: u16 = 0xC100;
const ldmia_r1_empty_list: u16 = 0xC900;

test "a push or multiple store with an empty list stores the instruction's address plus 6 alone, in a block of 64 bytes" {
    for ([_]struct { opcode: u16, base: u4, address: u32, written_back: u32 }{
        .{ .opcode = push_empty_list, .base = 13, .address = 0x0FC0, .written_back = 0x0FC0 },
        .{ .opcode = stmia_r1_empty_list, .base = 1, .address = 0x1000, .written_back = 0x1040 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(row.base, 0x1000);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
            .{ .write = .{ .address = row.address, .width = 32, .access = .nonsequential, .value = 0x106 } },
        }, bus.recorded());
        try expectEqual(row.written_back, cpu.registers.read(row.base));
    }
}

test "a pop or multiple load with an empty list loads r15 alone, less bit 0, in a block of 64 bytes, leaving the CPSR as it was" {
    for ([_]struct { opcode: u16, base: u4 }{
        .{ .opcode = pop_empty_list, .base = 13 },
        .{ .opcode = ldmia_r1_empty_list, .base = 1 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.cpsr = .fromWord(0x0000_0033);
        cpu.registers.writeSpsr(.fromWord(0xF000_0010));
        cpu.registers.write(row.base, 0x1000);

        var bus: RecordingBus = .{ .read_data = &.{0x201} };
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
            .{ .read = .{ .address = 0x1000, .width = 32, .access = .nonsequential } },
            .internal,
            .{ .fetch = .{ .address = 0x200, .width = 16, .access = .nonsequential } },
            .{ .fetch = .{ .address = 0x202, .width = 16, .access = .sequential } },
        }, bus.recorded());
        try expectEqual(0x1040, cpu.registers.read(row.base));
        try expectEqual(0x202, cpu.registers.read(15));
        try expectEqual(0x0000_0033, @backingInt(cpu.registers.cpsr));
    }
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

const swi_0x12: u16 = 0xDF12;

// ARM DDI 0029G, Table 6-15.
test "a software interrupt fetches once more, then refills the pipeline from address 8 with words" {
    var cpu = aboutToExecute(swi_0x12, 0x100);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
        .{ .fetch = .{ .address = 0x8, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0xC, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0xC, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029G, Table 2-3.
test "a software interrupt leaves the following instruction's address in the Supervisor r14 and the interrupted CPSR, T bit set, in the Supervisor SPSR" {
    var cpu = aboutToExecute(swi_0x12, 0x100);
    cpu.registers.cpsr = .fromWord(0xA000_0030);
    cpu.registers.write(14, 0x1234_5678);
    const interrupted = cpu.registers.cpsr;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(.supervisor, cpu.registers.cpsr.mode);
    try expectEqual(0x102, cpu.registers.read(14));
    try expectEqual(interrupted, cpu.registers.readSpsr());
    try expectEqual(0x1234_5678, cpu.registers.readIn(.user, 14));
}

// ARM DDI 0029G, 2.8.2 and Table 2-4.
test "a software interrupt enters Supervisor mode in ARM state with IRQs disabled and every other CPSR bit as it was" {
    for ([_]struct { before: u32, after: u32 }{
        .{ .before = 0xF000_0030, .after = 0xF000_0093 },
        .{ .before = 0x0FFF_FF7F, .after = 0x0FFF_FFD3 },
    }) |row| {
        var cpu = aboutToExecute(swi_0x12, 0x100);
        cpu.registers.cpsr = .fromWord(row.before);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.after, @backingInt(cpu.registers.cpsr));
    }
}

const undefined_in_the_stack_group: u16 = 0xB100;
const undefined_with_condition_14: u16 = 0xDE00;
const undefined_after_branch: u16 = 0xE800;

// ARM DDI 0029G, Table 6-21.
test "an undefined instruction follows its fetch with an internal cycle, then refills the pipeline from address 4 with words" {
    for ([_]u16{ undefined_in_the_stack_group, undefined_with_condition_14, undefined_after_branch }) |opcode| {
        var cpu = aboutToExecute(opcode, 0x100);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x104, .width = 16, .access = .sequential } },
            .internal,
            .{ .fetch = .{ .address = 0x4, .width = 32, .access = .nonsequential } },
            .{ .fetch = .{ .address = 0x8, .width = 32, .access = .sequential } },
        }, bus.recorded());
        try expectEqual(0x8, cpu.registers.read(15));
        try expectEqual(.sequential, cpu.next_fetch);
    }
}

// ARM DDI 0029G, 2.8.2, Table 2-3 and Table 2-4.
test "an undefined instruction enters Undefined mode in ARM state with IRQs disabled, leaving the following instruction's address in r14 and the interrupted CPSR in the SPSR" {
    var cpu = aboutToExecute(undefined_with_condition_14, 0x100);
    cpu.registers.cpsr = .fromWord(0xF000_0030);
    cpu.registers.write(14, 0x1234_5678);
    const interrupted = cpu.registers.cpsr;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0xF000_009B, @backingInt(cpu.registers.cpsr));
    try expectEqual(0x102, cpu.registers.read(14));
    try expectEqual(interrupted, cpu.registers.readSpsr());
    try expectEqual(0x1234_5678, cpu.registers.readIn(.user, 14));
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
