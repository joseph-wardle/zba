const std = @import("std");
const Cpu = @This();
const Registers = @import("Cpu/Registers.zig");
const arm = @import("Cpu/arm.zig");
const thumb = @import("Cpu/thumb.zig");

registers: Registers,
decoded: u32,
decoded_is_interruptible: bool,
interrupt_requested: bool,
fetched: u32,
next_fetch: Access,

pub const Access = enum { nonsequential, sequential };

pub fn powerOn(bus: anytype) Cpu {
    var cpu: Cpu = .{
        .registers = .power_on,
        .decoded = undefined,
        .decoded_is_interruptible = undefined,
        .interrupt_requested = false,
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
    const take_interrupt = cpu.decoded_is_interruptible and cpu.interrupt_requested;
    const opcode = cpu.decoded;
    cpu.decoded = cpu.fetched;
    cpu.decoded_is_interruptible = !cpu.registers.cpsr.irq_disabled;
    const fetch_address = cpu.registers.read(15) +% cpu.instructionWidth();
    cpu.registers.write(15, fetch_address);
    cpu.fetched = cpu.fetchOpcode(bus, fetch_address, cpu.next_fetch);
    cpu.next_fetch = .sequential;

    if (take_interrupt) {
        cpu.enterException(bus, .interrupt);
    } else if (cpu.registers.cpsr.thumb) {
        thumb.execute(cpu, bus, @truncate(opcode));
    } else {
        arm.execute(cpu, bus, opcode);
    }
    // alyosha-tas, "irq/halt_pc": a CPU woken from halt acts on the request as it stood when it halted.
    cpu.interrupt_requested = bus.interruptRequested();
}

// ARM DDI 0029E, 3.7.
pub fn jump(cpu: *Cpu, bus: anytype, target: u32) void {
    const first = if (cpu.registers.cpsr.thumb) target & ~@as(u32, 1) else target;
    const second = first +% cpu.instructionWidth();
    cpu.decoded = cpu.fetchOpcode(bus, first, .nonsequential);
    cpu.fetched = cpu.fetchOpcode(bus, second, .sequential);
    cpu.registers.write(15, second);
    cpu.decoded_is_interruptible = !cpu.registers.cpsr.irq_disabled;
}

pub fn writeStatusKeepingPipeline(cpu: *Cpu, status: Registers.ProgramStatus) void {
    const enters_thumb = status.thumb and !cpu.registers.cpsr.thumb;
    cpu.registers.cpsr = status;
    if (enters_thumb) cpu.registers.write(15, cpu.registers.read(15) +% 2);
}

pub const Exception = enum { undefined_instruction, software_interrupt, interrupt };

// ARM DDI 0029G, 2.8.2 and Table 2-3.
pub fn enterException(cpu: *Cpu, bus: anytype, exception: Exception) void {
    const entry: struct { mode: Registers.ProgramStatus.Mode, vector: u32 } = switch (exception) {
        .undefined_instruction => .{ .mode = .undefined, .vector = 0x04 },
        .software_interrupt => .{ .mode = .supervisor, .vector = 0x08 },
        .interrupt => .{ .mode = .irq, .vector = 0x18 },
    };
    const width = cpu.instructionWidth();
    const return_address = switch (exception) {
        .undefined_instruction, .software_interrupt => cpu.registers.read(15) -% width,
        .interrupt => cpu.registers.read(15) -% 2 * width +% 4,
    };
    const interrupted = cpu.registers.cpsr;

    cpu.registers.cpsr.mode = entry.mode;
    cpu.registers.cpsr.thumb = false;
    cpu.registers.cpsr.irq_disabled = true;
    cpu.registers.writeSpsr(interrupted);
    cpu.registers.write(14, return_address);
    cpu.jump(bus, entry.vector);
}

pub fn instructionWidth(cpu: *const Cpu) u32 {
    return if (cpu.registers.cpsr.thumb) 2 else 4;
}

pub fn decodedAddress(cpu: *const Cpu) u32 {
    const width = cpu.instructionWidth();
    return (cpu.registers.read(15) -% width) & ~(width - 1);
}

fn fetchOpcode(cpu: *const Cpu, bus: anytype, address: u32, access: Access) u32 {
    return if (cpu.registers.cpsr.thumb) bus.fetch(u16, address, access) else bus.fetch(u32, address, access);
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

test "an opcode fetch passes r15 to the bus with its low bits" {
    var bus: RecordingBus = .{};
    var cpu: Cpu = .powerOn(&bus);
    cpu.registers.write(15, 0x203);
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x207, .width = 32, .access = .sequential } },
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

test "a jump in Thumb state fills the pipeline with two halfword fetches" {
    var power_on_bus: RecordingBus = .{};
    var cpu: Cpu = .powerOn(&power_on_bus);
    cpu.registers.cpsr.thumb = true;

    var bus: RecordingBus = .{};
    cpu.jump(&bus, 0x200);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x200, .width = 16, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x202, .width = 16, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x202, cpu.registers.read(15));
    try expectEqual(0xFDFF, cpu.decoded);
    try expectEqual(0xFDFD, cpu.fetched);
}

