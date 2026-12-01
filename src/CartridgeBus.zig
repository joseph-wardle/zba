const std = @import("std");
const Access = @import("Cpu.zig").Access;
const CartridgeBus = @This();

wait_control: WaitControl,
cpu_holds: u8,
burst: Burst,
continues_at: u32,

pub const Kind = enum { opcode, data };

const Burst = union(enum) {
    none,
    data: u32,
    opcodes: u32,
    prefetched: Prefetch,
};

const Prefetch = struct {
    head: u32,
    reading: u32,
    elapsed: u8,
    stopped: bool,

    fn bytesHeld(prefetch: Prefetch) u32 {
        return prefetch.reading - prefetch.head;
    }
};

// GBATEK, "GBA System Control", WAITCNT.
const WaitControl = packed struct(u16) {
    save_memory: u2,
    rom_0: RomWaits,
    rom_1: RomWaits,
    rom_2: RomWaits,
    clock_output: u2,
    unused: u1,
    prefetch_enabled: bool,
    cartridge_is_cgb: bool,

    const RomWaits = packed struct(u3) { first_access: u2, second_access: u1 };
};

const rom_start = 0x0800_0000;
const rom_range_size = 32 * 1024 * 1024;
const rom_burst_size = 128 * 1024;
const prefetch_capacity = 8 * @sizeOf(u16);
const save_memory_start = 0x0E00_0000;
const first_access_cycles = [4]u8{ 5, 4, 3, 9 };
const second_access_cycles = [3][2]u8{ .{ 3, 2 }, .{ 5, 2 }, .{ 9, 2 } };

pub fn powerOn() CartridgeBus {
    return .{ .wait_control = @fromBackingInt(0), .cpu_holds = 0, .burst = .none, .continues_at = rom_start };
}

pub fn waitControl(bus: *const CartridgeBus) u16 {
    return @backingInt(bus.wait_control);
}

pub fn writeWaitControl(bus: *CartridgeBus, value: u16, mask: u16) void {
    bus.wait_control = @fromBackingInt((bus.waitControl() & ~mask) | (value & mask));
    bus.wait_control.unused = 0;
    bus.wait_control.cartridge_is_cgb = false;
}

// GBATEK, "GBA GamePak Prefetch"; alyosha-tas gba-tests, prefetcher.
pub fn begin(bus: *CartridgeBus, kind: Kind, comptime Data: type, address: u32, access: Access) u8 {
    const cycles = bus.waitForPrefetched(kind, Data, address) orelse driven: {
        const interrupted_read_cycles = bus.dropPrefetcher();
        break :driven interrupted_read_cycles + bus.drive(kind, Data, address, access);
    };
    bus.cpu_holds = cycles;
    return cycles;
}

// NBA hw-test, dma/burst-into-tears.
pub fn answeredFrom(bus: *const CartridgeBus, comptime Data: type) u32 {
    return bus.continues_at - @sizeOf(Data);
}

// NBA hw-test, bus/128kb-boundary.
pub fn keepDataBurst(bus: *CartridgeBus, cycles: u8) void {
    if (bus.burst == .data) bus.cpu_holds = cycles;
}

pub fn tick(bus: *CartridgeBus) void {
    if (bus.cpu_holds > 0) {
        bus.cpu_holds -= 1;
        return;
    }
    switch (bus.burst) {
        .none => {},
        .data => bus.burst = .none,
        .opcodes => |next| if (bus.wait_control.prefetch_enabled) {
            var prefetch: Prefetch = .{ .head = next, .reading = next, .elapsed = 0, .stopped = false };
            bus.advance(&prefetch);
            bus.burst = .{ .prefetched = prefetch };
        } else {
            bus.burst = .none;
        },
        .prefetched => |*prefetch| bus.advance(prefetch),
    }
}

