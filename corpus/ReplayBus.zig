const std = @import("std");
const Cpu = @import("zba").Cpu;
const ReplayBus = @This();

script: []const Transaction,
position: usize = 0,
first_divergence: ?Divergence = null,
last_cycle_was_internal: bool = false,

pub const Transaction = [@typeInfo(Field).@"enum".field_names.len * 4]u8;

const Field = enum(usize) { kind, width, address, data, cycle, access };

fn field(scripted: *const Transaction, which: Field) u32 {
    return std.mem.readInt(u32, scripted[4 * @backingInt(which) ..][0..4], .little);
}

pub fn accessFromBits(bits: u32) Cpu.Access {
    return if (bits & 1 != 0) .sequential else .nonsequential;
}

pub const Cycle = struct {
    kind: enum(u32) { fetch, read, write },
    width: u32,
    address: u32,
    access: Cpu.Access,
    written: ?u32 = null,

    pub fn format(cycle: Cycle, writer: *std.Io.Writer) !void {
        try writer.print("{t} {d}-byte {t} at {x:0>8}", .{ cycle.access, cycle.width, cycle.kind, cycle.address });
        if (cycle.written) |written| try writer.print(" of {x:0>8}", .{written});
    }
};

pub const Divergence = struct {
    position: usize,
    expected: ?Cycle,
    actual: ?Cycle,

    pub fn format(found: Divergence, writer: *std.Io.Writer) !void {
        try writer.print("bus cycle {d}: expected ", .{found.position});
        if (found.expected) |expected| try writer.print("{f}", .{expected}) else try writer.writeAll("no cycle");
        try writer.writeAll(", found ");
        if (found.actual) |actual| try writer.print("{f}", .{actual}) else try writer.writeAll("no cycle");
    }
};

pub fn fetch(bus: *ReplayBus, comptime Word: type, address: u32, access: Cpu.Access) Word {
    const aligned = address & ~@as(u32, @sizeOf(Word) - 1);
    return @truncate(bus.next(.{ .kind = .fetch, .width = @sizeOf(Word), .address = aligned, .access = access }));
}

pub fn read(bus: *ReplayBus, comptime Data: type, address: u32, access: Cpu.Access) Data {
    return @truncate(bus.next(.{ .kind = .read, .width = @sizeOf(Data), .address = address, .access = access }));
}

pub fn write(bus: *ReplayBus, comptime Data: type, address: u32, access: Cpu.Access, value: Data) void {
    _ = bus.next(.{ .kind = .write, .width = @sizeOf(Data), .address = address, .access = access, .written = value });
}

pub fn lock(_: *ReplayBus) void {}

pub fn unlock(_: *ReplayBus) void {}

pub fn internal(bus: *ReplayBus) void {
    bus.last_cycle_was_internal = true;
}

pub fn interruptRequested(_: *const ReplayBus) bool {
    return false;
}

fn next(bus: *ReplayBus, actual: Cycle) u32 {
    defer bus.position += 1;
    bus.last_cycle_was_internal = false;

    const expected = bus.expectedCycle();
    if (bus.first_divergence == null and !std.meta.eql(expected, @as(?Cycle, actual))) {
        bus.first_divergence = .{ .position = bus.position, .expected = expected, .actual = actual };
    }
    return if (expected == null) 0 else field(&bus.script[bus.position], .data);
}

fn expectedCycle(bus: *const ReplayBus) ?Cycle {
    if (bus.position >= bus.script.len) return null;

    const scripted = &bus.script[bus.position];
    const kind: @FieldType(Cycle, "kind") = @fromBackingInt(field(scripted, .kind));
    return .{
        .kind = kind,
        .width = field(scripted, .width),
        .address = field(scripted, .address),
        .access = accessFromBits(field(scripted, .access)),
        .written = if (kind == .write) field(scripted, .data) else null,
    };
}

pub fn divergence(bus: *const ReplayBus) ?Divergence {
    if (bus.first_divergence) |found| return found;
    if (bus.expectedCycle()) |unperformed| return .{ .position = bus.position, .expected = unperformed, .actual = null };
    return null;
}

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn transaction(kind: u32, width: u32, address: u32, data: u32, access: u32) Transaction {
    var bytes: Transaction = undefined;
    for ([_]u32{ kind, width, address, data, 0, access }, 0..) |value, index| {
        std.mem.writeInt(u32, bytes[4 * index ..][0..4], value, .little);
    }
    return bytes;
}

const two_fetches = [_]Transaction{
    transaction(0, 4, 0x100, 0xAAAA_AAAA, 2),
    transaction(0, 4, 0x104, 0xBBBB_BBBB, 3),
};

test "cycles that follow the script are answered from it and leave no divergence" {
    var bus: ReplayBus = .{ .script = &two_fetches };

    try expectEqual(0xAAAA_AAAA, bus.fetch(u32, 0x100, .nonsequential));
    try expectEqual(0xBBBB_BBBB, bus.fetch(u32, 0x104, .sequential));
    try expectEqual(null, bus.divergence());
}

