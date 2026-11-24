const std = @import("std");
const Cpu = @import("../Cpu.zig");
const ProgramStatus = @import("Registers.zig").ProgramStatus;
const arithmetic = @import("arithmetic.zig");
const Condition = @import("condition.zig").Condition;

pub fn execute(cpu: *Cpu, bus: anytype, opcode: u32) void {
    const condition: Condition = @fromBackingInt(@as(u4, @intCast(opcode >> 28)));
    if (!condition.holds(cpu.registers.cpsr)) return;

    switch (decode(opcode)) {
        .branch => |instruction| branch(cpu, bus, instruction),
        .branch_exchange => |instruction| branchExchange(cpu, bus, instruction),
        .data_processing => |instruction| dataProcessing(cpu, bus, instruction),
        .multiply => |instruction| multiply(cpu, bus, instruction),
        .multiply_long => |instruction| multiplyLong(cpu, bus, instruction),
        .single_transfer => |instruction| singleTransfer(cpu, bus, instruction),
        .halfword_transfer => |instruction| halfwordTransfer(cpu, bus, instruction),
        .swap => |instruction| swap(cpu, bus, instruction),
        .block_transfer => |instruction| blockTransfer(cpu, bus, instruction),
        .read_status => |instruction| readStatus(cpu, instruction),
        .write_status => |instruction| writeStatus(cpu, instruction),
        .register_copy => |instruction| registerCopy(cpu, bus, instruction),
        .software_interrupt => cpu.enterException(bus, .software_interrupt),
        .undefined => undefinedInstruction(cpu, bus),
    }
}

const Instruction = union(enum) {
    branch: Branch,
    branch_exchange: BranchExchange,
    data_processing: DataProcessing,
    multiply: Multiply,
    multiply_long: MultiplyLong,
    single_transfer: SingleTransfer,
    halfword_transfer: HalfwordTransfer,
    swap: Swap,
    block_transfer: BlockTransfer,
    read_status: ReadStatus,
    write_status: WriteStatus,
    register_copy: RegisterCopy,
    software_interrupt,
    undefined,
};

fn decode(opcode: u32) Instruction {
    switch (@as(u3, @truncate(opcode >> 25))) {
        0b000, 0b001 => {
            if (opcode & 0x0F80_00F0 == 0x0000_0090) return .{ .multiply = @fromBackingInt(opcode) };
            if (opcode & 0x0F80_00F0 == 0x0080_0090) return .{ .multiply_long = @fromBackingInt(opcode) };
            if (opcode & 0x0F00_00F0 == 0x0100_0090) return .{ .swap = @fromBackingInt(opcode) };
            if (opcode & 0x0FB0_0010 == 0x0100_0000) return .{ .read_status = @fromBackingInt(opcode) };
            if (opcode & 0x0FB0_0010 == 0x0120_0000) return .{ .write_status = @fromBackingInt(opcode) };
            if (opcode & 0x0FB0_0000 == 0x0320_0000) return .{ .write_status = @fromBackingInt(opcode) };
            if (opcode & 0x0FB0_0000 == 0x0300_0000) return .{ .register_copy = @fromBackingInt(opcode) };
            if (opcode & 0x0F90_0090 == 0x0100_0010) return .{ .branch_exchange = @fromBackingInt(opcode) };

            const instruction: DataProcessing = @fromBackingInt(opcode);
            const operand: RegisterShiftedRegister = @bitCast(instruction.operand);

            const is_halfword_transfer = !instruction.immediate and operand.by_register and operand.zero != 0;
            if (is_halfword_transfer) return .{ .halfword_transfer = @fromBackingInt(opcode) };
            return .{ .data_processing = instruction };
        },
        0b010, 0b011 => {
            const instruction: SingleTransfer = @fromBackingInt(opcode);
            const offset: ShiftedRegister = @bitCast(instruction.offset);

            if (instruction.register_offset and offset.by_register) return .undefined;
            return .{ .single_transfer = instruction };
        },
        0b100 => return .{ .block_transfer = @fromBackingInt(opcode) },
        0b101 => return .{ .branch = @fromBackingInt(opcode) },
        0b110 => return .undefined,
        0b111 => return if (opcode >> 24 & 1 == 1) .software_interrupt else .undefined,
    }
}

const DataProcessing = packed struct(u32) {
    operand: u12,
    destination: u4,
    first_operand: u4,
    set_flags: bool,
    operation: Operation,
    immediate: bool,
    format: u2,
    condition: Condition,

    const Operation = enum(u4) {
        bitwise_and,
        exclusive_or,
        subtract,
        reverse_subtract,
        add,
        add_with_carry,
        subtract_with_carry,
        reverse_subtract_with_carry,
        test_bits,
        test_equivalence,
        compare,
        compare_negative,
        bitwise_or,
        move,
        bit_clear,
        move_not,

        fn discardsResult(operation: Operation) bool {
            return switch (operation) {
                .test_bits, .test_equivalence, .compare, .compare_negative => true,
                else => false,
            };
        }
    };
};

const RotatedImmediate = packed struct(u12) {
    value: u8,
    half_rotation: u4,
};

const ShiftedRegister = packed struct(u12) {
    register: u4,
    by_register: bool,
    kind: arithmetic.Shift,
    amount: u5,
};

const RegisterShiftedRegister = packed struct(u12) {
    register: u4,
    by_register: bool,
    kind: arithmetic.Shift,
    zero: u1,
    amount_register: u4,
};

fn dataProcessing(cpu: *Cpu, bus: anytype, instruction: DataProcessing) void {
    const flags = cpu.registers.cpsr;
    const shifted: ShiftedRegister = @bitCast(instruction.operand);

    var first: u32 = undefined;
    var second: arithmetic.Shifted = undefined;
    if (instruction.immediate) {
        const immediate: RotatedImmediate = @bitCast(instruction.operand);
        first = cpu.registers.read(instruction.first_operand);
        second = arithmetic.shift(.rotate_right, immediate.value, 2 * @as(u8, immediate.half_rotation), flags.carry);
    } else if (!shifted.by_register) {
        first = cpu.registers.read(instruction.first_operand);
        second = arithmetic.shiftByEncodedAmount(shifted.kind, cpu.registers.read(shifted.register), shifted.amount, flags.carry);
    } else {
        const by_register: RegisterShiftedRegister = @bitCast(instruction.operand);
        const amount: u8 = @truncate(cpu.registers.read(by_register.amount_register));
        bus.internal();
        first = readAfterFirstCycle(cpu, instruction.first_operand);
        second = arithmetic.shift(by_register.kind, readAfterFirstCycle(cpu, by_register.register), amount, flags.carry);
    }

    var result: arithmetic.Sum = .{ .value = undefined, .carry = second.carry, .overflow = flags.overflow };
    switch (instruction.operation) {
        .bitwise_and, .test_bits => result.value = first & second.value,
        .exclusive_or, .test_equivalence => result.value = first ^ second.value,
        .subtract, .compare => result = arithmetic.add(first, ~second.value, true),
        .reverse_subtract => result = arithmetic.add(second.value, ~first, true),
        .add, .compare_negative => result = arithmetic.add(first, second.value, false),
        .add_with_carry => result = arithmetic.add(first, second.value, flags.carry),
        .subtract_with_carry => result = arithmetic.add(first, ~second.value, flags.carry),
        .reverse_subtract_with_carry => result = arithmetic.add(second.value, ~first, flags.carry),
        .bitwise_or => result.value = first | second.value,
        .move => result.value = second.value,
        .bit_clear => result.value = first & ~second.value,
        .move_not => result.value = ~second.value,
    }

    if (instruction.set_flags) {
        cpu.registers.cpsr.negative = result.value >> 31 != 0;
        cpu.registers.cpsr.zero = result.value == 0;
        cpu.registers.cpsr.carry = result.carry;
        cpu.registers.cpsr.overflow = result.overflow;
        if (instruction.destination == 15) cpu.writeStatusKeepingPipeline(cpu.registers.readSpsr());
    }

    if (instruction.operation.discardsResult()) return;
    if (instruction.destination == 15) {
        cpu.jump(bus, result.value);
    } else {
        cpu.registers.write(instruction.destination, result.value);
    }
}

// ARM DDI 0029G, Table 6-4.
fn readAfterFirstCycle(cpu: *const Cpu, number: u4) u32 {
    const value = cpu.registers.read(number);
    return if (number == 15) value +% 4 else value;
}

const Multiply = packed struct(u32) {
    multiplicand: u4,
    format_low: u4,
    multiplier: u4,
    addend: u4,
    destination: u4,
    set_flags: bool,
    accumulate: bool,
    format: u6,
    condition: Condition,
};

fn multiply(cpu: *Cpu, bus: anytype, instruction: Multiply) void {
    const product = arithmetic.multiply(
        readAfterFirstCycle(cpu, instruction.multiplicand),
        readAfterFirstCycle(cpu, instruction.multiplier),
        if (instruction.accumulate) readAfterFirstCycle(cpu, instruction.addend) else 0,
    );
    for (0..product.cycles) |_| bus.internal();
    if (instruction.accumulate) bus.internal();

    if (instruction.set_flags) {
        cpu.registers.cpsr.negative = product.value >> 31 != 0;
        cpu.registers.cpsr.zero = product.value == 0;
        cpu.registers.cpsr.carry = product.carry;
    }

    if (instruction.destination == 15) {
        cpu.jump(bus, product.value);
    } else {
        cpu.registers.write(instruction.destination, product.value);
    }
}

const MultiplyLong = packed struct(u32) {
    multiplicand: u4,
    format_low: u4,
    multiplier: u4,
    destination_low: u4,
    destination_high: u4,
    set_flags: bool,
    accumulate: bool,
    signedness: arithmetic.Signedness,
    format: u5,
    condition: Condition,
};

fn multiplyLong(cpu: *Cpu, bus: anytype, instruction: MultiplyLong) void {
    const addend_high: u64 = readAfterFirstCycle(cpu, instruction.destination_high);
    const addend_low = readAfterFirstCycle(cpu, instruction.destination_low);
    const product = arithmetic.multiplyLong(
        instruction.signedness,
        readAfterFirstCycle(cpu, instruction.multiplicand),
        readAfterFirstCycle(cpu, instruction.multiplier),
        if (instruction.accumulate) addend_high << 32 | addend_low else 0,
    );
    for (0..product.cycles) |_| bus.internal();
    bus.internal();
    if (instruction.accumulate) bus.internal();

    if (instruction.set_flags) {
        cpu.registers.cpsr.negative = product.value >> 63 != 0;
        cpu.registers.cpsr.zero = product.value == 0;
        cpu.registers.cpsr.carry = product.carry;
    }

    cpu.registers.write(instruction.destination_low, @truncate(product.value));
    cpu.registers.write(instruction.destination_high, @intCast(product.value >> 32));
    if (instruction.destination_low == 15 or instruction.destination_high == 15) cpu.jump(bus, cpu.registers.read(15));
}

const SingleTransfer = packed struct(u32) {
    offset: u12,
    register: u4,
    base: u4,
    load: bool,
    write_back: bool,
    byte: bool,
    add_offset: bool,
    pre_indexed: bool,
    register_offset: bool,
    format: u2,
    condition: Condition,
};

fn singleTransfer(cpu: *Cpu, bus: anytype, instruction: SingleTransfer) void {
    const shifted: ShiftedRegister = @bitCast(instruction.offset);
    const magnitude = if (instruction.register_offset)
        arithmetic.shiftByEncodedAmount(shifted.kind, cpu.registers.read(shifted.register), shifted.amount, cpu.registers.cpsr.carry).value
    else
        instruction.offset;
    const offset = if (instruction.add_offset) magnitude else 0 -% magnitude;

    const base = cpu.registers.read(instruction.base);
    const address = if (instruction.pre_indexed) base +% offset else base;
    const writes_back = instruction.write_back or !instruction.pre_indexed;
    const written_back = readAfterFirstCycle(cpu, instruction.base) +% offset;

    if (instruction.load) {
        const value = if (instruction.byte)
            bus.read(u8, address, .nonsequential)
        else
            arithmetic.wordAsLoaded(address, bus.read(u32, address, .nonsequential));
        bus.internal();

        if (writes_back) cpu.registers.write(instruction.base, written_back);
        cpu.registers.write(instruction.register, value);
        if (instruction.register == 15 or (writes_back and instruction.base == 15)) cpu.jump(bus, cpu.registers.read(15));
    } else {
        const value = readAfterFirstCycle(cpu, instruction.register);
        if (instruction.byte) {
            bus.write(u8, address, .nonsequential, @truncate(value));
        } else {
            bus.write(u32, address, .nonsequential, value);
        }

        if (writes_back) cpu.registers.write(instruction.base, written_back);
        if (writes_back and instruction.base == 15) {
            cpu.jump(bus, written_back);
        } else {
            cpu.next_fetch = .nonsequential;
        }
    }
}

const HalfwordTransfer = packed struct(u32) {
    offset_low: u4,
    format_low: u1,
    kind: enum(u2) { multiply_or_swap, halfword, signed_byte, signed_halfword },
    format_middle: u1,
    offset_high: u4,
    register: u4,
    base: u4,
    load: bool,
    write_back: bool,
    immediate_offset: bool,
    add_offset: bool,
    pre_indexed: bool,
    format: u3,
    condition: Condition,
};

fn halfwordTransfer(cpu: *Cpu, bus: anytype, instruction: HalfwordTransfer) void {
    const magnitude = if (instruction.immediate_offset)
        @as(u32, instruction.offset_high) << 4 | instruction.offset_low
    else
        cpu.registers.read(instruction.offset_low);
    const offset = if (instruction.add_offset) magnitude else 0 -% magnitude;

    const base = cpu.registers.read(instruction.base);
    const address = if (instruction.pre_indexed) base +% offset else base;
    const writes_back = instruction.write_back or !instruction.pre_indexed;
    const written_back = readAfterFirstCycle(cpu, instruction.base) +% offset;

    if (instruction.load) {
        const value = switch (instruction.kind) {
            .multiply_or_swap => unreachable,
            .halfword => arithmetic.halfwordAsLoaded(address, bus.read(u16, address, .nonsequential)),
            .signed_byte => arithmetic.signExtended(bus.read(u8, address, .nonsequential)),
            .signed_halfword => arithmetic.signedHalfwordAsLoaded(address, bus.read(u16, address, .nonsequential)),
        };
        bus.internal();

        if (writes_back) cpu.registers.write(instruction.base, written_back);
        cpu.registers.write(instruction.register, value);
        if (instruction.register == 15 or (writes_back and instruction.base == 15)) cpu.jump(bus, cpu.registers.read(15));
    } else {
        const value = readAfterFirstCycle(cpu, instruction.register);
        switch (instruction.kind) {
            .multiply_or_swap => unreachable,
            .halfword, .signed_halfword => bus.write(u16, address, .nonsequential, @truncate(value)),
            .signed_byte => bus.write(u8, address, .nonsequential, @truncate(value)),
        }

        if (writes_back) cpu.registers.write(instruction.base, written_back);
        if (writes_back and instruction.base == 15) {
            cpu.jump(bus, written_back);
        } else {
            cpu.next_fetch = .nonsequential;
        }
    }
}

const Swap = packed struct(u32) {
    source: u4,
    format_low: u8,
    destination: u4,
    base: u4,
    format_middle: u2,
    byte: bool,
    format: u5,
    condition: Condition,
};

fn swap(cpu: *Cpu, bus: anytype, instruction: Swap) void {
    const address = readAfterFirstCycle(cpu, instruction.base);
    const source = readAfterFirstCycle(cpu, instruction.source);

    bus.lock();
    const value = if (instruction.byte)
        bus.read(u8, address, .nonsequential)
    else
        arithmetic.wordAsLoaded(address, bus.read(u32, address, .nonsequential));
    if (instruction.byte) {
        bus.write(u8, address, .nonsequential, @truncate(source));
    } else {
        bus.write(u32, address, .nonsequential, source);
    }
    bus.unlock();
    bus.internal();

    cpu.registers.write(instruction.destination, value);
    if (instruction.destination == 15) cpu.jump(bus, value);
}

pub const BlockTransfer = packed struct(u32) {
    register_list: u16,
    base: u4,
    load: bool,
    write_back: bool,
    restore_status_or_user_bank: bool,
    ascending: bool,
    pre_indexed: bool,
    format: u3 = 0b100,
    condition: Condition = .always,
};

pub fn blockTransfer(cpu: *Cpu, bus: anytype, instruction: BlockTransfer) void {
    const list: u16 = if (instruction.register_list == 0) 1 << 15 else instruction.register_list;
    const size: u32 = if (instruction.register_list == 0) 64 else 4 * @as(u32, @popCount(list));

    const base = cpu.registers.read(instruction.base);
    const written_back = if (instruction.ascending) base +% size else base -% size;
    const writes_back_into_r15 = instruction.write_back and instruction.base == 15;
    const loads_r15 = instruction.load and list >> 15 == 1;
    const bank = if (instruction.restore_status_or_user_bank and !loads_r15) .user else cpu.registers.cpsr.mode;

    var address = if (instruction.ascending)
        (if (instruction.pre_indexed) base +% 4 else base)
    else
        (if (instruction.pre_indexed) written_back else written_back +% 4);
    var access: Cpu.Access = .nonsequential;

    if (instruction.load) {
        if (instruction.write_back) cpu.registers.writeIn(bank, instruction.base, written_back);
        for (0..16) |index| {
            const number: u4 = @intCast(index);
            if (list >> number & 1 == 0) continue;

            cpu.registers.writeIn(bank, number, bus.read(u32, address, access));
            address +%= 4;
            access = .sequential;
        }
        bus.internal();

        if (instruction.restore_status_or_user_bank and loads_r15) cpu.registers.cpsr = cpu.registers.readSpsr();
        if (loads_r15 or writes_back_into_r15) cpu.jump(bus, cpu.registers.read(15));
    } else {
        const first_stored = @ctz(list);
        for (0..16) |index| {
            const number: u4 = @intCast(index);
            if (list >> number & 1 == 0) continue;

            const stores_new_base = instruction.write_back and number == instruction.base and number != first_stored;
            const value = if (stores_new_base)
                written_back
            else if (number == 15)
                cpu.registers.read(15) +% cpu.instructionWidth()
            else
                cpu.registers.readIn(bank, number);
            bus.write(u32, address, access, value);
            address +%= 4;
            access = .sequential;
        }

        if (instruction.write_back) cpu.registers.writeIn(bank, instruction.base, written_back);
        if (writes_back_into_r15) {
            cpu.jump(bus, written_back);
        } else {
            cpu.next_fetch = .nonsequential;
        }
    }
}