fn waitForPrefetched(bus: *CartridgeBus, kind: Kind, comptime Word: type, address: u32) ?u8 {
    if (kind != .opcode or bus.burst != .prefetched) return null;
    var prefetch = bus.burst.prefetched;
    if (address != prefetch.head) return null;

    bus.advance(&prefetch);
    var cycles: u8 = 1;
    while (prefetch.bytesHeld() < @sizeOf(Word)) : (cycles += 1) {
        if (prefetch.stopped or prefetch.reading % rom_burst_size == 0) return null;
        bus.advance(&prefetch);
    }
    prefetch.head += @sizeOf(Word);
    bus.continues_at = prefetch.head;
    bus.burst = .{ .prefetched = prefetch };
    return cycles;
}

fn advance(bus: *const CartridgeBus, prefetch: *Prefetch) void {
    if (prefetch.stopped) return;
    if (prefetch.elapsed == 0 and (prefetch.bytesHeld() == prefetch_capacity or !bus.wait_control.prefetch_enabled)) {
        prefetch.stopped = true;
        return;
    }
    prefetch.elapsed += 1;
    if (prefetch.elapsed < bus.prefetchReadCycles(prefetch.*)) return;
    prefetch.elapsed = 0;
    if (prefetch.reading % rom_burst_size != 0) prefetch.reading += 2;
}

fn dropPrefetcher(bus: *CartridgeBus) u8 {
    const prefetch = switch (bus.burst) {
        .prefetched => |prefetch| prefetch,
        else => return 0,
    };
    bus.burst = .none;
    return @intFromBool(prefetch.elapsed + 1 == bus.prefetchReadCycles(prefetch));
}

fn prefetchReadCycles(bus: *const CartridgeBus, prefetch: Prefetch) u8 {
    const previous_halfword = prefetch.reading - @sizeOf(u16);
    return bus.sequentialCycles(previous_halfword);
}

fn drive(bus: *CartridgeBus, kind: Kind, comptime Data: type, address: u32, access: Access) u8 {
    const aligned = address & ~@as(u32, @sizeOf(Data) - 1);
    if (aligned >= save_memory_start) {
        bus.burst = .none;
        return first_access_cycles[bus.wait_control.save_memory];
    }
    const continues_burst = access == .sequential and switch (bus.burst) {
        .none => false,
        .data, .opcodes => |next| next % rom_burst_size != 0,
        .prefetched => unreachable,
    };
    if (!continues_burst) bus.continues_at = aligned;
    bus.continues_at += @sizeOf(Data);
    const next = aligned + @sizeOf(Data);
    bus.burst = switch (kind) {
        .data => .{ .data = next },
        .opcode => .{ .opcodes = next },
    };
    return bus.romCycles(Data, aligned, continues_burst);
}

fn romWaits(bus: *const CartridgeBus, address: u32) WaitControl.RomWaits {
    return switch ((address - rom_start) / rom_range_size) {
        0 => bus.wait_control.rom_0,
        1 => bus.wait_control.rom_1,
        else => bus.wait_control.rom_2,
    };
}

fn sequentialCycles(bus: *const CartridgeBus, address: u32) u8 {
    return second_access_cycles[(address - rom_start) / rom_range_size][bus.romWaits(address).second_access];
}

// GBATEK, "GBA Memory Map" and "GBA System Control".
fn romCycles(bus: *const CartridgeBus, comptime Data: type, aligned: u32, continues_burst: bool) u8 {
    const sequential_cycles = bus.sequentialCycles(aligned);
    const opening_cycles = if (continues_burst) sequential_cycles else first_access_cycles[bus.romWaits(aligned).first_access];
    return if (Data == u32) opening_cycles + sequential_cycles else opening_cycles;
}

const expectEqual = std.testing.expectEqual;

fn pass(bus: *CartridgeBus, cycles: usize) void {
    for (0..cycles) |_| bus.tick();
}

fn perform(bus: *CartridgeBus, kind: Kind, comptime Data: type, address: u32, access: Access) u8 {
    const cycles = bus.begin(kind, Data, address, access);
    pass(bus, cycles);
    return cycles;
}

fn fetch(bus: *CartridgeBus, comptime Word: type, address: u32, access: Access) u8 {
    return perform(bus, .opcode, Word, address, access);
}

