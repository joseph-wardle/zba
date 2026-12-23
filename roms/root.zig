const std = @import("std");
const zba = @import("zba");

const emibios: *const [zba.Machine.bios_size]u8 = @embedFile("emibios.bin");
const game_entry = 0x0800_0000;
const cycle_deadline = 110_000_000;

fn boot(machine: *zba.Machine, rom: []const u8, save_chip: zba.Machine.SaveChip) !void {
    machine.powerOn(emibios, rom, save_chip);
    try runTo(machine, game_entry, cycle_deadline);
}

fn runTo(machine: *zba.Machine, address: u32, deadline: u64) !void {
    while (machine.cycles() < deadline) {
        if (machine.decodedAddress() == address) return;
        machine.step();
    }
    return error.DidNotFinish;
}

fn firstFailedTest(rom: []const u8, finish_address: u32, failed_test_register: u4) !u32 {
    var machine: zba.Machine = undefined;
    try boot(&machine, rom, .none);
    try runTo(&machine, finish_address, cycle_deadline);
    return machine.registers().read(failed_test_register);
}

fn firstFailedTestAndHandlerReturn(rom: []const u8, finish_address: u32) ![2]u32 {
    var machine: zba.Machine = undefined;
    try boot(&machine, rom, .none);
    try runTo(&machine, finish_address, cycle_deadline);
    return .{ machine.registers().read(12), machine.registers().read(5) };
}

fn testsRunAndPassed(rom: []const u8, finish_address: u32, counters_address: u32) ![2]u32 {
    var machine: zba.Machine = undefined;
    try boot(&machine, rom, .none);
    try runTo(&machine, finish_address, cycle_deadline);
    return counters(&machine, counters_address);
}

fn counters(machine: *const zba.Machine, counters_address: u32) [2]u32 {
    return .{ machine.load(u32, counters_address), machine.load(u32, counters_address + 4) };
}

test "jsmolka arm" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("jsmolka/arm.gba"), 0x0800_1D4C, 12));
}

test "jsmolka thumb" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("jsmolka/thumb.gba"), 0x0800_0934, 7));
}

test "jsmolka memory" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("jsmolka/memory.gba"), 0x0800_0350, 12));
}

test "jsmolka save sram" {
    var machine: zba.Machine = undefined;
    try boot(&machine, @embedFile("jsmolka/sram.gba"), .static_ram);
    try runTo(&machine, 0x0800_02F8, cycle_deadline);
    try std.testing.expectEqual(0, machine.registers().read(12));
}

test "jsmolka save flash64" {
    var machine: zba.Machine = undefined;
    try boot(&machine, @embedFile("jsmolka/flash64.gba"), .{ .flash = .sst_39vf512 });
    try runTo(&machine, 0x0800_0AC8, cycle_deadline);
    try std.testing.expectEqual(2, machine.registers().read(12));
}

test "jsmolka save none" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("jsmolka/none.gba"), 0x0800_0130, 12));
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

test "alyosha bounday_test_1" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/bounday_test_1.gba"), 0x0802_001C, 12));
}

test "alyosha prefetcher_boundary_1" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetcher_boundary_1.gba"), 0x0802_0024, 12));
}

test "alyosha prefetcher_boundary_2" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetcher_boundary_2.gba"), 0x0802_0024, 12));
}

test "alyosha prefetcher_boundary_3" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetcher_boundary_3.gba"), 0x0802_0024, 12));
}

test "alyosha prefetcher_boundary_4" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetcher_boundary_4.gba"), 0x0802_0024, 12));
}

test "alyosha prefetcher_branch_thumb" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetcher_branch_thumb.gba"), 0x0800_02A8, 12));
}

test "alyosha prefetcher_branch_thumb_2" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetcher_branch_thumb_2.gba"), 0x0800_04F8, 12));
}

test "alyosha prefetcher_branch_thumb_3" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetcher_branch_thumb_3.gba"), 0x0800_0390, 12));
}

test "alyosha prefetcher_branch_thumb_4" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetcher_branch_thumb_4.gba"), 0x0800_02A4, 12));
}

test "alyosha prefetcher_branch_thumb_5" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetcher_branch_thumb_5.gba"), 0x0800_0210, 12));
}

test "alyosha prefetcher_branch_thumb_6" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetcher_branch_thumb_6.gba"), 0x0800_018C, 12));
}

test "alyosha prefetcher_branch_thumb_arm" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetcher_branch_thumb_arm.gba"), 0x0800_01DC, 12));
}

// A failure of this ROM's first check reports a pass; a test in src/Board.zig pins that check.
test "alyosha prefetcher_branch_thumb_arm_3" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetcher_branch_thumb_arm_3.gba"), 0x0800_01C4, 12));
}

test "alyosha prefetcher_branch_thumb_arm_4" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetcher_branch_thumb_arm_4.gba"), 0x0800_017C, 12));
}

test "alyosha prefetcher_full_arm" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetcher_full_arm.gba"), 0x0800_0528, 12));
}

test "alyosha prefetcher_full_arm_2" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetcher_full_arm_2.gba"), 0x0800_0194, 12));
}

test "alyosha prefetcher_full_thumb" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetcher_full_thumb.gba"), 0x0800_0268, 12));
}

test "alyosha prefetch_enable" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetch_enable.gba"), 0x0800_0174, 12));
}

test "alyosha prefetch_enable_2" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetch_enable_2.gba"), 0x0800_0174, 12));
}

test "alyosha Push_no_regs" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Push_no_regs.gba"), 0x0800_0188, 12));
}