const Branch = packed struct(u32) {
    offset: i24,
    link: bool,
    format: u3,
    condition: Condition,
};

fn branch(cpu: *Cpu, bus: anytype, opcode: Branch) void {
    const pc = cpu.registers.read(15);
    if (opcode.link) cpu.registers.write(14, pc -% 4);
    cpu.jump(bus, pc +% @as(u32, @bitCast(@as(i32, opcode.offset) << 2)));
}

const StatusRegister = enum(u1) { cpsr, spsr };

const StatusBytes = packed struct(u4) {
    bits_7_to_0: bool,
    bits_15_to_8: bool,
    bits_23_to_16: bool,
    bits_31_to_24: bool,

    fn mask(bytes: StatusBytes) u32 {
        var bits: u32 = 0;
        if (bytes.bits_7_to_0) bits |= 0x0000_00FF;
        if (bytes.bits_15_to_8) bits |= 0x0000_FF00;
        if (bytes.bits_23_to_16) bits |= 0x00FF_0000;
        if (bytes.bits_31_to_24) bits |= 0xFF00_0000;
        return bits;
    }
};

fn readStatusRegister(cpu: *const Cpu, register: StatusRegister) ProgramStatus {
    return switch (register) {
        .cpsr => cpu.registers.cpsr,
        .spsr => cpu.registers.readSpsr(),
    };
}

fn writeStatusRegister(cpu: *Cpu, register: StatusRegister, status: ProgramStatus) void {
    switch (register) {
        .cpsr => cpu.writeStatusKeepingPipeline(status),
        .spsr => cpu.registers.writeSpsr(status),
    }
}

fn writeStatusBytes(cpu: *Cpu, register: StatusRegister, bytes: StatusBytes, source: u32) void {
    // ARM DDI 0029E, 4.6.1.
    const is_user_cpsr = register == .cpsr and cpu.registers.cpsr.mode == .user;
    const written_bits = if (is_user_cpsr) bytes.mask() & 0xFF00_0000 else bytes.mask();
    const kept = @backingInt(readStatusRegister(cpu, register)) & ~written_bits;
    writeStatusRegister(cpu, register, .fromWord(kept | (source & written_bits)));
}

const BranchExchange = packed struct(u32) {
    source: u4,
    format_low: u8,
    destination: u4,
    written: StatusBytes,
    format_middle: u2,
    status: StatusRegister,
    format: u5,
    condition: Condition,
};

// ARM DDI 0029E, 4.3.
fn branchExchange(cpu: *Cpu, bus: anytype, instruction: BranchExchange) void {
    const value = cpu.registers.read(instruction.source);

    const writes_only_the_thumb_bit = instruction.written.bits_7_to_0 and instruction.written.bits_31_to_24;
    if (writes_only_the_thumb_bit) {
        var status = readStatusRegister(cpu, instruction.status);
        status.thumb = value & 1 != 0;
        writeStatusRegister(cpu, instruction.status, status);
    } else {
        writeStatusBytes(cpu, instruction.status, instruction.written, value);
    }

    if (instruction.destination == 15) {
        cpu.jump(bus, value);
    } else {
        cpu.registers.write(instruction.destination, value);
    }
}

const ReadStatus = packed struct(u32) {
    format_low: u12,
    destination: u4,
    format_middle: u6,
    source: StatusRegister,
    format: u5,
    condition: Condition,
};

fn readStatus(cpu: *Cpu, instruction: ReadStatus) void {
    cpu.registers.write(instruction.destination, @backingInt(readStatusRegister(cpu, instruction.source)));
}

const WriteStatus = packed struct(u32) {
    operand: u12,
    format_low: u4,
    written: StatusBytes,
    format_middle: u2,
    destination: StatusRegister,
    format_high: u2,
    immediate: bool,
    format: u2,
    condition: Condition,
};

fn writeStatus(cpu: *Cpu, instruction: WriteStatus) void {
    const immediate: RotatedImmediate = @bitCast(instruction.operand);
    const shifted: ShiftedRegister = @bitCast(instruction.operand);
    const source = if (instruction.immediate)
        arithmetic.shift(.rotate_right, immediate.value, 2 * @as(u8, immediate.half_rotation), cpu.registers.cpsr.carry).value
    else
        arithmetic.shiftByEncodedAmount(shifted.kind, cpu.registers.read(shifted.register), shifted.amount, cpu.registers.cpsr.carry).value;

    writeStatusBytes(cpu, instruction.destination, instruction.written, source);
}

const RegisterCopy = packed struct(u32) {
    format_low: u12,
    destination: u4,
    source: u4,
    format: u8,
    condition: Condition,
};

fn registerCopy(cpu: *Cpu, bus: anytype, instruction: RegisterCopy) void {
    const value = cpu.registers.read(instruction.source);
    if (instruction.destination == 15) {
        cpu.jump(bus, value);
    } else {
        cpu.registers.write(instruction.destination, value);
    }
}

// ARM DDI 0029G, Table 6-21.
fn undefinedInstruction(cpu: *Cpu, bus: anytype) void {
    bus.internal();
    cpu.enterException(bus, .undefined_instruction);
}

const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const RecordingBus = @import("RecordingBus.zig");

fn aboutToExecute(opcode: u32, address: u32) Cpu {
    var cpu: Cpu = .{
        .registers = .power_on,
        .decoded = opcode,
        .decoded_is_interruptible = true,
        .interrupt_requested = false,
        .fetched = ~(address +% 4),
        .next_fetch = .sequential,
    };
    cpu.registers.write(15, address +% 4);
    return cpu;
}

const branch_if_equal: u32 = 0x0A00_0000;

// ARM DDI 0029G, Table 6-22.
test "an instruction whose condition fails takes one sequential fetch" {
    var cpu = aboutToExecute(branch_if_equal, 0x100);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x108, cpu.registers.read(15));
    try expectEqual(~@as(u32, 0x104), cpu.decoded);
    try expectEqual(~@as(u32, 0x108), cpu.fetched);
}

test "a condition is judged against the CPSR flags, not the current mode's SPSR" {
    var cpu = aboutToExecute(branch_if_equal, 0x100);
    cpu.registers.cpsr.mode = .irq;
    cpu.registers.cpsr.zero = true;
    cpu.registers.writeSpsr(.fromWord(0));

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x10C, .width = 32, .access = .sequential } },
    }, bus.recorded());
}

const InstructionClass = std.meta.Tag(Instruction);

const classes_by_bits_27_to_20_and_7_to_4 = [_]struct { []const u8, InstructionClass }{
    .{ "00000xxx 1001", .multiply },
    .{ "00001xxx 1001", .multiply_long },
    .{ "0001xxxx 1001", .swap },
    .{ "000xxxxx 1xx1", .halfword_transfer },
    .{ "00010x00 xxx0", .read_status },
    .{ "00010x10 xxx0", .write_status },
    .{ "00110x10 xxxx", .write_status },
    .{ "00110x00 xxxx", .register_copy },
    .{ "00010xx0 0xx1", .branch_exchange },
    .{ "00xxxxxx xxxx", .data_processing },
    .{ "011xxxxx xxx1", .undefined },
    .{ "01xxxxxx xxxx", .single_transfer },
    .{ "100xxxxx xxxx", .block_transfer },
    .{ "101xxxxx xxxx", .branch },
    .{ "110xxxxx xxxx", .undefined },
    .{ "1110xxxx xxxx", .undefined },
    .{ "1111xxxx xxxx", .software_interrupt },
};

fn selects(pattern: []const u8, bits: u12) bool {
    var position: u4 = 12;
    for (pattern) |mark| {
        if (mark == ' ') continue;
        position -= 1;
        const bit: u8 = if (bits >> position & 1 == 1) '1' else '0';
        if (mark != 'x' and mark != bit) return false;
    }
    return true;
}

// ARM DDI 0029E, Figure 4-1.
test "every encoding decodes to the first class whose pattern selects it" {
    for (0..0x1000) |index| {
        const bits: u12 = @intCast(index);
        const opcode = @as(u32, bits >> 4) << 20 | @as(u32, bits & 0xF) << 4;

        const expected: InstructionClass = for (classes_by_bits_27_to_20_and_7_to_4) |class| {
            if (selects(class[0], bits)) break class[1];
        } else unreachable;
        try expectEqual(expected, @as(InstructionClass, decode(opcode)));
    }
}

// ARM DDI 0029G, Table 6-1.
test "a taken branch fetches once more, then refills the pipeline from its target" {
    var cpu = aboutToExecute(0xEA00_0006, 0x100);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x120, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x124, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x124, cpu.registers.read(15));
    try expectEqual(~@as(u32, 0x120), cpu.decoded);
    try expectEqual(~@as(u32, 0x124), cpu.fetched);
    try expectEqual(.sequential, cpu.next_fetch);
    try expectEqual(0, cpu.registers.read(14));
}

test "a branch offset is a signed count of words from two instructions ahead" {
    try expectBranchTarget(0x100, .{ .opcode = 0xEAFF_FFFE, .address = 0x100 });
    try expectBranchTarget(0x0200_0104, .{ .opcode = 0xEA7F_FFFF, .address = 0x100 });
    try expectBranchTarget(0x0100_0108, .{ .opcode = 0xEA80_0000, .address = 0x0300_0100 });
}

test "a branch target wraps around the address space in both directions" {
    try expectBranchTarget(0xFFFF_FFD0, .{ .opcode = 0xEAFF_FFF0, .address = 0x8 });
    try expectBranchTarget(0, .{ .opcode = 0xEA00_0002, .address = 0xFFFF_FFF0 });
}

fn expectBranchTarget(target: u32, branch_at: struct { opcode: u32, address: u32 }) !void {
    var cpu = aboutToExecute(branch_at.opcode, branch_at.address);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(target, bus.recorded()[1].fetch.address);
}

// ARM DDI 0029G, Table 6-1.
test "branch with link leaves the following instruction's address in the current mode's r14" {
    var cpu = aboutToExecute(0xEB00_0006, 0x100);
    cpu.registers.cpsr.mode = .irq;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x120, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x124, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x104, cpu.registers.read(14));
    try expectEqual(0, cpu.registers.readIn(.user, 14));
}

test "a branch with link whose condition fails leaves r14 unchanged" {
    var cpu = aboutToExecute(0x0B00_0006, 0x100);
    cpu.registers.write(14, 0x1234_5678);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x1234_5678, cpu.registers.read(14));
}

test "the link address and the pipeline refill wrap around the address space" {
    var cpu = aboutToExecute(0xEBFF_FFFF, 0xFFFF_FFF8);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0xFFFF_FFFC, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0xFFFF_FFFC, cpu.registers.read(14));
    try expectEqual(0, cpu.registers.read(15));
}

const bx_r0: u32 = 0xE12F_FF10;
const bx_pc: u32 = 0xE12F_FF1F;

// ARM DDI 0029G, Table 6-3.
test "a branch and exchange to an odd address enters Thumb state and refills the pipeline with halfwords" {
    var cpu = aboutToExecute(bx_r0, 0x100);
    cpu.registers.cpsr = .fromWord(0x6000_0093);
    cpu.registers.write(0, 0x201);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x6000_00B3, @backingInt(cpu.registers.cpsr));
    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x200, .width = 16, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x202, .width = 16, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x202, cpu.registers.read(15));
    try expectEqual(0, cpu.registers.read(14));
}

test "a branch and exchange to an even address stays in ARM state, whatever bit 1 holds" {
    var cpu = aboutToExecute(bx_r0, 0x100);
    cpu.registers.write(0, 0x202);
    const cpsr_before = cpu.registers.cpsr;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(cpsr_before, cpu.registers.cpsr);
    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x202, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x206, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x206, cpu.registers.read(15));
}

test "a branch and exchange through r15 goes two instructions ahead" {
    var cpu = aboutToExecute(bx_pc, 0x100);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x108, bus.recorded()[1].fetch.address);
    try expectEqual(false, cpu.registers.cpsr.thumb);
}

const bx_r0_with_bit_5_set: u32 = 0xE12F_FF30;
const bx_r0_with_bit_6_set: u32 = 0xE12F_FF50;
const bx_r0_with_bit_21_clear: u32 = 0xE10F_FF10;

// png183 gba-tests, arm/branches.asm, tests 58, 59 and 79.
test "a branch and exchange ignores bits 21, 6 and 5" {
    for ([_]u32{ bx_r0_with_bit_5_set, bx_r0_with_bit_6_set, bx_r0_with_bit_21_clear }) |opcode| {
        var cpu = aboutToExecute(opcode, 0x100);
        cpu.registers.write(0, 0x0300_0001);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
            .{ .fetch = .{ .address = 0x0300_0000, .width = 16, .access = .nonsequential } },
            .{ .fetch = .{ .address = 0x0300_0002, .width = 16, .access = .sequential } },
        }, bus.recorded());
        try expectEqual(true, cpu.registers.cpsr.thumb);
    }
}

const bx_r0_into_r1: u32 = 0xE12F_1F10;
const bx_r0_into_r1_with_no_mask_and_bit_21_clear: u32 = 0xE100_1F10;

// png183 gba-tests, arm/branches.asm, tests 60 to 62.
test "a branch and exchange with a destination other than r15 writes the register there and the T bit, refilling nothing" {
    var cpu = aboutToExecute(bx_r0_into_r1, 0x100);
    cpu.registers.write(0, 0x0300_0001);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x0300_0001, cpu.registers.read(1));
    try expectEqual(true, cpu.registers.cpsr.thumb);
    try expectEqual(0x10A, cpu.registers.read(15));
    try expectEqual(~@as(u32, 0x104), cpu.decoded);
    try expectEqual(.sequential, cpu.next_fetch);
}

// png183 gba-tests, arm/branches.asm, test 78.
test "a branch and exchange with an empty mask and a destination other than r15 only copies the register" {
    var cpu = aboutToExecute(bx_r0_into_r1_with_no_mask_and_bit_21_clear, 0x100);
    cpu.registers.write(0, 0xF000_00F1);

    var expected = cpu.registers;
    expected.write(1, 0xF000_00F1);
    expected.write(15, 0x108);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(1, bus.recorded().len);
    try expectEqual(expected, cpu.registers);
}

const bx_r0_with_mask_0000: u32 = 0xE120_FF10;
const bx_r0_with_mask_0001: u32 = 0xE121_FF10;
const bx_r0_with_mask_1000: u32 = 0xE128_FF10;
const bx_r0_with_mask_1001: u32 = 0xE129_FF10;
const bx_r0_with_mask_0110: u32 = 0xE126_FF10;

// png183 gba-tests, arm/branches.asm, tests 63 to 74.
test "a branch and exchange writes Rm to the CPSR bytes its mask selects, or only bit 0 to the T bit when the mask has bits 3 and 0" {
    for ([_]struct { opcode: u32, r0: u32, cpsr: u32, target: u32, width: u16 }{
        .{ .opcode = bx_r0_with_mask_1001, .r0 = 0xF300_00D1, .cpsr = 0x0000_003F, .target = 0xF300_00D0, .width = 16 },
        .{ .opcode = bx_r0_with_mask_1001, .r0 = 0xF300_00F0, .cpsr = 0x0000_001F, .target = 0xF300_00F0, .width = 32 },
        .{ .opcode = bx_r0_with_mask_0000, .r0 = 0xF300_0031, .cpsr = 0x0000_001F, .target = 0xF300_0031, .width = 32 },
        .{ .opcode = bx_r0_with_mask_1000, .r0 = 0xF300_0031, .cpsr = 0xF300_001F, .target = 0xF300_0031, .width = 32 },
        .{ .opcode = bx_r0_with_mask_0001, .r0 = 0xF300_0031, .cpsr = 0x0000_0031, .target = 0xF300_0030, .width = 16 },
        .{ .opcode = bx_r0_with_mask_0001, .r0 = 0xF300_0011, .cpsr = 0x0000_0011, .target = 0xF300_0011, .width = 32 },
        .{ .opcode = bx_r0_with_mask_0110, .r0 = 0xF3A5_5A31, .cpsr = 0x00A5_5A1F, .target = 0xF3A5_5A31, .width = 32 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.cpsr = .fromWord(0x0000_001F);
        cpu.registers.write(0, row.r0);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.cpsr, @backingInt(cpu.registers.cpsr));
        try expectEqual(3, bus.recorded().len);
        try expectEqual(
            RecordingBus.Cycle{ .fetch = .{ .address = row.target, .width = row.width, .access = .nonsequential } },
            bus.recorded()[1],
        );
    }
}

test "in User mode a branch and exchange writes the T bit but not the control byte" {
    for ([_]struct { opcode: u32, r0: u32, cpsr: u32 }{
        .{ .opcode = bx_r0, .r0 = 0x0300_0001, .cpsr = 0x0000_0030 },
        .{ .opcode = bx_r0_with_mask_0001, .r0 = 0x0300_00F1, .cpsr = 0x0000_0010 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.cpsr = .fromWord(0x0000_0010);
        cpu.registers.write(0, row.r0);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.cpsr, @backingInt(cpu.registers.cpsr));
    }
}

const bx_r0_with_mask_1011: u32 = 0xE12B_FF10;
const bx_r0_with_mask_1101: u32 = 0xE12D_FF10;

test "a branch and exchange whose mask has bits 3 and 0 writes only the T bit whatever the middle mask bits" {
    for ([_]u32{ bx_r0_with_mask_1011, bx_r0_with_mask_1101 }) |opcode| {
        var cpu = aboutToExecute(opcode, 0x100);
        cpu.registers.cpsr = .fromWord(0x0000_001F);
        cpu.registers.write(0, 0xF3A5_5AD1);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(0x0000_003F, @backingInt(cpu.registers.cpsr));
    }
}

const bx_lr_with_mask_0001: u32 = 0xE121_FF1E;
const bx_r0_into_lr_with_mask_0001: u32 = 0xE121_EF10;

test "a branch and exchange that changes mode goes to the Rm of the mode it left" {
    var cpu = aboutToExecute(bx_lr_with_mask_0001, 0x100);
    cpu.registers.cpsr = .fromWord(0x0000_001F);
    cpu.registers.write(14, 0x0300_0011);
    cpu.registers.writeIn(.fiq, 14, 0x0400_0000);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x0000_0011, @backingInt(cpu.registers.cpsr));
    try expectEqual(0x0300_0011, bus.recorded()[1].fetch.address);
}

test "a branch and exchange that changes mode writes Rd in the mode it enters" {
    var cpu = aboutToExecute(bx_r0_into_lr_with_mask_0001, 0x100);
    cpu.registers.cpsr = .fromWord(0x0000_001F);
    cpu.registers.write(0, 0x0300_0011);
    cpu.registers.write(14, 0x0400_0000);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x0000_0011, @backingInt(cpu.registers.cpsr));
    try expectEqual(0x0300_0011, cpu.registers.readIn(.fiq, 14));
    try expectEqual(0x0400_0000, cpu.registers.readIn(.system, 14));
}