fn prefetchingAtFourAndTwoCycles() CartridgeBus {
    var bus: CartridgeBus = .powerOn();
    bus.writeWaitControl(0x4014, 0xFFFF);
    return bus;
}

test "power-on leaves the wait-control register zero and no burst to continue" {
    var bus: CartridgeBus = .powerOn();

    try expectEqual(0, bus.waitControl());
    try expectEqual(5, perform(&bus, .data, u16, 0x0800_0002, .sequential));
}

test "the wait-control register keeps its documented bits, in the lanes of the mask" {
    var bus: CartridgeBus = .powerOn();

    bus.writeWaitControl(0xFFFF, 0xFF00);
    try expectEqual(0x5F00, bus.waitControl());

    bus.writeWaitControl(0x00AB, 0x00FF);
    try expectEqual(0x5FAB, bus.waitControl());
}

const rom_ranges = [_]u32{ 0x0800_0000, 0x0A00_0000, 0x0C00_0000 };
const slow_second_access_cycles = [_]u8{ 3, 5, 9 };

// GBATEK, "GBA System Control".
test "the wait-control register sets each ROM range's first-access time at every width" {
    for (rom_ranges, 0..) |range, index| {
        for ([_]u8{ 5, 4, 3, 9 }, 0..) |cycles, setting| {
            var bus: CartridgeBus = .powerOn();
            bus.writeWaitControl(@intCast(setting << @intCast(2 + 3 * index)), 0xFFFF);

            for (rom_ranges, slow_second_access_cycles) |probed, second| {
                const first = if (probed == range) cycles else 5;
                try expectEqual(.{ first, first, first + second }, .{
                    perform(&bus, .data, u8, probed, .nonsequential),
                    perform(&bus, .data, u16, probed, .nonsequential),
                    perform(&bus, .data, u32, probed, .nonsequential),
                });
            }
        }
    }
}

// GBATEK, "GBA System Control".
test "the wait-control register sets each ROM range's second-access time at every width" {
    for (rom_ranges, slow_second_access_cycles, 0..) |range, slow, index| {
        const fast_bit = @as(u16, 0x0010) << @intCast(3 * index);
        for ([_]u16{ 0, ~fast_bit }) |others| {
            for ([_]bool{ false, true }) |fast| {
                var bus: CartridgeBus = .powerOn();
                bus.writeWaitControl(if (fast) others | fast_bit else others, 0xFFFF);
                const second: u8 = if (fast) 2 else slow;

                _ = perform(&bus, .data, u16, range, .nonsequential);
                try expectEqual(.{ second, second, 2 * second }, .{
                    perform(&bus, .data, u8, range + 2, .sequential),
                    perform(&bus, .data, u16, range + 4, .sequential),
                    perform(&bus, .data, u32, range + 8, .sequential),
                });
            }
        }
    }
}

// GBATEK, "GBA System Control".
test "the wait-control register sets the save memory access time" {
    for ([_]u8{ 5, 4, 3, 9 }, 0..) |cycles, setting| {
        var bus: CartridgeBus = .powerOn();
        bus.writeWaitControl(@intCast(setting), 0xFFFF);

        try expectEqual(cycles, perform(&bus, .data, u8, 0x0E00_0000, .nonsequential));
    }
}

test "a burst lasts while the CPU holds the bus and ends on the first idle cycle" {
    var bus: CartridgeBus = .powerOn();

    try expectEqual(5, perform(&bus, .data, u16, 0x0800_0000, .nonsequential));
    try expectEqual(Burst{ .data = 0x0800_0002 }, bus.burst);
    try expectEqual(3, perform(&bus, .data, u16, 0x0800_0002, .sequential));

    pass(&bus, 1);
    try expectEqual(.none, bus.burst);
    try expectEqual(5, perform(&bus, .data, u16, 0x0800_0004, .sequential));
}