// ARM DDI 0029E, 3.7.
test "a jump in Thumb state clears bit 0 of its target and keeps bit 1" {
    var power_on_bus: RecordingBus = .{};
    var cpu: Cpu = .powerOn(&power_on_bus);
    cpu.registers.cpsr.thumb = true;

    var bus: RecordingBus = .{};
    cpu.jump(&bus, 0x203);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x202, .width = 16, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x204, .width = 16, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x204, cpu.registers.read(15));
}

test "an opcode fetch in Thumb state passes r15 to the bus with bit 0" {
    const bcs_with_carry_clear = 0xD200;

    var power_on_bus: RecordingBus = .{};
    var cpu: Cpu = .powerOn(&power_on_bus);
    cpu.registers.cpsr.thumb = true;
    cpu.decoded = bcs_with_carry_clear;
    cpu.registers.write(15, 0x203);

    var bus: RecordingBus = .{};
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x205, .width = 16, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x205, cpu.registers.read(15));
}

test "the decoded address is that of the next instruction to execute in ARM state" {
    var bus: RecordingBus = .{};
    var cpu: Cpu = .powerOn(&bus);
    try expectEqual(0, cpu.decodedAddress());

    cpu.step(&bus);
    try expectEqual(4, cpu.decodedAddress());
}

test "the decoded address is that of the next instruction to execute in Thumb state" {
    var bus: RecordingBus = .{};
    var cpu: Cpu = .powerOn(&bus);
    cpu.registers.cpsr.thumb = true;
    cpu.jump(&bus, 0x200);

    try expectEqual(0x200, cpu.decodedAddress());
}

test "the decoded address is aligned while r15 keeps its low bits" {
    var bus: RecordingBus = .{};
    var cpu: Cpu = .powerOn(&bus);
    cpu.jump(&bus, 0x203);
    try expectEqual(0x200, cpu.decodedAddress());

    cpu.registers.cpsr.thumb = true;
    cpu.registers.write(15, 0x205);
    try expectEqual(0x202, cpu.decodedAddress());
}

const mov_r0_1: u32 = 0xE3A0_0001;
const msr_cpsr_ctl_0x13: u32 = 0xE321_F013;
const msr_cpsr_ctl_0x93: u32 = 0xE321_F093;
const b_0x20_from_0: u32 = 0xEA00_0006;

fn poweredOnWithIrqsEnabled() Cpu {
    var bus: RecordingBus = .{};
    var cpu: Cpu = .powerOn(&bus);
    cpu.registers.cpsr.irq_disabled = false;
    cpu.decoded_is_interruptible = true;
    return cpu;
}

// ARM DDI 0029G, Table 6-15.
test "an interrupt fetches once more, then refills the pipeline from address 0x18" {
    var cpu = poweredOnWithIrqsEnabled();
    cpu.interrupt_requested = true;

    var bus: RecordingBus = .{ .interrupt_requested_from_cycle = 0 };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x8, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x18, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x1C, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x1C, cpu.registers.read(15));
    try expectEqual(.sequential, cpu.next_fetch);
}

// ARM DDI 0029G, Table 2-3 and Table 2-4.
test "an interrupt enters IRQ mode with IRQs disabled, keeping the unexecuted instruction's address plus 4 in r14 and the interrupted CPSR in the SPSR" {
    var cpu = poweredOnWithIrqsEnabled();
    cpu.interrupt_requested = true;
    cpu.registers.cpsr = .fromWord(0x6FFF_FF13);

    var bus: RecordingBus = .{ .interrupt_requested_from_cycle = 0 };
    cpu.step(&bus);

    try expectEqual(0x6FFF_FF92, @backingInt(cpu.registers.cpsr));
    try expectEqual(0x4, cpu.registers.read(14));
    try expectEqual(0x6FFF_FF13, @backingInt(cpu.registers.readSpsr()));
    try expectEqual(0, cpu.registers.readIn(.supervisor, 14));
}

fn inThumbStateWithIrqsEnabled(address: u32) Cpu {
    var cpu = poweredOnWithIrqsEnabled();
    cpu.registers.cpsr.thumb = true;
    var bus: RecordingBus = .{};
    cpu.jump(&bus, address);
    return cpu;
}

// ARM DDI 0029G, Table 6-15.
test "an interrupt in Thumb state fetches one more halfword, then refills the pipeline from address 0x18 with words" {
    var cpu = inThumbStateWithIrqsEnabled(0x200);
    cpu.interrupt_requested = true;

    var bus: RecordingBus = .{ .interrupt_requested_from_cycle = 0 };
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x204, .width = 16, .access = .sequential } },
        .{ .fetch = .{ .address = 0x18, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x1C, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x1C, cpu.registers.read(15));
}

