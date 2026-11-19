const std = @import("std");
const Cpu = @import("Cpu");
const ReplayBus = @import("ReplayBus.zig");

const skipped = [_][]const u8{
    "arm_bx",
    "arm_cdp",
    "arm_data_proc_immediate",
    "arm_data_proc_immediate_shift",
    "arm_data_proc_register_shift",
    "arm_ldm_stm",
    "arm_ldr_str_immediate_offset",
    "arm_ldr_str_register_offset",
    "arm_ldrh_strh",
    "arm_ldrsb_ldrsh",
    "arm_mcr_mrc",
    "arm_mrs",
    "arm_msr_imm",
    "arm_msr_reg",
    "arm_mul_mla",
    "arm_mull_mlal",
    "arm_stc_ldc",
    "arm_swi",
    "arm_swp",
    "thumb_add_cmp_mov_hi",
    "thumb_add_sp_or_pc",
    "thumb_add_sub",
    "thumb_add_sub_sp",
    "thumb_b",
    "thumb_bcc",
    "thumb_bl_blx_prefix",
    "thumb_bl_suffix",
    "thumb_bx",
    "thumb_data_proc",
    "thumb_ldm_stm",
    "thumb_ldr_pc_rel",
    "thumb_ldr_str_imm_offset",
    "thumb_ldr_str_reg_offset",
    "thumb_ldr_str_sp_rel",
    "thumb_ldrb_strb_imm_offset",
    "thumb_ldrh_strh_imm_offset",
    "thumb_ldrh_strh_reg_offset",
    "thumb_ldrsb_strb_reg_offset",
    "thumb_ldrsh_ldrsb_reg_offset",
    "thumb_lsl_lsr_asr",
    "thumb_mov_cmp_add_sub",
    "thumb_push_pop",
    "thumb_swi",
    "thumb_undefined_bcc",
};

const file_suffix = ".json.bin";

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const arguments = try init.minimal.args.toSlice(arena);

    var directory = try std.Io.Dir.cwd().openDir(io, arguments[1], .{ .iterate = true });
    defer directory.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var skipped_count: usize = 0;
    if (arguments.len > 2) {
        for (arguments[2..]) |name| try names.append(arena, name);
    } else {
        var entries = directory.iterate();
        while (try entries.next(io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, file_suffix)) continue;
            const name = entry.name[0 .. entry.name.len - file_suffix.len];
            if (isSkipped(name)) skipped_count += 1 else try names.append(arena, try arena.dupe(u8, name));
        }
        std.mem.sort([]const u8, names.items, {}, nameLessThan);
    }

    var buffer: [4096]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), io, &buffer);
    const writer = &stdout.interface;

    var failed_count: usize = 0;
    for (names.items) |name| {
        const file_name = try std.mem.concat(arena, u8, &.{ name, file_suffix });
        const bytes = directory.readFileAlloc(io, file_name, init.gpa, .unlimited) catch |err| {
            std.process.fatal("{s}: {t}", .{ file_name, err });
        };
        defer init.gpa.free(bytes);

        if (!try runFile(writer, name, bytes)) failed_count += 1;
        try writer.flush();
    }

    try writer.print("files: {d} passed, {d} failed, {d} skipped\n", .{ names.items.len - failed_count, failed_count, skipped_count });
    try writer.flush();
    return if (failed_count == 0) 0 else 1;
}

fn isSkipped(name: []const u8) bool {
    for (skipped) |skipped_name| {
        if (std.mem.eql(u8, name, skipped_name)) return true;
    }
    return false;
}

fn nameLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn word(bytes: []const u8, index: usize) u32 {
    return std.mem.readInt(u32, bytes[4 * index ..][0..4], .little);
}

const case_count_at = 1;
const first_case_at = 2;

fn runFile(writer: *std.Io.Writer, name: []const u8, bytes: []const u8) !bool {
    const case_count = word(bytes, case_count_at);
    var failed_count: usize = 0;
    var first_failure: ?struct {
        index: usize,
        case: Case,
        divergence: ?ReplayBus.Divergence,
        actual: Cpu,
    } = null;

    var remaining = bytes[4 * first_case_at ..];
    for (0..case_count) |index| {
        const case: Case = .{ .bytes = remaining[0..word(remaining, Case.size_at)] };
        remaining = remaining[case.bytes.len..];

        var cpu = case.initial();
        var bus: ReplayBus = .{ .script = case.script() };
        cpu.step(&bus);

        const divergence = bus.divergence();
        if (divergence == null and std.meta.eql(case.final(), cpu)) continue;

        failed_count += 1;
        if (first_failure == null) first_failure = .{ .index = index, .case = case, .divergence = divergence, .actual = cpu };
    }

    try writer.print("{s}: {d} passed", .{ name, case_count - failed_count });
    if (first_failure) |failure| {
        try writer.print(", {d} failed\n  test {d}, opcode {x:0>8} at {x:0>8}\n", .{
            failed_count, failure.index, failure.case.opcode(), failure.case.address(),
        });
        if (failure.divergence) |divergence| {
            try writer.print("    {f}\n", .{divergence});
        } else {
            try writeStateDifferences(writer, failure.case.final(), failure.actual);
        }
    } else {
        try writer.writeAll("\n");
    }
    return failed_count == 0;
}

