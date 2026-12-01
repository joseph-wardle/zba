const std = @import("std");
const zba = @import("zba");

const emibios: *const [zba.Machine.bios_size]u8 = @embedFile("emibios.bin");
const cycle_budget = 30_000_000;

// GBATEK, "BIOS Reset Functions", SoftReset; alyosha-tas gba-tests, ppu/start_up*, for where the display is.
fn startGame(machine: *zba.Machine) void {
    const cpu = &machine.cpu;
    cpu.registers.cpsr = .fromWord(0b000_11111);
    cpu.registers.writeIn(.system, 13, 0x0300_7F00);
    cpu.registers.writeIn(.irq, 13, 0x0300_7FA0);
    cpu.registers.writeIn(.supervisor, 13, 0x0300_7FE0);
    cpu.jump(&machine.board, 0x0800_0000);
    machine.board.post_boot_flag = true;
    machine.board.ppu.line = 126;
    machine.board.ppu.cycle = 841;
}

fn runTo(machine: *zba.Machine, address: u32, budget: u64) !void {
    while (machine.board.cycles < budget) {
        if (machine.cpu.decodedAddress() == address) return;
        machine.step();
    }
    return error.DidNotFinish;
}

fn firstFailedTest(rom: []const u8, finish_address: u32, failed_test_register: u4) !u32 {
    var machine = zba.Machine.powerOn(emibios, rom);
    startGame(&machine);
    try runTo(&machine, finish_address, cycle_budget);
    return machine.cpu.registers.read(failed_test_register);
}

fn testsRunAndPassed(rom: []const u8, finish_address: u32, counters_address: u32) ![2]u32 {
    var machine = zba.Machine.powerOn(emibios, rom);
    startGame(&machine);
    try runTo(&machine, finish_address, cycle_budget);
    return counters(&machine, counters_address);
}

fn counters(machine: *const zba.Machine, counters_address: u32) [2]u32 {
    return .{ machine.board.load(u32, counters_address), machine.board.load(u32, counters_address + 4) };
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

// This ROM also passes when the vertical count it reads is zero, as it would be for a display starting at line 0.
test "alyosha start_up" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/start_up.gba"), 0x0800_0184, 12));
}

test "alyosha start_up_vbl" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/start_up_vbl.gba"), 0x0800_0184, 12));
}

test "alyosha start_up_vbl_irq_halt" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/start_up_vbl_irq_halt.gba"), 0x0800_022C, 7));
}

// This ROM also passes when no interrupt is ever taken.
test "alyosha Internal_Cycle_DMA_IRQ" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Internal_Cycle_DMA_IRQ.gba"), 0x0800_0224, 12));
}

// This ROM also passes when no transfer runs, or when no interrupt is ever taken.
test "alyosha Internal_Cycle_DMA_IRQ_7" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Internal_Cycle_DMA_IRQ_7.gba"), 0x0800_0224, 12));
}

// This ROM also passes when no interrupt is ever taken.
test "alyosha Internal_Cycle_DMA_IRQ_ST" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Internal_Cycle_DMA_IRQ_ST.gba"), 0x0800_0224, 12));
}

// This ROM also passes when no transfer runs, or when no interrupt is ever taken.
test "alyosha Internal_Cycle_DMA_IRQ_ST_p3" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Internal_Cycle_DMA_IRQ_ST_p3.gba"), 0x0800_0224, 12));
}

// This ROM also passes when no transfer runs, or when no interrupt is ever taken.
test "alyosha Internal_Cycle_DMA_IRQ_br" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Internal_Cycle_DMA_IRQ_br.gba"), 0x0800_0230, 12));
}

// This ROM also passes when no transfer runs, or when no interrupt is ever taken.
test "alyosha Internal_Cycle_DMA_IRQ_Br_pre" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Internal_Cycle_DMA_IRQ_Br_pre.gba"), 0x0800_0238, 12));
}

// This ROM also passes when no interrupt is ever taken.
test "alyosha Internal_Cycle_DMA_IRQ_Br_pre_tim" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Internal_Cycle_DMA_IRQ_Br_pre_tim.gba"), 0x0800_0238, 12));
}

// This ROM also passes when no interrupt is ever taken.
test "alyosha Internal_Cycle_DMA_TIM_Br_pre" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Internal_Cycle_DMA_TIM_Br_pre.gba"), 0x0800_0238, 12));
}

// This ROM also passes when no interrupt is ever taken.
test "alyosha Internal_Cycle_DMA_IRQ_br1_IWRAM" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Internal_Cycle_DMA_IRQ_br1_IWRAM.gba"), 0x0800_0278, 12));
}

// This ROM also passes when no transfer runs, or when no interrupt is ever taken.
test "alyosha Internal_Cycle_DMA_IRQ_ldr_IWRAM" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Internal_Cycle_DMA_IRQ_ldr_IWRAM.gba"), 0x0800_027C, 12));
}

// This ROM also passes when no interrupt is ever taken.
test "alyosha Internal_Cycle_DMA_IRQ_nop_IWRAM" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Internal_Cycle_DMA_IRQ_nop_IWRAM.gba"), 0x0800_027C, 12));
}

test "alyosha Internal_Cycle_DMA_Mul" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Internal_Cycle_DMA_Mul.gba"), 0x0800_0208, 12));
}

// This ROM also passes when no interrupt is ever taken.
test "alyosha Internal_Cycle_DMA_MUL_IRQ" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Internal_Cycle_DMA_MUL_IRQ.gba"), 0x0800_0244, 12));
}

// This ROM also passes when no interrupt is ever taken.
test "alyosha Halt_IRQ" {
    try std.testing.expectEqual(0, try firstFailedTest(@embedFile("alyosha/Halt_IRQ.gba"), 0x0800_0210, 12));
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
const status_irq_dma_cycle_budget = 1_100_000_000;

// NanoBoyAdvance hw-test, "lib/source/ui.c": the menu acts on a key's release, which takes two polls to see.
fn press(machine: *zba.Machine, keys: zba.Machine.Keys) !void {
    machine.board.keypad.held = keys;
    try runPast(machine, status_irq_dma_key_poll_address);
    machine.board.keypad.held = .{};
    try runPast(machine, status_irq_dma_key_poll_address);
}

fn runPast(machine: *zba.Machine, address: u32) !void {
    try runTo(machine, address, status_irq_dma_cycle_budget);
    machine.step();
}

fn menuEntryCounters(entry: usize, finish_address: u32) ![2]u32 {
    var machine = zba.Machine.powerOn(emibios, status_irq_dma);
    startGame(&machine);
    for (0..entry) |_| try press(&machine, .{ .down = true });
    try press(&machine, .{ .a = true });
    try runTo(&machine, finish_address, status_irq_dma_cycle_budget);
    return counters(&machine, status_irq_dma_counters_address);
}

test "nba ppu status-irq-dma, DISPSTAT" {
    try std.testing.expectEqual(.{ 5, 5 }, try menuEntryCounters(0, 0x0800_05E4));
}

test "nba ppu status-irq-dma, VCOUNT" {
    try std.testing.expectEqual(.{ 1, 1 }, try menuEntryCounters(1, 0x0800_06B0));
}

test "nba ppu status-irq-dma, IRQ (IF)" {
    try std.testing.expectEqual(.{ 3, 3 }, try menuEntryCounters(2, 0x0800_07BC));
}

test "nba ppu status-irq-dma, DMA" {
    try std.testing.expectEqual(.{ 3, 3 }, try menuEntryCounters(3, 0x0800_08D4));
}