test "an opcode fetch leaves a burst at the address after it, which a data access continues" {
    var bus: CartridgeBus = .powerOn();

    _ = fetch(&bus, u32, 0x0800_0000, .nonsequential);
    try expectEqual(Burst{ .opcodes = 0x0800_0004 }, bus.burst);
    try expectEqual(3, perform(&bus, .data, u16, 0x0800_0100, .sequential));
}

test "a save memory access ends a burst" {
    var bus: CartridgeBus = .powerOn();

    _ = perform(&bus, .data, u16, 0x0800_0000, .nonsequential);
    _ = perform(&bus, .data, u8, 0x0E00_0000, .nonsequential);

    try expectEqual(.none, bus.burst);
    try expectEqual(5, perform(&bus, .data, u16, 0x0800_0002, .sequential));
}

// NBA hw-test, bus/128kb-boundary.
test "the access after one that ends at a 128 KB block is nonsequential, wherever either is" {
    var bus: CartridgeBus = .powerOn();

    _ = perform(&bus, .data, u16, 0x0801_FFFE, .nonsequential);
    try expectEqual(5, perform(&bus, .data, u16, 0x0801_FFFE, .sequential));
    try expectEqual(5, perform(&bus, .data, u16, 0x0802_0000, .sequential));
    try expectEqual(3, perform(&bus, .data, u16, 0x0802_0002, .sequential));

    _ = perform(&bus, .data, u16, 0x0802_0002, .nonsequential);
    try expectEqual(3, perform(&bus, .data, u16, 0x0802_0000, .sequential));
    try expectEqual(3, perform(&bus, .data, u16, 0x0801_FFFE, .sequential));
    try expectEqual(5, perform(&bus, .data, u16, 0x0801_FFFC, .sequential));
}

// NBA hw-test, bus/128kb-boundary.
test "a data burst kept through an access elsewhere ends on the first idle cycle after it" {
    var bus: CartridgeBus = .powerOn();
    _ = perform(&bus, .data, u16, 0x0800_0000, .nonsequential);

    bus.keepDataBurst(3);
    pass(&bus, 3);
    try expectEqual(3, perform(&bus, .data, u16, 0x0800_0002, .sequential));

    bus.keepDataBurst(1);
    pass(&bus, 2);
    try expectEqual(5, perform(&bus, .data, u16, 0x0800_0004, .sequential));
}

test "an access elsewhere keeps no opcode burst from the prefetcher" {
    var bus = prefetchingAtFourAndTwoCycles();
    _ = fetch(&bus, u16, 0x0800_0000, .nonsequential);

    bus.keepDataBurst(1);
    pass(&bus, 1);

    try expectEqual(Burst{ .prefetched = .{ .head = 0x0800_0002, .reading = 0x0800_0002, .elapsed = 1, .stopped = false } }, bus.burst);
}

// NBA hw-test, dma/burst-into-tears.
test "a nonsequential ROM access is answered from its address, and a sequential one from where the burst has reached" {
    var bus: CartridgeBus = .powerOn();

    _ = perform(&bus, .data, u16, 0x0800_0100, .nonsequential);
    try expectEqual(0x0800_0100, bus.answeredFrom(u16));
    _ = perform(&bus, .data, u16, 0x0800_0100, .sequential);
    try expectEqual(0x0800_0102, bus.answeredFrom(u16));
    _ = perform(&bus, .data, u16, 0x0800_00FE, .sequential);
    try expectEqual(0x0800_0104, bus.answeredFrom(u16));

    _ = perform(&bus, .data, u32, 0x0800_0203, .nonsequential);
    try expectEqual(0x0800_0200, bus.answeredFrom(u32));
    _ = perform(&bus, .data, u32, 0x0800_0200, .sequential);
    try expectEqual(0x0800_0204, bus.answeredFrom(u32));
}

test "an access forced nonsequential by a 128 KB block is answered from its address" {
    var bus: CartridgeBus = .powerOn();
    _ = perform(&bus, .data, u16, 0x0801_FFFE, .nonsequential);

    _ = perform(&bus, .data, u16, 0x0800_0100, .sequential);

    try expectEqual(0x0800_0100, bus.answeredFrom(u16));
}