test "alyosha Pop_no_regs" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Pop_no_regs.gba"), 0x0800_01A0, 12));
}

test "alyosha BL_1" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/BL_1.gba"), 0x0800_0190, 12));
}

// This ROM also passes when no interrupt is ever taken.
test "alyosha BL_IRQ" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/BL_IRQ.gba"), 0x0800_02CC, 12));
}

// This ROM's first check never fails: its branch was assembled as a Thumb-2 instruction.
test "alyosha BL_IRQ_2" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/BL_IRQ_2.gba"), 0x0800_0340, 12));
}

test "alyosha BL_IRQ_3" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/BL_IRQ_3.gba"), 0x0800_0308, 12));
}

test "alyosha BL_IRQ_R14" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/BL_IRQ_R14.gba"), 0x0800_0200, 12));
}

test "alyosha IE" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/IE.gba"), 0x0800_02C0, 12));
}

test "alyosha IF" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/IF.gba"), 0x0800_03F0, 12));
}

test "alyosha IF_Timer" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/IF_Timer.gba"), 0x0800_0218, 12));
}

test "alyosha halt_pc" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/halt_pc.gba"), 0x0800_01EC, 12));
}

// This ROM also passes when its interrupt handler has not run by the time it checks.
test "alyosha halt_pc_2" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/halt_pc_2.gba"), 0x0800_01EC, 12));
}

// This ROM also passes when its interrupt handler has not run by the time it checks.
test "alyosha halt_pc_3" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/halt_pc_3.gba"), 0x0800_01EC, 12));
}

// This ROM also passes when its interrupt handler has not run by the time it checks.
test "alyosha halt_pc_4" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/halt_pc_4.gba"), 0x0800_01EC, 12));
}

test "alyosha psr" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/psr.gba"), 0x0800_02D8, 12));
}

test "alyosha timer_disable" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/timer_disable.gba"), 0x0800_0200, 12));
}

test "alyosha DMA_Mode_Change" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/DMA_Mode_Change.gba"), 0x0800_01EC, 12));
}

test "alyosha DMA_ROM_Fixed" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/DMA_ROM_Fixed.gba"), 0x0800_01C4, 12));
}

test "alyosha DMA_CPU_Bus_Interaction" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/DMA_CPU_Bus_Interaction.gba"), 0x0800_01E8, 12));
}

test "alyosha DMA_IWRAM_Bus" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/DMA_IWRAM_Bus.gba"), 0x0800_022C, 12));
}

// This ROM also passes when no transfer runs or the byte it checks reads zero; a test in src/Dma.zig pins which sources are not read.
test "alyosha DMA_Outside_Bios_Bus" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/DMA_Outside_Bios_Bus.gba"), 0x0800_0218, 12));
}

test "alyosha LDRSH_misaligned" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/LDRSH_misaligned.gba"), 0x0800_01C0, 12));
}

test "alyosha Unused_location_update_bus" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Unused_location_update_bus.gba"), 0x0800_0248, 12));
}

test "alyosha fifo_2" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/fifo_2.gba"), 0x0800_0880, 12));
}

test "alyosha fifo_3" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/fifo_3.gba"), 0x0800_03CC, 12));
}

test "alyosha fifo_4" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/fifo_4.gba"), 0x0800_03E8, 12));
}

test "alyosha fifo_5" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/fifo_5.gba"), 0x0800_03D8, 12));
}

test "alyosha fifo_dma_disable_3" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/fifo_dma_disable_3.gba"), 0x0800_0360, 12));
}

test "alyosha fifo_dma_disable_4" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/fifo_dma_disable_4.gba"), 0x0800_037C, 12));
}

test "alyosha fifo_dma_disable_5" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/fifo_dma_disable_5.gba"), 0x0800_0360, 12));
}

test "alyosha prefetcher_dma" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/prefetcher_dma.gba"), 0x0800_0238, 12));
}

test "alyosha dma_long" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/dma_long.gba"), 0x0800_0190, 12));
}

// This ROM also passes when no transfer runs.
test "alyosha dma_from_bios" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/dma_from_bios.gba"), 0x0800_026C, 12));
}

// This ROM also passes when the timer byte it checks reads zero.
test "alyosha cpy_data_bios" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/cpy_data_bios.gba"), 0x0800_017C, 12));
}

test "alyosha bios" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/bios.gba"), 0x0800_0248, 12));
}

test "alyosha PAL_8_bit_writes" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/PAL_8_bit_writes.gba"), 0x0800_0204, 12));
}

test "alyosha VRAM_8_bit_writes" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/VRAM_8_bit_writes.gba"), 0x0800_0204, 12));
}

test "alyosha DMA_OAM_Bus" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/DMA_OAM_Bus.gba"), 0x0800_0218, 12));
}

// This ROM also passes when no transfer starts at horizontal blank.
test "alyosha DMA_pause_timing_end_1" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/DMA_pause_timing_end_1.gba"), 0x0800_0230, 12));
}

test "alyosha DMA_pause_timing_end_2" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/DMA_pause_timing_end_2.gba"), 0x0800_022C, 12));
}

// This ROM also passes when no transfer starts at horizontal blank.
test "alyosha DMA_pause_timing_end_3" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/DMA_pause_timing_end_3.gba"), 0x0800_0230, 12));
}

test "alyosha DMA_pause_timing_end_4" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/DMA_pause_timing_end_4.gba"), 0x0800_0230, 12));
}

// This ROM also passes when no transfer starts at horizontal blank.
test "alyosha DMA_pause_timing_mid_1" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/DMA_pause_timing_mid_1.gba"), 0x0800_0268, 12));
}