const bx_r0_writing_the_spsr: u32 = 0xE16F_FF10;
const bx_r0_writing_the_spsr_with_mask_1000: u32 = 0xE168_FF10;

// png183 gba-tests, arm/branches.asm, tests 75 to 77.
test "a branch and exchange with bit 22 set writes the SPSR instead and stays in ARM state" {
    for ([_]struct { opcode: u32, spsr: u32 }{
        .{ .opcode = bx_r0_writing_the_spsr, .spsr = 0x0000_0030 },
        .{ .opcode = bx_r0_writing_the_spsr_with_mask_1000, .spsr = 0xF300_0010 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.cpsr = .fromWord(0x0000_0011);
        cpu.registers.writeSpsr(.fromWord(0x0000_0010));
        cpu.registers.write(0, 0xF300_0001);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.spsr, @backingInt(cpu.registers.readSpsr()));
        try expectEqual(0x0000_0011, @backingInt(cpu.registers.cpsr));
        try expectEqual(
            RecordingBus.Cycle{ .fetch = .{ .address = 0xF300_0001, .width = 32, .access = .nonsequential } },
            bus.recorded()[1],
        );
    }
}

const adds_r0_r1_r2: u32 = 0xE091_0002;
const adds_pc_r1_r2: u32 = 0xE091_F002;
const adds_r0_r1_r2_lsl_r3: u32 = 0xE091_0312;
const adds_pc_r1_r2_lsl_r3: u32 = 0xE091_F312;

fn flagsOf(status: ProgramStatus) u4 {
    return @intCast(@backingInt(status) >> 28);
}

// ARM DDI 0029G, Table 6-4.
test "a data operation takes one sequential fetch" {
    var cpu = aboutToExecute(adds_r0_r1_r2, 0x100);
    cpu.registers.write(1, 0x200);
    cpu.registers.write(2, 0x34);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x234, cpu.registers.read(0));
    try expectEqual(0x108, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029G, Table 6-4.
test "a data operation whose destination is r15 refills the pipeline from its result" {
    var cpu = aboutToExecute(adds_pc_r1_r2, 0x100);
    cpu.registers.write(1, 0x200);
    cpu.registers.write(2, 0x34);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x234, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x238, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x238, cpu.registers.read(15));
    try expectEqual(~@as(u32, 0x234), cpu.decoded);
    try expectEqual(~@as(u32, 0x238), cpu.fetched);
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029G, Table 6-4.
test "a shift by a register adds an internal cycle after the fetch" {
    var cpu = aboutToExecute(adds_r0_r1_r2_lsl_r3, 0x100);
    cpu.registers.write(1, 0x200);
    cpu.registers.write(2, 0x34);
    cpu.registers.write(3, 4);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .internal,
    }, bus.recorded());
    try expectEqual(0x540, cpu.registers.read(0));
    try expectEqual(0x108, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029G, Table 6-4.
test "a shift by a register with destination r15 refills the pipeline after the internal cycle" {
    var cpu = aboutToExecute(adds_pc_r1_r2_lsl_r3, 0x100);
    cpu.registers.write(1, 0x200);
    cpu.registers.write(2, 0x34);
    cpu.registers.write(3, 4);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .internal,
        .{ .fetch = .{ .address = 0x540, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x544, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x544, cpu.registers.read(15));
}

const ands_r0_r1_r2: u32 = 0xE011_0002;
const eors_r0_r1_r2: u32 = 0xE031_0002;
const subs_r0_r1_r2: u32 = 0xE051_0002;
const rsbs_r0_r1_r2: u32 = 0xE071_0002;
const adcs_r0_r1_r2: u32 = 0xE0B1_0002;
const sbcs_r0_r1_r2: u32 = 0xE0D1_0002;
const rscs_r0_r1_r2: u32 = 0xE0F1_0002;
const tst_r1_r2: u32 = 0xE111_0002;
const teq_r1_r2: u32 = 0xE131_0002;
const cmp_r1_r2: u32 = 0xE151_0002;
const cmn_r1_r2: u32 = 0xE171_0002;
const orrs_r0_r1_r2: u32 = 0xE191_0002;
const movs_r0_r2: u32 = 0xE1B0_0002;
const bics_r0_r1_r2: u32 = 0xE1D1_0002;
const mvns_r0_r2: u32 = 0xE1F0_0002;

// ARM DDI 0029E, Table 4-3 and 4.5.1.
test "each operation combines r1 = 5 and r2 = 3 into its documented result and flags" {
    const untouched = 0xDEAD_BEEF;

    for ([_]struct { opcode: u32, carry_in: bool, r0: u32, nzcv: u4 }{
        .{ .opcode = ands_r0_r1_r2, .carry_in = false, .r0 = 1, .nzcv = 0b0001 },
        .{ .opcode = eors_r0_r1_r2, .carry_in = false, .r0 = 6, .nzcv = 0b0001 },
        .{ .opcode = subs_r0_r1_r2, .carry_in = false, .r0 = 2, .nzcv = 0b0010 },
        .{ .opcode = rsbs_r0_r1_r2, .carry_in = false, .r0 = 0xFFFF_FFFE, .nzcv = 0b1000 },
        .{ .opcode = adds_r0_r1_r2, .carry_in = true, .r0 = 8, .nzcv = 0b0000 },
        .{ .opcode = adcs_r0_r1_r2, .carry_in = false, .r0 = 8, .nzcv = 0b0000 },
        .{ .opcode = adcs_r0_r1_r2, .carry_in = true, .r0 = 9, .nzcv = 0b0000 },
        .{ .opcode = sbcs_r0_r1_r2, .carry_in = false, .r0 = 1, .nzcv = 0b0010 },
        .{ .opcode = sbcs_r0_r1_r2, .carry_in = true, .r0 = 2, .nzcv = 0b0010 },
        .{ .opcode = rscs_r0_r1_r2, .carry_in = false, .r0 = 0xFFFF_FFFD, .nzcv = 0b1000 },
        .{ .opcode = rscs_r0_r1_r2, .carry_in = true, .r0 = 0xFFFF_FFFE, .nzcv = 0b1000 },
        .{ .opcode = tst_r1_r2, .carry_in = true, .r0 = untouched, .nzcv = 0b0011 },
        .{ .opcode = teq_r1_r2, .carry_in = true, .r0 = untouched, .nzcv = 0b0011 },
        .{ .opcode = cmp_r1_r2, .carry_in = false, .r0 = untouched, .nzcv = 0b0010 },
        .{ .opcode = cmn_r1_r2, .carry_in = true, .r0 = untouched, .nzcv = 0b0000 },
        .{ .opcode = orrs_r0_r1_r2, .carry_in = false, .r0 = 7, .nzcv = 0b0001 },
        .{ .opcode = movs_r0_r2, .carry_in = false, .r0 = 3, .nzcv = 0b0001 },
        .{ .opcode = bics_r0_r1_r2, .carry_in = false, .r0 = 4, .nzcv = 0b0001 },
        .{ .opcode = mvns_r0_r2, .carry_in = true, .r0 = 0xFFFF_FFFC, .nzcv = 0b1011 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, untouched);
        cpu.registers.write(1, 5);
        cpu.registers.write(2, 3);
        cpu.registers.cpsr.carry = row.carry_in;
        cpu.registers.cpsr.overflow = true;

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.r0, cpu.registers.read(0));
        try expectEqual(row.nzcv, flagsOf(cpu.registers.cpsr));
    }
}

const eors_r0_r1_r1: u32 = 0xE031_0001;

test "a zero result sets the zero flag" {
    var cpu = aboutToExecute(eors_r0_r1_r1, 0x100);
    cpu.registers.write(1, 5);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0b0100, flagsOf(cpu.registers.cpsr));
}

const add_r0_r1_r2: u32 = 0xE081_0002;

test "without the S bit the flags are left as they were" {
    var cpu = aboutToExecute(add_r0_r1_r2, 0x100);
    cpu.registers.write(1, 0x8000_0000);
    cpu.registers.write(2, 0x8000_0000);
    cpu.registers.cpsr.negative = true;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0, cpu.registers.read(0));
    try expectEqual(0b1000, flagsOf(cpu.registers.cpsr));
}

const movs_r0_0xff: u32 = 0xE3B0_00FF;
const movs_r0_0xff000000: u32 = 0xE3B0_04FF;
const movs_r0_0x3fc: u32 = 0xE3B0_0FFF;

// ARM DDI 0029E, 4.5.3.
test "an immediate is eight bits rotated right by twice the rotate field, carrying out bit 31 when rotated" {
    for ([_]struct { opcode: u32, carry_in: bool, r0: u32, carry: bool }{
        .{ .opcode = movs_r0_0xff, .carry_in = false, .r0 = 0xFF, .carry = false },
        .{ .opcode = movs_r0_0xff, .carry_in = true, .r0 = 0xFF, .carry = true },
        .{ .opcode = movs_r0_0xff000000, .carry_in = false, .r0 = 0xFF00_0000, .carry = true },
        .{ .opcode = movs_r0_0x3fc, .carry_in = true, .r0 = 0x3FC, .carry = false },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.cpsr.carry = row.carry_in;

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.r0, cpu.registers.read(0));
        try expectEqual(row.carry, cpu.registers.cpsr.carry);
    }
}

const movs_r0_r2_lsl_4: u32 = 0xE1B0_0202;
const movs_r0_r2_lsr_32: u32 = 0xE1B0_0022;
const movs_r0_r2_rrx: u32 = 0xE1B0_0062;
const movs_r0_r2_lsr_r3: u32 = 0xE1B0_0332;

// ARM DDI 0029E, 4.5.2.
test "a shift amount in the instruction is an encoded amount" {
    for ([_]struct { opcode: u32, r2: u32, r0: u32, carry: bool }{
        .{ .opcode = movs_r0_r2_lsl_4, .r2 = 0x1000_0012, .r0 = 0x0000_0120, .carry = true },
        .{ .opcode = movs_r0_r2_lsr_32, .r2 = 0x8000_0000, .r0 = 0, .carry = true },
        .{ .opcode = movs_r0_r2_rrx, .r2 = 0x0000_0002, .r0 = 0x8000_0001, .carry = false },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(2, row.r2);
        cpu.registers.cpsr.carry = true;

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.r0, cpu.registers.read(0));
        try expectEqual(row.carry, cpu.registers.cpsr.carry);
    }
}

// ARM DDI 0029E, 4.5.2.
test "a shift amount in a register is the number of places in its low byte" {
    for ([_]struct { r3: u32, r0: u32, carry: bool }{
        .{ .r3 = 0, .r0 = 0x8000_0010, .carry = false },
        .{ .r3 = 0xFFFF_FF00, .r0 = 0x8000_0010, .carry = false },
        .{ .r3 = 0xFFFF_FF04, .r0 = 0x0800_0001, .carry = false },
        .{ .r3 = 32, .r0 = 0, .carry = true },
        .{ .r3 = 33, .r0 = 0, .carry = false },
    }) |row| {
        var cpu = aboutToExecute(movs_r0_r2_lsr_r3, 0x100);
        cpu.registers.write(2, 0x8000_0010);
        cpu.registers.write(3, row.r3);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.r0, cpu.registers.read(0));
        try expectEqual(row.carry, cpu.registers.cpsr.carry);
    }
}

const add_r0_pc_4: u32 = 0xE28F_0004;
const add_r0_pc_pc: u32 = 0xE08F_000F;

// ARM DDI 0029E, 4.5.5.
test "r15 as an operand reads as the instruction's address plus 8" {
    var cpu = aboutToExecute(add_r0_pc_4, 0x100);
    var bus: RecordingBus = .{};
    cpu.step(&bus);
    try expectEqual(0x10C, cpu.registers.read(0));

    cpu = aboutToExecute(add_r0_pc_pc, 0x100);
    bus = .{};
    cpu.step(&bus);
    try expectEqual(0x210, cpu.registers.read(0));
}

const add_r0_pc_r2_lsl_r3: u32 = 0xE08F_0312;
const mov_r0_pc_lsl_r3: u32 = 0xE1A0_031F;

// ARM DDI 0029E, 4.5.5.
test "with a shift by a register, r15 as either operand reads as the instruction's address plus 12" {
    var cpu = aboutToExecute(add_r0_pc_r2_lsl_r3, 0x100);
    var bus: RecordingBus = .{};
    cpu.step(&bus);
    try expectEqual(0x10C, cpu.registers.read(0));

    cpu = aboutToExecute(mov_r0_pc_lsl_r3, 0x100);
    bus = .{};
    cpu.step(&bus);
    try expectEqual(0x10C, cpu.registers.read(0));
    try expectEqual(0x108, cpu.registers.read(15));
}

const mov_r0_r2_lsl_pc: u32 = 0xE1A0_0F12;

test "r15 as the shift amount register reads as the instruction's address plus 8" {
    var cpu = aboutToExecute(mov_r0_r2_lsl_pc, 0x100);
    cpu.registers.write(2, 1);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x100, cpu.registers.read(0));
}

const mov_pc_r2: u32 = 0xE1A0_F002;

test "r15 keeps the low bits of a result written to it, and the refill passes them to the bus" {
    var cpu = aboutToExecute(mov_pc_r2, 0x100);
    cpu.registers.write(2, 0x203);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x203, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x207, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x207, cpu.registers.read(15));
}

const subs_pc_r14_4: u32 = 0xE25E_F004;

// ARM DDI 0029E, 4.5.4.
test "with the S bit and destination r15, the current mode's SPSR becomes the CPSR" {
    var cpu = aboutToExecute(subs_pc_r14_4, 0x100);
    cpu.registers.cpsr.mode = .irq;
    cpu.registers.cpsr.irq_disabled = true;
    cpu.registers.write(14, 0x204);
    cpu.registers.writeSpsr(.fromWord(0x6000_0010));

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(ProgramStatus.fromWord(0x6000_0010), cpu.registers.cpsr);
    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x200, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x204, .width = 32, .access = .sequential } },
    }, bus.recorded());
}

test "with the S bit and destination r15, an SPSR in Thumb state refills the pipeline with halfword fetches" {
    var cpu = aboutToExecute(subs_pc_r14_4, 0x100);
    cpu.registers.cpsr.mode = .irq;
    cpu.registers.write(14, 0x204);
    cpu.registers.writeSpsr(.fromWord(0x0000_0030));

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x200, .width = 16, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x202, .width = 16, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x202, cpu.registers.read(15));
}

// ARM DDI 0029E, 4.5.4.
test "without the S bit, destination r15 leaves the CPSR as it was" {
    var cpu = aboutToExecute(mov_pc_r2, 0x100);
    cpu.registers.cpsr.mode = .irq;
    cpu.registers.write(2, 0x200);
    cpu.registers.writeSpsr(.fromWord(0x6000_0010));
    const cpsr_before = cpu.registers.cpsr;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(cpsr_before, cpu.registers.cpsr);
    try expectEqual(0x204, cpu.registers.read(15));
}

test "with the S bit and destination r15 in a mode without an SPSR, the flags take the result" {
    var cpu = aboutToExecute(adds_pc_r1_r2, 0x100);
    cpu.registers.cpsr.mode = .system;
    cpu.registers.write(1, 0x8000_0000);
    cpu.registers.write(2, 0x8000_0200);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(ProgramStatus.fromWord(0x3000_001F), cpu.registers.cpsr);
    try expectEqual(0x204, cpu.registers.read(15));
}

const teqp_r1_r2: u32 = 0xE131_F002;

// ARM DDI 0029E, 4.5.6.
test "a test operation with destination r15 makes the SPSR the CPSR without refilling the pipeline" {
    var cpu = aboutToExecute(teqp_r1_r2, 0x100);
    cpu.registers.cpsr.mode = .supervisor;
    cpu.registers.write(15, 0x104);
    cpu.registers.writeSpsr(.fromWord(0x9000_0010));

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(ProgramStatus.fromWord(0x9000_0010), cpu.registers.cpsr);
    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x108, cpu.registers.read(15));
}

test "a test operation with destination r15 that sets the T bit refills nothing and leaves r15 a halfword past the last fetch" {
    var cpu = aboutToExecute(teqp_r1_r2, 0x100);
    cpu.registers.cpsr.mode = .supervisor;
    cpu.registers.writeSpsr(.fromWord(0x0000_0030));

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(ProgramStatus.fromWord(0x0000_0030), cpu.registers.cpsr);
    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x10A, cpu.registers.read(15));
}

const mul_r0_r1_r2: u32 = 0xE000_0291;
const muls_r0_r1_r2: u32 = 0xE010_0291;
const mla_r0_r1_r2_r3: u32 = 0xE020_3291;
const mlas_r0_r1_r2_r3: u32 = 0xE030_3291;

// ARM DDI 0029G, Table 6-5.
test "a multiply follows its fetch with an internal cycle for each cycle of the multiplier array" {
    for ([_]struct { r2: u32, internal_cycles: usize }{
        .{ .r2 = 0x12, .internal_cycles = 1 },
        .{ .r2 = 0x1234, .internal_cycles = 2 },
        .{ .r2 = 0x12_3456, .internal_cycles = 3 },
        .{ .r2 = 0x1234_5678, .internal_cycles = 4 },
    }) |row| {
        var cpu = aboutToExecute(mul_r0_r1_r2, 0x100);
        cpu.registers.write(1, 3);
        cpu.registers.write(2, row.r2);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        const cycles = bus.recorded();
        try expectEqual(RecordingBus.Cycle{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } }, cycles[0]);
        try expectEqual(row.internal_cycles, cycles.len - 1);
        for (cycles[1..]) |cycle| try expectEqual(.internal, cycle);
        try expectEqual(3 * row.r2, cpu.registers.read(0));
        try expectEqual(0x108, cpu.registers.read(15));
        try expectEqual(.sequential, cpu.next_fetch);
    }
}

// ARM DDI 0029G, Table 6-6.
test "a multiply accumulate spends one more internal cycle" {
    var cpu = aboutToExecute(mla_r0_r1_r2_r3, 0x100);
    cpu.registers.write(1, 3);
    cpu.registers.write(2, 0x1234);
    cpu.registers.write(3, 0x10_0000);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .internal,
        .internal,
        .internal,
    }, bus.recorded());
    try expectEqual(0x10_369C, cpu.registers.read(0));
}

const mul_r0_r1_r2_with_rn_r3: u32 = 0xE000_3291;