test "a fetch served by the prefetcher is answered from its address" {
    var bus = prefetchingAtFourAndTwoCycles();
    _ = fetch(&bus, u16, 0x0800_0000, .nonsequential);
    pass(&bus, 4);

    _ = fetch(&bus, u16, 0x0800_0002, .sequential);
    try expectEqual(0x0800_0002, bus.answeredFrom(u16));
    _ = fetch(&bus, u16, 0x0800_0004, .sequential);
    try expectEqual(0x0800_0004, bus.answeredFrom(u16));
}

test "an access is timed at its address aligned to its width" {
    var bus: CartridgeBus = .powerOn();

    _ = fetch(&bus, u32, 0x0801_FFFB, .nonsequential);
    try expectEqual(Burst{ .opcodes = 0x0801_FFFC }, bus.burst);
    try expectEqual(3 + 3, fetch(&bus, u32, 0x0801_FFFF, .sequential));
    try expectEqual(5, perform(&bus, .data, u16, 0x0802_0001, .sequential));
}

test "with prefetch disabled, an idle cycle ends an opcode burst" {
    var bus: CartridgeBus = .powerOn();

    _ = fetch(&bus, u16, 0x0800_0000, .nonsequential);
    pass(&bus, 1);

    try expectEqual(.none, bus.burst);
    try expectEqual(5, fetch(&bus, u16, 0x0800_0002, .sequential));
}

test "with prefetch enabled, opcode fetches with no idle cycle between them stay the CPU's own burst" {
    var bus = prefetchingAtFourAndTwoCycles();

    try expectEqual(4, fetch(&bus, u16, 0x0800_0000, .nonsequential));
    try expectEqual(2, fetch(&bus, u16, 0x0800_0002, .sequential));
    try expectEqual(Burst{ .opcodes = 0x0800_0004 }, bus.burst);
}

test "the first idle cycle hands an opcode burst to the prefetcher, which reads a halfword every sequential time" {
    var bus = prefetchingAtFourAndTwoCycles();
    _ = fetch(&bus, u16, 0x0800_0000, .nonsequential);

    pass(&bus, 1);
    try expectEqual(Burst{ .prefetched = .{ .head = 0x0800_0002, .reading = 0x0800_0002, .elapsed = 1, .stopped = false } }, bus.burst);
    pass(&bus, 1);
    try expectEqual(Burst{ .prefetched = .{ .head = 0x0800_0002, .reading = 0x0800_0004, .elapsed = 0, .stopped = false } }, bus.burst);
    pass(&bus, 4);
    try expectEqual(Burst{ .prefetched = .{ .head = 0x0800_0002, .reading = 0x0800_0008, .elapsed = 0, .stopped = false } }, bus.burst);
}

test "the prefetcher reads at the sequential time of the range it is reading" {
    var bus: CartridgeBus = .powerOn();
    bus.writeWaitControl(0x4000, 0xFFFF);
    _ = fetch(&bus, u16, 0x0A00_0000, .nonsequential);

    pass(&bus, 4);
    try expectEqual(0, bus.burst.prefetched.bytesHeld());
    pass(&bus, 1);
    try expectEqual(2, bus.burst.prefetched.bytesHeld());
}

test "a fetch at the head of a prefetched burst takes one cycle when its halfwords are held, and the prefetcher reads on" {
    var bus = prefetchingAtFourAndTwoCycles();
    _ = fetch(&bus, u16, 0x0800_0000, .nonsequential);
    pass(&bus, 4);

    try expectEqual(1, fetch(&bus, u16, 0x0800_0002, .sequential));
    try expectEqual(Burst{ .prefetched = .{ .head = 0x0800_0004, .reading = 0x0800_0006, .elapsed = 1, .stopped = false } }, bus.burst);
}

