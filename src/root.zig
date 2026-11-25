pub const Cpu = @import("Cpu.zig");
pub const Machine = @import("Machine.zig");

test {
    _ = Cpu;
    _ = Machine;
    _ = @import("Dma.zig");
}
