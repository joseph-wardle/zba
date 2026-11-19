const std = @import("std");
const Cpu = @import("Cpu");

fn word(bytes: []const u8, index: usize) u32 {
    return std.mem.readInt(u32, bytes[4 * index ..][0..4], .little);
}

fn accessFromBits(bits: u32) Cpu.Access {
    return if (bits & 1 != 0) .sequential else .nonsequential;
}

const state_size = 40 * 4;

const exception_banks = .{
    .{ .mode = .fiq, .first_register = 8, .registers_at = 16, .spsr_at = 32 },
    .{ .mode = .supervisor, .first_register = 13, .registers_at = 23, .spsr_at = 33 },
    .{ .mode = .abort, .first_register = 13, .registers_at = 25, .spsr_at = 34 },
    .{ .mode = .irq, .first_register = 13, .registers_at = 27, .spsr_at = 35 },
    .{ .mode = .undefined, .first_register = 13, .registers_at = 29, .spsr_at = 36 },
};

fn cpuFromState(state: *const [state_size]u8) Cpu {
    var cpu: Cpu = .{
        .registers = .power_on,
        .decoded = word(state, 37),
        .fetched = word(state, 38),
        .next_fetch = accessFromBits(word(state, 39)),
    };

    cpu.registers.cpsr.mode = .user;
    for (0..15) |number| cpu.registers.write(@intCast(number), word(state, number));
    cpu.registers.write(15, word(state, 15) -% 4);

    inline for (exception_banks) |bank| {
        cpu.registers.cpsr.mode = bank.mode;
        for (bank.first_register..15, bank.registers_at..) |number, at| {
            cpu.registers.write(@intCast(number), word(state, at));
        }
        cpu.registers.writeSpsr(.fromWord(word(state, bank.spsr_at)));
    }

    cpu.registers.cpsr = .fromWord(word(state, 31));
    return cpu;
}

fn writeStateDifferences(writer: *std.Io.Writer, expected: Cpu, actual: Cpu) !void {
    var expected_registers = expected.registers;
    var actual_registers = actual.registers;

    expected_registers.cpsr.mode = .user;
    actual_registers.cpsr.mode = .user;
    for (0..16) |index| {
        const number: u4 = @intCast(index);
        try writeWordDifference(writer, "r{d} (user)", .{number}, expected_registers.read(number), actual_registers.read(number));
    }

    inline for (exception_banks) |bank| {
        const mode = " (" ++ @tagName(bank.mode) ++ ")";
        expected_registers.cpsr.mode = bank.mode;
        actual_registers.cpsr.mode = bank.mode;
        for (bank.first_register..15) |index| {
            const number: u4 = @intCast(index);
            try writeWordDifference(writer, "r{d}" ++ mode, .{number}, expected_registers.read(number), actual_registers.read(number));
        }
        try writeWordDifference(writer, "SPSR" ++ mode, .{}, @backingInt(expected_registers.readSpsr()), @backingInt(actual_registers.readSpsr()));
    }

    try writeWordDifference(writer, "CPSR", .{}, @backingInt(expected.registers.cpsr), @backingInt(actual.registers.cpsr));
    try writeWordDifference(writer, "decoded", .{}, expected.decoded, actual.decoded);
    try writeWordDifference(writer, "fetched", .{}, expected.fetched, actual.fetched);
    if (expected.next_fetch != actual.next_fetch) {
        try writer.print("    next fetch: expected {t}, found {t}\n", .{ expected.next_fetch, actual.next_fetch });
    }
}

fn writeWordDifference(writer: *std.Io.Writer, comptime name: []const u8, name_arguments: anytype, expected: u32, actual: u32) !void {
    if (expected == actual) return;
    try writer.print("    " ++ name ++ ": expected {x:0>8}, found {x:0>8}\n", name_arguments ++ .{ expected, actual });
}

const Cycle = struct {
    kind: enum(u32) { fetch, read, write },
    width: u32,
    address: u32,
    access: Cpu.Access,

    pub fn format(cycle: Cycle, writer: *std.Io.Writer) !void {
        try writer.print("{t} {d}-byte {t} at {x:0>8}", .{ cycle.access, cycle.width, cycle.kind, cycle.address });
    }
};