test "a fetch at the head of a prefetched burst waits for the halfwords still being read" {
    var thumb = prefetchingAtFourAndTwoCycles();
    _ = fetch(&thumb, u16, 0x0800_0000, .nonsequential);
    pass(&thumb, 1);
    try expectEqual(1, fetch(&thumb, u16, 0x0800_0002, .sequential));
    try expectEqual(2, fetch(&thumb, u16, 0x0800_0004, .sequential));

    var arm = prefetchingAtFourAndTwoCycles();
    _ = fetch(&arm, u32, 0x0800_0000, .nonsequential);
    pass(&arm, 1);
    try expectEqual(3, fetch(&arm, u32, 0x0800_0004, .sequential));
    try expectEqual(Burst{ .prefetched = .{ .head = 0x0800_0008, .reading = 0x0800_0008, .elapsed = 0, .stopped = false } }, arm.burst);
}

// alyosha-tas gba-tests, prefetcher/prefetcher_branch_thumb_3 and _4.
test "a fetch at the head of a prefetched burst is served whatever access the CPU claims" {
    var bus = prefetchingAtFourAndTwoCycles();
    _ = fetch(&bus, u16, 0x0800_0000, .nonsequential);
    pass(&bus, 1);

    try expectEqual(1, fetch(&bus, u16, 0x0800_0002, .nonsequential));
}

// alyosha-tas gba-tests, prefetcher/prefetcher_branch_thumb; a sequential claim, prefetcher_branch_thumb_arm_3.
test "an opcode fetch away from the head drops the prefetcher: nonsequential, and a cycle more in the last cycle of a read" {
    for ([_]struct { idle: usize, cycles: u8 }{
        .{ .idle = 1, .cycles = 4 + 1 },
        .{ .idle = 2, .cycles = 4 },
        .{ .idle = 3, .cycles = 4 + 1 },
    }) |row| {
        var bus = prefetchingAtFourAndTwoCycles();
        _ = fetch(&bus, u16, 0x0800_0000, .nonsequential);
        pass(&bus, row.idle);

        try expectEqual(row.cycles, fetch(&bus, u16, 0x0800_0100, .sequential));
        try expectEqual(Burst{ .opcodes = 0x0800_0102 }, bus.burst);
    }
}

// alyosha-tas gba-tests, prefetcher/prefetcher_full_arm_2.
test "a data access to ROM drops the prefetcher with the same extra cycle and hands it nothing afterwards" {
    for ([_]struct { idle: usize, cycles: u8 }{
        .{ .idle = 1, .cycles = 4 + 1 },
        .{ .idle = 2, .cycles = 4 },
    }) |row| {
        var bus = prefetchingAtFourAndTwoCycles();
        _ = fetch(&bus, u16, 0x0800_0000, .nonsequential);
        pass(&bus, row.idle);

        try expectEqual(row.cycles, perform(&bus, .data, u16, 0x0800_0100, .sequential));
        try expectEqual(Burst{ .data = 0x0800_0102 }, bus.burst);
        pass(&bus, 1);
        try expectEqual(.none, bus.burst);
    }
}

test "the extra cycle is for the last cycle of a read, not for any cycle after its first" {
    for ([_]struct { idle: usize, cycles: u8 }{
        .{ .idle = 1, .cycles = 5 },
        .{ .idle = 2, .cycles = 5 + 1 },
        .{ .idle = 3, .cycles = 5 },
    }) |row| {
        var bus: CartridgeBus = .powerOn();
        bus.writeWaitControl(0x4000, 0xFFFF);
        _ = fetch(&bus, u16, 0x0800_0000, .nonsequential);
        pass(&bus, row.idle);

        try expectEqual(row.cycles, fetch(&bus, u16, 0x0800_0100, .sequential));
    }
}

test "a save memory access drops the prefetcher as a ROM data access does" {
    var bus = prefetchingAtFourAndTwoCycles();
    _ = fetch(&bus, u16, 0x0800_0000, .nonsequential);
    pass(&bus, 1);

    try expectEqual(5 + 1, perform(&bus, .data, u8, 0x0E00_0000, .nonsequential));
    try expectEqual(.none, bus.burst);
}