test "alyosha DMA_pause_timing_mid_2" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/DMA_pause_timing_mid_2.gba"), 0x0800_0268, 12));
}

test "alyosha DMA_pause_timing_ROM_to_IWRAM" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/DMA_pause_timing_ROM_to_IWRAM.gba"), 0x0800_0268, 12));
}

// This ROM also passes when the vertical count it reads is zero.
test "alyosha start_up" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/start_up.gba"), 0x0800_0184, 12));
}

test "alyosha start_up_vbl" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/start_up_vbl.gba"), 0x0800_0184, 12));
}

// This ROM also passes when either timer byte it checks reads zero.
test "alyosha start_up_vbl_irq" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/start_up_vbl_irq.gba"), 0x0800_024C, 7));
}

test "alyosha start_up_vbl_irq_halt" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/start_up_vbl_irq_halt.gba"), 0x0800_022C, 7));
}

test "alyosha Internal_Cycle_DMA_IRQ" {
    try std.testing.expectEqual(.{ 0, 0x0A }, try firstFailedTestAndHandlerReturn(@embedFile("alyosha/Internal_Cycle_DMA_IRQ.gba"), 0x0800_0224));
}

// This ROM also passes when no transfer runs.
test "alyosha Internal_Cycle_DMA_IRQ_7" {
    try std.testing.expectEqual(.{ 0, 0x08 }, try firstFailedTestAndHandlerReturn(@embedFile("alyosha/Internal_Cycle_DMA_IRQ_7.gba"), 0x0800_0224));
}

test "alyosha Internal_Cycle_DMA_IRQ_ST" {
    try std.testing.expectEqual(.{ 0, 0x0A }, try firstFailedTestAndHandlerReturn(@embedFile("alyosha/Internal_Cycle_DMA_IRQ_ST.gba"), 0x0800_0224));
}

test "alyosha Internal_Cycle_DMA_IRQ_ST_p3" {
    try std.testing.expectEqual(.{ 0, 0x0A }, try firstFailedTestAndHandlerReturn(@embedFile("alyosha/Internal_Cycle_DMA_IRQ_ST_p3.gba"), 0x0800_0224));
}

test "alyosha Internal_Cycle_DMA_IRQ_br" {
    try std.testing.expectEqual(.{ 0, 0x16 }, try firstFailedTestAndHandlerReturn(@embedFile("alyosha/Internal_Cycle_DMA_IRQ_br.gba"), 0x0800_0230));
}

test "alyosha Internal_Cycle_DMA_IRQ_Br_pre" {
    try std.testing.expectEqual(.{ 0, 0x1E }, try firstFailedTestAndHandlerReturn(@embedFile("alyosha/Internal_Cycle_DMA_IRQ_Br_pre.gba"), 0x0800_0238));
}

// This ROM also passes when the timer byte it checks reads zero.
test "alyosha Internal_Cycle_DMA_TIM_Br_pre" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Internal_Cycle_DMA_TIM_Br_pre.gba"), 0x0800_0238, 12));
}

test "alyosha Internal_Cycle_DMA_IRQ_br1_IWRAM" {
    try std.testing.expectEqual(.{ 0, 0x26 }, try firstFailedTestAndHandlerReturn(@embedFile("alyosha/Internal_Cycle_DMA_IRQ_br1_IWRAM.gba"), 0x0800_0278));
}

// This ROM also passes when no transfer runs.
test "alyosha Internal_Cycle_DMA_IRQ_ldr_IWRAM" {
    try std.testing.expectEqual(.{ 0, 0x22 }, try firstFailedTestAndHandlerReturn(@embedFile("alyosha/Internal_Cycle_DMA_IRQ_ldr_IWRAM.gba"), 0x0800_027C));
}

test "alyosha Internal_Cycle_DMA_IRQ_nop_IWRAM" {
    try std.testing.expectEqual(.{ 0, 0x28 }, try firstFailedTestAndHandlerReturn(@embedFile("alyosha/Internal_Cycle_DMA_IRQ_nop_IWRAM.gba"), 0x0800_027C));
}

// This ROM also passes when the timer byte it checks reads zero.
test "alyosha Internal_Cycle_DMA_Mul" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Internal_Cycle_DMA_Mul.gba"), 0x0800_0208, 12));
}

// This ROM also passes when the timer byte it checks reads zero.
test "alyosha Internal_Cycle_DMA_MUL_IRQ" {
    try std.testing.expectEqual(.{ 0, 0x16 }, try firstFailedTestAndHandlerReturn(@embedFile("alyosha/Internal_Cycle_DMA_MUL_IRQ.gba"), 0x0800_0244));
}

// This ROM also passes when the timer byte it checks reads zero.
test "alyosha Halt_IRQ" {
    try std.testing.expectEqual(.{ 0, 0x74 }, try firstFailedTestAndHandlerReturn(@embedFile("alyosha/Halt_IRQ.gba"), 0x0800_0210));
}

// This ROM also passes when the timer byte it checks reads zero.
test "alyosha Sprite_Last_VRAM_Access" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Sprite_Last_VRAM_Access.gba"), 0x0800_0330, 12));
}

// This ROM also passes when the timer byte it checks reads zero.
test "alyosha Sprite_Last_VRAM_Access_Free" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Sprite_Last_VRAM_Access_Free.gba"), 0x0800_0350, 12));
}

test "alyosha serial_time" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/serial_time.gba"), 0x0800_0374, 12));
}

test "alyosha serial_time_2" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/serial_time_2.gba"), 0x0800_0374, 12));
}

