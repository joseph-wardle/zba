const std = @import("std");
const Cpu = @This();
const Registers = @import("Cpu/Registers.zig");
const ProgramStatus = Registers.ProgramStatus;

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

pub fn step(cpu: *Cpu, bus: anytype) void {
    const opcode = cpu.decoded;
    cpu.decoded = cpu.fetched;
    const fetch_address = cpu.registers.read(15) +% 4;
    cpu.registers.write(15, fetch_address);
    cpu.fetched = bus.fetch(u32, fetch_address, cpu.next_fetch);
    cpu.next_fetch = .sequential;

    const condition: Condition = @fromBackingInt(@as(u4, @intCast(opcode >> 28)));
    if (!condition.holds(cpu.registers.cpsr)) return;

    switch (@as(u3, @truncate(opcode >> 25))) {
        0b101 => cpu.branch(bus, @fromBackingInt(opcode)),
        else => std.debug.panic("ARM encoding 0x{x:0>8} is not implemented", .{opcode}),
    }
}

fn jump(cpu: *Cpu, bus: anytype, target: u32) void {
    cpu.decoded = bus.fetch(u32, target, .nonsequential);
    cpu.fetched = bus.fetch(u32, target +% 4, .sequential);
    cpu.registers.write(15, target +% 4);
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

const Condition = enum(u4) {
    equal,
    not_equal,
    unsigned_higher_or_same,
    unsigned_lower,
    negative,
    positive_or_zero,
    overflow,
    no_overflow,
    unsigned_higher,
    unsigned_lower_or_same,
    greater_or_equal,
    less_than,
    greater_than,
    less_than_or_equal,
    always,
    reserved,

    fn holds(condition: Condition, flags: ProgramStatus) bool {
        return switch (condition) {
            .equal => flags.zero,
            .not_equal => !flags.zero,
            .unsigned_higher_or_same => flags.carry,
            .unsigned_lower => !flags.carry,
            .negative => flags.negative,
            .positive_or_zero => !flags.negative,
            .overflow => flags.overflow,
            .no_overflow => !flags.overflow,
            .unsigned_higher => flags.carry and !flags.zero,
            .unsigned_lower_or_same => !flags.carry or flags.zero,
            .greater_or_equal => flags.negative == flags.overflow,
            .less_than => flags.negative != flags.overflow,
            .greater_than => !flags.zero and flags.negative == flags.overflow,
            .less_than_or_equal => flags.zero or flags.negative != flags.overflow,
            .always => true,
            .reserved => false,
        };
    }
};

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

// ARM DDI 0029G, Figure 3-22.
test "the first step after power-on fetches sequentially from address 8" {
    var bus: RecordingBus = .{};
    var cpu: Cpu = .powerOn(&bus);
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .address = 0, .width = 32, .access = .nonsequential },
        .{ .address = 4, .width = 32, .access = .sequential },
        .{ .address = 8, .width = 32, .access = .sequential },
    }, bus.recorded());
    try expectEqual(8, cpu.registers.read(15));
}

fn aboutToExecute(opcode: u32, address: u32) Cpu {
    var cpu: Cpu = .{
        .registers = .power_on,
        .decoded = opcode,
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
        .{ .address = 0x108, .width = 32, .access = .sequential },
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
        .{ .address = 0x108, .width = 32, .access = .sequential },
        .{ .address = 0x108, .width = 32, .access = .nonsequential },
        .{ .address = 0x10C, .width = 32, .access = .sequential },
    }, bus.recorded());
}

test "a pending nonsequential fetch type applies to one fetch only" {
    var cpu = aboutToExecute(branch_if_equal, 0x100);
    cpu.fetched = branch_if_equal;
    cpu.next_fetch = .nonsequential;

    var bus: RecordingBus = .{};
    cpu.step(&bus);
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .address = 0x108, .width = 32, .access = .nonsequential },
        .{ .address = 0x10C, .width = 32, .access = .sequential },
    }, bus.recorded());
}

test "the program counter wraps at the top of the address space" {
    var cpu = aboutToExecute(branch_if_equal, 0xFFFF_FFF8);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqual(0, cpu.registers.read(15));
}

// ARM DDI 0029E, Table 4-2.
test "each documented condition holds for exactly the documented flag combinations" {
    const holds_for_nzcv_0000_to_1111 = [15]*const [16]u8{
        "....xxxx....xxxx",
        "xxxx....xxxx....",
        "..xx..xx..xx..xx",
        "xx..xx..xx..xx..",
        "........xxxxxxxx",
        "xxxxxxxx........",
        ".x.x.x.x.x.x.x.x",
        "x.x.x.x.x.x.x.x.",
        "..xx......xx....",
        "xx..xxxxxx..xxxx",
        "x.x.x.x..x.x.x.x",
        ".x.x.x.xx.x.x.x.",
        "x.x......x.x....",
        ".x.xxxxxx.x.xxxx",
        "xxxxxxxxxxxxxxxx",
    };

    for (holds_for_nzcv_0000_to_1111, 0..) |row, code| {
        const condition: Condition = @fromBackingInt(@as(u4, @intCast(code)));

        for (row, 0..) |mark, nzcv| {
            const flags: ProgramStatus = .fromWord(@as(u32, @intCast(nzcv)) << 28);
            try expectEqual(mark == 'x', condition.holds(flags));
        }
    }
}

test "the reserved condition holds for no flag combination" {
    for (0..16) |nzcv| {
        const flags: ProgramStatus = .fromWord(@as(u32, @intCast(nzcv)) << 28);
        try expectEqual(false, Condition.reserved.holds(flags));
    }
}

// ARM DDI 0029G, Table 6-1.
test "a taken branch fetches once more, then refills the pipeline from its target" {
    var cpu = aboutToExecute(0xEA00_0006, 0x100);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .address = 0x108, .width = 32, .access = .sequential },
        .{ .address = 0x120, .width = 32, .access = .nonsequential },
        .{ .address = 0x124, .width = 32, .access = .sequential },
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

    try expectEqual(target, bus.recorded()[1].address);
}

// ARM DDI 0029G, Table 6-1.
test "branch with link leaves the following instruction's address in the current mode's r14" {
    var cpu = aboutToExecute(0xEB00_0006, 0x100);
    cpu.registers.cpsr.mode = .irq;

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .address = 0x108, .width = 32, .access = .sequential },
        .{ .address = 0x120, .width = 32, .access = .nonsequential },
        .{ .address = 0x124, .width = 32, .access = .sequential },
    }, bus.recorded());
    try expectEqual(0x104, cpu.registers.read(14));
    try expectEqual(0, cpu.registers.readUser(14));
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
        .{ .address = 0, .width = 32, .access = .sequential },
        .{ .address = 0xFFFF_FFFC, .width = 32, .access = .nonsequential },
        .{ .address = 0, .width = 32, .access = .sequential },
    }, bus.recorded());
    try expectEqual(0xFFFF_FFFC, cpu.registers.read(14));
    try expectEqual(0, cpu.registers.read(15));
}