test "a data access to ROM continues the CPU's own opcode burst, with no extra cycle" {
    var bus = prefetchingAtFourAndTwoCycles();
    _ = fetch(&bus, u16, 0x0800_0000, .nonsequential);

    try expectEqual(2, perform(&bus, .data, u16, 0x0800_0100, .sequential));
}

// alyosha-tas gba-tests, prefetcher/prefetcher_full_thumb and prefetcher_branch_thumb_4.
test "the prefetcher stops for good with eight halfwords held; they are served, then the next fetch is nonsequential" {
    var bus = prefetchingAtFourAndTwoCycles();
    _ = fetch(&bus, u16, 0x0800_0000, .nonsequential);

    pass(&bus, 16);
    try expectEqual(Burst{ .prefetched = .{ .head = 0x0800_0002, .reading = 0x0800_0012, .elapsed = 0, .stopped = false } }, bus.burst);
    pass(&bus, 1);
    try expectEqual(Burst{ .prefetched = .{ .head = 0x0800_0002, .reading = 0x0800_0012, .elapsed = 0, .stopped = true } }, bus.burst);

    try expectEqual(1, fetch(&bus, u16, 0x0800_0002, .sequential));
    pass(&bus, 10);
    try expectEqual(Burst{ .prefetched = .{ .head = 0x0800_0004, .reading = 0x0800_0012, .elapsed = 0, .stopped = true } }, bus.burst);

    for (2..9) |halfword| try expectEqual(1, fetch(&bus, u16, 0x0800_0000 + 2 * @as(u32, @intCast(halfword)), .sequential));
    try expectEqual(4, fetch(&bus, u16, 0x0800_0012, .sequential));
}

// alyosha-tas gba-tests, prefetcher/prefetcher_full_arm.
test "a prefetcher fetched from as its eighth halfword arrives finds room and reads on" {
    var bus = prefetchingAtFourAndTwoCycles();
    _ = fetch(&bus, u16, 0x0800_0000, .nonsequential);
    pass(&bus, 15);

    try expectEqual(1, fetch(&bus, u16, 0x0800_0002, .sequential));
    try expectEqual(Burst{ .prefetched = .{ .head = 0x0800_0004, .reading = 0x0800_0012, .elapsed = 0, .stopped = false } }, bus.burst);
    pass(&bus, 2);
    try expectEqual(Burst{ .prefetched = .{ .head = 0x0800_0004, .reading = 0x0800_0014, .elapsed = 0, .stopped = false } }, bus.burst);
}

test "a 32-bit fetch from a stopped prefetcher holding one halfword is an ordinary nonsequential fetch" {
    var bus = prefetchingAtFourAndTwoCycles();
    _ = fetch(&bus, u16, 0x0800_0002, .nonsequential);
    pass(&bus, 17);
    for (2..9) |halfword| _ = fetch(&bus, u16, 0x0800_0000 + 2 * @as(u32, @intCast(halfword)), .sequential);
    try expectEqual(2, bus.burst.prefetched.bytesHeld());

    try expectEqual(4 + 2, fetch(&bus, u32, 0x0800_0012, .sequential));
    try expectEqual(Burst{ .opcodes = 0x0800_0014 }, bus.burst);
}

// alyosha-tas gba-tests, prefetcher/bounday_test_1, prefetcher_boundary_1 and _3.
test "at a 128 KB boundary the prefetcher cycles without storing, and a fetch there is nonsequential with the extra cycle by phase" {
    for ([_]struct { idle: usize, cycles: u8 }{
        .{ .idle = 1, .cycles = 4 + 1 },
        .{ .idle = 2, .cycles = 4 },
        .{ .idle = 3, .cycles = 4 + 1 },
    }) |row| {
        var bus = prefetchingAtFourAndTwoCycles();
        _ = fetch(&bus, u16, 0x0801_FFFE, .nonsequential);
        pass(&bus, row.idle);
        try expectEqual(0, bus.burst.prefetched.bytesHeld());

        try expectEqual(row.cycles, fetch(&bus, u16, 0x0802_0000, .sequential));
    }
}