test "alyosha serial_time_3" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/serial_time_3.gba"), 0x0800_0378, 12));
}

test "alyosha serial_time_2M" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/serial_time_2M.gba"), 0x0800_0374, 12));
}

test "alyosha serial_time_2M_2" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/serial_time_2M_2.gba"), 0x0800_0374, 12));
}

test "alyosha serial_time_2M_3" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/serial_time_2M_3.gba"), 0x0800_0378, 12));
}

test "alyosha serial_time_start_bit" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/serial_time_start_bit.gba"), 0x0800_0340, 12));
}

test "alyosha serial_time_start_bit_2" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/serial_time_start_bit_2.gba"), 0x0800_0340, 12));
}

test "alyosha serial_read_data" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/serial_read_data.gba"), 0x0800_0368, 12));
}

test "the downloaded BIOS is emibios 0.2.1" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(emibios, &digest, .{});

    try std.testing.expectEqualStrings("95e6c8a6c236ed8e2629bdb60bc75791434c4f08ca69ad2305e30ca3f3c29d1b", &std.fmt.bytesToHex(digest, .lower));
}

test "nba timer start-stop" {
    try std.testing.expectEqual(.{ 2, 2 }, try testsRunAndPassed(@embedFile("nba/start-stop.gba"), 0x0300_0084, 0x0300_0264));
}

test "nba timer reload" {
    try std.testing.expectEqual(.{ 7, 7 }, try testsRunAndPassed(@embedFile("nba/reload.gba"), 0x0300_0208, 0x0300_0424));
}

test "nba timer tick-before-reload" {
    try std.testing.expectEqual(.{ 2, 2 }, try testsRunAndPassed(@embedFile("nba/tick-before-reload.gba"), 0x0300_0098, 0x0300_0284));
}

test "nba irq-delay" {
    try std.testing.expectEqual(.{ 3, 3 }, try testsRunAndPassed(@embedFile("nba/irq-delay.gba"), 0x0300_011C, 0x0300_03E8));
}

// The fourth check halts by a DMA write, after which the CPU here still finishes its instruction and reads 4150 for 4154.
test "nba haltcnt" {
    try std.testing.expectEqual(.{ 6, 5 }, try testsRunAndPassed(@embedFile("nba/haltcnt.gba"), 0x0300_02EC, 0x0300_04EC));
}

test "nba dma start-delay" {
    try std.testing.expectEqual(.{ 1, 1 }, try testsRunAndPassed(@embedFile("nba/start-delay.gba"), 0x0300_0066, 0x0300_01C4));
}

test "nba dma force-nseq-access" {
    try std.testing.expectEqual(.{ 2, 2 }, try testsRunAndPassed(@embedFile("nba/force-nseq-access.gba"), 0x0800_0336, 0x0300_014C));
}

test "nba dma latch" {
    try std.testing.expectEqual(.{ 4, 4 }, try testsRunAndPassed(@embedFile("nba/latch.gba"), 0x0800_0372, 0x0300_014C));
}

test "nba bus 128kb-boundary" {
    try std.testing.expectEqual(.{ 18, 18 }, try testsRunAndPassed(@embedFile("nba/128kb-boundary.gba"), 0x0300_0210, 0x0300_03DC));
}

test "nba dma burst-into-tears" {
    try std.testing.expectEqual(.{ 3, 3 }, try testsRunAndPassed(@embedFile("nba/burst-into-tears.gba"), 0x0300_00A4, 0x0300_0234));
}

test "nba ppu vram-mirror" {
    try std.testing.expectEqual(.{ 10, 10 }, try testsRunAndPassed(@embedFile("nba/vram-mirror.gba"), 0x0300_01C0, 0x0300_03F4));
}

const status_irq_dma = @embedFile("nba/status-irq-dma.gba");
const status_irq_dma_counters_address = 0x0300_33C4;
const status_irq_dma_key_poll_address = 0x0800_1602;
const menu_cycle_deadline = 1_200_000_000;

// NanoBoyAdvance hw-test, "lib/source/ui.c": the menu acts on a key's release, which takes two polls to see.
fn press(machine: *zba.Machine, keys: zba.Machine.Keys, key_poll_address: u32) !void {
    machine.holdKeys(keys);
    try runPast(machine, key_poll_address);
    machine.holdKeys(.{});
    try runPast(machine, key_poll_address);
}

fn runPast(machine: *zba.Machine, address: u32) !void {
    try runTo(machine, address, menu_cycle_deadline);
    machine.step();
}

fn chooseMenuEntry(machine: *zba.Machine, entry: usize, key_poll_address: u32) !void {
    for (0..entry) |_| try press(machine, .{ .down = true }, key_poll_address);
    try press(machine, .{ .a = true }, key_poll_address);
}

fn statusIrqDmaCounters(entry: usize, finish_address: u32) ![2]u32 {
    var machine: zba.Machine = undefined;
    try boot(&machine, status_irq_dma, .none);
    try chooseMenuEntry(&machine, entry, status_irq_dma_key_poll_address);
    try runTo(&machine, finish_address, menu_cycle_deadline);
    return counters(&machine, status_irq_dma_counters_address);
}

test "nba ppu status-irq-dma, DISPSTAT" {
    try std.testing.expectEqual(.{ 5, 5 }, try statusIrqDmaCounters(0, 0x0800_05E4));
}

test "nba ppu status-irq-dma, VCOUNT" {
    try std.testing.expectEqual(.{ 1, 1 }, try statusIrqDmaCounters(1, 0x0800_06B0));
}

