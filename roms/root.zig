const std = @import("std");
const zba = @import("zba");

const zeroed_bios: [16 * 1024]u8 = @splat(0);
const cycle_budget = 1_000_000;

// GBATEK, "BIOS Reset Functions", SoftReset.
fn firstFailedTest(rom: []const u8, finish_address: u32, failed_test_register: u4) !u32 {
    var board = zba.Board.powerOn(&zeroed_bios, rom);
    var cpu = zba.Cpu.powerOn(&board);
    cpu.registers.cpsr = .fromWord(0b000_11111);
    cpu.registers.writeIn(.system, 13, 0x0300_7F00);
    cpu.registers.writeIn(.irq, 13, 0x0300_7FA0);
    cpu.registers.writeIn(.supervisor, 13, 0x0300_7FE0);
    cpu.jump(&board, 0x0800_0000);

    while (board.cycles < cycle_budget) {
        if (cpu.decodedAddress() == finish_address) return cpu.registers.read(failed_test_register);
        cpu.step(&board);
    }
    return error.DidNotFinish;
}

test "jsmolka arm" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("jsmolka/arm.gba"), 0x0800_1D4C, 12));
}

test "jsmolka thumb" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("jsmolka/thumb.gba"), 0x0800_0934, 7));
}

test "alyosha arm" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/arm.gba"), 0x0800_1D44, 12));
}

test "alyosha blx" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/blx.gba"), 0x0800_0174, 12));
}

test "alyosha cpy" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/cpy.gba"), 0x0800_0174, 12));
}

test "alyosha STM_ALU_IMM" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/STM_ALU_IMM.gba"), 0x0800_0220, 0));
}
