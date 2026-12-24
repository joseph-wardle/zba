const std = @import("std");
const Cpu = @import("Cpu.zig");
const Apu = @import("Apu.zig");
const Board = @import("Board.zig");
const Keypad = @import("Keypad.zig");
const Ppu = @import("Ppu.zig");
const SaveMemory = @import("SaveMemory.zig");
const Machine = @This();

cpu: Cpu,
board: Board,

pub const bios_size = Board.bios_size;
pub const Keys = Keypad.Keys;
pub const Colour = Ppu.Colour;
pub const Frame = Ppu.Frame;
pub const SaveChip = SaveMemory.Kind;
pub const Sample = Apu.Sample;
pub const Trace = @import("Trace.zig");
pub const samples_per_second = 16_777_216 / Apu.cycles_per_sample;

// A machine is half a megabyte, and returning one takes over twice that in stack.
pub fn powerOn(machine: *Machine, bios: *const [bios_size]u8, rom: []const u8, save_chip: SaveChip) void {
    machine.board = .powerOn(bios, rom, save_chip);
    machine.cpu = .powerOn(&machine.board);
}

pub fn step(machine: *Machine) void {
    switch (machine.board.power) {
        .running => {
            machine.board.record(if (machine.cpu.takesInterrupt(&machine.board)) .interrupt_entered else .{ .instruction = .{
                .address = machine.cpu.decodedAddress(),
                .opcode = if (machine.cpu.registers.cpsr.thumb) .{ .thumb = @truncate(machine.cpu.decoded) } else .{ .arm = machine.cpu.decoded },
            } });
            machine.cpu.step(&machine.board);
        },
        .halted => machine.board.stepHalted(),
        .stopped => machine.board.stepStopped(),
    }
}

pub fn runFrame(machine: *Machine) void {
    machine.board.apu.discardSamples();
    const finished = machine.board.ppu.frames_finished;
    while (machine.board.ppu.frames_finished == finished) {
        machine.step();
        if (machine.board.power == .stopped) return;
    }
}

pub fn frame(machine: *const Machine) *const Frame {
    return &machine.board.ppu.frame;
}

pub fn samples(machine: *const Machine) []const Sample {
    return machine.board.apu.samples();
}

pub fn save(machine: *Machine) []u8 {
    return machine.board.save_memory.bytes();
}

pub fn traceInto(machine: *Machine, trace: ?*Trace) void {
    machine.board.trace = trace;
}

pub fn holdKeys(machine: *Machine, keys: Keys) void {
    machine.board.keypad.held = keys;
}

pub fn registers(machine: *const Machine) *const Cpu.Registers {
    return &machine.cpu.registers;
}

pub fn decodedAddress(machine: *const Machine) u32 {
    return machine.cpu.decodedAddress();
}

pub fn load(machine: *const Machine, comptime Data: type, address: u32) Data {
    return machine.board.load(Data, address);
}

pub fn cycles(machine: *const Machine) u64 {
    return machine.board.cycles;
}

const expectEqual = std.testing.expectEqual;

const program_address = 0x40;
const b_0x40_from_0: u32 = 0xEA00_000E;
const mov_r1_0x04000000: u32 = 0xE3A0_1301;
const add_r2_r1_0x200: u32 = 0xE281_2C02;
const mov_r0_8: u32 = 0xE3A0_0008;
const strh_r0_at_r2: u32 = 0xE1C2_00B0;
const mov_r0_1: u32 = 0xE3A0_0001;
const mov_r0_0: u32 = 0xE3A0_0000;
const strh_r0_at_r2_plus_8: u32 = 0xE1C2_00B8;
const msr_cpsr_c_system_mode: u32 = 0xE321_F01F;
const add_r1_r1_0x100: u32 = 0xE281_1C01;
const mov_r3_0x00C00000: u32 = 0xE3A0_38C0;
const orr_r3_r3_0xFF00: u32 = 0xE383_3CFF;
const str_r3_at_r1: u32 = 0xE581_3000;
const strb_r0_at_r2_plus_0x101: u32 = 0xE5C2_0101;
const mov_r5_1: u32 = 0xE3A0_5001;
const mov_r6_1: u32 = 0xE3A0_6001;
const orr_r3_r3_0xFF: u32 = 0xE383_30FF;
const nop: u32 = 0xE1A0_0000;