test "nba ppu status-irq-dma, IRQ (IF)" {
    try std.testing.expectEqual(.{ 3, 3 }, try statusIrqDmaCounters(2, 0x0800_07BC));
}

test "nba ppu status-irq-dma, DMA" {
    try std.testing.expectEqual(.{ 3, 3 }, try statusIrqDmaCounters(3, 0x0800_08D4));
}

const ram_access_timing = @embedFile("nba/ram-access-timing.gba");
const ram_access_timing_key_poll_address = 0x0800_1876;
const ram_access_timing_cycles = 1231;
const ram_access_timing_byte_of_cycle_0 = 139;

// NanoBoyAdvance hw-test, "ppu/ram-access-timing": the ROM delays its access by each of 1 to 1,231 cycles and saves a byte for each, 1 where it waited.
fn accessWaits(menu_path: []const usize) ![ram_access_timing_cycles]u8 {
    var machine: zba.Machine = undefined;
    try boot(&machine, ram_access_timing, .static_ram);
    for (menu_path) |entry| try chooseMenuEntry(&machine, entry, ram_access_timing_key_poll_address);
    try runTo(&machine, ram_access_timing_key_poll_address, menu_cycle_deadline);
    return machine.save()[0..ram_access_timing_cycles].*;
}

fn waitingEveryFourthCycle(first: usize, count: usize) [ram_access_timing_cycles]u8 {
    var waits: [ram_access_timing_cycles]u8 = @splat(0);
    for (0..count) |index| waits[first + 4 * index] = 1;
    return waits;
}

const waiting_at_each_bitmap_fetch = waitingEveryFourthCycle(ram_access_timing_byte_of_cycle_0 + 34, 243);
const waiting_at_each_front_colour_read = waitingEveryFourthCycle(ram_access_timing_byte_of_cycle_0 + 46, 240);
const waiting_at_each_read_of_the_colour_behind = waitingEveryFourthCycle(ram_access_timing_byte_of_cycle_0 + 48, 240);
const never_waiting: [ram_access_timing_cycles]u8 = @splat(0);

// NanoBoyAdvance hw-docs, "ppu/background": a map entry and its tile in the cycle after, every four cycles, and nothing from cycle 1006. No expected result is published for the Mode 2 entries.
fn waitingAtEachAffineFetch(first_map_cycles: []const usize) [ram_access_timing_cycles]u8 {
    var waits: [ram_access_timing_cycles]u8 = @splat(0);
    for (first_map_cycles) |first| {
        for (first..1006) |cycle| {
            if ((cycle - first) % 4 < 2) waits[ram_access_timing_byte_of_cycle_0 + cycle] = 1;
        }
    }
    return waits;
}

test "nba ppu ram-access-timing, Mode 2, background 2" {
    try std.testing.expectEqual(waitingAtEachAffineFetch(&.{33}), try accessWaits(&.{ 1, 0 }));
}

test "nba ppu ram-access-timing, Mode 2, background 3" {
    try std.testing.expectEqual(waitingAtEachAffineFetch(&.{31}), try accessWaits(&.{ 1, 1 }));
}

test "nba ppu ram-access-timing, Mode 2, backgrounds 2 and 3" {
    try std.testing.expectEqual(waitingAtEachAffineFetch(&.{ 33, 31 }), try accessWaits(&.{ 1, 2 }));
}

test "nba ppu ram-access-timing, Mode 3" {
    try std.testing.expectEqual(waiting_at_each_bitmap_fetch, try accessWaits(&.{2}));
}

test "nba ppu ram-access-timing, Mode 5" {
    try std.testing.expectEqual(waiting_at_each_bitmap_fetch, try accessWaits(&.{4}));
}

test "nba ppu ram-access-timing, PRAM (OFF)" {
    try std.testing.expectEqual(waiting_at_each_front_colour_read, try accessWaits(&.{ 5, 0 }));
}

test "nba ppu ram-access-timing, PRAM Mode 3" {
    try std.testing.expectEqual(never_waiting, try accessWaits(&.{ 5, 9 }));
}

test "nba ppu ram-access-timing, PRAM (INC 0 0)" {
    try std.testing.expectEqual(waiting_at_each_front_colour_read, try accessWaits(&.{ 5, 1 }));
}

test "nba ppu ram-access-timing, PRAM (INC BG0 0)" {
    try std.testing.expectEqual(waiting_at_each_front_colour_read, try accessWaits(&.{ 5, 2 }));
}

test "nba ppu ram-access-timing, PRAM (ALPHA 0 0)" {
    try std.testing.expectEqual(waiting_at_each_front_colour_read, try accessWaits(&.{ 5, 3 }));
}

test "nba ppu ram-access-timing, PRAM (ALPHA BG0 0)" {
    try std.testing.expectEqual(waiting_at_each_front_colour_read, try accessWaits(&.{ 5, 4 }));
}

// NanoBoyAdvance hw-test, "ppu/ram-access-timing", whose source expects a second read where background 0 is opaque: the line measured is pixel row 1 of the menu's "(OFF)" in the console font, on backgrounds 0 and 1 alike, and these are its opaque columns.
const waiting_again_where_the_menu_text_mixes = waits: {
    var waits = waiting_at_each_front_colour_read;
    for ([_]usize{ 19, 20, 26, 27, 30, 31, 34, 35, 42, 43, 51, 52 }) |x| waits[ram_access_timing_byte_of_cycle_0 + 48 + 4 * x] = 1;
    break :waits waits;
};