const section_header_words = 2;

const Case = struct {
    bytes: []const u8,

    const size_at = 0;
    const initial_state_at = size_at + 1 + section_header_words;
    const final_state_at = initial_state_at + state_words + section_header_words;
    const transaction_count_at = final_state_at + state_words + section_header_words;
    const script_at = transaction_count_at + 1;
    const words_after_script = section_header_words + 2;

    fn initial(case: Case) Cpu {
        return cpuFromState(case.bytes[4 * initial_state_at ..][0 .. 4 * state_words]);
    }

    fn final(case: Case) Cpu {
        return cpuFromState(case.bytes[4 * final_state_at ..][0 .. 4 * state_words]);
    }

    fn script(case: Case) []align(1) const ReplayBus.Transaction {
        return std.mem.bytesAsSlice(ReplayBus.Transaction, case.bytes[4 * script_at .. case.bytes.len - 4 * words_after_script]);
    }

    fn opcode(case: Case) u32 {
        return word(case.bytes, case.bytes.len / 4 - 2);
    }

    fn address(case: Case) u32 {
        return word(case.bytes, case.bytes.len / 4 - 1);
    }
};

const state_words = 40;
const cpsr_at = 31;
const decoded_at = 37;
const fetched_at = 38;
const next_fetch_at = 39;

const exception_banks = .{
    .{ .mode = .fiq, .first_register = 8, .registers_at = 16, .spsr_at = 32 },
    .{ .mode = .supervisor, .first_register = 13, .registers_at = 23, .spsr_at = 33 },
    .{ .mode = .abort, .first_register = 13, .registers_at = 25, .spsr_at = 34 },
    .{ .mode = .irq, .first_register = 13, .registers_at = 27, .spsr_at = 35 },
    .{ .mode = .undefined, .first_register = 13, .registers_at = 29, .spsr_at = 36 },
};

fn cpuFromState(state: *const [4 * state_words]u8) Cpu {
    var cpu: Cpu = .{
        .registers = .power_on,
        .decoded = word(state, decoded_at),
        .fetched = word(state, fetched_at),
        .next_fetch = ReplayBus.accessFromBits(word(state, next_fetch_at)),
    };

    for (0..15) |number| cpu.registers.writeUser(@intCast(number), word(state, number));
    cpu.registers.writeUser(15, word(state, 15) -% 4);

    inline for (exception_banks) |bank| {
        cpu.registers.cpsr.mode = bank.mode;
        for (bank.first_register..15, bank.registers_at..) |number, at| {
            cpu.registers.write(@intCast(number), word(state, at));
        }
        cpu.registers.writeSpsr(.fromWord(word(state, bank.spsr_at)));
    }

    cpu.registers.cpsr = .fromWord(word(state, cpsr_at));
    return cpu;
}

fn writeStateDifferences(writer: *std.Io.Writer, expected: Cpu, actual: Cpu) !void {
    for (0..16) |index| {
        const number: u4 = @intCast(index);
        try writeWordDifference(writer, "r{d} (user)", .{number}, expected.registers.readUser(number), actual.registers.readUser(number));
    }

    var expected_registers = expected.registers;
    var actual_registers = actual.registers;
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

const expectEqualStrings = std.testing.expectEqualStrings;

test {
    _ = ReplayBus;
}

fn stateWith(changes: []const struct { index: usize, value: u32 }) [4 * state_words]u8 {
    var state: [4 * state_words]u8 = @splat(0);
    for (changes) |change| std.mem.writeInt(u32, state[4 * change.index ..][0..4], change.value, .little);
    return state;
}

test "identical states have no differences" {
    const state = stateWith(&.{ .{ .index = 24, .value = 1 }, .{ .index = cpsr_at, .value = 0x13 } });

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
        .{ .index = cpsr_at, .value = 0x8000_0000 },
        .{ .index = 35, .value = 0x4000_0000 },
        .{ .index = decoded_at, .value = 2 },
        .{ .index = fetched_at, .value = 3 },
        .{ .index = next_fetch_at, .value = 1 },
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