const transaction_size = 6 * 4;

const ReplayBus = struct {
    script: []const [transaction_size]u8,
    position: usize = 0,
    first_divergence: ?Divergence = null,

    const Divergence = struct {
        position: usize,
        expected: ?Cycle,
        actual: ?Cycle,
    };

    pub fn fetch(bus: *ReplayBus, comptime Word: type, address: u32, access: Cpu.Access) Word {
        return @truncate(bus.next(.{ .kind = .fetch, .width = @sizeOf(Word), .address = address, .access = access }));
    }

    fn next(bus: *ReplayBus, actual: Cycle) u32 {
        defer bus.position += 1;

        const expected = bus.expectedCycle();
        if (bus.first_divergence == null and !std.meta.eql(expected, @as(?Cycle, actual))) {
            bus.first_divergence = .{ .position = bus.position, .expected = expected, .actual = actual };
        }
        return if (expected == null) 0 else word(&bus.script[bus.position], 3);
    }

    fn expectedCycle(bus: *const ReplayBus) ?Cycle {
        if (bus.position >= bus.script.len) return null;

        const scripted = &bus.script[bus.position];
        return .{
            .kind = @fromBackingInt(word(scripted, 0)),
            .width = word(scripted, 1),
            .address = word(scripted, 2),
            .access = accessFromBits(word(scripted, 5)),
        };
    }

    fn divergence(bus: *const ReplayBus) ?Divergence {
        if (bus.first_divergence) |found| return found;
        if (bus.expectedCycle()) |unperformed| return .{ .position = bus.position, .expected = unperformed, .actual = null };
        return null;
    }
};

fn writeDivergence(writer: *std.Io.Writer, divergence: ReplayBus.Divergence) !void {
    try writer.print("    bus cycle {d}: expected ", .{divergence.position});
    if (divergence.expected) |expected| try writer.print("{f}", .{expected}) else try writer.writeAll("no cycle");
    try writer.writeAll(", found ");
    if (divergence.actual) |actual| try writer.print("{f}", .{actual}) else try writer.writeAll("no cycle");
    try writer.writeAll("\n");
}

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn stateWith(changes: []const struct { index: usize, value: u32 }) [state_size]u8 {
    var state: [state_size]u8 = @splat(0);
    for (changes) |change| std.mem.writeInt(u32, state[4 * change.index ..][0..4], change.value, .little);
    return state;
}

test "identical states have no differences" {
    const state = stateWith(&.{ .{ .index = 24, .value = 1 }, .{ .index = 31, .value = 0x13 } });

    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeStateDifferences(&writer, cpuFromState(&state), cpuFromState(&state));

    try expectEqualStrings("", writer.buffered());
}

test "a differing register is reported by its number and the mode that owns it" {
    const expected = stateWith(&.{.{ .index = 24, .value = 0x962763CC }});
    const actual = stateWith(&.{.{ .index = 24, .value = 0x6EF35A2B }});

    var buffer: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeStateDifferences(&writer, cpuFromState(&expected), cpuFromState(&actual));

    try expectEqualStrings("    r14 (supervisor): expected 962763cc, found 6ef35a2b\n", writer.buffered());
}

test "every kind of state difference is reported" {
    const expected = stateWith(&.{});
    const actual = stateWith(&.{
        .{ .index = 15, .value = 8 },
        .{ .index = 16, .value = 1 },
        .{ .index = 31, .value = 0x8000_0000 },
        .{ .index = 35, .value = 0x4000_0000 },
        .{ .index = 37, .value = 2 },
        .{ .index = 38, .value = 3 },
        .{ .index = 39, .value = 1 },
    });

    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeStateDifferences(&writer, cpuFromState(&expected), cpuFromState(&actual));

    try expectEqualStrings(
        \\    r15 (user): expected fffffffc, found 00000004
        \\    r8 (fiq): expected 00000000, found 00000001
        \\    SPSR (irq): expected 00000010, found 40000010
        \\    CPSR: expected 00000010, found 80000010
        \\    decoded: expected 00000000, found 00000002
        \\    fetched: expected 00000000, found 00000003
        \\    next fetch: expected nonsequential, found sequential
        \\
    , writer.buffered());
}