// ARM DDI 0029E, 4.7.
test "a multiply without the accumulate bit ignores Rn" {
    var cpu = aboutToExecute(mul_r0_r1_r2_with_rn_r3, 0x100);
    cpu.registers.write(1, 5);
    cpu.registers.write(2, 3);
    cpu.registers.write(3, 7);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(15, cpu.registers.read(0));
}

const mul_r0_r1_r0_with_bit_22_set: u32 = 0xE040_0091;

// png183 gba-tests, arm/multiply.asm, tests 334 to 336.
test "a multiply ignores bit 22" {
    var cpu = aboutToExecute(mul_r0_r1_r0_with_bit_22_set, 0x100);
    cpu.registers.write(0, 0xFFFF_FFFC);
    cpu.registers.write(1, 8);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .internal,
    }, bus.recorded());
    try expectEqual(0xFFFF_FFE0, cpu.registers.read(0));
}

// ARM DDI 0029E, 4.7 and 4.7.2.
test "a multiply with the S bit sets N and Z from the result and leaves V" {
    for ([_]struct { opcode: u32, r1: u32, r2: u32, r3: u32, overflow_in: bool, r0: u32, nzcv: u4 }{
        .{ .opcode = muls_r0_r1_r2, .r1 = 5, .r2 = 3, .r3 = 7, .overflow_in = false, .r0 = 15, .nzcv = 0b0000 },
        .{ .opcode = muls_r0_r1_r2, .r1 = 5, .r2 = 3, .r3 = 7, .overflow_in = true, .r0 = 15, .nzcv = 0b0001 },
        .{ .opcode = muls_r0_r1_r2, .r1 = 0xFFFF_FFFF, .r2 = 1, .r3 = 1, .overflow_in = false, .r0 = 0xFFFF_FFFF, .nzcv = 0b1000 },
        .{ .opcode = muls_r0_r1_r2, .r1 = 0x4000_0000, .r2 = 1, .r3 = 1, .overflow_in = false, .r0 = 0x4000_0000, .nzcv = 0b0000 },
        .{ .opcode = muls_r0_r1_r2, .r1 = 5, .r2 = 0, .r3 = 7, .overflow_in = true, .r0 = 0, .nzcv = 0b0101 },
        .{ .opcode = mlas_r0_r1_r2_r3, .r1 = 5, .r2 = 3, .r3 = 7, .overflow_in = true, .r0 = 22, .nzcv = 0b0001 },
        .{ .opcode = mlas_r0_r1_r2_r3, .r1 = 0xFFFF_FFFF, .r2 = 1, .r3 = 1, .overflow_in = false, .r0 = 0, .nzcv = 0b0100 },
        .{ .opcode = mlas_r0_r1_r2_r3, .r1 = 5, .r2 = 0, .r3 = 0x8000_0000, .overflow_in = false, .r0 = 0x8000_0000, .nzcv = 0b1000 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(1, row.r1);
        cpu.registers.write(2, row.r2);
        cpu.registers.write(3, row.r3);
        cpu.registers.cpsr.carry = true;
        cpu.registers.cpsr.overflow = row.overflow_in;

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.r0, cpu.registers.read(0));
        try expectEqual(row.nzcv, flagsOf(cpu.registers.cpsr));
    }
}

// bmchtech.github.io/post/multiply.
test "a multiply with the S bit takes its carry from the multiplier array" {
    for ([_]struct { opcode: u32, r3: u32, r0: u32, nzcv: u4 }{
        .{ .opcode = muls_r0_r1_r2, .r3 = 0x8000_0000, .r0 = 0x8000_0000, .nzcv = 0b1010 },
        .{ .opcode = mlas_r0_r1_r2_r3, .r3 = 0x8000_0000, .r0 = 0, .nzcv = 0b0110 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(1, 1);
        cpu.registers.write(2, 0x8000_0000);
        cpu.registers.write(3, row.r3);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.r0, cpu.registers.read(0));
        try expectEqual(row.nzcv, flagsOf(cpu.registers.cpsr));
    }
}

test "a multiply without the S bit leaves the flags as they were" {
    var cpu = aboutToExecute(mul_r0_r1_r2, 0x100);
    cpu.registers.write(1, 1);
    cpu.registers.write(2, 0x8000_0000);
    cpu.registers.cpsr.zero = true;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x8000_0000, cpu.registers.read(0));
    try expectEqual(0b0100, flagsOf(cpu.registers.cpsr));
}

const mul_r0_pc_r2: u32 = 0xE000_029F;
const mul_r0_r1_pc: u32 = 0xE000_0F91;
const mla_r0_r1_r2_pc: u32 = 0xE020_F291;

test "r15 as any operand of a multiply reads as the instruction's address plus 12" {
    for ([_]u32{ mul_r0_pc_r2, mul_r0_r1_pc, mla_r0_r1_r2_pc }) |opcode| {
        var cpu = aboutToExecute(opcode, 0x100);
        cpu.registers.write(1, 1);
        cpu.registers.write(2, 1);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        const product: u32 = if (opcode == mla_r0_r1_r2_pc) 1 else 0;
        try expectEqual(product + 0x10C, cpu.registers.read(0));
    }
}

const mul_pc_r1_r2: u32 = 0xE00F_0291;
const muls_pc_r1_r2: u32 = 0xE01F_0291;

test "a multiply whose destination is r15 refills the pipeline from its result after the internal cycles" {
    var cpu = aboutToExecute(mul_pc_r1_r2, 0x100);
    cpu.registers.write(1, 0x10);
    cpu.registers.write(2, 0x20);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .internal,
        .{ .fetch = .{ .address = 0x200, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x204, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x204, cpu.registers.read(15));
}

test "a multiply with the S bit and destination r15 sets the flags and leaves the rest of the CPSR" {
    var cpu = aboutToExecute(muls_pc_r1_r2, 0x100);
    cpu.registers.cpsr.mode = .irq;
    cpu.registers.write(1, 0);
    cpu.registers.write(2, 0x20);
    cpu.registers.writeSpsr(.fromWord(0x9000_0010));

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(ProgramStatus.fromWord(0x4000_0012), cpu.registers.cpsr);
    try expectEqual(4, cpu.registers.read(15));
}

const mul_r1_r1_r2: u32 = 0xE001_0291;

test "a multiply whose destination is its multiplicand register still gives the product" {
    var cpu = aboutToExecute(mul_r1_r1_r2, 0x100);
    cpu.registers.write(1, 5);
    cpu.registers.write(2, 3);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(15, cpu.registers.read(1));
}

const umull_r0_r1_r2_r3: u32 = 0xE081_0392;
const umulls_r0_r1_r2_r3: u32 = 0xE091_0392;
const umlal_r0_r1_r2_r3: u32 = 0xE0A1_0392;
const umlals_r0_r1_r2_r3: u32 = 0xE0B1_0392;
const smull_r0_r1_r2_r3: u32 = 0xE0C1_0392;
const smulls_r0_r1_r2_r3: u32 = 0xE0D1_0392;
const smlal_r0_r1_r2_r3: u32 = 0xE0E1_0392;
const smlals_r0_r1_r2_r3: u32 = 0xE0F1_0392;

// ARM DDI 0029G, Table 6-7.
test "a long multiply spends one more internal cycle than its multiplier array takes" {
    for ([_]struct { r3: u32, internal_cycles: usize }{
        .{ .r3 = 0x12, .internal_cycles = 2 },
        .{ .r3 = 0x1234, .internal_cycles = 3 },
        .{ .r3 = 0x12_3456, .internal_cycles = 4 },
        .{ .r3 = 0x1234_5678, .internal_cycles = 5 },
    }) |row| {
        var cpu = aboutToExecute(umull_r0_r1_r2_r3, 0x100);
        cpu.registers.write(2, 3);
        cpu.registers.write(3, row.r3);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        const cycles = bus.recorded();
        try expectEqual(RecordingBus.Cycle{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } }, cycles[0]);
        try expectEqual(row.internal_cycles, cycles.len - 1);
        for (cycles[1..]) |cycle| try expectEqual(.internal, cycle);
        try expectEqual(0x108, cpu.registers.read(15));
        try expectEqual(.sequential, cpu.next_fetch);
    }
}

// ARM DDI 0029G, Table 6-8.
test "a long multiply accumulate spends one more internal cycle again" {
    var cpu = aboutToExecute(umlal_r0_r1_r2_r3, 0x100);
    cpu.registers.write(2, 3);
    cpu.registers.write(3, 0x12);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .internal,
        .internal,
        .internal,
    }, bus.recorded());
}

// ARM DDI 0029E, 4.8.
test "each long multiply leaves its 64-bit result with the low half in RdLo and the high half in RdHi" {
    for ([_]struct { opcode: u32, r0: u32, r1: u32 }{
        .{ .opcode = umull_r0_r1_r2_r3, .r0 = 0xFFFF_FFFE, .r1 = 1 },
        .{ .opcode = umlal_r0_r1_r2_r3, .r0 = 3, .r1 = 3 },
        .{ .opcode = smull_r0_r1_r2_r3, .r0 = 0xFFFF_FFFE, .r1 = 0xFFFF_FFFF },
        .{ .opcode = smlal_r0_r1_r2_r3, .r0 = 3, .r1 = 1 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, 5);
        cpu.registers.write(1, 1);
        cpu.registers.write(2, 0xFFFF_FFFF);
        cpu.registers.write(3, 2);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.r0, cpu.registers.read(0));
        try expectEqual(row.r1, cpu.registers.read(1));
    }
}

// ARM DDI 0029E, 4.8.2.
test "a long multiply with the S bit sets N from bit 63 and Z only when all 64 bits are zero" {
    for ([_]struct { opcode: u32, r0: u32, r1: u32, r2: u32, r3: u32, nzcv: u4 }{
        .{ .opcode = umulls_r0_r1_r2_r3, .r0 = 5, .r1 = 1, .r2 = 0x8000_0000, .r3 = 1, .nzcv = 0b0000 },
        .{ .opcode = umulls_r0_r1_r2_r3, .r0 = 5, .r1 = 1, .r2 = 0x8000_0000, .r3 = 2, .nzcv = 0b0000 },
        .{ .opcode = umulls_r0_r1_r2_r3, .r0 = 5, .r1 = 1, .r2 = 5, .r3 = 0, .nzcv = 0b0100 },
        .{ .opcode = smulls_r0_r1_r2_r3, .r0 = 5, .r1 = 1, .r2 = 0xFFFF_FFFF, .r3 = 1, .nzcv = 0b1000 },
        .{ .opcode = umlals_r0_r1_r2_r3, .r0 = 0xFFFF_FFFF, .r1 = 0xFFFF_FFFF, .r2 = 1, .r3 = 1, .nzcv = 0b0100 },
        .{ .opcode = smlals_r0_r1_r2_r3, .r0 = 1, .r1 = 0, .r2 = 1, .r3 = 0xFFFF_FFFF, .nzcv = 0b0100 },
        .{ .opcode = umlals_r0_r1_r2_r3, .r0 = 0, .r1 = 0x8000_0000, .r2 = 0, .r3 = 0x20, .nzcv = 0b1000 },
        .{ .opcode = umlals_r0_r1_r2_r3, .r0 = 0, .r1 = 0x4000_0000, .r2 = 0, .r3 = 0x20, .nzcv = 0b0000 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, row.r0);
        cpu.registers.write(1, row.r1);
        cpu.registers.write(2, row.r2);
        cpu.registers.write(3, row.r3);
        cpu.registers.cpsr.carry = true;

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.nzcv, flagsOf(cpu.registers.cpsr));
    }
}

// bmchtech.github.io/post/multiply.
test "a long multiply with the S bit takes its carry from the multiplier array" {
    for ([_]struct { opcode: u32, r0: u32, r1: u32, r2: u32, r3: u32 }{
        .{ .opcode = umulls_r0_r1_r2_r3, .r0 = 0, .r1 = 0, .r2 = 0xFFFF_FFFF, .r3 = 0xFFFF_FFFF },
        .{ .opcode = smlals_r0_r1_r2_r3, .r0 = 0xCFB1_17BA, .r1 = 0x0000_84A3, .r2 = 0xB0E9_2127, .r3 = 0x00B8_B7C1 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, row.r0);
        cpu.registers.write(1, row.r1);
        cpu.registers.write(2, row.r2);
        cpu.registers.write(3, row.r3);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(true, cpu.registers.cpsr.carry);
    }
}

test "a long multiply leaves the overflow flag as it was" {
    for ([_]bool{ false, true }) |overflow| {
        var cpu = aboutToExecute(smulls_r0_r1_r2_r3, 0x100);
        cpu.registers.write(2, 0x8000_0000);
        cpu.registers.write(3, 0x8000_0000);
        cpu.registers.cpsr.overflow = overflow;

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(overflow, cpu.registers.cpsr.overflow);
    }
}

test "a long multiply without the S bit leaves the flags as they were" {
    var cpu = aboutToExecute(smull_r0_r1_r2_r3, 0x100);
    cpu.registers.write(2, 0xFFFF_FFFF);
    cpu.registers.write(3, 1);
    cpu.registers.cpsr.zero = true;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0b0100, flagsOf(cpu.registers.cpsr));
}

const umull_r0_r0_r2_r3: u32 = 0xE080_0392;

test "a long multiply whose two destinations are one register leaves the high half in it" {
    var cpu = aboutToExecute(umull_r0_r0_r2_r3, 0x100);
    cpu.registers.write(2, 0xFFFF_FFFF);
    cpu.registers.write(3, 2);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(1, cpu.registers.read(0));
}

const umull_r0_r1_pc_r3: u32 = 0xE081_039F;
const umull_r0_r1_r2_pc: u32 = 0xE081_0F92;

test "r15 as either factor of a long multiply reads as the instruction's address plus 12" {
    for ([_]u32{ umull_r0_r1_pc_r3, umull_r0_r1_r2_pc }) |opcode| {
        var cpu = aboutToExecute(opcode, 0x100);
        cpu.registers.write(2, 1);
        cpu.registers.write(3, 1);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(0x10C, cpu.registers.read(0));
    }
}

const umlal_pc_r1_r2_r3: u32 = 0xE0A1_F392;
const umlal_r0_pc_r2_r3: u32 = 0xE0AF_0392;

test "r15 as either destination of a long multiply accumulate adds the address plus 12, then refills the pipeline from its half of the result" {
    for ([_]u32{ umlal_pc_r1_r2_r3, umlal_r0_pc_r2_r3 }) |opcode| {
        var cpu = aboutToExecute(opcode, 0x100);
        cpu.registers.write(2, 0x10);
        cpu.registers.write(3, 0x20);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        const target: u32 = if (opcode == umlal_pc_r1_r2_r3) 0x30C else 0x10C;
        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
            .internal,
            .internal,
            .internal,
            .{ .fetch = .{ .address = target, .width = 32, .access = .nonsequential } },
            .{ .fetch = .{ .address = target + 4, .width = 32, .access = .sequential } },
        }, bus.recorded());
        try expectEqual(target + 4, cpu.registers.read(15));
    }
}

const umulls_r0_pc_r2_r3: u32 = 0xE09F_0392;

test "a long multiply with the S bit and a destination of r15 sets the flags and leaves the rest of the CPSR" {
    var cpu = aboutToExecute(umulls_r0_pc_r2_r3, 0x100);
    cpu.registers.cpsr.mode = .irq;
    cpu.registers.write(2, 0);
    cpu.registers.write(3, 0x20);
    cpu.registers.writeSpsr(.fromWord(0x9000_0010));

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(ProgramStatus.fromWord(0x4000_0012), cpu.registers.cpsr);
    try expectEqual(4, cpu.registers.read(15));
}

const ldr_r0_at_r1_plus_4: u32 = 0xE591_0004;
const ldr_pc_at_r1_plus_4: u32 = 0xE591_F004;
const str_r0_at_r1_plus_4: u32 = 0xE581_0004;

// ARM DDI 0029G, Table 6-9.
test "a load follows its fetch with a nonsequential read and an internal cycle" {
    var cpu = aboutToExecute(ldr_r0_at_r1_plus_4, 0x100);
    cpu.registers.write(1, 0x0300_0000);

    var bus: RecordingBus = .{ .read_data = &.{0x1234_5678} };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .read = .{ .address = 0x0300_0004, .width = 32, .access = .nonsequential } },
        .internal,
    }, bus.recorded());
    try expectEqual(0x1234_5678, cpu.registers.read(0));
    try expectEqual(0x0300_0000, cpu.registers.read(1));
    try expectEqual(0x108, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029G, Table 6-9.
test "a load into r15 refills the pipeline from the loaded value after the internal cycle" {
    var cpu = aboutToExecute(ldr_pc_at_r1_plus_4, 0x100);
    cpu.registers.write(1, 0x0300_0000);

    var bus: RecordingBus = .{ .read_data = &.{0x200} };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .read = .{ .address = 0x0300_0004, .width = 32, .access = .nonsequential } },
        .internal,
        .{ .fetch = .{ .address = 0x200, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x204, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x204, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029G, Table 6-11.
test "a store follows its fetch with a nonsequential write, and the next fetch is nonsequential" {
    var cpu = aboutToExecute(str_r0_at_r1_plus_4, 0x100);
    cpu.registers.write(0, 0x1234_5678);
    cpu.registers.write(1, 0x0300_0000);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .write = .{ .address = 0x0300_0004, .width = 32, .access = .nonsequential, .value = 0x1234_5678 } },
    }, bus.recorded());
    try expectEqual(0x0300_0000, cpu.registers.read(1));
    try expectEqual(0x108, cpu.registers.read(15));
    try expectEqual(.nonsequential, cpu.next_fetch);
}

const ldr_r0_at_r1_plus_0xfff: u32 = 0xE591_0FFF;
const ldr_r0_at_r1_minus_4: u32 = 0xE511_0004;
const ldr_r0_at_r1_plus_4_writeback: u32 = 0xE5B1_0004;
const ldr_r0_at_r1_minus_4_writeback: u32 = 0xE531_0004;
const ldr_r0_at_r1_then_plus_4: u32 = 0xE491_0004;
const ldr_r0_at_r1_then_minus_4: u32 = 0xE411_0004;
const ldrt_r0_at_r1_then_plus_4: u32 = 0xE4B1_0004;

