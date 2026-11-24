pub const Cpu = @import("Cpu.zig");
pub const Board = @import("Board.zig");

test {
    _ = Cpu;
    _ = Board;
    _ = @import("Interrupts.zig");
}