test "a prefetcher that reaches a 128 KB boundary still serves the halfwords it holds" {
    var bus = prefetchingAtFourAndTwoCycles();
    _ = fetch(&bus, u16, 0x0801_FFFA, .nonsequential);
    pass(&bus, 8);

    try expectEqual(1, fetch(&bus, u16, 0x0801_FFFC, .sequential));
    try expectEqual(1, fetch(&bus, u16, 0x0801_FFFE, .sequential));
    try expectEqual(4, fetch(&bus, u16, 0x0802_0000, .sequential));
}

test "a prefetcher that reaches the end of ROM cycles there at the last range's sequential time" {
    var bus = prefetchingAtFourAndTwoCycles();
    _ = fetch(&bus, u16, 0x0DFF_FFFE, .nonsequential);

    pass(&bus, 8);
    try expectEqual(Burst{ .prefetched = .{ .head = 0x0E00_0000, .reading = 0x0E00_0000, .elapsed = 8, .stopped = false } }, bus.burst);
    pass(&bus, 1);
    try expectEqual(Burst{ .prefetched = .{ .head = 0x0E00_0000, .reading = 0x0E00_0000, .elapsed = 0, .stopped = false } }, bus.burst);
}

test "a prefetcher that reaches the next range cycles there at the sequential time of the range it left" {
    for ([_]struct { idle: usize, cycles: u8 }{
        .{ .idle = 1, .cycles = 5 + 1 },
        .{ .idle = 2, .cycles = 5 },
    }) |row| {
        var bus = prefetchingAtFourAndTwoCycles();
        _ = fetch(&bus, u16, 0x09FF_FFFE, .nonsequential);
        pass(&bus, row.idle);

        try expectEqual(row.cycles, fetch(&bus, u16, 0x0A00_0000, .sequential));
    }
}

// alyosha-tas gba-tests, prefetcher/prefetcher_branch_thumb_arm_3.
test "the head is compared with the fetch address as given, so 32-bit fetches at addresses with bit 1 set never match it" {
    var unaligned = prefetchingAtFourAndTwoCycles();
    try expectEqual(4 + 2, fetch(&unaligned, u32, 0x0800_0002, .nonsequential));
    pass(&unaligned, 2);
    try expectEqual(0x0800_0004, unaligned.burst.prefetched.head);
    try expectEqual(4 + 2, fetch(&unaligned, u32, 0x0800_0006, .sequential));

    var aligned = prefetchingAtFourAndTwoCycles();
    _ = fetch(&aligned, u32, 0x0800_0000, .nonsequential);
    pass(&aligned, 2);
    try expectEqual(2, fetch(&aligned, u32, 0x0800_0004, .sequential));
}

test "a prefetcher disabled during a read finishes it and stops, and still serves what it holds" {
    var bus = prefetchingAtFourAndTwoCycles();
    _ = fetch(&bus, u16, 0x0800_0000, .nonsequential);
    pass(&bus, 1);

    bus.writeWaitControl(0x0014, 0xFFFF);
    pass(&bus, 1);
    try expectEqual(Burst{ .prefetched = .{ .head = 0x0800_0002, .reading = 0x0800_0004, .elapsed = 0, .stopped = false } }, bus.burst);
    pass(&bus, 1);
    try expectEqual(Burst{ .prefetched = .{ .head = 0x0800_0002, .reading = 0x0800_0004, .elapsed = 0, .stopped = true } }, bus.burst);

    try expectEqual(1, fetch(&bus, u16, 0x0800_0002, .sequential));
    try expectEqual(4, fetch(&bus, u16, 0x0800_0004, .sequential));
}

test "a prefetcher disabled during a read still costs the extra cycle in that read's last cycle" {
    var bus = prefetchingAtFourAndTwoCycles();
    _ = fetch(&bus, u16, 0x0800_0000, .nonsequential);
    pass(&bus, 1);

    bus.writeWaitControl(0x0014, 0xFFFF);

    try expectEqual(4 + 1, fetch(&bus, u16, 0x0800_0100, .sequential));
}