fn biosHaltingWithTimer0Running(mov_r0_master_enable: u32) [bios_size]u8 {
    return biosRunning(&.{
        mov_r1_0x04000000,        add_r2_r1_0x200,      mov_r0_8,               strh_r0_at_r2,
        mov_r0_master_enable,     strh_r0_at_r2_plus_8, msr_cpsr_c_system_mode, add_r1_r1_0x100,
        mov_r3_0x00C00000,        orr_r3_r3_0xFF00,     str_r3_at_r1,           mov_r0_0,
        strb_r0_at_r2_plus_0x101, mov_r5_1,             mov_r6_1,
    });
}

fn biosRunning(program: []const u32) [bios_size]u8 {
    var bios: [bios_size]u8 = @splat(0);
    std.mem.writeInt(u32, bios[0..4], b_0x40_from_0, .little);
    for (program, 0..) |opcode, index| std.mem.writeInt(u32, bios[program_address + 4 * index ..][0..4], opcode, .little);
    return bios;
}

const steps_to_halt = 1 + 13;
const mov_r6_1_address = program_address + 4 * 14;

fn stepUntilRunning(machine: *Machine) !void {
    for (0..1000) |_| {
        if (machine.board.power == .running) return;
        machine.step();
    }
    return error.StillHalted;
}

test "power-on runs the CPU's power-on cycles on the machine's own board" {
    const bios = biosHaltingWithTimer0Running(mov_r0_1);
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);

    try expectEqual(4, machine.board.cycles);
    try expectEqual(b_0x40_from_0, machine.cpu.decoded);
}

const mov_r13_0x100: u32 = 0xE3A0_DC01;
const msr_cpsr_c_irq_mode: u32 = 0xE321_F012;

test "the registers lent are the CPU's, every mode's bank among them" {
    const bios = biosRunning(&.{ mov_r13_0x100, msr_cpsr_c_irq_mode });
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);

    for (0..1 + 2) |_| machine.step();

    const registers_lent = machine.registers();
    try expectEqual(.{ .irq, 0, 0x100 }, .{ registers_lent.cpsr.mode, registers_lent.read(13), registers_lent.readIn(.supervisor, 13) });
}

test "the decoded address is that of the instruction the next step runs" {
    const bios = biosRunning(&.{ mov_r13_0x100, msr_cpsr_c_irq_mode });
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);
    const at_power_on = machine.decodedAddress();

    machine.step();
    const after_the_branch = machine.decodedAddress();
    machine.step();

    try expectEqual(.{ 0, program_address, program_address + 4 }, .{ at_power_on, after_the_branch, machine.decodedAddress() });
}

test "a load answers at each width with the bytes from its address up" {
    const bios = biosRunning(&.{mov_r13_0x100});
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);

    try expectEqual(.{ 0xE3A0_DC01, 0xE3A0, 0xA0 }, .{ machine.load(u32, program_address), machine.load(u16, program_address + 2), machine.load(u8, program_address + 2) });
}

test "the cycle count begins after the power-on cycles, and a halted step adds one" {
    const bios = biosHaltingWithTimer0Running(mov_r0_1);
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);
    const at_power_on = machine.cycles();
    for (0..steps_to_halt) |_| machine.step();
    const halted_at = machine.cycles();

    machine.step();

    try expectEqual(.{ 4, 1 }, .{ at_power_on, machine.cycles() - halted_at });
}

test "a machine lends the bytes of the save chip its cartridge has, and nothing without one" {
    const bios = biosRunning(&.{});
    var with_static_ram: Machine = undefined;
    with_static_ram.powerOn(&bios, &.{}, .static_ram);
    var without_a_chip: Machine = undefined;
    without_a_chip.powerOn(&bios, &.{}, .none);

    try expectEqual(.{ 32 * 1024, 0 }, .{ with_static_ram.save().len, without_a_chip.save().len });
}

const mov_r1_0x0E000000: u32 = 0xE3A0_140E;

test "a save handed in before the first step is what the program reads" {
    const ldrb_r0_at_r1: u32 = 0xE5D1_0000;
    const bios = biosRunning(&.{ mov_r1_0x0E000000, ldrb_r0_at_r1 });
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .static_ram);

    machine.save()[0] = 0x5A;
    for (0..1 + 2) |_| machine.step();

    try expectEqual(0x5A, machine.cpu.registers.read(0));
}

test "a byte the program saves is in the save taken back" {
    const mov_r0_0x5A: u32 = 0xE3A0_005A;
    const strb_r0_at_r1: u32 = 0xE5C1_0000;
    const bios = biosRunning(&.{ mov_r1_0x0E000000, mov_r0_0x5A, strb_r0_at_r1 });
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .static_ram);

    for (0..1 + 3) |_| machine.step();

    try expectEqual(.{ 0x5A, 0xFF }, .{ machine.save()[0], machine.save()[1] });
}