fn transaction(kind: u32, width: u32, address: u32, data: u32, access: u32) [transaction_size]u8 {
    var bytes: [transaction_size]u8 = undefined;
    for ([_]u32{ kind, width, address, data, 0, access }, 0..) |value, index| {
        std.mem.writeInt(u32, bytes[4 * index ..][0..4], value, .little);
    }
    return bytes;
}

const two_fetches = [_][transaction_size]u8{
    transaction(0, 4, 0x100, 0xAAAA_AAAA, 2),
    transaction(0, 4, 0x104, 0xBBBB_BBBB, 3),
};

test "cycles that follow the script are answered from it and leave no divergence" {
    var bus: ReplayBus = .{ .script = &two_fetches };

    try expectEqual(0xAAAA_AAAA, bus.fetch(u32, 0x100, .nonsequential));
    try expectEqual(0xBBBB_BBBB, bus.fetch(u32, 0x104, .sequential));
    try expectEqual(null, bus.divergence());
}

test "the first cycle that differs from the script is the divergence" {
    var bus: ReplayBus = .{ .script = &two_fetches };

    _ = bus.fetch(u32, 0x100, .sequential);
    _ = bus.fetch(u32, 0x108, .sequential);

    try expectEqual(ReplayBus.Divergence{
        .position = 0,
        .expected = .{ .kind = .fetch, .width = 4, .address = 0x100, .access = .nonsequential },
        .actual = .{ .kind = .fetch, .width = 4, .address = 0x100, .access = .sequential },
    }, bus.divergence());
}

test "a cycle diverges when its kind, width, or address is not the scripted one" {
    for ([_][transaction_size]u8{
        transaction(1, 4, 0x100, 0, 2),
        transaction(0, 2, 0x100, 0, 2),
        transaction(0, 4, 0x104, 0, 2),
    }) |scripted| {
        var bus: ReplayBus = .{ .script = &.{scripted} };
        _ = bus.fetch(u32, 0x100, .nonsequential);
        try expectEqual(0, bus.divergence().?.position);
    }
}

test "a cycle past the end of the script is the divergence and reads as zero" {
    var bus: ReplayBus = .{ .script = &two_fetches };

    _ = bus.fetch(u32, 0x100, .nonsequential);
    _ = bus.fetch(u32, 0x104, .sequential);
    try expectEqual(0, bus.fetch(u32, 0x108, .sequential));

    try expectEqual(ReplayBus.Divergence{
        .position = 2,
        .expected = null,
        .actual = .{ .kind = .fetch, .width = 4, .address = 0x108, .access = .sequential },
    }, bus.divergence());
}

test "a script left unfinished diverges at its first unperformed cycle" {
    var bus: ReplayBus = .{ .script = &two_fetches };

    _ = bus.fetch(u32, 0x100, .nonsequential);

    try expectEqual(ReplayBus.Divergence{
        .position = 1,
        .expected = .{ .kind = .fetch, .width = 4, .address = 0x104, .access = .sequential },
        .actual = null,
    }, bus.divergence());
}

test "a divergence is reported with the cycle expected and the cycle found" {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeDivergence(&writer, .{
        .position = 1,
        .expected = .{ .kind = .write, .width = 2, .address = 0x0300_0000, .access = .nonsequential },
        .actual = .{ .kind = .fetch, .width = 4, .address = 0x104, .access = .sequential },
    });
    try writeDivergence(&writer, .{ .position = 3, .expected = null, .actual = null });

    try expectEqualStrings(
        \\    bus cycle 1: expected nonsequential 2-byte write at 03000000, found sequential 4-byte fetch at 00000104
        \\    bus cycle 3: expected no cycle, found no cycle
        \\
    , writer.buffered());
}