test "nba ppu ram-access-timing, PRAM (ALPHA BG0 BD)" {
    try std.testing.expectEqual(waiting_again_where_the_menu_text_mixes, try accessWaits(&.{ 5, 5 }));
}

test "nba ppu ram-access-timing, PRAM (ALPHA BG0 BG1) BG0=1 BG1=0" {
    try std.testing.expectEqual(waiting_at_each_front_colour_read, try accessWaits(&.{ 5, 6 }));
}

test "nba ppu ram-access-timing, PRAM (ALPHA BG0 BG1) BG0=1 BG1=1" {
    try std.testing.expectEqual(waiting_again_where_the_menu_text_mixes, try accessWaits(&.{ 5, 7 }));
}

test "nba ppu ram-access-timing, PRAM (ALPHA BG0 BG1) BG0=0 BG1=1" {
    try std.testing.expectEqual(waiting_at_each_front_colour_read, try accessWaits(&.{ 5, 8 }));
}

test "nba ppu ram-access-timing, PRAM Mode 3 + BD blend" {
    try std.testing.expectEqual(waiting_at_each_read_of_the_colour_behind, try accessWaits(&.{ 5, 10 }));
}

const EvenCycles = struct { first: usize, last: usize };

// NanoBoyAdvance hw-test, "ppu/ram-access-timing": the byte of cycle 1,092 is the one the ROM does not save.
fn waitingAtEvenCycles(ranges: []const EvenCycles) [ram_access_timing_cycles]u8 {
    const cycles_per_line = ram_access_timing_cycles + 1;
    var waits: [ram_access_timing_cycles]u8 = @splat(0);
    for (ranges) |range| {
        var cycle = range.first;
        while (cycle <= range.last) : (cycle += 2) {
            const byte = (ram_access_timing_byte_of_cycle_0 + cycle) % cycles_per_line;
            if (byte < ram_access_timing_cycles) waits[byte] = 1;
        }
    }
    return waits;
}

fn expectObjectFetchWaits(entry: usize, ranges: []const EvenCycles) !void {
    const sprite_menu = 6;
    try std.testing.expectEqual(waitingAtEvenCycles(ranges), try accessWaits(&.{ sprite_menu, entry }));
}

// NanoBoyAdvance hw-docs, "ppu/sprite": no expected result is published for the Sprite entries, so these are the cycles its rules give.
test "nba ppu ram-access-timing, Sprite, three objects 16 wide, attributes" {
    try expectObjectFetchWaits(0, &.{ .{ .first = 40, .last = 44 }, .{ .first = 58, .last = 60 }, .{ .first = 74, .last = 76 }, .{ .first = 90, .last = 336 } });
}

test "nba ppu ram-access-timing, Sprite, three objects 16 wide, tiles" {
    try expectObjectFetchWaits(1, &.{.{ .first = 44, .last = 90 }});
}

test "nba ppu ram-access-timing, Sprite, three affine objects 16 wide, attributes" {
    try expectObjectFetchWaits(4, &.{ .{ .first = 40, .last = 52 }, .{ .first = 84, .last = 94 }, .{ .first = 126, .last = 136 }, .{ .first = 168, .last = 414 } });
}

test "nba ppu ram-access-timing, Sprite, three affine objects 16 wide, tiles" {
    try expectObjectFetchWaits(5, &.{ .{ .first = 54, .last = 84 }, .{ .first = 96, .last = 126 }, .{ .first = 138, .last = 168 } });
}

test "nba ppu ram-access-timing, Sprite, three double-size affine objects 16 wide, attributes" {
    try expectObjectFetchWaits(6, &.{ .{ .first = 40, .last = 52 }, .{ .first = 116, .last = 126 }, .{ .first = 190, .last = 200 }, .{ .first = 264, .last = 510 } });
}

test "nba ppu ram-access-timing, Sprite, three double-size affine objects 16 wide, tiles" {
    try expectObjectFetchWaits(7, &.{ .{ .first = 54, .last = 116 }, .{ .first = 128, .last = 190 }, .{ .first = 202, .last = 264 } });
}

// alyosha-tas gba-tests, "ppu/Sprite_Last_VRAM_Access_Free", for cycle 998.
test "nba ppu ram-access-timing, Sprite, 128 objects with bit 5 set, tiles" {
    try expectObjectFetchWaits(9, &.{.{ .first = 44, .last = 998 }});
}

test "nba ppu ram-access-timing, Sprite, 128 objects with bit 5 clear, tiles" {
    try expectObjectFetchWaits(11, &.{ .{ .first = 0, .last = 38 }, .{ .first = 44, .last = 1230 } });
}

test "nba ppu ram-access-timing, Sprite, objects off each edge, attributes" {
    try expectObjectFetchWaits(12, &.{ .{ .first = 40, .last = 44 }, .{ .first = 52, .last = 56 }, .{ .first = 70, .last = 316 } });
}

test "nba ppu ram-access-timing, Sprite, objects off each edge, tiles" {
    try expectObjectFetchWaits(13, &.{ .{ .first = 44, .last = 52 }, .{ .first = 56, .last = 70 } });
}

const TileDepth = enum { four_bits, eight_bits };