// ARM DDI 0029E, 4.9.1.
test "the offset is added or subtracted before or after the transfer, and written back when asked or when after" {
    for ([_]struct { opcode: u32, address: u32, r1: u32 }{
        .{ .opcode = ldr_r0_at_r1_plus_4, .address = 0x0300_0104, .r1 = 0x0300_0100 },
        .{ .opcode = ldr_r0_at_r1_plus_0xfff, .address = 0x0300_10FF, .r1 = 0x0300_0100 },
        .{ .opcode = ldr_r0_at_r1_minus_4, .address = 0x0300_00FC, .r1 = 0x0300_0100 },
        .{ .opcode = ldr_r0_at_r1_plus_4_writeback, .address = 0x0300_0104, .r1 = 0x0300_0104 },
        .{ .opcode = ldr_r0_at_r1_minus_4_writeback, .address = 0x0300_00FC, .r1 = 0x0300_00FC },
        .{ .opcode = ldr_r0_at_r1_then_plus_4, .address = 0x0300_0100, .r1 = 0x0300_0104 },
        .{ .opcode = ldr_r0_at_r1_then_minus_4, .address = 0x0300_0100, .r1 = 0x0300_00FC },
        .{ .opcode = ldrt_r0_at_r1_then_plus_4, .address = 0x0300_0100, .r1 = 0x0300_0104 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(1, 0x0300_0100);

        var bus: RecordingBus = .{ .read_data = &.{0} };
        cpu.step(&bus);

        try expectEqual(row.address, bus.recorded()[1].read.address);
        try expectEqual(row.r1, cpu.registers.read(1));
    }
}

const str_r0_at_r1_minus_4_writeback: u32 = 0xE521_0004;
const str_r0_at_r1_then_plus_4: u32 = 0xE481_0004;

// ARM DDI 0029E, 4.9.1.
test "a store writes back its base as a load does" {
    for ([_]struct { opcode: u32, address: u32, r1: u32 }{
        .{ .opcode = str_r0_at_r1_minus_4_writeback, .address = 0x0300_00FC, .r1 = 0x0300_00FC },
        .{ .opcode = str_r0_at_r1_then_plus_4, .address = 0x0300_0100, .r1 = 0x0300_0104 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(1, 0x0300_0100);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.address, bus.recorded()[1].write.address);
        try expectEqual(row.r1, cpu.registers.read(1));
        try expectEqual(.nonsequential, cpu.next_fetch);
    }
}

const ldr_r0_at_r1_plus_r2: u32 = 0xE791_0002;
const ldr_r0_at_r1_plus_r2_lsl_2: u32 = 0xE791_0102;
const ldr_r0_at_r1_minus_r2_lsr_4: u32 = 0xE711_0222;
const ldr_r0_at_r1_plus_r2_asr_32: u32 = 0xE791_0042;
const ldr_r0_at_r1_plus_r2_rrx: u32 = 0xE791_0062;

// ARM DDI 0029E, 4.9.2.
test "a register offset is shifted by an encoded amount" {
    for ([_]struct { opcode: u32, r2: u32, address: u32 }{
        .{ .opcode = ldr_r0_at_r1_plus_r2, .r2 = 0x40, .address = 0x0300_0140 },
        .{ .opcode = ldr_r0_at_r1_plus_r2_lsl_2, .r2 = 0x40, .address = 0x0300_0200 },
        .{ .opcode = ldr_r0_at_r1_minus_r2_lsr_4, .r2 = 0x40, .address = 0x0300_00FC },
        .{ .opcode = ldr_r0_at_r1_plus_r2_asr_32, .r2 = 0x8000_0000, .address = 0x0300_00FF },
        .{ .opcode = ldr_r0_at_r1_plus_r2_rrx, .r2 = 0x40, .address = 0x8300_0120 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(1, 0x0300_0100);
        cpu.registers.write(2, row.r2);
        cpu.registers.cpsr.carry = true;

        var bus: RecordingBus = .{ .read_data = &.{0} };
        cpu.step(&bus);

        try expectEqual(row.address, bus.recorded()[1].read.address);
        try expectEqual(true, cpu.registers.cpsr.carry);
    }
}

const ldrb_r0_at_r1_plus_4: u32 = 0xE5D1_0004;
const strb_r0_at_r1_plus_4: u32 = 0xE5C1_0004;

// ARM DDI 0029E, 4.9.3.
test "a byte load reads eight bits at the address and fills the rest of the register with zeros" {
    var cpu = aboutToExecute(ldrb_r0_at_r1_plus_4, 0x100);
    cpu.registers.write(0, 0xFFFF_FFFF);
    cpu.registers.write(1, 0x0300_0001);

    var bus: RecordingBus = .{ .read_data = &.{0x80} };
    cpu.step(&bus);

    try expectEqual(RecordingBus.Cycle{ .read = .{ .address = 0x0300_0005, .width = 8, .access = .nonsequential } }, bus.recorded()[1]);
    try expectEqual(0x80, cpu.registers.read(0));
}

// ARM DDI 0029E, 4.9.3.
test "a byte store writes the bottom eight bits of the register" {
    var cpu = aboutToExecute(strb_r0_at_r1_plus_4, 0x100);
    cpu.registers.write(0, 0x1234_5678);
    cpu.registers.write(1, 0x0300_0001);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(RecordingBus.Cycle{ .write = .{ .address = 0x0300_0005, .width = 8, .access = .nonsequential, .value = 0x78 } }, bus.recorded()[1]);
}

// ARM DDI 0029E, 4.9.3.
test "a word load from an unaligned address reads at that address and rotates the word" {
    var cpu = aboutToExecute(ldr_r0_at_r1_plus_4, 0x100);
    cpu.registers.write(1, 0x0300_0001);

    var bus: RecordingBus = .{ .read_data = &.{0x4433_2211} };
    cpu.step(&bus);

    try expectEqual(RecordingBus.Cycle{ .read = .{ .address = 0x0300_0005, .width = 32, .access = .nonsequential } }, bus.recorded()[1]);
    try expectEqual(0x1144_3322, cpu.registers.read(0));
}

// ARM DDI 0029E, 4.9.3.
test "a word store to an unaligned address writes the word as it is at that address" {
    var cpu = aboutToExecute(str_r0_at_r1_plus_4, 0x100);
    cpu.registers.write(0, 0x4433_2211);
    cpu.registers.write(1, 0x0300_0001);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(RecordingBus.Cycle{ .write = .{ .address = 0x0300_0005, .width = 32, .access = .nonsequential, .value = 0x4433_2211 } }, bus.recorded()[1]);
}

const ldr_r0_at_pc_plus_4: u32 = 0xE59F_0004;
const str_r0_at_pc_plus_4: u32 = 0xE58F_0004;
const str_pc_at_r1_plus_4: u32 = 0xE581_F004;
const ldr_r0_at_r1_plus_pc: u32 = 0xE791_000F;

// ARM DDI 0029E, 4.9.4.
test "r15 as the base of a transfer reads as the instruction's address plus 8" {
    var cpu = aboutToExecute(ldr_r0_at_pc_plus_4, 0x100);

    var bus: RecordingBus = .{ .read_data = &.{0} };
    cpu.step(&bus);

    try expectEqual(0x10C, bus.recorded()[1].read.address);
    try expectEqual(0x108, cpu.registers.read(15));

    cpu = aboutToExecute(str_r0_at_pc_plus_4, 0x100);
    bus = .{};
    cpu.step(&bus);

    try expectEqual(0x10C, bus.recorded()[1].write.address);
    try expectEqual(0x108, cpu.registers.read(15));
}

// ARM DDI 0029E, 4.9.4.
test "r15 as the stored register is written as the instruction's address plus 12" {
    var cpu = aboutToExecute(str_pc_at_r1_plus_4, 0x100);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x10C, bus.recorded()[1].write.value);
}

test "r15 as the offset register reads as the instruction's address plus 8" {
    var cpu = aboutToExecute(ldr_r0_at_r1_plus_pc, 0x100);
    cpu.registers.write(1, 0x0300_0000);

    var bus: RecordingBus = .{ .read_data = &.{0} };
    cpu.step(&bus);

    try expectEqual(0x0300_0108, bus.recorded()[1].read.address);
}

const ldr_r1_at_r1_plus_4_writeback: u32 = 0xE5B1_1004;
const ldr_r1_at_r1_then_plus_4: u32 = 0xE491_1004;
const str_r1_at_r1_plus_4_writeback: u32 = 0xE5A1_1004;

test "a load into its own base register keeps the loaded value over the written-back base" {
    for ([_]u32{ ldr_r1_at_r1_plus_4_writeback, ldr_r1_at_r1_then_plus_4 }) |opcode| {
        var cpu = aboutToExecute(opcode, 0x100);
        cpu.registers.write(1, 0x0300_0000);

        var bus: RecordingBus = .{ .read_data = &.{0x1234_5678} };
        cpu.step(&bus);

        try expectEqual(0x1234_5678, cpu.registers.read(1));
    }
}

test "a store of its own base register writes the base as it was before writeback" {
    var cpu = aboutToExecute(str_r1_at_r1_plus_4_writeback, 0x100);
    cpu.registers.write(1, 0x0300_0000);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x0300_0000, bus.recorded()[1].write.value);
    try expectEqual(0x0300_0004, cpu.registers.read(1));
}

const ldr_r0_at_pc_plus_4_writeback: u32 = 0xE5BF_0004;
const ldr_r0_at_pc_then_plus_4: u32 = 0xE49F_0004;
const str_r0_at_pc_plus_4_writeback: u32 = 0xE5AF_0004;
const ldr_pc_at_pc_plus_4_writeback: u32 = 0xE5BF_F004;

test "a load that writes back into r15 refills the pipeline from the instruction's address plus 12 plus the offset" {
    for ([_]struct { opcode: u32, address: u32 }{
        .{ .opcode = ldr_r0_at_pc_plus_4_writeback, .address = 0x10C },
        .{ .opcode = ldr_r0_at_pc_then_plus_4, .address = 0x108 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);

        var bus: RecordingBus = .{ .read_data = &.{0x1234_5678} };
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
            .{ .read = .{ .address = row.address, .width = 32, .access = .nonsequential } },
            .internal,
            .{ .fetch = .{ .address = 0x110, .width = 32, .access = .nonsequential } },
            .{ .fetch = .{ .address = 0x114, .width = 32, .access = .sequential } },
        }, bus.recorded());
        try expectEqual(0x1234_5678, cpu.registers.read(0));
        try expectEqual(0x114, cpu.registers.read(15));
    }
}

test "a store that writes back into r15 refills the pipeline the same way, leaving the next fetch sequential" {
    var cpu = aboutToExecute(str_r0_at_pc_plus_4_writeback, 0x100);
    cpu.registers.write(0, 0x1234_5678);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .write = .{ .address = 0x10C, .width = 32, .access = .nonsequential, .value = 0x1234_5678 } },
        .{ .fetch = .{ .address = 0x110, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x114, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x114, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

test "a load into r15 that also writes back into r15 refills the pipeline once, from the loaded value" {
    var cpu = aboutToExecute(ldr_pc_at_pc_plus_4_writeback, 0x100);

    var bus: RecordingBus = .{ .read_data = &.{0x200} };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .read = .{ .address = 0x10C, .width = 32, .access = .nonsequential } },
        .internal,
        .{ .fetch = .{ .address = 0x200, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x204, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x204, cpu.registers.read(15));
}

const ldrh_r0_at_r1_plus_4: u32 = 0xE1D1_00B4;
const ldrh_pc_at_r1_plus_4: u32 = 0xE1D1_F0B4;
const strh_r0_at_r1_plus_4: u32 = 0xE1C1_00B4;

// ARM DDI 0029G, Table 6-9.
test "a halfword load follows its fetch with a nonsequential 16-bit read and an internal cycle" {
    var cpu = aboutToExecute(ldrh_r0_at_r1_plus_4, 0x100);
    cpu.registers.write(1, 0x0300_0000);

    var bus: RecordingBus = .{ .read_data = &.{0x1234} };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .read = .{ .address = 0x0300_0004, .width = 16, .access = .nonsequential } },
        .internal,
    }, bus.recorded());
    try expectEqual(0x1234, cpu.registers.read(0));
    try expectEqual(0x0300_0000, cpu.registers.read(1));
    try expectEqual(0x108, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029G, Table 6-9.
test "a halfword load into r15 refills the pipeline from the loaded value after the internal cycle" {
    var cpu = aboutToExecute(ldrh_pc_at_r1_plus_4, 0x100);
    cpu.registers.write(1, 0x0300_0000);

    var bus: RecordingBus = .{ .read_data = &.{0x200} };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .read = .{ .address = 0x0300_0004, .width = 16, .access = .nonsequential } },
        .internal,
        .{ .fetch = .{ .address = 0x200, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x204, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x204, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029G, Table 6-11.
test "a halfword store follows its fetch with a nonsequential write of the register's bottom 16 bits, and the next fetch is nonsequential" {
    var cpu = aboutToExecute(strh_r0_at_r1_plus_4, 0x100);
    cpu.registers.write(0, 0x1234_5678);
    cpu.registers.write(1, 0x0300_0000);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .write = .{ .address = 0x0300_0004, .width = 16, .access = .nonsequential, .value = 0x5678 } },
    }, bus.recorded());
    try expectEqual(0x0300_0000, cpu.registers.read(1));
    try expectEqual(0x108, cpu.registers.read(15));
    try expectEqual(.nonsequential, cpu.next_fetch);
}

const store_r2_at_r11_in_the_signed_byte_slot: u32 = 0xE1CB_20D0;
const store_r2_at_r11_in_the_signed_halfword_slot: u32 = 0xE1CB_20F0;

// png183 gba-tests, arm/halfword_transfer.asm, tests 422 to 426.
test "a store in the signed byte slot writes a byte, and in the signed halfword slot a halfword" {
    for ([_]struct { opcode: u32, width: u16, value: u32 }{
        .{ .opcode = store_r2_at_r11_in_the_signed_byte_slot, .width = 8, .value = 0x78 },
        .{ .opcode = store_r2_at_r11_in_the_signed_halfword_slot, .width = 16, .value = 0x5678 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(2, 0x1234_5678);
        cpu.registers.write(11, 0x0300_0000);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
            .{ .write = .{ .address = 0x0300_0000, .width = row.width, .access = .nonsequential, .value = row.value } },
        }, bus.recorded());
        try expectEqual(0x0300_0000, cpu.registers.read(11));
        try expectEqual(.nonsequential, cpu.next_fetch);
    }
}

const ldrsb_r0_at_r1_plus_4: u32 = 0xE1D1_00D4;
const ldrsh_r0_at_r1_plus_4: u32 = 0xE1D1_00F4;

// ARM DDI 0029E, 4.10.3.
test "an unsigned halfword load fills the top of the register with zeros, a signed load with the sign bit of what it read" {
    for ([_]struct { opcode: u32, width: u16, read_data: u32, r0: u32 }{
        .{ .opcode = ldrh_r0_at_r1_plus_4, .width = 16, .read_data = 0x8001, .r0 = 0x0000_8001 },
        .{ .opcode = ldrsh_r0_at_r1_plus_4, .width = 16, .read_data = 0x8001, .r0 = 0xFFFF_8001 },
        .{ .opcode = ldrsh_r0_at_r1_plus_4, .width = 16, .read_data = 0x7FFF, .r0 = 0x0000_7FFF },
        .{ .opcode = ldrsb_r0_at_r1_plus_4, .width = 8, .read_data = 0x80, .r0 = 0xFFFF_FF80 },
        .{ .opcode = ldrsb_r0_at_r1_plus_4, .width = 8, .read_data = 0x7F, .r0 = 0x0000_007F },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, 0x5555_5555);
        cpu.registers.write(1, 0x0300_0000);

        var bus: RecordingBus = .{ .read_data = &.{row.read_data} };
        cpu.step(&bus);

        try expectEqual(RecordingBus.Cycle{ .read = .{ .address = 0x0300_0004, .width = row.width, .access = .nonsequential } }, bus.recorded()[1]);
        try expectEqual(row.r0, cpu.registers.read(0));
    }
}

const ldrh_r0_at_r1_plus_0xa5: u32 = 0xE1D1_0AB5;
const ldrh_r0_at_r1_minus_4: u32 = 0xE151_00B4;
const ldrh_r0_at_r1_plus_4_writeback: u32 = 0xE1F1_00B4;
const ldrh_r0_at_r1_minus_4_writeback: u32 = 0xE171_00B4;
const ldrh_r0_at_r1_then_plus_4: u32 = 0xE0D1_00B4;
const ldrh_r0_at_r1_then_minus_4: u32 = 0xE051_00B4;
const ldrh_r0_at_r1_plus_r2: u32 = 0xE191_00B2;
const ldrh_r0_at_r1_minus_r2: u32 = 0xE111_00B2;
const ldrh_r0_at_r1_then_plus_r2: u32 = 0xE091_00B2;

// ARM DDI 0029E, 4.10.1.
test "a halfword transfer's offset is eight bits split across the instruction or a register, applied as a word transfer's is" {
    for ([_]struct { opcode: u32, address: u32, r1: u32 }{
        .{ .opcode = ldrh_r0_at_r1_plus_4, .address = 0x0300_0104, .r1 = 0x0300_0100 },
        .{ .opcode = ldrh_r0_at_r1_plus_0xa5, .address = 0x0300_01A5, .r1 = 0x0300_0100 },
        .{ .opcode = ldrh_r0_at_r1_minus_4, .address = 0x0300_00FC, .r1 = 0x0300_0100 },
        .{ .opcode = ldrh_r0_at_r1_plus_4_writeback, .address = 0x0300_0104, .r1 = 0x0300_0104 },
        .{ .opcode = ldrh_r0_at_r1_minus_4_writeback, .address = 0x0300_00FC, .r1 = 0x0300_00FC },
        .{ .opcode = ldrh_r0_at_r1_then_plus_4, .address = 0x0300_0100, .r1 = 0x0300_0104 },
        .{ .opcode = ldrh_r0_at_r1_then_minus_4, .address = 0x0300_0100, .r1 = 0x0300_00FC },
        .{ .opcode = ldrh_r0_at_r1_plus_r2, .address = 0x0300_0140, .r1 = 0x0300_0100 },
        .{ .opcode = ldrh_r0_at_r1_minus_r2, .address = 0x0300_00C0, .r1 = 0x0300_0100 },
        .{ .opcode = ldrh_r0_at_r1_then_plus_r2, .address = 0x0300_0100, .r1 = 0x0300_0140 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(1, 0x0300_0100);
        cpu.registers.write(2, 0x40);

        var bus: RecordingBus = .{ .read_data = &.{0} };
        cpu.step(&bus);

        try expectEqual(row.address, bus.recorded()[1].read.address);
        try expectEqual(row.r1, cpu.registers.read(1));
    }
}

const strh_r0_at_r1_minus_4_writeback: u32 = 0xE161_00B4;
const strh_r0_at_r1_then_plus_4: u32 = 0xE0C1_00B4;

// ARM DDI 0029E, 4.10.1.
test "a halfword store writes back its base as a load does" {
    for ([_]struct { opcode: u32, address: u32, r1: u32 }{
        .{ .opcode = strh_r0_at_r1_minus_4_writeback, .address = 0x0300_00FC, .r1 = 0x0300_00FC },
        .{ .opcode = strh_r0_at_r1_then_plus_4, .address = 0x0300_0100, .r1 = 0x0300_0104 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(1, 0x0300_0100);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.address, bus.recorded()[1].write.address);
        try expectEqual(row.r1, cpu.registers.read(1));
        try expectEqual(.nonsequential, cpu.next_fetch);
    }
}

const ldrh_r0_at_r1_plus_r2_with_bits_11_to_8_set: u32 = 0xE191_0FB2;

test "a halfword transfer with a register offset ignores bits 11 to 8" {
    var cpu = aboutToExecute(ldrh_r0_at_r1_plus_r2_with_bits_11_to_8_set, 0x100);
    cpu.registers.write(1, 0x0300_0100);
    cpu.registers.write(2, 0x40);

    var bus: RecordingBus = .{ .read_data = &.{0} };
    cpu.step(&bus);

    try expectEqual(0x0300_0140, bus.recorded()[1].read.address);
}

test "a halfword load from an odd address reads 16 bits at that address and rotates them by a byte" {
    var cpu = aboutToExecute(ldrh_r0_at_r1_plus_4, 0x100);
    cpu.registers.write(1, 0x0300_0001);

    var bus: RecordingBus = .{ .read_data = &.{0x2211} };
    cpu.step(&bus);

    try expectEqual(RecordingBus.Cycle{ .read = .{ .address = 0x0300_0005, .width = 16, .access = .nonsequential } }, bus.recorded()[1]);
    try expectEqual(0x1100_0022, cpu.registers.read(0));
}

test "a signed halfword load from an odd address reads 16 bits at that address and sign-extends their high byte" {
    var cpu = aboutToExecute(ldrsh_r0_at_r1_plus_4, 0x100);
    cpu.registers.write(1, 0x0300_0001);

    var bus: RecordingBus = .{ .read_data = &.{0x8011} };
    cpu.step(&bus);

    try expectEqual(RecordingBus.Cycle{ .read = .{ .address = 0x0300_0005, .width = 16, .access = .nonsequential } }, bus.recorded()[1]);
    try expectEqual(0xFFFF_FF80, cpu.registers.read(0));
}

test "a halfword store to an odd address writes the halfword as it is at that address" {
    var cpu = aboutToExecute(strh_r0_at_r1_plus_4, 0x100);
    cpu.registers.write(0, 0x2211);
    cpu.registers.write(1, 0x0300_0001);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(RecordingBus.Cycle{ .write = .{ .address = 0x0300_0005, .width = 16, .access = .nonsequential, .value = 0x2211 } }, bus.recorded()[1]);
}

const ldrh_r0_at_pc_plus_4: u32 = 0xE1DF_00B4;
const strh_r0_at_pc_plus_4: u32 = 0xE1CF_00B4;
const strh_pc_at_r1_plus_4: u32 = 0xE1C1_F0B4;
const ldrh_r0_at_r1_plus_pc: u32 = 0xE191_00BF;

// ARM DDI 0029E, 4.10.5.
test "r15 as the base of a halfword transfer reads as the instruction's address plus 8" {
    var cpu = aboutToExecute(ldrh_r0_at_pc_plus_4, 0x100);

    var bus: RecordingBus = .{ .read_data = &.{0} };
    cpu.step(&bus);

    try expectEqual(0x10C, bus.recorded()[1].read.address);
    try expectEqual(0x108, cpu.registers.read(15));

    cpu = aboutToExecute(strh_r0_at_pc_plus_4, 0x100);
    bus = .{};
    cpu.step(&bus);

    try expectEqual(0x10C, bus.recorded()[1].write.address);
    try expectEqual(0x108, cpu.registers.read(15));
}

// ARM DDI 0029E, 4.10.5.
test "r15 as the register of a halfword store is written as the instruction's address plus 12" {
    var cpu = aboutToExecute(strh_pc_at_r1_plus_4, 0x100);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x10C, bus.recorded()[1].write.value);
}

test "r15 as the offset register of a halfword transfer reads as the instruction's address plus 8" {
    var cpu = aboutToExecute(ldrh_r0_at_r1_plus_pc, 0x100);
    cpu.registers.write(1, 0x0300_0000);

    var bus: RecordingBus = .{ .read_data = &.{0} };
    cpu.step(&bus);

    try expectEqual(0x0300_0108, bus.recorded()[1].read.address);
}

const ldrh_r1_at_r1_plus_4_writeback: u32 = 0xE1F1_10B4;
const ldrh_r1_at_r1_then_plus_4: u32 = 0xE0D1_10B4;
const strh_r1_at_r1_plus_4_writeback: u32 = 0xE1E1_10B4;

test "a halfword load into its own base register keeps the loaded value over the written-back base" {
    for ([_]u32{ ldrh_r1_at_r1_plus_4_writeback, ldrh_r1_at_r1_then_plus_4 }) |opcode| {
        var cpu = aboutToExecute(opcode, 0x100);
        cpu.registers.write(1, 0x0300_0000);

        var bus: RecordingBus = .{ .read_data = &.{0x1234} };
        cpu.step(&bus);

        try expectEqual(0x1234, cpu.registers.read(1));
    }
}

test "a halfword store of its own base register writes the base as it was before writeback" {
    var cpu = aboutToExecute(strh_r1_at_r1_plus_4_writeback, 0x100);
    cpu.registers.write(1, 0x0300_1230);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x1230, bus.recorded()[1].write.value);
    try expectEqual(0x0300_1234, cpu.registers.read(1));
}

const ldrh_r0_at_pc_plus_4_writeback: u32 = 0xE1FF_00B4;
const ldrh_r0_at_pc_then_plus_4: u32 = 0xE0DF_00B4;
const strh_r0_at_pc_plus_4_writeback: u32 = 0xE1EF_00B4;
const ldrh_pc_at_pc_plus_4_writeback: u32 = 0xE1FF_F0B4;

test "a halfword load that writes back into r15 refills the pipeline from the instruction's address plus 12 plus the offset" {
    for ([_]struct { opcode: u32, address: u32 }{
        .{ .opcode = ldrh_r0_at_pc_plus_4_writeback, .address = 0x10C },
        .{ .opcode = ldrh_r0_at_pc_then_plus_4, .address = 0x108 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);

        var bus: RecordingBus = .{ .read_data = &.{0x1234} };
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
            .{ .read = .{ .address = row.address, .width = 16, .access = .nonsequential } },
            .internal,
            .{ .fetch = .{ .address = 0x110, .width = 32, .access = .nonsequential } },
            .{ .fetch = .{ .address = 0x114, .width = 32, .access = .sequential } },
        }, bus.recorded());
        try expectEqual(0x1234, cpu.registers.read(0));
        try expectEqual(0x114, cpu.registers.read(15));
    }
}

test "a halfword store that writes back into r15 refills the pipeline the same way, leaving the next fetch sequential" {
    var cpu = aboutToExecute(strh_r0_at_pc_plus_4_writeback, 0x100);
    cpu.registers.write(0, 0x1234_5678);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .write = .{ .address = 0x10C, .width = 16, .access = .nonsequential, .value = 0x5678 } },
        .{ .fetch = .{ .address = 0x110, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x114, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x114, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

test "a halfword load into r15 that also writes back into r15 refills the pipeline once, from the loaded value" {
    var cpu = aboutToExecute(ldrh_pc_at_pc_plus_4_writeback, 0x100);

    var bus: RecordingBus = .{ .read_data = &.{0x200} };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .read = .{ .address = 0x10C, .width = 16, .access = .nonsequential } },
        .internal,
        .{ .fetch = .{ .address = 0x200, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x204, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x204, cpu.registers.read(15));
}

const swp_r0_r2_at_r1: u32 = 0xE101_0092;
const swp_r0_r0_at_r1: u32 = 0xE101_0090;
const swpb_r0_r2_at_r1: u32 = 0xE141_0092;

// ARM DDI 0029G, Table 6-14.
test "a swap follows its fetch with a locked nonsequential read and write, then an internal cycle" {
    var cpu = aboutToExecute(swp_r0_r2_at_r1, 0x100);
    cpu.registers.write(1, 0x0300_0000);
    cpu.registers.write(2, 0x8765_4321);

    var bus: RecordingBus = .{ .read_data = &.{0x1234_5678} };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .lock,
        .{ .read = .{ .address = 0x0300_0000, .width = 32, .access = .nonsequential } },
        .{ .write = .{ .address = 0x0300_0000, .width = 32, .access = .nonsequential, .value = 0x8765_4321 } },
        .unlock,
        .internal,
    }, bus.recorded());
    try expectEqual(0x1234_5678, cpu.registers.read(0));
    try expectEqual(0x0300_0000, cpu.registers.read(1));
    try expectEqual(0x8765_4321, cpu.registers.read(2));
    try expectEqual(0x108, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029E, 4.12.
test "a swap whose source and destination are one register writes its old value and leaves the value read in it" {
    var cpu = aboutToExecute(swp_r0_r0_at_r1, 0x100);
    cpu.registers.write(0, 0x8765_4321);
    cpu.registers.write(1, 0x0300_0000);

    var bus: RecordingBus = .{ .read_data = &.{0x1234_5678} };
    cpu.step(&bus);

    try expectEqual(0x8765_4321, bus.recorded()[3].write.value);
    try expectEqual(0x1234_5678, cpu.registers.read(0));
}

// ARM DDI 0029E, 4.12.1.
test "a byte swap reads and writes eight bits, and fills the rest of the destination with zeros" {
    var cpu = aboutToExecute(swpb_r0_r2_at_r1, 0x100);
    cpu.registers.write(0, 0xFFFF_FFFF);
    cpu.registers.write(1, 0x0300_0001);
    cpu.registers.write(2, 0x8765_4321);

    var bus: RecordingBus = .{ .read_data = &.{0x80} };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .read = .{ .address = 0x0300_0001, .width = 8, .access = .nonsequential } },
        .{ .write = .{ .address = 0x0300_0001, .width = 8, .access = .nonsequential, .value = 0x21 } },
    }, bus.recorded()[2..4]);
    try expectEqual(0x80, cpu.registers.read(0));
}

// ARM DDI 0029E, 4.12.1.
test "a word swap at an unaligned address rotates the word it reads and writes the source as it is" {
    var cpu = aboutToExecute(swp_r0_r2_at_r1, 0x100);
    cpu.registers.write(1, 0x0300_0001);
    cpu.registers.write(2, 0x8765_4321);

    var bus: RecordingBus = .{ .read_data = &.{0x4433_2211} };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .read = .{ .address = 0x0300_0001, .width = 32, .access = .nonsequential } },
        .{ .write = .{ .address = 0x0300_0001, .width = 32, .access = .nonsequential, .value = 0x8765_4321 } },
    }, bus.recorded()[2..4]);
    try expectEqual(0x1144_3322, cpu.registers.read(0));
}