test "the instruction writing the halt register runs last, and each halted step takes one cycle" {
    const bios = biosHaltingWithTimer0Running(mov_r0_1);
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);

    for (0..steps_to_halt) |_| machine.step();
    try expectEqual(.halted, machine.board.power);
    const halted_at = machine.board.cycles;
    for (0..10) |_| machine.step();

    try expectEqual(.{ .halted, halted_at + 10 }, .{ machine.board.power, machine.board.cycles });
    try expectEqual(0, machine.cpu.registers.read(5));
}

// alyosha-tas, "irq/halt_pc".
test "a CPU woken by an interrupt runs one instruction, then takes the interrupt" {
    const bios = biosHaltingWithTimer0Running(mov_r0_1);
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);
    for (0..steps_to_halt) |_| machine.step();
    try stepUntilRunning(&machine);

    machine.step();
    try expectEqual(.{ 1, .system }, .{ machine.cpu.registers.read(5), machine.cpu.registers.cpsr.mode });
    machine.step();

    try expectEqual(.{ 0, .irq }, .{ machine.cpu.registers.read(6), machine.cpu.registers.cpsr.mode });
    try expectEqual(mov_r6_1_address + 4, machine.cpu.registers.read(14));
}

// NanoBoyAdvance hw-test, "haltcnt".
test "a CPU woken with the master enable clear carries on without an interrupt" {
    const bios = biosHaltingWithTimer0Running(mov_r0_0);
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);
    for (0..steps_to_halt) |_| machine.step();
    try stepUntilRunning(&machine);

    machine.step();
    machine.step();

    try expectEqual(.{ 1, 1 }, .{ machine.cpu.registers.read(5), machine.cpu.registers.read(6) });
    try expectEqual(.system, machine.cpu.registers.cpsr.mode);
}

// alyosha-tas, "irq/halt_pc_2".
test "a CPU that halts with the interrupt requested takes it on waking, not the next instruction" {
    const program = [_]u32{
        mov_r1_0x04000000, add_r2_r1_0x200,          mov_r0_8,               strh_r0_at_r2,
        mov_r0_1,          strh_r0_at_r2_plus_8,     msr_cpsr_c_system_mode, add_r1_r1_0x100,
        mov_r3_0x00C00000, orr_r3_r3_0xFF00,         orr_r3_r3_0xFF,         mov_r0_0,
        str_r3_at_r1,      nop,                      nop,                    nop,
        nop,               strb_r0_at_r2_plus_0x101, mov_r5_1,
    };
    const mov_r5_1_address = program_address + 4 * (program.len - 1);
    const bios = biosRunning(&program);
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);
    for (0..program.len) |_| machine.step();
    try expectEqual(.{ .halted, true }, .{ machine.board.power, machine.board.interruptRequested() });
    try stepUntilRunning(&machine);

    machine.step();

    try expectEqual(.{ 0, .irq }, .{ machine.cpu.registers.read(5), machine.cpu.registers.cpsr.mode });
    try expectEqual(mov_r5_1_address + 4, machine.cpu.registers.read(14));
}

test "a traced step first records the address and opcode it runs, ARM or Thumb, at the cycles passed" {
    const add_r0_r15_1: u32 = 0xE28F_0001;
    const bx_r0: u32 = 0xE12F_FF10;
    const thumb_mov_r0_1: u16 = 0x2001;
    const bios = biosRunning(&.{ add_r0_r15_1, bx_r0, thumb_mov_r0_1 });
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);
    for (0..1 + 1) |_| machine.step();
    var records: [8]Trace.Record = undefined;
    var trace: Trace = .init(&records);
    machine.traceInto(&trace);

    const bx_began_at = machine.cycles();
    machine.step();
    const first_of_the_arm_step = trace.at(0);
    trace = .init(&records);
    const thumb_began_at = machine.cycles();
    machine.step();

    try expectEqual(Trace.Record{ .cycle = bx_began_at, .event = .{ .instruction = .{ .address = program_address + 4, .opcode = .{ .arm = bx_r0 } } } }, first_of_the_arm_step);
    try expectEqual(Trace.Record{ .cycle = thumb_began_at, .event = .{ .instruction = .{ .address = program_address + 8, .opcode = .{ .thumb = thumb_mov_r0_1 } } } }, trace.at(0));
}