// NanoBoyAdvance hw-test, "ppu/ram-access-timing": Mode 0 asks for a background and its tile depth, then for a horizontal scroll that Right raises.
fn textAccessWaits(background: usize, depth: TileDepth, scroll: usize) ![ram_access_timing_cycles]u8 {
    const backgrounds_entry = switch (depth) {
        .four_bits => background,
        .eight_bits => 4 + background,
    };
    var machine: zba.Machine = undefined;
    try boot(&machine, ram_access_timing, .static_ram);
    try chooseMenuEntry(&machine, 0, ram_access_timing_key_poll_address);
    try chooseMenuEntry(&machine, backgrounds_entry, ram_access_timing_key_poll_address);
    for (0..scroll) |_| try press(&machine, .{ .right = true }, ram_access_timing_key_poll_address);
    try press(&machine, .{ .a = true }, ram_access_timing_key_poll_address);
    try runTo(&machine, ram_access_timing_key_poll_address, menu_cycle_deadline);
    return machine.save()[0..ram_access_timing_cycles].*;
}

// NanoBoyAdvance hw-docs, "ppu/background": a map entry every 32 cycles, then its tile's halfwords. NanoBoyAdvance's source, unconfirmed on hardware: an entry read in cycles 1003 to 1005 is dropped, and none is read later.
fn waitingAtEachTextFetch(background: usize, depth: TileDepth, scroll: usize) [ram_access_timing_cycles]u8 {
    const halfword_cycles_after_map: []const usize = switch (depth) {
        .four_bits => &.{ 4, 20 },
        .eight_bits => &.{ 4, 12, 20, 28 },
    };
    var waits: [ram_access_timing_cycles]u8 = @splat(0);
    var map_cycle = 31 + background - 4 * (scroll % 8);
    while (map_cycle < 1006) : (map_cycle += 32) {
        waits[ram_access_timing_byte_of_cycle_0 + map_cycle] = 1;
        const entry_is_kept = map_cycle < 1003;
        if (entry_is_kept) {
            for (halfword_cycles_after_map) |after| waits[ram_access_timing_byte_of_cycle_0 + map_cycle + after] = 1;
        }
    }
    return waits;
}

fn expectTextFetchWaits(background: usize, depth: TileDepth, scroll: usize) !void {
    try std.testing.expectEqual(waitingAtEachTextFetch(background, depth, scroll), try textAccessWaits(background, depth, scroll));
}

test "nba ppu ram-access-timing, Mode 0, background 0 at 4 bits, scroll 0" {
    try expectTextFetchWaits(0, .four_bits, 0);
}

test "nba ppu ram-access-timing, Mode 0, background 1 at 4 bits, scroll 0" {
    try expectTextFetchWaits(1, .four_bits, 0);
}

test "nba ppu ram-access-timing, Mode 0, background 2 at 4 bits, scroll 0" {
    try expectTextFetchWaits(2, .four_bits, 0);
}

test "nba ppu ram-access-timing, Mode 0, background 3 at 4 bits, scroll 0" {
    try expectTextFetchWaits(3, .four_bits, 0);
}

test "nba ppu ram-access-timing, Mode 0, background 0 at 8 bits, scroll 0" {
    try expectTextFetchWaits(0, .eight_bits, 0);
}

test "nba ppu ram-access-timing, Mode 0, background 1 at 8 bits, scroll 0" {
    try expectTextFetchWaits(1, .eight_bits, 0);
}

test "nba ppu ram-access-timing, Mode 0, background 2 at 8 bits, scroll 0" {
    try expectTextFetchWaits(2, .eight_bits, 0);
}

test "nba ppu ram-access-timing, Mode 0, background 3 at 8 bits, scroll 0" {
    try expectTextFetchWaits(3, .eight_bits, 0);
}

test "nba ppu ram-access-timing, Mode 0, background 0 at 4 bits, scroll 1" {
    try expectTextFetchWaits(0, .four_bits, 1);
}

test "nba ppu ram-access-timing, Mode 0, background 0 at 4 bits, scroll 2" {
    try expectTextFetchWaits(0, .four_bits, 2);
}

test "nba ppu ram-access-timing, Mode 0, background 0 at 4 bits, scroll 3" {
    try expectTextFetchWaits(0, .four_bits, 3);
}

test "nba ppu ram-access-timing, Mode 0, background 0 at 4 bits, scroll 4" {
    try expectTextFetchWaits(0, .four_bits, 4);
}

test "nba ppu ram-access-timing, Mode 0, background 0 at 4 bits, scroll 5" {
    try expectTextFetchWaits(0, .four_bits, 5);
}

test "nba ppu ram-access-timing, Mode 0, background 0 at 4 bits, scroll 6" {
    try expectTextFetchWaits(0, .four_bits, 6);
}

test "nba ppu ram-access-timing, Mode 0, background 0 at 4 bits, scroll 7" {
    try expectTextFetchWaits(0, .four_bits, 7);
}

test "nba ppu ram-access-timing, Mode 0, background 0 at 4 bits, scroll 8" {
    try expectTextFetchWaits(0, .four_bits, 8);
}

test "nba ppu ram-access-timing, Mode 0, background 1 at 4 bits, scroll 5" {
    try expectTextFetchWaits(1, .four_bits, 5);
}

test "nba ppu ram-access-timing, Mode 0, background 2 at 4 bits, scroll 5" {
    try expectTextFetchWaits(2, .four_bits, 5);
}

test "nba ppu ram-access-timing, Mode 0, background 3 at 4 bits, scroll 5" {
    try expectTextFetchWaits(3, .four_bits, 5);
}

test "nba ppu ram-access-timing, Mode 0, background 3 at 4 bits, scroll 6" {
    try expectTextFetchWaits(3, .four_bits, 6);
}

test "nba ppu ram-access-timing, Mode 0, background 0 at 8 bits, scroll 5" {
    try expectTextFetchWaits(0, .eight_bits, 5);
}