const swp_r0_r2_at_r1_with_bits_11_to_8_set: u32 = 0xE101_0F92;

test "a swap ignores bits 11 to 8" {
    var cpu = aboutToExecute(swp_r0_r2_at_r1_with_bits_11_to_8_set, 0x100);
    cpu.registers.write(1, 0x0300_0000);

    var bus: RecordingBus = .{ .read_data = &.{0x1234_5678} };
    cpu.step(&bus);

    try expectEqual(0x0300_0000, bus.recorded()[2].read.address);
    try expectEqual(0x1234_5678, cpu.registers.read(0));
}

const swpb_r1_r0_at_r11_with_bits_23_21_and_20_set: u32 = 0xE1FB_1090;

// png183 gba-tests, arm/data_swap.asm, tests 457 and 458.
test "a swap ignores bits 23, 21 and 20" {
    var cpu = aboutToExecute(swpb_r1_r0_at_r11_with_bits_23_21_and_20_set, 0x100);
    cpu.registers.write(0, 0x11);
    cpu.registers.write(11, 0x0300_0000);

    var bus: RecordingBus = .{ .read_data = &.{0x7F} };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .lock,
        .{ .read = .{ .address = 0x0300_0000, .width = 8, .access = .nonsequential } },
        .{ .write = .{ .address = 0x0300_0000, .width = 8, .access = .nonsequential, .value = 0x11 } },
        .unlock,
        .internal,
    }, bus.recorded());
    try expectEqual(0x7F, cpu.registers.read(1));
    try expectEqual(0x0300_0000, cpu.registers.read(11));
}

const swp_r0_r2_at_pc: u32 = 0xE10F_0092;
const swp_r0_pc_at_r1: u32 = 0xE101_009F;
const swp_pc_r2_at_r1: u32 = 0xE101_F092;

test "r15 as the base or the source of a swap reads as the instruction's address plus 12" {
    var cpu = aboutToExecute(swp_r0_r2_at_pc, 0x100);
    var bus: RecordingBus = .{ .read_data = &.{0} };
    cpu.step(&bus);
    try expectEqual(0x10C, bus.recorded()[2].read.address);
    try expectEqual(0x10C, bus.recorded()[3].write.address);

    cpu = aboutToExecute(swp_r0_pc_at_r1, 0x100);
    bus = .{ .read_data = &.{0} };
    cpu.step(&bus);
    try expectEqual(0x10C, bus.recorded()[3].write.value);
}

test "a swap whose destination is r15 refills the pipeline from the value read after the internal cycle" {
    var cpu = aboutToExecute(swp_pc_r2_at_r1, 0x100);
    cpu.registers.write(1, 0x0300_0000);

    var bus: RecordingBus = .{ .read_data = &.{0x200} };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .lock,
        .{ .read = .{ .address = 0x0300_0000, .width = 32, .access = .nonsequential } },
        .{ .write = .{ .address = 0x0300_0000, .width = 32, .access = .nonsequential, .value = 0 } },
        .unlock,
        .internal,
        .{ .fetch = .{ .address = 0x200, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x204, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x204, cpu.registers.read(15));
}

const ldmia_r0_list_r1_r5_r7: u32 = 0xE890_00A2;
const ldmia_r0_list_r1_pc: u32 = 0xE890_8002;
const stmia_r0_list_r1_r5_r7: u32 = 0xE880_00A2;

// ARM DDI 0029G, Table 6-12.
test "a block load follows its fetch with a nonsequential read, a sequential read for each further register, and an internal cycle" {
    var cpu = aboutToExecute(ldmia_r0_list_r1_r5_r7, 0x100);
    cpu.registers.write(0, 0x0300_0000);

    var bus: RecordingBus = .{ .read_data = &.{ 0x1111_1111, 0x5555_5555, 0x7777_7777 } };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .read = .{ .address = 0x0300_0000, .width = 32, .access = .nonsequential } },
        .{ .read = .{ .address = 0x0300_0004, .width = 32, .access = .sequential } },
        .{ .read = .{ .address = 0x0300_0008, .width = 32, .access = .sequential } },
        .internal,
    }, bus.recorded());
    try expectEqual(0x1111_1111, cpu.registers.read(1));
    try expectEqual(0x5555_5555, cpu.registers.read(5));
    try expectEqual(0x7777_7777, cpu.registers.read(7));
    try expectEqual(0x0300_0000, cpu.registers.read(0));
    try expectEqual(0x108, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029G, Table 6-12.
test "a block load with r15 in the list refills the pipeline from the loaded value after the internal cycle" {
    var cpu = aboutToExecute(ldmia_r0_list_r1_pc, 0x100);
    cpu.registers.write(0, 0x0300_0000);

    var bus: RecordingBus = .{ .read_data = &.{ 0x1111_1111, 0x200 } };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .read = .{ .address = 0x0300_0000, .width = 32, .access = .nonsequential } },
        .{ .read = .{ .address = 0x0300_0004, .width = 32, .access = .sequential } },
        .internal,
        .{ .fetch = .{ .address = 0x200, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x204, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x1111_1111, cpu.registers.read(1));
    try expectEqual(0x204, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029G, Table 6-13.
test "a block store follows its fetch with a nonsequential write and a sequential write for each further register, and the next fetch is nonsequential" {
    var cpu = aboutToExecute(stmia_r0_list_r1_r5_r7, 0x100);
    cpu.registers.write(0, 0x0300_0000);
    cpu.registers.write(1, 0x1111_1111);
    cpu.registers.write(5, 0x5555_5555);
    cpu.registers.write(7, 0x7777_7777);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .write = .{ .address = 0x0300_0000, .width = 32, .access = .nonsequential, .value = 0x1111_1111 } },
        .{ .write = .{ .address = 0x0300_0004, .width = 32, .access = .sequential, .value = 0x5555_5555 } },
        .{ .write = .{ .address = 0x0300_0008, .width = 32, .access = .sequential, .value = 0x7777_7777 } },
    }, bus.recorded());
    try expectEqual(0x0300_0000, cpu.registers.read(0));
    try expectEqual(0x108, cpu.registers.read(15));
    try expectEqual(.nonsequential, cpu.next_fetch);
}

const ldmia_r0_writeback_list_r1_r5_r7: u32 = 0xE8B0_00A2;
const ldmib_r0_list_r1_r5_r7: u32 = 0xE990_00A2;
const ldmib_r0_writeback_list_r1_r5_r7: u32 = 0xE9B0_00A2;
const ldmda_r0_list_r1_r5_r7: u32 = 0xE810_00A2;
const ldmda_r0_writeback_list_r1_r5_r7: u32 = 0xE830_00A2;
const ldmdb_r0_list_r1_r5_r7: u32 = 0xE910_00A2;
const ldmdb_r0_writeback_list_r1_r5_r7: u32 = 0xE930_00A2;