// ARM DDI 0029G, Table 2-3.
test "an interrupt in Thumb state enters ARM state, keeping the unexecuted instruction's address plus 4 in r14 and the T bit in the SPSR" {
    var cpu = inThumbStateWithIrqsEnabled(0x200);
    cpu.interrupt_requested = true;
    cpu.registers.cpsr = .fromWord(0x6000_0030);

    var bus: RecordingBus = .{ .interrupt_requested_from_cycle = 0 };
    cpu.step(&bus);

    try expectEqual(0x6000_0092, @backingInt(cpu.registers.cpsr));
    try expectEqual(0x204, cpu.registers.read(14));
    try expectEqual(0x6000_0030, @backingInt(cpu.registers.readSpsr()));
}

// ARM DDI 0029G, Table 2-3.
test "an interrupt is taken in place of the decoded instruction" {
    var cpu = poweredOnWithIrqsEnabled();
    cpu.interrupt_requested = true;
    cpu.decoded = mov_r0_1;

    var bus: RecordingBus = .{ .interrupt_requested_from_cycle = 0 };
    cpu.step(&bus);

    try expectEqual(0, cpu.registers.read(0));
}

// ARM DDI 0029G, 2.7.2.
test "an interrupt request is ignored while the CPSR disables IRQs" {
    var power_on_bus: RecordingBus = .{};
    var cpu: Cpu = .powerOn(&power_on_bus);
    cpu.interrupt_requested = true;

    var bus: RecordingBus = .{ .interrupt_requested_from_cycle = 0 };
    cpu.step(&bus);

    try expectEqual(1, bus.recorded().len);
    try expectEqual(.supervisor, cpu.registers.cpsr.mode);
}

test "an interrupt is not taken again while its handler leaves IRQs disabled" {
    var cpu = poweredOnWithIrqsEnabled();
    cpu.interrupt_requested = true;

    var bus: RecordingBus = .{ .interrupt_requested_from_cycle = 0 };
    cpu.step(&bus);
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x20, .width = 32, .access = .sequential } },
    }, bus.recorded()[3..]);
}

test "an interrupt requested during an instruction is not taken in its place" {
    var cpu = poweredOnWithIrqsEnabled();

    var bus: RecordingBus = .{ .interrupt_requested_from_cycle = 1 };
    cpu.step(&bus);

    try expectEqual(1, bus.recorded().len);
    try expectEqual(.supervisor, cpu.registers.cpsr.mode);
}

test "a pending interrupt is taken one instruction after the instruction that enables IRQs" {
    var power_on_bus: RecordingBus = .{};
    var cpu: Cpu = .powerOn(&power_on_bus);
    cpu.decoded = msr_cpsr_ctl_0x13;

    var bus: RecordingBus = .{ .interrupt_requested_from_cycle = 0 };
    cpu.step(&bus);
    cpu.step(&bus);
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x8, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0xC, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x10, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x18, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x1C, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0xC, cpu.registers.read(14));
}

test "an interrupt requested while an instruction disables IRQs is still taken after it" {
    var cpu = poweredOnWithIrqsEnabled();
    cpu.decoded = msr_cpsr_ctl_0x93;

    var bus: RecordingBus = .{ .interrupt_requested_from_cycle = 1 };
    cpu.step(&bus);
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x8, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0xC, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x18, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x1C, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x0000_0093, @backingInt(cpu.registers.readSpsr()));
}

test "an interrupt requested by an instruction's last cycle is taken after it" {
    var cpu = poweredOnWithIrqsEnabled();
    cpu.decoded = b_0x20_from_0;

    var bus: RecordingBus = .{ .interrupt_requested_from_cycle = 3 };
    cpu.step(&bus);
    try expectEqual(3, bus.recorded().len);
    cpu.step(&bus);

    try expectEqual(.irq, cpu.registers.cpsr.mode);
    try expectEqual(0x24, cpu.registers.read(14));
}

test "an interrupt request withdrawn before the first interruptible instruction is not taken" {
    var power_on_bus: RecordingBus = .{};
    var cpu: Cpu = .powerOn(&power_on_bus);
    cpu.decoded = msr_cpsr_ctl_0x13;

    var bus: RecordingBus = .{ .interrupt_requested_from_cycle = 0 };
    cpu.step(&bus);
    bus.interrupt_requested_from_cycle = null;
    cpu.step(&bus);
    cpu.step(&bus);

    try expectEqual(.supervisor, cpu.registers.cpsr.mode);
}

test "a pending interrupt is taken at the target of a pipeline refill made with IRQs enabled" {
    var power_on_bus: RecordingBus = .{};
    var cpu: Cpu = .powerOn(&power_on_bus);
    cpu.registers.cpsr.irq_disabled = false;
    cpu.decoded = b_0x20_from_0;

    var bus: RecordingBus = .{ .interrupt_requested_from_cycle = 0 };
    cpu.step(&bus);
    cpu.step(&bus);

    try expectEqualSlices(RecordingBus.Cycle, &.{
        .{ .fetch = .{ .address = 0x8, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x20, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x24, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x28, .width = 32, .access = .sequential } },
        .{ .fetch = .{ .address = 0x18, .width = 32, .access = .nonsequential } },
        .{ .fetch = .{ .address = 0x1C, .width = 32, .access = .sequential } },
    }, bus.recorded());
    try expectEqual(0x24, cpu.registers.read(14));
}