test "a step that takes an interrupt records the entry in place of the instruction" {
    const bios = biosHaltingWithTimer0Running(mov_r0_1);
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);
    for (0..steps_to_halt) |_| machine.step();
    try stepUntilRunning(&machine);
    machine.step();
    var records: [8]Trace.Record = undefined;
    var trace: Trace = .init(&records);
    machine.traceInto(&trace);

    const entered_at = machine.cycles();
    machine.step();

    try expectEqual(Trace.Record{ .cycle = entered_at, .event = .interrupt_entered }, trace.at(0));
}

test "a halted step records no instruction" {
    const bios = biosHaltingWithTimer0Running(mov_r0_1);
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);
    for (0..steps_to_halt) |_| machine.step();
    var records: [2]Trace.Record = undefined;
    var trace: Trace = .init(&records);
    machine.traceInto(&trace);

    machine.step();

    try expectEqual(0, trace.count());
}

test "a machine records only while a trace is attached" {
    const bios = biosRunning(&.{ nop, nop });
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);
    var records: [2]Trace.Record = undefined;
    var trace: Trace = .init(&records);

    machine.traceInto(&trace);
    machine.step();
    machine.traceInto(null);
    const written_while_attached = trace.written();
    machine.step();

    try expectEqual(true, written_while_attached > 0);
    try expectEqual(written_while_attached, trace.written());
}

test "a traced machine runs as an untraced one" {
    const bios = biosHaltingWithTimer0Running(mov_r0_1);
    var untraced: Machine = undefined;
    untraced.powerOn(&bios, &.{}, .none);
    var traced: Machine = undefined;
    traced.powerOn(&bios, &.{}, .none);
    var records: [2]Trace.Record = undefined;
    var trace: Trace = .init(&records);
    traced.traceInto(&trace);

    untraced.runFrame();
    traced.runFrame();

    traced.traceInto(null);
    try expectEqual(true, std.meta.eql(untraced, traced));
}

const ldrh_r0_at_r1_plus_0x30: u32 = 0xE1D1_03B0;
const ldrh_r4_at_r1_plus_0x30: u32 = 0xE1D1_43B0;
const reading_the_keys_into_r0_then_r4 = [_]u32{ mov_r1_0x04000000, add_r1_r1_0x100, ldrh_r0_at_r1_plus_0x30, ldrh_r4_at_r1_plus_0x30 };
const steps_to_the_first_key_read = 1 + 2;

test "a key held between two steps is seen by the next read of the key input register" {
    const bios = biosRunning(&reading_the_keys_into_r0_then_r4);
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);
    for (0..steps_to_the_first_key_read + 1) |_| machine.step();

    machine.holdKeys(.{ .a = true });
    machine.step();

    try expectEqual(.{ 0x03FF, 0x03FE }, .{ machine.cpu.registers.read(0), machine.cpu.registers.read(4) });
}

test "holding keys releases the keys held before" {
    const bios = biosRunning(&reading_the_keys_into_r0_then_r4);
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);
    for (0..steps_to_the_first_key_read) |_| machine.step();

    machine.holdKeys(.{ .a = true });
    machine.step();
    machine.holdKeys(.{ .b = true });
    machine.step();

    try expectEqual(.{ 0x03FE, 0x03FD }, .{ machine.cpu.registers.read(0), machine.cpu.registers.read(4) });
}

const b_to_itself: u32 = 0xEAFF_FFFE;
const b_to_itself_cycles = 3;
const vertical_blank_begins = 160 * 1232;
const cycles_per_frame = 228 * 1232;

test "a frame run returns at the first instruction boundary after vertical blank begins" {
    const bios = biosRunning(&.{b_to_itself});
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);

    machine.runFrame();

    const returned_at = machine.cycles();
    try expectEqual(true, returned_at >= vertical_blank_begins and returned_at < vertical_blank_begins + b_to_itself_cycles);
}

test "a frame run begun in vertical blank returns in the next one" {
    comptime std.debug.assert(cycles_per_frame % b_to_itself_cycles == 0);
    const bios = biosRunning(&.{b_to_itself});
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);
    machine.runFrame();
    const first_return = machine.board.cycles;

    machine.runFrame();

    try expectEqual(first_return + cycles_per_frame, machine.board.cycles);
}