test "a fetch is compared at the address aligned to its width, as the corpus records it" {
    var bus: ReplayBus = .{ .script = &two_fetches };

    try expectEqual(0xAAAA_AAAA, bus.fetch(u32, 0x103, .nonsequential));
    try expectEqual(0xBBBB, bus.fetch(u16, 0x105, .sequential));
    try expectEqual(Divergence{
        .position = 1,
        .expected = .{ .kind = .fetch, .width = 4, .address = 0x104, .access = .sequential },
        .actual = .{ .kind = .fetch, .width = 2, .address = 0x104, .access = .sequential },
    }, bus.divergence().?);
}

test "an internal cycle is not scripted, and is the last cycle only until the next scripted one" {
    var bus: ReplayBus = .{ .script = &two_fetches };

    _ = bus.fetch(u32, 0x100, .nonsequential);
    try expectEqual(false, bus.last_cycle_was_internal);

    bus.internal();
    try expectEqual(true, bus.last_cycle_was_internal);

    try expectEqual(0xBBBB_BBBB, bus.fetch(u32, 0x104, .sequential));
    try expectEqual(false, bus.last_cycle_was_internal);
    try expectEqual(null, bus.divergence());
}

test "the first cycle that differs from the script is the divergence" {
    var bus: ReplayBus = .{ .script = &two_fetches };

    _ = bus.fetch(u32, 0x100, .sequential);
    _ = bus.fetch(u32, 0x108, .sequential);

    try expectEqual(Divergence{
        .position = 0,
        .expected = .{ .kind = .fetch, .width = 4, .address = 0x100, .access = .nonsequential },
        .actual = .{ .kind = .fetch, .width = 4, .address = 0x100, .access = .sequential },
    }, bus.divergence());
}

test "a cycle diverges when its kind, width, or address is not the scripted one" {
    for ([_]Transaction{
        transaction(1, 4, 0x100, 0, 2),
        transaction(0, 2, 0x100, 0, 2),
        transaction(0, 4, 0x104, 0, 2),
    }) |scripted| {
        var bus: ReplayBus = .{ .script = &.{scripted} };
        _ = bus.fetch(u32, 0x100, .nonsequential);
        try expectEqual(0, bus.divergence().?.position);
    }
}

const load_then_store = [_]Transaction{
    transaction(1, 1, 0x0300_0001, 0xFFFF_FF80, 0),
    transaction(2, 2, 0x0300_0002, 0x0000_BEEF, 0),
};

test "a read is answered from the script, truncated to its width" {
    var bus: ReplayBus = .{ .script = &load_then_store };

    try expectEqual(0x80, bus.read(u8, 0x0300_0001, .nonsequential));
    bus.write(u16, 0x0300_0002, .nonsequential, 0xBEEF);
    try expectEqual(null, bus.divergence());
}

test "a write diverges when its data is not the scripted data" {
    var bus: ReplayBus = .{ .script = &load_then_store };

    _ = bus.read(u8, 0x0300_0001, .nonsequential);
    bus.write(u16, 0x0300_0002, .nonsequential, 0xBEEE);

    try expectEqual(Divergence{
        .position = 1,
        .expected = .{ .kind = .write, .width = 2, .address = 0x0300_0002, .access = .nonsequential, .written = 0xBEEF },
        .actual = .{ .kind = .write, .width = 2, .address = 0x0300_0002, .access = .nonsequential, .written = 0xBEEE },
    }, bus.divergence());
}

test "a cycle past the end of the script is the divergence and reads as zero" {
    var bus: ReplayBus = .{ .script = &two_fetches };

    _ = bus.fetch(u32, 0x100, .nonsequential);
    _ = bus.fetch(u32, 0x104, .sequential);
    try expectEqual(0, bus.fetch(u32, 0x108, .sequential));

    try expectEqual(Divergence{
        .position = 2,
        .expected = null,
        .actual = .{ .kind = .fetch, .width = 4, .address = 0x108, .access = .sequential },
    }, bus.divergence());
}

test "a script left unfinished diverges at its first unperformed cycle" {
    var bus: ReplayBus = .{ .script = &two_fetches };

    _ = bus.fetch(u32, 0x100, .nonsequential);

    try expectEqual(Divergence{
        .position = 1,
        .expected = .{ .kind = .fetch, .width = 4, .address = 0x104, .access = .sequential },
        .actual = null,
    }, bus.divergence());
}

test "a divergence is reported with the cycle expected and the cycle found" {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writer.print("{f}\n{f}\n", .{
        Divergence{
            .position = 1,
            .expected = .{ .kind = .write, .width = 2, .address = 0x0300_0000, .access = .nonsequential, .written = 0xBEEF },
            .actual = .{ .kind = .fetch, .width = 4, .address = 0x104, .access = .sequential },
        },
        Divergence{ .position = 3, .expected = null, .actual = null },
    });

    try expectEqualStrings(
        \\bus cycle 1: expected nonsequential 2-byte write at 03000000 of 0000beef, found sequential 4-byte fetch at 00000104
        \\bus cycle 3: expected no cycle, found no cycle
        \\
    , writer.buffered());
}