// ARM DDI 0029E, 4.11.2.
test "each addressing order transfers the lowest register at the lowest address of its block, and moves the base by the block's size when writing back" {
    for ([_]struct { opcode: u32, lowest_address: u32, r0: u32 }{
        .{ .opcode = ldmia_r0_list_r1_r5_r7, .lowest_address = 0x1000, .r0 = 0x1000 },
        .{ .opcode = ldmia_r0_writeback_list_r1_r5_r7, .lowest_address = 0x1000, .r0 = 0x100C },
        .{ .opcode = ldmib_r0_list_r1_r5_r7, .lowest_address = 0x1004, .r0 = 0x1000 },
        .{ .opcode = ldmib_r0_writeback_list_r1_r5_r7, .lowest_address = 0x1004, .r0 = 0x100C },
        .{ .opcode = ldmda_r0_list_r1_r5_r7, .lowest_address = 0x0FF8, .r0 = 0x1000 },
        .{ .opcode = ldmda_r0_writeback_list_r1_r5_r7, .lowest_address = 0x0FF8, .r0 = 0x0FF4 },
        .{ .opcode = ldmdb_r0_list_r1_r5_r7, .lowest_address = 0x0FF4, .r0 = 0x1000 },
        .{ .opcode = ldmdb_r0_writeback_list_r1_r5_r7, .lowest_address = 0x0FF4, .r0 = 0x0FF4 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, 0x1000);

        var bus: RecordingBus = .{ .read_data = &.{ 0x1111_1111, 0x5555_5555, 0x7777_7777 } };
        cpu.step(&bus);

        try expectEqual(row.lowest_address, bus.recorded()[1].read.address);
        try expectEqual(row.lowest_address + 4, bus.recorded()[2].read.address);
        try expectEqual(row.lowest_address + 8, bus.recorded()[3].read.address);
        try expectEqual(0x1111_1111, cpu.registers.read(1));
        try expectEqual(0x7777_7777, cpu.registers.read(7));
        try expectEqual(row.r0, cpu.registers.read(0));
    }
}

const stmib_r0_list_r1_r5_r7: u32 = 0xE980_00A2;
const stmdb_r0_writeback_list_r1_r5_r7: u32 = 0xE920_00A2;

// ARM DDI 0029E, 4.11.2.
test "a block store places its block and writes back its base as a block load does" {
    for ([_]struct { opcode: u32, lowest_address: u32, r0: u32 }{
        .{ .opcode = stmib_r0_list_r1_r5_r7, .lowest_address = 0x1004, .r0 = 0x1000 },
        .{ .opcode = stmdb_r0_writeback_list_r1_r5_r7, .lowest_address = 0x0FF4, .r0 = 0x0FF4 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, 0x1000);
        cpu.registers.write(1, 0x1111_1111);
        cpu.registers.write(7, 0x7777_7777);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.lowest_address, bus.recorded()[1].write.address);
        try expectEqual(0x1111_1111, bus.recorded()[1].write.value);
        try expectEqual(row.lowest_address + 8, bus.recorded()[3].write.address);
        try expectEqual(0x7777_7777, bus.recorded()[3].write.value);
        try expectEqual(row.r0, cpu.registers.read(0));
        try expectEqual(.nonsequential, cpu.next_fetch);
    }
}

const ldmia_r0_list_r1_r2: u32 = 0xE890_0006;
const stmia_r0_list_r1_r2: u32 = 0xE880_0006;

// ARM DDI 0029E, 4.11.3.
test "a block transfer from an unaligned base puts the unaligned addresses on the bus and transfers the words as they are" {
    var cpu = aboutToExecute(ldmia_r0_list_r1_r2, 0x100);
    cpu.registers.write(0, 0x0300_0001);

    var bus: RecordingBus = .{ .read_data = &.{ 0x4433_2211, 0x8877_6655 } };
    cpu.step(&bus);

    try expectEqual(0x0300_0001, bus.recorded()[1].read.address);
    try expectEqual(0x0300_0005, bus.recorded()[2].read.address);
    try expectEqual(0x4433_2211, cpu.registers.read(1));
    try expectEqual(0x8877_6655, cpu.registers.read(2));

    cpu = aboutToExecute(stmia_r0_list_r1_r2, 0x100);
    cpu.registers.write(0, 0x0300_0001);
    cpu.registers.write(1, 0x4433_2211);
    bus = .{};
    cpu.step(&bus);

    try expectEqual(RecordingBus.Cycle{ .write = .{ .address = 0x0300_0001, .width = 32, .access = .nonsequential, .value = 0x4433_2211 } }, bus.recorded()[1]);
    try expectEqual(0x0300_0005, bus.recorded()[2].write.address);
}

const stmia_r0_writeback_list_r0_r1: u32 = 0xE8A0_0003;
const stmia_r1_writeback_list_r0_r1: u32 = 0xE8A1_0003;
const stmia_r1_list_r0_r1: u32 = 0xE881_0003;
const ldmia_r0_writeback_list_r0_r1: u32 = 0xE8B0_0003;
const ldmia_r1_writeback_list_r0_r1: u32 = 0xE8B1_0003;

// ARM DDI 0029E, 4.11.6.
test "a block store that writes back stores its base unchanged when the base is the first register stored" {
    var cpu = aboutToExecute(stmia_r0_writeback_list_r0_r1, 0x100);
    cpu.registers.write(0, 0x0300_0000);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x0300_0000, bus.recorded()[1].write.value);
    try expectEqual(0x0300_0008, cpu.registers.read(0));
}

// ARM DDI 0029E, 4.11.6.
test "a block store stores the written-back base when the base is a later register, and the unchanged base without writeback" {
    for ([_]struct { opcode: u32, stored: u32 }{
        .{ .opcode = stmia_r1_writeback_list_r0_r1, .stored = 0x0300_0008 },
        .{ .opcode = stmia_r1_list_r0_r1, .stored = 0x0300_0000 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(1, 0x0300_0000);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.stored, bus.recorded()[2].write.value);
        try expectEqual(row.stored, cpu.registers.read(1));
    }
}

// ARM DDI 0029E, 4.11.6.
test "a block load with its base in the list keeps the loaded value over the written-back base" {
    for ([_]struct { opcode: u32, base: u4, loaded: u32 }{
        .{ .opcode = ldmia_r0_writeback_list_r0_r1, .base = 0, .loaded = 0x1111_1111 },
        .{ .opcode = ldmia_r1_writeback_list_r0_r1, .base = 1, .loaded = 0x2222_2222 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(row.base, 0x0300_0000);

        var bus: RecordingBus = .{ .read_data = &.{ 0x1111_1111, 0x2222_2222 } };
        cpu.step(&bus);

        try expectEqual(row.loaded, cpu.registers.read(row.base));
    }
}

const stmia_r0_list_pc: u32 = 0xE880_8000;

// ARM DDI 0029E, 4.11.1.
test "r15 in the list of a block store is written as the instruction's address plus 12" {
    var cpu = aboutToExecute(stmia_r0_list_pc, 0x100);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x10C, bus.recorded()[1].write.value);
}

const ldmia_pc_list_r0: u32 = 0xE89F_0001;
const stmia_pc_list_r0: u32 = 0xE88F_0001;

test "r15 as the base of a block transfer reads as the instruction's address plus 8" {
    var cpu = aboutToExecute(ldmia_pc_list_r0, 0x100);

    var bus: RecordingBus = .{ .read_data = &.{0} };
    cpu.step(&bus);

    try expectEqual(0x108, bus.recorded()[1].read.address);
    try expectEqual(0x108, cpu.registers.read(15));

    cpu = aboutToExecute(stmia_pc_list_r0, 0x100);
    bus = .{};
    cpu.step(&bus);

    try expectEqual(0x108, bus.recorded()[1].write.address);
    try expectEqual(0x108, cpu.registers.read(15));
}

const ldmia_pc_writeback_list_r0_r1: u32 = 0xE8BF_0003;
const stmia_pc_writeback_list_r0: u32 = 0xE8AF_0001;
const stmia_pc_writeback_list_r0_pc: u32 = 0xE8AF_8001;
const stmdb_pc_writeback_list_pc: u32 = 0xE92F_8000;
const ldmia_pc_writeback_list_pc: u32 = 0xE8BF_8000;

test "a block load that writes back into r15 refills the pipeline from the instruction's address plus 8 moved by the block's size" {
    var cpu = aboutToExecute(ldmia_pc_writeback_list_r0_r1, 0x100);

    var bus: RecordingBus = .{ .read_data = &.{ 0x1111_1111, 0x2222_2222 } };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .read = .{ .address = 0x108, .width = 32, .access = .nonsequential } },
        .{ .read = .{ .address = 0x10C, .width = 32, .access = .sequential } },
        .internal,
        .{ .fetch = .{ .address = 0x110, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x114, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x2222_2222, cpu.registers.read(1));
    try expectEqual(0x114, cpu.registers.read(15));
}

test "a block store that writes back into r15 refills the pipeline the same way, leaving the next fetch sequential" {
    var cpu = aboutToExecute(stmia_pc_writeback_list_r0, 0x100);
    cpu.registers.write(0, 0x1234_5678);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .write = .{ .address = 0x108, .width = 32, .access = .nonsequential, .value = 0x1234_5678 } },
        .{ .fetch = .{ .address = 0x10C, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x110, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x110, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

test "a block store that writes back into r15 stores r15 as the written-back base when it is a later register, and as the address plus 12 when it is the first" {
    var cpu = aboutToExecute(stmia_pc_writeback_list_r0_pc, 0x100);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x110, bus.recorded()[2].write.value);

    cpu = aboutToExecute(stmdb_pc_writeback_list_pc, 0x100);
    bus = .{};
    cpu.step(&bus);

    try expectEqual(RecordingBus.Cycle{ .write = .{ .address = 0x104, .width = 32, .access = .nonsequential, .value = 0x10C } }, bus.recorded()[1]);
    try expectEqual(RecordingBus.Cycle{ .fetch = .{ .address = 0x104, .width = 32, .access = .nonsequential } }, bus.recorded()[2]);
}

test "a block load of r15 that also writes back into r15 refills the pipeline once, from the loaded value" {
    var cpu = aboutToExecute(ldmia_pc_writeback_list_pc, 0x100);

    var bus: RecordingBus = .{ .read_data = &.{0x200} };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .read = .{ .address = 0x108, .width = 32, .access = .nonsequential } },
        .internal,
        .{ .fetch = .{ .address = 0x200, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x204, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x204, cpu.registers.read(15));
}

const stmia_r0_list_r8_r13_user_bank: u32 = 0xE8C0_2100;
const ldmia_r0_list_r8_r13_user_bank: u32 = 0xE8D0_2100;
const stmia_r0_list_r13_pc_user_bank: u32 = 0xE8C0_A000;

// ARM DDI 0029E, 4.11.4.
test "a block store with the S bit stores the User registers, whatever the mode and whether or not r15 is in the list" {
    for ([_]struct { opcode: u32, stored: [2]u32 }{
        .{ .opcode = stmia_r0_list_r8_r13_user_bank, .stored = .{ 0x0000_0008, 0x0000_000D } },
        .{ .opcode = stmia_r0_list_r13_pc_user_bank, .stored = .{ 0x0000_000D, 0x10C } },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(8, 0x0000_0008);
        cpu.registers.write(13, 0x0000_000D);
        cpu.registers.cpsr.mode = .fiq;
        cpu.registers.write(8, 0xF000_0008);
        cpu.registers.write(13, 0xF000_000D);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.stored[0], bus.recorded()[1].write.value);
        try expectEqual(row.stored[1], bus.recorded()[2].write.value);
        try expectEqual(.fiq, cpu.registers.cpsr.mode);
    }
}

// ARM DDI 0029E, 4.11.4.
test "a block load with the S bit and without r15 loads the User registers and leaves the current mode's" {
    var cpu = aboutToExecute(ldmia_r0_list_r8_r13_user_bank, 0x100);
    cpu.registers.cpsr.mode = .fiq;
    cpu.registers.write(8, 0xF000_0008);
    cpu.registers.write(13, 0xF000_000D);
    const cpsr_before = cpu.registers.cpsr;

    var bus: RecordingBus = .{ .read_data = &.{ 0x0000_0008, 0x0000_000D } };
    cpu.step(&bus);

    try expectEqual(0x0000_0008, cpu.registers.readIn(.user, 8));
    try expectEqual(0x0000_000D, cpu.registers.readIn(.user, 13));
    try expectEqual(0xF000_0008, cpu.registers.read(8));
    try expectEqual(0xF000_000D, cpu.registers.read(13));
    try expectEqual(cpsr_before, cpu.registers.cpsr);
}

const ldmia_r0_list_r13_pc_restore_status: u32 = 0xE8D0_A000;

// ARM DDI 0029E, 4.11.4.
test "a block load of r15 with the S bit loads the current mode's registers, then makes its SPSR the CPSR" {
    var cpu = aboutToExecute(ldmia_r0_list_r13_pc_restore_status, 0x100);
    cpu.registers.cpsr.mode = .irq;
    cpu.registers.cpsr.irq_disabled = true;
    cpu.registers.writeSpsr(.fromWord(0x6000_0010));

    var bus: RecordingBus = .{ .read_data = &.{ 0x0300_7F00, 0x200 } };
    cpu.step(&bus);

    try expectEqual(ProgramStatus.fromWord(0x6000_0010), cpu.registers.cpsr);
    try expectEqual(0x0300_7F00, cpu.registers.readIn(.irq, 13));
    try expectEqual(0, cpu.registers.readIn(.user, 13));
    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .read = .{ .address = 0, .width = 32, .access = .nonsequential } },
        .{ .read = .{ .address = 4, .width = 32, .access = .sequential } },
        .internal,
        .{ .fetch = .{ .address = 0x200, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x204, .width = 32, .access = .sequential } },
    }, bus.recorded());
}

test "a block load of r15 with the S bit and an SPSR in Thumb state refills the pipeline with halfword fetches" {
    var cpu = aboutToExecute(ldmia_r0_list_r13_pc_restore_status, 0x100);
    cpu.registers.cpsr.mode = .irq;
    cpu.registers.writeSpsr(.fromWord(0x0000_0030));

    var bus: RecordingBus = .{ .read_data = &.{ 0x0300_7F00, 0x200 } };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x200, .width = 16, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x202, .width = 16, .access = .sequential } },
    }, bus.recorded()[4..]);
    try expectEqual(0x202, cpu.registers.read(15));
}

const ldmia_r0_list_r13_pc: u32 = 0xE890_A000;

// ARM DDI 0029E, 4.11.4.
test "a block load of r15 without the S bit leaves the CPSR as it was" {
    var cpu = aboutToExecute(ldmia_r0_list_r13_pc, 0x100);
    cpu.registers.cpsr.mode = .irq;
    cpu.registers.writeSpsr(.fromWord(0x6000_0010));
    const cpsr_before = cpu.registers.cpsr;

    var bus: RecordingBus = .{ .read_data = &.{ 0x0300_7F00, 0x200 } };
    cpu.step(&bus);

    try expectEqual(cpsr_before, cpu.registers.cpsr);
    try expectEqual(0x204, cpu.registers.read(15));
}

test "a block load of r15 with the S bit in a mode without an SPSR leaves the CPSR as it was" {
    var cpu = aboutToExecute(ldmia_r0_list_r13_pc_restore_status, 0x100);
    cpu.registers.cpsr = .fromWord(0x6000_001F);

    var bus: RecordingBus = .{ .read_data = &.{ 0x0300_7F00, 0x200 } };
    cpu.step(&bus);

    try expectEqual(ProgramStatus.fromWord(0x6000_001F), cpu.registers.cpsr);
    try expectEqual(0x0300_7F00, cpu.registers.read(13));
    try expectEqual(0x204, cpu.registers.read(15));
}

const stmdb_r13_writeback_list_r0_user_bank: u32 = 0xE96D_0001;
const ldmia_r13_writeback_list_r0_user_bank: u32 = 0xE8FD_0001;

test "a block transfer of the User registers takes its address from the current mode's base and writes back the User base" {
    var cpu = aboutToExecute(stmdb_r13_writeback_list_r0_user_bank, 0x100);
    cpu.registers.write(13, 0x0300_6000);
    cpu.registers.cpsr.mode = .irq;
    cpu.registers.write(13, 0x0300_7F00);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x0300_7EFC, bus.recorded()[1].write.address);
    try expectEqual(0x0300_7F00, cpu.registers.read(13));
    try expectEqual(0x0300_7EFC, cpu.registers.readIn(.user, 13));

    cpu = aboutToExecute(ldmia_r13_writeback_list_r0_user_bank, 0x100);
    cpu.registers.write(13, 0x0300_6000);
    cpu.registers.cpsr.mode = .irq;
    cpu.registers.write(13, 0x0300_7F00);
    bus = .{ .read_data = &.{0} };
    cpu.step(&bus);

    try expectEqual(0x0300_7F00, bus.recorded()[1].read.address);
    try expectEqual(0x0300_7F00, cpu.registers.read(13));
    try expectEqual(0x0300_7F04, cpu.registers.readIn(.user, 13));
}

const stmia_r0_empty_list: u32 = 0xE880_0000;
const stmia_r0_writeback_empty_list: u32 = 0xE8A0_0000;
const stmib_r0_writeback_empty_list: u32 = 0xE9A0_0000;
const stmda_r0_writeback_empty_list: u32 = 0xE820_0000;
const stmdb_r0_writeback_empty_list: u32 = 0xE920_0000;

test "a block store with an empty list stores r15 alone, in a block of 64 bytes" {
    for ([_]struct { opcode: u32, address: u32, r0: u32 }{
        .{ .opcode = stmia_r0_empty_list, .address = 0x1000, .r0 = 0x1000 },
        .{ .opcode = stmia_r0_writeback_empty_list, .address = 0x1000, .r0 = 0x1040 },
        .{ .opcode = stmib_r0_writeback_empty_list, .address = 0x1004, .r0 = 0x1040 },
        .{ .opcode = stmda_r0_writeback_empty_list, .address = 0x0FC4, .r0 = 0x0FC0 },
        .{ .opcode = stmdb_r0_writeback_empty_list, .address = 0x0FC0, .r0 = 0x0FC0 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, 0x1000);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
            .{ .write = .{ .address = row.address, .width = 32, .access = .nonsequential, .value = 0x10C } },
        }, bus.recorded());
        try expectEqual(row.r0, cpu.registers.read(0));
    }
}

const ldmia_r0_empty_list: u32 = 0xE890_0000;
const ldmia_r0_writeback_empty_list: u32 = 0xE8B0_0000;
const ldmib_r0_writeback_empty_list: u32 = 0xE9B0_0000;
const ldmda_r0_writeback_empty_list: u32 = 0xE830_0000;
const ldmdb_r0_writeback_empty_list: u32 = 0xE930_0000;

test "a block load with an empty list loads r15 alone, in a block of 64 bytes" {
    for ([_]struct { opcode: u32, address: u32, r0: u32 }{
        .{ .opcode = ldmia_r0_empty_list, .address = 0x1000, .r0 = 0x1000 },
        .{ .opcode = ldmia_r0_writeback_empty_list, .address = 0x1000, .r0 = 0x1040 },
        .{ .opcode = ldmib_r0_writeback_empty_list, .address = 0x1004, .r0 = 0x1040 },
        .{ .opcode = ldmda_r0_writeback_empty_list, .address = 0x0FC4, .r0 = 0x0FC0 },
        .{ .opcode = ldmdb_r0_writeback_empty_list, .address = 0x0FC0, .r0 = 0x0FC0 },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.write(0, 0x1000);

        var bus: RecordingBus = .{ .read_data = &.{0x200} };
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
            .{ .read = .{ .address = row.address, .width = 32, .access = .nonsequential } },
            .internal,
            .{ .fetch = .{ .address = 0x200, .width = 32, .access = .nonsequential } },
            .{ .fetch = .{ .address = 0x204, .width = 32, .access = .sequential } },
        }, bus.recorded());
        try expectEqual(row.r0, cpu.registers.read(0));
    }
}