test "a frame run leaves the whole picture drawn" {
    const mov_r1_0x05000000: u32 = 0xE3A0_1405;
    const mov_r0_0x1F: u32 = 0xE3A0_001F;
    const strh_r0_at_r1: u32 = 0xE1C1_00B0;
    const bios = biosRunning(&.{ mov_r1_0x05000000, mov_r0_0x1F, strh_r0_at_r1, b_to_itself });
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);

    machine.runFrame();

    try expectEqual(@as(Frame, @splat(@splat(.fromHalfword(0x001F)))), machine.frame().*);
}

test "a frame run leaves the samples of its own cycles, one for every 64" {
    comptime std.debug.assert(cycles_per_frame % b_to_itself_cycles == 0 and cycles_per_frame % Apu.cycles_per_sample == 0);
    const mov_r0_0x200: u32 = 0xE3A0_0C02;
    const strh_r0_at_r1_plus_0x88: u32 = 0xE1C1_08B8;
    const bios = biosRunning(&.{ mov_r1_0x04000000, mov_r0_0x200, strh_r0_at_r1_plus_0x88, b_to_itself });
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);
    machine.runFrame();

    machine.runFrame();

    const at_the_bias_level: [cycles_per_frame / Apu.cycles_per_sample]Sample = @splat(.{ .left = 0x200, .right = 0x200 });
    try std.testing.expectEqualSlices(Sample, &at_the_bias_level, machine.samples());
}

test "a frame run carries on through a halt to vertical blank" {
    const bios = biosRunning(&.{ mov_r1_0x04000000, add_r2_r1_0x200, mov_r0_0, strb_r0_at_r2_plus_0x101 });
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);

    machine.runFrame();

    try expectEqual(.{ .halted, vertical_blank_begins }, .{ machine.board.power, machine.cycles() });
}

fn biosStoppingUntilAIsHeld() [bios_size]u8 {
    const mov_r0_0x1000: u32 = 0xE3A0_0A01;
    const mov_r0_0x4000: u32 = 0xE3A0_0901;
    const orr_r0_r0_1: u32 = 0xE380_0001;
    const strh_r0_at_r1_plus_0x32: u32 = 0xE1C1_03B2;
    const mov_r0_0x80: u32 = 0xE3A0_0080;
    return biosRunning(&.{
        mov_r1_0x04000000, add_r2_r1_0x200,          mov_r0_0x1000, strh_r0_at_r2,
        add_r1_r1_0x100,   mov_r0_0x4000,            orr_r0_r0_1,   strh_r0_at_r1_plus_0x32,
        mov_r0_0x80,       strb_r0_at_r2_plus_0x101, mov_r5_1,      b_to_itself,
    });
}

test "a frame run returns as the machine stops" {
    const bios = biosStoppingUntilAIsHeld();
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);

    machine.runFrame();

    try expectEqual(.{ .stopped, 0 }, .{ machine.board.power, machine.board.ppu.frames_finished });
}

test "a frame run begun stopped returns at once with no samples" {
    const bios = biosStoppingUntilAIsHeld();
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);
    machine.runFrame();
    const stopped_at = machine.cycles();

    machine.runFrame();

    try expectEqual(stopped_at, machine.cycles());
    try expectEqual(0, machine.samples().len);
}

test "a frame run begun stopped with the waking key held runs on from the next instruction to vertical blank" {
    const bios = biosStoppingUntilAIsHeld();
    var machine: Machine = undefined;
    machine.powerOn(&bios, &.{}, .none);
    machine.runFrame();

    machine.holdKeys(.{ .a = true });
    machine.runFrame();

    try expectEqual(.{ 1, 1 }, .{ machine.cpu.registers.read(5), machine.board.ppu.frames_finished });
}

test "a copy of a machine is a capture, and a machine copied from it runs on identically" {
    const bios = biosHaltingWithTimer0Running(mov_r0_1);
    const machines = try std.testing.allocator.alloc(Machine, 3);
    defer std.testing.allocator.free(machines);
    const machine, const capture, const restored = .{ &machines[0], &machines[1], &machines[2] };
    machine.powerOn(&bios, &.{}, .none);
    const steps_into_the_program = steps_to_halt / 2;
    const steps_past_the_halt_and_the_interrupt = 2000;
    for (0..steps_into_the_program) |_| machine.step();

    capture.* = machine.*;
    for (0..steps_past_the_halt_and_the_interrupt) |_| machine.step();
    restored.* = capture.*;
    for (0..steps_past_the_halt_and_the_interrupt) |_| restored.step();

    try expectEqual(.{ false, true }, .{ std.meta.eql(capture.*, machine.*), std.meta.eql(restored.*, machine.*) });
}
