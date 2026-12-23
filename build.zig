const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const core = b.addModule("zba", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const corpus_runner = b.createModule(.{
        .root_source_file = b.path("corpus/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zba", .module = core }},
    });

    const test_step = b.step("test", "Run the core's tests and the corpus runner's");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = core })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = corpus_runner })).step);

    const corpus = pinnedClone(b, "https://github.com/SingleStepTests/ARM7TDMI", "e3097d88d428752736b949d94c094d5da50f0db6");

    const run_corpus = b.addRunArtifact(b.addExecutable(.{ .name = "corpus", .root_module = corpus_runner }));
    run_corpus.addDirectoryArg(corpus.path(b, "v1"));
    run_corpus.addPassthruArgs();
    b.step("corpus", "Run the CPU against the SingleStepTests corpus; the first run downloads 1.3 GB").dependOn(&run_corpus.step);

    const jsmolka = pinnedClone(b, "https://github.com/jsmolka/gba-tests", "a7113b67e63f83a9b321696ddd7042ccfad6c881");
    const roms = b.createModule(.{
        .root_source_file = b.path("roms/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zba", .module = core }},
    });
    roms.addAnonymousImport("jsmolka/arm.gba", .{ .root_source_file = jsmolka.path(b, "arm/arm.gba") });
    roms.addAnonymousImport("jsmolka/thumb.gba", .{ .root_source_file = jsmolka.path(b, "thumb/thumb.gba") });
    roms.addAnonymousImport("jsmolka/memory.gba", .{ .root_source_file = jsmolka.path(b, "memory/memory.gba") });
    roms.addAnonymousImport("jsmolka/sram.gba", .{ .root_source_file = jsmolka.path(b, "save/sram.gba") });
    roms.addAnonymousImport("jsmolka/none.gba", .{ .root_source_file = jsmolka.path(b, "save/none.gba") });
    roms.addAnonymousImport("jsmolka/flash64.gba", .{ .root_source_file = jsmolka.path(b, "save/flash64.gba") });
    roms.addAnonymousImport("jsmolka/stripes.gba", .{ .root_source_file = jsmolka.path(b, "ppu/stripes.gba") });
    roms.addAnonymousImport("jsmolka/shades.gba", .{ .root_source_file = jsmolka.path(b, "ppu/shades.gba") });

    const alyosha = pinnedClone(b, "https://github.com/alyosha-tas/gba-tests", "66f5f1d60cd7030b600606886c76f5c821ecaf9d");
    roms.addAnonymousImport("alyosha/arm.gba", .{ .root_source_file = alyosha.path(b, "arm/arm.gba") });
    roms.addAnonymousImport("alyosha/blx.gba", .{ .root_source_file = alyosha.path(b, "thumb/blx.gba") });
    roms.addAnonymousImport("alyosha/cpy.gba", .{ .root_source_file = alyosha.path(b, "thumb/cpy.gba") });
    roms.addAnonymousImport("alyosha/STM_ALU_IMM.gba", .{ .root_source_file = alyosha.path(b, "STM_ALU_IMM.gba") });
    roms.addAnonymousImport("alyosha/bounday_test_1.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/bounday_test_1.gba") });
    roms.addAnonymousImport("alyosha/prefetcher_boundary_1.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/prefetcher_boundary_1.gba") });
    roms.addAnonymousImport("alyosha/prefetcher_boundary_2.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/prefetcher_boundary_2.gba") });
    roms.addAnonymousImport("alyosha/prefetcher_boundary_3.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/prefetcher_boundary_3.gba") });
    roms.addAnonymousImport("alyosha/prefetcher_boundary_4.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/prefetcher_boundary_4.gba") });
    roms.addAnonymousImport("alyosha/prefetcher_branch_thumb.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/prefetcher_branch_thumb.gba") });
    roms.addAnonymousImport("alyosha/prefetcher_branch_thumb_2.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/prefetcher_branch_thumb_2.gba") });
    roms.addAnonymousImport("alyosha/prefetcher_branch_thumb_3.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/prefetcher_branch_thumb_3.gba") });
    roms.addAnonymousImport("alyosha/prefetcher_branch_thumb_4.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/prefetcher_branch_thumb_4.gba") });
    roms.addAnonymousImport("alyosha/prefetcher_branch_thumb_5.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/prefetcher_branch_thumb_5.gba") });
    roms.addAnonymousImport("alyosha/prefetcher_branch_thumb_6.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/prefetcher_branch_thumb_6.gba") });
    roms.addAnonymousImport("alyosha/prefetcher_branch_thumb_arm.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/prefetcher_branch_thumb_arm.gba") });
    roms.addAnonymousImport("alyosha/prefetcher_branch_thumb_arm_3.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/prefetcher_branch_thumb_arm_3.gba") });
    roms.addAnonymousImport("alyosha/prefetcher_branch_thumb_arm_4.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/prefetcher_branch_thumb_arm_4.gba") });
    roms.addAnonymousImport("alyosha/prefetcher_full_arm.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/prefetcher_full_arm.gba") });
    roms.addAnonymousImport("alyosha/prefetcher_full_arm_2.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/prefetcher_full_arm_2.gba") });
    roms.addAnonymousImport("alyosha/prefetcher_full_thumb.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/prefetcher_full_thumb.gba") });
    roms.addAnonymousImport("alyosha/prefetch_enable.gba", .{ .root_source_file = alyosha.path(b, "timing/prefetch_enable.gba") });
    roms.addAnonymousImport("alyosha/prefetch_enable_2.gba", .{ .root_source_file = alyosha.path(b, "timing/prefetch_enable_2.gba") });
    roms.addAnonymousImport("alyosha/Push_no_regs.gba", .{ .root_source_file = alyosha.path(b, "thumb/Push_no_regs.gba") });
    roms.addAnonymousImport("alyosha/Pop_no_regs.gba", .{ .root_source_file = alyosha.path(b, "thumb/Pop_no_regs.gba") });
    roms.addAnonymousImport("alyosha/BL_1.gba", .{ .root_source_file = alyosha.path(b, "irq/BL_1.gba") });
    roms.addAnonymousImport("alyosha/BL_IRQ.gba", .{ .root_source_file = alyosha.path(b, "irq/BL_IRQ.gba") });
    roms.addAnonymousImport("alyosha/BL_IRQ_2.gba", .{ .root_source_file = alyosha.path(b, "irq/BL_IRQ_2.gba") });
    roms.addAnonymousImport("alyosha/BL_IRQ_3.gba", .{ .root_source_file = alyosha.path(b, "irq/BL_IRQ_3.gba") });
    roms.addAnonymousImport("alyosha/BL_IRQ_R14.gba", .{ .root_source_file = alyosha.path(b, "irq/BL_IRQ_R14.gba") });
    roms.addAnonymousImport("alyosha/IE.gba", .{ .root_source_file = alyosha.path(b, "irq/IE.gba") });
    roms.addAnonymousImport("alyosha/IF.gba", .{ .root_source_file = alyosha.path(b, "irq/IF.gba") });
    roms.addAnonymousImport("alyosha/IF_Timer.gba", .{ .root_source_file = alyosha.path(b, "irq/IF_Timer.gba") });
    roms.addAnonymousImport("alyosha/halt_pc.gba", .{ .root_source_file = alyosha.path(b, "irq/halt_pc.gba") });
    roms.addAnonymousImport("alyosha/halt_pc_2.gba", .{ .root_source_file = alyosha.path(b, "irq/halt_pc_2.gba") });
    roms.addAnonymousImport("alyosha/halt_pc_3.gba", .{ .root_source_file = alyosha.path(b, "irq/halt_pc_3.gba") });
    roms.addAnonymousImport("alyosha/halt_pc_4.gba", .{ .root_source_file = alyosha.path(b, "irq/halt_pc_4.gba") });
    roms.addAnonymousImport("alyosha/psr.gba", .{ .root_source_file = alyosha.path(b, "psr/psr.gba") });
    roms.addAnonymousImport("alyosha/timer_disable.gba", .{ .root_source_file = alyosha.path(b, "timer/timer_disable.gba") });
    roms.addAnonymousImport("alyosha/DMA_Mode_Change.gba", .{ .root_source_file = alyosha.path(b, "DMA/DMA_Mode_Change.gba") });
    roms.addAnonymousImport("alyosha/DMA_ROM_Fixed.gba", .{ .root_source_file = alyosha.path(b, "DMA/DMA_ROM_Fixed.gba") });
    roms.addAnonymousImport("alyosha/DMA_CPU_Bus_Interaction.gba", .{ .root_source_file = alyosha.path(b, "Bus/DMA_CPU_Bus_Interaction.gba") });
    roms.addAnonymousImport("alyosha/DMA_IWRAM_Bus.gba", .{ .root_source_file = alyosha.path(b, "Bus/DMA_IWRAM_Bus.gba") });
    roms.addAnonymousImport("alyosha/DMA_Outside_Bios_Bus.gba", .{ .root_source_file = alyosha.path(b, "Bus/DMA_Outside_Bios_Bus.gba") });
    roms.addAnonymousImport("alyosha/LDRSH_misaligned.gba", .{ .root_source_file = alyosha.path(b, "Bus/LDRSH_misaligned.gba") });
    roms.addAnonymousImport("alyosha/Unused_location_update_bus.gba", .{ .root_source_file = alyosha.path(b, "Bus/Unused_location_update_bus.gba") });
    roms.addAnonymousImport("alyosha/fifo_2.gba", .{ .root_source_file = alyosha.path(b, "fifo_dma/fifo_2.gba") });
    roms.addAnonymousImport("alyosha/fifo_3.gba", .{ .root_source_file = alyosha.path(b, "fifo_dma/fifo_3.gba") });
    roms.addAnonymousImport("alyosha/fifo_4.gba", .{ .root_source_file = alyosha.path(b, "fifo_dma/fifo_4.gba") });
    roms.addAnonymousImport("alyosha/fifo_5.gba", .{ .root_source_file = alyosha.path(b, "fifo_dma/fifo_5.gba") });
    roms.addAnonymousImport("alyosha/fifo_dma_disable_3.gba", .{ .root_source_file = alyosha.path(b, "fifo_dma/fifo_dma_disable_3.gba") });
    roms.addAnonymousImport("alyosha/fifo_dma_disable_4.gba", .{ .root_source_file = alyosha.path(b, "fifo_dma/fifo_dma_disable_4.gba") });
    roms.addAnonymousImport("alyosha/fifo_dma_disable_5.gba", .{ .root_source_file = alyosha.path(b, "fifo_dma/fifo_dma_disable_5.gba") });
    roms.addAnonymousImport("alyosha/prefetcher_dma.gba", .{ .root_source_file = alyosha.path(b, "prefetcher/prefetcher_dma.gba") });
    roms.addAnonymousImport("alyosha/dma_long.gba", .{ .root_source_file = alyosha.path(b, "timing/dma_long.gba") });
    roms.addAnonymousImport("alyosha/dma_from_bios.gba", .{ .root_source_file = alyosha.path(b, "timing/dma_from_bios.gba") });
    roms.addAnonymousImport("alyosha/cpy_data_bios.gba", .{ .root_source_file = alyosha.path(b, "timing/cpy_data_bios.gba") });
    roms.addAnonymousImport("alyosha/bios.gba", .{ .root_source_file = alyosha.path(b, "bios/bios.gba") });
    roms.addAnonymousImport("alyosha/PAL_8_bit_writes.gba", .{ .root_source_file = alyosha.path(b, "memory/PAL_8_bit_writes.gba") });
    roms.addAnonymousImport("alyosha/VRAM_8_bit_writes.gba", .{ .root_source_file = alyosha.path(b, "memory/VRAM_8_bit_writes.gba") });
    roms.addAnonymousImport("alyosha/DMA_OAM_Bus.gba", .{ .root_source_file = alyosha.path(b, "Bus/DMA_OAM_Bus.gba") });
    roms.addAnonymousImport("alyosha/DMA_pause_timing_end_1.gba", .{ .root_source_file = alyosha.path(b, "DMA/DMA_pause_timing_end_1.gba") });
    roms.addAnonymousImport("alyosha/DMA_pause_timing_end_2.gba", .{ .root_source_file = alyosha.path(b, "DMA/DMA_pause_timing_end_2.gba") });
    roms.addAnonymousImport("alyosha/DMA_pause_timing_end_3.gba", .{ .root_source_file = alyosha.path(b, "DMA/DMA_pause_timing_end_3.gba") });
    roms.addAnonymousImport("alyosha/DMA_pause_timing_end_4.gba", .{ .root_source_file = alyosha.path(b, "DMA/DMA_pause_timing_end_4.gba") });
    roms.addAnonymousImport("alyosha/DMA_pause_timing_mid_1.gba", .{ .root_source_file = alyosha.path(b, "DMA/DMA_pause_timing_mid_1.gba") });
    roms.addAnonymousImport("alyosha/DMA_pause_timing_mid_2.gba", .{ .root_source_file = alyosha.path(b, "DMA/DMA_pause_timing_mid_2.gba") });
    roms.addAnonymousImport("alyosha/DMA_pause_timing_ROM_to_IWRAM.gba", .{ .root_source_file = alyosha.path(b, "DMA/DMA_pause_timing_ROM_to_IWRAM.gba") });
    roms.addAnonymousImport("alyosha/start_up.gba", .{ .root_source_file = alyosha.path(b, "ppu/start_up.gba") });
    roms.addAnonymousImport("alyosha/start_up_vbl.gba", .{ .root_source_file = alyosha.path(b, "ppu/start_up_vbl.gba") });
    roms.addAnonymousImport("alyosha/start_up_vbl_irq.gba", .{ .root_source_file = alyosha.path(b, "ppu/start_up_vbl_irq.gba") });
    roms.addAnonymousImport("alyosha/start_up_vbl_irq_halt.gba", .{ .root_source_file = alyosha.path(b, "ppu/start_up_vbl_irq_halt.gba") });
    roms.addAnonymousImport("alyosha/Internal_Cycle_DMA_IRQ.gba", .{ .root_source_file = alyosha.path(b, "Interactions/Internal_Cycle_DMA_IRQ.gba") });
    roms.addAnonymousImport("alyosha/Internal_Cycle_DMA_IRQ_7.gba", .{ .root_source_file = alyosha.path(b, "Interactions/Internal_Cycle_DMA_IRQ_7.gba") });
    roms.addAnonymousImport("alyosha/Internal_Cycle_DMA_IRQ_ST.gba", .{ .root_source_file = alyosha.path(b, "Interactions/Internal_Cycle_DMA_IRQ_ST.gba") });
    roms.addAnonymousImport("alyosha/Internal_Cycle_DMA_IRQ_ST_p3.gba", .{ .root_source_file = alyosha.path(b, "Interactions/Internal_Cycle_DMA_IRQ_ST_p3.gba") });
    roms.addAnonymousImport("alyosha/Internal_Cycle_DMA_IRQ_br.gba", .{ .root_source_file = alyosha.path(b, "Interactions/Internal_Cycle_DMA_IRQ_br.gba") });
    roms.addAnonymousImport("alyosha/Internal_Cycle_DMA_IRQ_Br_pre.gba", .{ .root_source_file = alyosha.path(b, "Interactions/Internal_Cycle_DMA_IRQ_Br_pre.gba") });
    roms.addAnonymousImport("alyosha/Internal_Cycle_DMA_TIM_Br_pre.gba", .{ .root_source_file = alyosha.path(b, "Interactions/Internal_Cycle_DMA_TIM_Br_pre.gba") });
    roms.addAnonymousImport("alyosha/Internal_Cycle_DMA_IRQ_br1_IWRAM.gba", .{ .root_source_file = alyosha.path(b, "Interactions/Internal_Cycle_DMA_IRQ_br1_IWRAM.gba") });
    roms.addAnonymousImport("alyosha/Internal_Cycle_DMA_IRQ_ldr_IWRAM.gba", .{ .root_source_file = alyosha.path(b, "Interactions/Internal_Cycle_DMA_IRQ_ldr_IWRAM.gba") });
    roms.addAnonymousImport("alyosha/Internal_Cycle_DMA_IRQ_nop_IWRAM.gba", .{ .root_source_file = alyosha.path(b, "Interactions/Internal_Cycle_DMA_IRQ_nop_IWRAM.gba") });
    roms.addAnonymousImport("alyosha/Internal_Cycle_DMA_Mul.gba", .{ .root_source_file = alyosha.path(b, "Interactions/Internal_Cycle_DMA_Mul.gba") });
    roms.addAnonymousImport("alyosha/Internal_Cycle_DMA_MUL_IRQ.gba", .{ .root_source_file = alyosha.path(b, "Interactions/Internal_Cycle_DMA_MUL_IRQ.gba") });
    roms.addAnonymousImport("alyosha/Halt_IRQ.gba", .{ .root_source_file = alyosha.path(b, "Interactions/Halt_IRQ.gba") });
    roms.addAnonymousImport("alyosha/Sprite_Last_VRAM_Access.gba", .{ .root_source_file = alyosha.path(b, "ppu/Sprite_Last_VRAM_Access.gba") });
    roms.addAnonymousImport("alyosha/Sprite_Last_VRAM_Access_Free.gba", .{ .root_source_file = alyosha.path(b, "ppu/Sprite_Last_VRAM_Access_Free.gba") });
    roms.addAnonymousImport("alyosha/serial_time.gba", .{ .root_source_file = alyosha.path(b, "Serial/serial_time.gba") });
    roms.addAnonymousImport("alyosha/serial_time_2.gba", .{ .root_source_file = alyosha.path(b, "Serial/serial_time_2.gba") });
    roms.addAnonymousImport("alyosha/serial_time_3.gba", .{ .root_source_file = alyosha.path(b, "Serial/serial_time_3.gba") });
    roms.addAnonymousImport("alyosha/serial_time_2M.gba", .{ .root_source_file = alyosha.path(b, "Serial/serial_time_2M.gba") });
    roms.addAnonymousImport("alyosha/serial_time_2M_2.gba", .{ .root_source_file = alyosha.path(b, "Serial/serial_time_2M_2.gba") });
    roms.addAnonymousImport("alyosha/serial_time_2M_3.gba", .{ .root_source_file = alyosha.path(b, "Serial/serial_time_2M_3.gba") });
    roms.addAnonymousImport("alyosha/serial_time_start_bit.gba", .{ .root_source_file = alyosha.path(b, "Serial/serial_time_start_bit.gba") });
    roms.addAnonymousImport("alyosha/serial_time_start_bit_2.gba", .{ .root_source_file = alyosha.path(b, "Serial/serial_time_start_bit_2.gba") });
    roms.addAnonymousImport("alyosha/serial_read_data.gba", .{ .root_source_file = alyosha.path(b, "Serial/serial_read_data.gba") });

    const nba = pinnedClone(b, "https://codeberg.org/nba-emu/hw-test", "fbc99140e06f083c0a47612467cfbb02470e56dc");
    roms.addAnonymousImport("nba/start-stop.gba", .{ .root_source_file = nba.path(b, "timer/start-stop/start-stop.gba") });
    roms.addAnonymousImport("nba/reload.gba", .{ .root_source_file = nba.path(b, "timer/reload/reload.gba") });
    roms.addAnonymousImport("nba/tick-before-reload.gba", .{ .root_source_file = nba.path(b, "timer/tick-before-reload/tick-before-reload.gba") });
    roms.addAnonymousImport("nba/irq-delay.gba", .{ .root_source_file = nba.path(b, "irq/irq-delay/irq-delay.gba") });
    roms.addAnonymousImport("nba/haltcnt.gba", .{ .root_source_file = nba.path(b, "haltcnt/haltcnt.gba") });
    roms.addAnonymousImport("nba/start-delay.gba", .{ .root_source_file = nba.path(b, "dma/start-delay/start-delay.gba") });
    roms.addAnonymousImport("nba/force-nseq-access.gba", .{ .root_source_file = nba.path(b, "dma/force-nseq-access/force-nseq-access.gba") });
    roms.addAnonymousImport("nba/latch.gba", .{ .root_source_file = nba.path(b, "dma/latch/latch.gba") });
    roms.addAnonymousImport("nba/128kb-boundary.gba", .{ .root_source_file = nba.path(b, "bus/128kb-boundary/128kb-boundary.gba") });
    roms.addAnonymousImport("nba/burst-into-tears.gba", .{ .root_source_file = nba.path(b, "dma/burst-into-tears/burst-into-tears.gba") });
    roms.addAnonymousImport("nba/vram-mirror.gba", .{ .root_source_file = nba.path(b, "ppu/vram-mirror/vram-mirror.gba") });
    roms.addAnonymousImport("nba/status-irq-dma.gba", .{ .root_source_file = nba.path(b, "ppu/status-irq-dma/status-irq-dma.gba") });
    roms.addAnonymousImport("nba/bgx.gba", .{ .root_source_file = nba.path(b, "ppu/bgx/bgx.gba") });
    roms.addAnonymousImport("nba/greenswap.gba", .{ .root_source_file = nba.path(b, "ppu/greenswap/greenswap.gba") });
    roms.addAnonymousImport("nba/dispcnt-latch.gba", .{ .root_source_file = nba.path(b, "ppu/dispcnt-latch/dispcnt-latch.gba") });
    roms.addAnonymousImport("nba/ram-access-timing.gba", .{ .root_source_file = nba.path(b, "ppu/ram-access-timing/ram-access-timing.gba") });

    const destoer = pinnedClone(b, "https://github.com/destoer/gba_tests", "d714cda49375b84183f8437b35848adb80c19562");
    roms.addAnonymousImport("destoer/window_midframe.gba", .{ .root_source_file = destoer.path(b, "window_midframe/window_midframe.gba") });

    roms.addAnonymousImport("emibios.bin", .{ .root_source_file = download(b, "https://github.com/coolbho3k/emibios/releases/download/0.2.1/gba_bios.bin") });
    b.step("roms", "Run test ROMs on the machine; the first run downloads them").dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = roms,
        .test_runner = .{ .path = b.path("roms/runner.zig"), .mode = .simple },
    })).step);
}

fn pinnedClone(b: *std.Build, url: []const u8, revision: []const u8) std.Build.LazyPath {
    const clone = b.addSystemCommand(&.{
        "git",
        "-c",
        "advice.detachedHead=false",
        "clone",
        "--quiet",
        "--depth",
        "1",
        "--revision",
        revision,
        url,
    });
    return clone.addOutputDirectoryArg("clone");
}

fn download(b: *std.Build, url: []const u8) std.Build.LazyPath {
    const curl = b.addSystemCommand(&.{ "curl", "--silent", "--show-error", "--fail", "--location", url, "--output" });
    return curl.addOutputFileArg("download");
}