const swi_0x123456: u32 = 0xEF12_3456;
const swieq_0x123456: u32 = 0x0F12_3456;

// ARM DDI 0029G, Table 6-15.
test "a software interrupt fetches once more, then refills the pipeline from address 8" {
    var cpu = aboutToExecute(swi_0x123456, 0x100);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x8, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0xC, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0xC, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029G, Table 2-3.
test "a software interrupt leaves the following instruction's address in the Supervisor r14 and the interrupted CPSR in the Supervisor SPSR" {
    var cpu = aboutToExecute(swi_0x123456, 0x100);
    cpu.registers.cpsr = .fromWord(0xA000_0010);
    cpu.registers.write(14, 0x1234_5678);
    const interrupted = cpu.registers.cpsr;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(.supervisor, cpu.registers.cpsr.mode);
    try expectEqual(0x104, cpu.registers.read(14));
    try expectEqual(interrupted, cpu.registers.readSpsr());
    try expectEqual(0x1234_5678, cpu.registers.readIn(.user, 14));
}

// ARM DDI 0029G, Table 2-4.
test "a software interrupt enters Supervisor mode with IRQs disabled and every other CPSR bit as it was" {
    for ([_]struct { before: u32, after: u32 }{
        .{ .before = 0xF000_0010, .after = 0xF000_0093 },
        .{ .before = 0x0FFF_FF5F, .after = 0x0FFF_FFD3 },
    }) |row| {
        var cpu = aboutToExecute(swi_0x123456, 0x100);
        cpu.registers.cpsr = .fromWord(row.before);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(row.after, @backingInt(cpu.registers.cpsr));
    }
}

test "a software interrupt taken in Supervisor mode replaces that mode's own r14 and SPSR" {
    var cpu = aboutToExecute(swi_0x123456, 0x100);
    cpu.registers.cpsr = .fromWord(0x6000_0013);
    cpu.registers.write(14, 0x1234_5678);
    cpu.registers.writeSpsr(.fromWord(0x9000_0010));

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x104, cpu.registers.read(14));
    try expectEqual(0x6000_0013, @backingInt(cpu.registers.readSpsr()));
}

test "a software interrupt whose condition fails changes nothing but the pipeline" {
    var cpu = aboutToExecute(swieq_0x123456, 0x100);
    const registers_before = cpu.registers;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    var expected = registers_before;
    expected.write(15, 0x108);
    try expectEqual(expected, cpu.registers);
    try expectEqual(1, bus.recorded().len);
}

// ARM DDI 0029E, 4.13.2.
test "the comment field of a software interrupt changes nothing" {
    var with_zero_comment = aboutToExecute(0xEF00_0000, 0x100);
    var with_ones_comment = aboutToExecute(0xEFFF_FFFF, 0x100);

    var bus_for_zero: RecordingBus = .{};
    var bus_for_ones: RecordingBus = .{};
    with_zero_comment.step(&bus_for_zero);
    with_ones_comment.step(&bus_for_ones);

    try expectEqual(with_zero_comment, with_ones_comment);
    try expectEqualSlices(RecordingBus.Cycle, bus_for_zero.recorded(), bus_for_ones.recorded());
}

const undefined_instruction: u32 = 0xE600_0010;
const cdp_p1_0_c0_c0_c0: u32 = 0xEE00_0100;
const mcr_p1_0_r0_c0_c0: u32 = 0xEE00_0110;
const mrc_p1_0_r0_c0_c0: u32 = 0xEE10_0110;
const ldc_p1_c0_r0: u32 = 0xED90_0100;
const stc_p1_c0_r0: u32 = 0xED80_0100;

// ARM DDI 0029G, Table 6-21.
test "an undefined instruction fetches once more, spends an internal cycle, then refills the pipeline from address 4" {
    var cpu = aboutToExecute(undefined_instruction, 0x100);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .internal,
        .{ .fetch = .{ .address = 0x4, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x8, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x8, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029G, Table 2-3 and Table 2-4.
test "an undefined instruction enters Undefined mode with IRQs disabled, keeping the following instruction's address in r14 and the interrupted CPSR in the SPSR" {
    var cpu = aboutToExecute(undefined_instruction, 0x100);
    cpu.registers.cpsr = .fromWord(0xAFFF_FF50);
    cpu.registers.write(14, 0x1234_5678);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0xAFFF_FFDB, @backingInt(cpu.registers.cpsr));
    try expectEqual(0x104, cpu.registers.read(14));
    try expectEqual(0xAFFF_FF50, @backingInt(cpu.registers.readSpsr()));
    try expectEqual(0x1234_5678, cpu.registers.readIn(.user, 14));
}

// ARM DDI 0029G, 6.18.
test "every coprocessor instruction is taken as an undefined instruction" {
    var as_undefined = aboutToExecute(undefined_instruction, 0x100);
    var bus_for_undefined: RecordingBus = .{};
    as_undefined.step(&bus_for_undefined);

    for ([_]u32{ cdp_p1_0_c0_c0_c0, mcr_p1_0_r0_c0_c0, mrc_p1_0_r0_c0_c0, ldc_p1_c0_r0, stc_p1_c0_r0 }) |opcode| {
        var cpu = aboutToExecute(opcode, 0x100);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(as_undefined, cpu);
        try expectEqualSlices(RecordingBus.Cycle, bus_for_undefined.recorded(), bus.recorded());
    }
}

const mrs_r0_cpsr: u32 = 0xE10F_0000;
const mrs_r0_spsr: u32 = 0xE14F_0000;
const mrs_pc_cpsr: u32 = 0xE10F_F000;
const mrs_lr_cpsr: u32 = 0xE10F_E000;

// ARM DDI 0029E, 4.6.3.
test "a status register read takes one sequential fetch" {
    var cpu = aboutToExecute(mrs_r0_cpsr, 0x100);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x108, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029E, 4.6.
test "a status register read copies every bit of the CPSR into the destination and leaves the CPSR as it was" {
    for ([_]u32{ 0xA5A5_A59F, 0x5A5A_5A50, 0x6000_0012 }) |word| {
        var cpu = aboutToExecute(mrs_r0_cpsr, 0x100);
        cpu.registers.cpsr = .fromWord(word);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(word, cpu.registers.read(0));
        try expectEqual(word, @backingInt(cpu.registers.cpsr));
    }
}

// ARM DDI 0029E, 4.6.
test "a status register read of the SPSR copies the current mode's SPSR" {
    var cpu = aboutToExecute(mrs_r0_spsr, 0x100);
    cpu.registers.cpsr = .fromWord(0x6000_0012);
    cpu.registers.writeSpsr(.fromWord(0x9000_00DF));
    cpu.registers.cpsr.mode = .supervisor;
    cpu.registers.writeSpsr(.fromWord(0x3000_0010));
    cpu.registers.cpsr.mode = .irq;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x9000_00DF, cpu.registers.read(0));
}

test "a status register read of the SPSR in a mode without one copies the CPSR" {
    var cpu = aboutToExecute(mrs_r0_spsr, 0x100);
    cpu.registers.cpsr = .fromWord(0x6000_001F);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x6000_001F, cpu.registers.read(0));
}

test "a status register read writes its destination in the current mode's bank" {
    var cpu = aboutToExecute(mrs_lr_cpsr, 0x100);
    cpu.registers.cpsr = .fromWord(0x6000_0012);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x6000_0012, cpu.registers.read(14));
    try expectEqual(0, cpu.registers.readIn(.user, 14));
}

test "a status register read into r15 writes r15 without refilling the pipeline" {
    var cpu = aboutToExecute(mrs_pc_cpsr, 0x100);
    cpu.registers.cpsr = .fromWord(0x6000_001F);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(1, bus.recorded().len);
    try expectEqual(0x6000_001F, cpu.registers.read(15));
    try expectEqual(~@as(u32, 0x104), cpu.decoded);
    try expectEqual(.sequential, cpu.next_fetch);
}

const mrs_r0_cpsr_with_bits_7_to_5_set: u32 = 0xE10F_00E0;

// png183 gba-tests, arm/psr/psr2.asm, test 15.
test "a status register read ignores bits 7 to 5" {
    var cpu = aboutToExecute(mrs_r0_cpsr_with_bits_7_to_5_set, 0x100);
    cpu.registers.cpsr = .fromWord(0xF000_001F);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0xF000_001F, cpu.registers.read(0));
}

const msr_cpsr_all_r0: u32 = 0xE129_F000;
const msr_cpsr_flg_r0: u32 = 0xE128_F000;
const msr_cpsr_flg_0xf0000000: u32 = 0xE328_F20F;
const msr_cpsr_flg_lr: u32 = 0xE128_F00E;
const msr_cpsr_all_pc: u32 = 0xE129_F00F;
const msr_cpsr_every_byte_r0: u32 = 0xE12F_F000;
const msr_spsr_all_r0: u32 = 0xE169_F000;
const msr_spsr_no_byte_r0: u32 = 0xE160_F000;

// ARM DDI 0029E, 4.6.3.
test "a status register write takes one sequential fetch" {
    var cpu = aboutToExecute(msr_cpsr_flg_r0, 0x100);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x108, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029E, 4.6.
test "a write of the whole CPSR from a register changes the flags, the interrupt disables and the mode" {
    var cpu = aboutToExecute(msr_cpsr_all_r0, 0x100);
    cpu.registers.cpsr = .fromWord(0x6000_00D3);
    cpu.registers.write(0, 0x9000_0012);
    cpu.registers.writeIn(.irq, 13, 0x0300_7FA0);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x9000_0012, @backingInt(cpu.registers.cpsr));
    try expectEqual(0x0300_7FA0, cpu.registers.read(13));
    try expectEqual(0x0000_0010, @backingInt(cpu.registers.readSpsr()));
}

// ARM DDI 0029E, 4.6.
test "a write of the CPSR flags changes the flags alone, from a register or from a rotated immediate" {
    for ([_]u32{ msr_cpsr_flg_r0, msr_cpsr_flg_0xf0000000 }) |opcode| {
        var cpu = aboutToExecute(opcode, 0x100);
        cpu.registers.cpsr = .fromWord(0x0000_00D3);
        cpu.registers.write(0, 0xF000_001F);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqual(0xF000_00D3, @backingInt(cpu.registers.cpsr));
    }
}

test "a status register write reads its source from the current mode's bank" {
    var cpu = aboutToExecute(msr_cpsr_flg_lr, 0x100);
    cpu.registers.cpsr = .fromWord(0x0000_00D2);
    cpu.registers.write(14, 0xF000_0000);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0xF000_00D2, @backingInt(cpu.registers.cpsr));
}

// ARM DDI 0029E, 4.6.
test "a write of the SPSR changes the current mode's SPSR and leaves the CPSR as it was" {
    var cpu = aboutToExecute(msr_spsr_all_r0, 0x100);
    cpu.registers.cpsr = .fromWord(0x6000_00D2);
    cpu.registers.write(0, 0x9000_001F);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x9000_001F, @backingInt(cpu.registers.readSpsr()));
    try expectEqual(0x6000_00D2, @backingInt(cpu.registers.cpsr));
    cpu.registers.cpsr.mode = .supervisor;
    try expectEqual(0x0000_0010, @backingInt(cpu.registers.readSpsr()));
}

// ARM DDI 0029E, 4.6.1.
test "a write of the CPSR in User mode changes only its top byte" {
    var cpu = aboutToExecute(msr_cpsr_every_byte_r0, 0x100);
    cpu.registers.cpsr = .fromWord(0x0000_0010);
    cpu.registers.write(0, 0xFFFF_FFDF);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0xFF00_0010, @backingInt(cpu.registers.cpsr));
}

test "each mask bit of a status register write selects one whole byte, reserved bits included" {
    for ([_]struct { mask: u4, written_bits: u32 }{
        .{ .mask = 0b0000, .written_bits = 0x0000_0000 },
        .{ .mask = 0b0001, .written_bits = 0x0000_00FF },
        .{ .mask = 0b0010, .written_bits = 0x0000_FF00 },
        .{ .mask = 0b0100, .written_bits = 0x00FF_0000 },
        .{ .mask = 0b1000, .written_bits = 0xFF00_0000 },
        .{ .mask = 0b1111, .written_bits = 0xFFFF_FFFF },
    }) |row| {
        for ([_]struct { before: u32, source: u32 }{
            .{ .before = 0x0000_0010, .source = 0xFFFF_FFFF },
            .{ .before = 0xFFFF_FFFF, .source = 0x0000_0010 },
        }) |values| {
            var cpu = aboutToExecute(msr_spsr_no_byte_r0 | @as(u32, row.mask) << 16, 0x100);
            cpu.registers.cpsr.mode = .supervisor;
            cpu.registers.writeSpsr(.fromWord(values.before));
            cpu.registers.write(0, values.source);

            var bus: RecordingBus = .{};
            cpu.step(&bus);

            const expected = (values.before & ~row.written_bits) | (values.source & row.written_bits);
            try expectEqual(expected, @backingInt(cpu.registers.readSpsr()));
        }
    }
}

test "a write of the CPSR in a privileged mode changes every selected byte, reserved bits included" {
    var cpu = aboutToExecute(msr_cpsr_every_byte_r0, 0x100);
    cpu.registers.cpsr = .fromWord(0x0000_001F);
    cpu.registers.write(0, 0xFFFF_FFD3);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0xFFFF_FFD3, @backingInt(cpu.registers.cpsr));
}

test "a write of the SPSR in a mode without one changes nothing" {
    var cpu = aboutToExecute(msr_spsr_all_r0, 0x100);
    cpu.registers.cpsr = .fromWord(0x6000_001F);
    cpu.registers.write(0, 0x9000_00D2);
    var expected = cpu.registers;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    expected.write(15, 0x108);
    try expectEqual(expected, cpu.registers);
}

test "a status register write from r15 writes the instruction's address plus 8" {
    var cpu = aboutToExecute(msr_cpsr_all_pc, 0x9000_0008);
    cpu.registers.cpsr = .fromWord(0x0000_001F);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x9000_0010, @backingInt(cpu.registers.cpsr));
}

const msr_cpsr_flg_r2_lsl_31: u32 = 0xE128_FF82;
const msr_cpsr_flg_r2_ror_2: u32 = 0xE128_F162;
const msr_cpsr_flg_r2_rrx: u32 = 0xE128_F062;
const msr_cpsr_ctl_r2_lsl_1: u32 = 0xE121_F082;

// png183 gba-tests, arm/psr/psr2.asm, tests 9 to 11.
test "a status register write from a register shifts it by an encoded amount" {
    for ([_]struct { opcode: u32, r2: u32, cpsr: u32, written: u32 }{
        .{ .opcode = msr_cpsr_flg_r2_lsl_31, .r2 = 0x0000_0001, .cpsr = 0x0000_001F, .written = 0x8000_001F },
        .{ .opcode = msr_cpsr_flg_r2_ror_2, .r2 = 0x0000_0001, .cpsr = 0x0000_001F, .written = 0x4000_001F },
        .{ .opcode = msr_cpsr_flg_r2_rrx, .r2 = 0xF000_0000, .cpsr = 0x0000_001F, .written = 0x7800_001F },
        .{ .opcode = msr_cpsr_flg_r2_rrx, .r2 = 0x0000_0000, .cpsr = 0x2000_001F, .written = 0x8000_001F },
    }) |row| {
        var cpu = aboutToExecute(row.opcode, 0x100);
        cpu.registers.cpsr = .fromWord(row.cpsr);
        cpu.registers.write(2, row.r2);

        var bus: RecordingBus = .{};
        cpu.step(&bus);

        try expectEqualSlices(RecordingBus.Cycle, &.{
            .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        }, bus.recorded());
        try expectEqual(row.written, @backingInt(cpu.registers.cpsr));
    }
}

test "the shift in a status register write leaves the carry flag as it was" {
    var cpu = aboutToExecute(msr_cpsr_ctl_r2_lsl_1, 0x100);
    cpu.registers.cpsr = .fromWord(0x0000_001F);
    cpu.registers.write(2, 0x8000_0008);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x0000_0010, @backingInt(cpu.registers.cpsr));
}

test "a write that sets the CPSR T bit refills nothing and leaves r15 a halfword past the last fetch" {
    var cpu = aboutToExecute(msr_cpsr_all_r0, 0x100);
    cpu.registers.cpsr = .fromWord(0x0000_001F);
    cpu.registers.write(0, 0x0000_003F);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(true, cpu.registers.cpsr.thumb);
    try expectEqual(1, bus.recorded().len);
    try expectEqual(0x10A, cpu.registers.read(15));
    try expectEqual(~@as(u32, 0x104), cpu.decoded);
}

const copy_r1_to_r0: u32 = 0xE301_0000;
const copy_r0_to_r3_with_bit_22_and_the_immediate_set: u32 = 0xE340_31F2;
const copy_pc_to_r0: u32 = 0xE30F_0000;
const copy_r1_to_pc: u32 = 0xE301_F000;

// png183 gba-tests, arm/psr/psr2.asm, tests 17 and 18.
test "a register copy writes Rn into Rd in one sequential fetch" {
    var cpu = aboutToExecute(copy_r1_to_r0, 0x100);
    cpu.registers.cpsr = .fromWord(0x6000_001F);
    cpu.registers.write(1, 0x1234_5678);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x1234_5678, cpu.registers.read(0));
    try expectEqual(0x6000_001F, @backingInt(cpu.registers.cpsr));
    try expectEqual(0x108, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// png183 gba-tests, arm/psr/psr2.asm, tests 19 and 20.
test "a register copy ignores its immediate and bit 22" {
    var cpu = aboutToExecute(copy_r0_to_r3_with_bit_22_and_the_immediate_set, 0x100);
    cpu.registers.write(0, 0xFE);
    cpu.registers.write(1, 1);
    cpu.registers.write(2, 42);

    var expected = cpu.registers;
    expected.write(3, 0xFE);
    expected.write(15, 0x108);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(expected, cpu.registers);
}

// png183 gba-tests, arm/psr/psr2.asm, test 16.
test "r15 as the source of a register copy reads as the instruction's address plus 8" {
    var cpu = aboutToExecute(copy_pc_to_r0, 0x100);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0x108, cpu.registers.read(0));
}

test "a register copy into r15 refills the pipeline from the copied value" {
    var cpu = aboutToExecute(copy_r1_to_pc, 0x100);
    cpu.registers.write(1, 0x0300_0000);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x108, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x0300_0000, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x0300_0004, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x0300_0004, cpu.registers.read(15));
}
