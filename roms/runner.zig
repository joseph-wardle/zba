const std = @import("std");
const builtin = @import("builtin");

var next_test: std.atomic.Value(usize) = .init(0);
var failures: std.atomic.Value(usize) = .init(0);

pub fn main() !void {
    const tests = builtin.test_functions;
    var workers: [64]std.Thread = undefined;
    const count = @min(workers.len, tests.len, try std.Thread.getCpuCount());
    for (workers[0..count]) |*worker| worker.* = try std.Thread.spawn(.{}, runTests, .{});
    for (workers[0..count]) |worker| worker.join();

    const failed = failures.load(.monotonic);
    std.debug.print("{d} of {d} ROM tests passed\n", .{ tests.len - failed, tests.len });
    if (failed > 0) std.process.exit(1);
}

fn runTests() void {
    const tests = builtin.test_functions;
    while (true) {
        const index = next_test.fetchAdd(1, .monotonic);
        if (index >= tests.len) return;
        tests[index].func() catch |err| {
            std.debug.print("FAILED: {s}: {t}\n", .{ tests[index].name, err });
            _ = failures.fetchAdd(1, .monotonic);
        };
    }
}