// A game starts part of the way down a frame, so its first frame run finishes a picture it did not begin.
fn frameAfter(rom: []const u8, frame_runs: usize) !zba.Machine.Frame {
    var machine: zba.Machine = undefined;
    try boot(&machine, rom, .none);
    for (0..frame_runs) |_| machine.runFrame();
    return machine.frame().*;
}

// The ROM's expected.png has the line at column 129, not 130; the picture's origin is unknown and a hardware run would settle it.
test "nba ppu bgx" {
    const green: zba.Machine.Colour = .fromHalfword(0x0668);
    var expected: zba.Machine.Frame = @splat(@splat(green));
    expected[0][0] = .white;
    for (1..160) |line| expected[line][130] = .white;

    try std.testing.expectEqual(expected, try frameAfter(@embedFile("nba/bgx.gba"), 10));
}

// The ROM's expected.png is a photo, with line 0 lost in glare and one column a dim green.
test "nba ppu greenswap" {
    const Colour = zba.Machine.Colour;
    const plain = [3]u16{ 0x001F, 0x03E0, 0x7C00 };
    const swapped = [6]u16{ 0x03FF, 0x0000, 0x7C00, 0x001F, 0x0000, 0x7FE0 };
    const dim_column = 85;
    var expected: [240]Colour = undefined;
    for (&expected, 0..) |*colour, x| colour.* = .fromHalfword(if (x < dim_column) swapped[x % 6] else plain[x % 3]);

    const frame = try frameAfter(@embedFile("nba/greenswap.gba"), 11);

    for (frame[1..]) |*line| {
        try std.testing.expectEqualSlices(Colour, expected[0..dim_column], line[0..dim_column]);
        try std.testing.expectEqualSlices(Colour, expected[dim_column + 1 ..], line[dim_column + 1 ..]);
    }
}

test "jsmolka ppu stripes" {
    var expected: zba.Machine.Frame = undefined;
    for (&expected) |*row| {
        for (row, 0..) |*colour, x| colour.* = .fromHalfword(if (x / 8 % 2 == 0) 0x560B else 0x6290);
    }

    try std.testing.expectEqual(expected, try frameAfter(@embedFile("jsmolka/stripes.gba"), 2));
}

test "jsmolka ppu shades" {
    var expected: zba.Machine.Frame = undefined;
    for (&expected) |*row| {
        for (row, 0..) |*colour, x| colour.* = .fromHalfword(@intCast((x / 16) << 11));
    }

    try std.testing.expectEqual(expected, try frameAfter(@embedFile("jsmolka/shades.gba"), 2));
}

// The ROM's expected.png is scaled by 2.5, so each of the first 64 lines is checked by what it is made of, past the 8 columns that show objects, lines 32 to 39 and 48 to 55 being inside a window with no layers; the objects are checked pixel by pixel in the first 16 columns: the 127 entries the ROM never writes, 8 by 8 at the origin, and its one object, 16 by 16 at line 64, turned on in the horizontal blank of line 71.
test "nba ppu dispcnt-latch" {
    const Colour = zba.Machine.Colour;
    const Content = enum { backdrop, white, text };
    const backdrop: Colour = .fromHalfword(0x51A7);
    const frame = try frameAfter(@embedFile("nba/dispcnt-latch.gba"), 11);

    var expected: [64]Content = undefined;
    var drawn: [64]Content = undefined;
    for (&expected, &drawn, frame[0..64], 0..) |*expected_content, *drawn_content, *line, number| {
        expected_content.* = switch (number) {
            0...9, 15, 31, 47, 63 => .backdrop,
            32...39, 48...55 => .backdrop,
            16...25 => .white,
            else => .text,
        };
        const checked = line[8..];
        drawn_content.* = if (std.mem.allEqual(Colour, checked, backdrop))
            .backdrop
        else if (std.mem.allEqual(Colour, checked, .white))
            .white
        else
            .text;
    }

    try std.testing.expectEqual(expected, drawn);

    const green: Colour = .fromHalfword(0x03E0);
    const red: Colour = .fromHalfword(0x001F);
    const object_top = 64;
    const line_objects_are_turned_on_in = 71;
    const first_line_shown = line_objects_are_turned_on_in + 3;
    for (&frame, 0..) |*line, number| {
        const object_columns: usize = switch (number) {
            0...7 => 8,
            first_line_shown...object_top + 15 => 16,
            else => 0,
        };
        for (line[0..16], 0..) |colour, x| {
            if (x < object_columns) {
                try std.testing.expectEqual(if ((x + number) % 2 == 0) green else red, colour);
            } else {
                try std.testing.expect(colour != green and colour != red);
            }
        }
    }
}

// The picture is built from the ROM's "window.s"; its expected.png agrees on the lines and is a few levels off in colour. A core that misses a vertical count match shows the picture on every other frame.
test "destoer window_midframe, two frames running" {
    const frame_runs_the_rom_fills_video_ram_in = 14;
    const backdrop: zba.Machine.Colour = .black;
    var expected: zba.Machine.Frame = undefined;
    for (&expected, 0..) |*row, y| {
        for (row, 0..) |*colour, x| colour.* = switch (y) {
            0...4, 10...40, 101...140 => backdrop,
            else => .fromHalfword(@truncate(10 * (240 * y + x))),
        };
    }

    var machine: zba.Machine = undefined;
    try boot(&machine, @embedFile("destoer/window_midframe.gba"), .none);
    for (0..frame_runs_the_rom_fills_video_ram_in) |_| machine.runFrame();
    for (0..2) |_| {
        machine.runFrame();
        try std.testing.expectEqual(expected, machine.frame().*);
    }
}
