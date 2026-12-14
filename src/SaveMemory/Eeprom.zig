const std = @import("std");
const Eeprom = @This();

part: Part,
blocks: [1024][block_size]u8,
awaiting: Awaiting,
cycles_until_ready: u32,

pub const Part = enum { rohm_9853, rohm_9854 };

const block_size = 8;
const write_cycles = 108_368;
// insideGadgets, "GBxCart RW part 3".
const bits_before_a_block = 0b0111;

const Command = enum(u1) { write, read };

const Awaiting = union(enum) {
    start_bit,
    command,
    address: struct { command: Command, received: u14, bits_left: u4 },
    read_closing_bit: u10,
    reads: struct { bits: u68, left: u7 },
    data: struct { block: u10, received: u64, bits_left: u7 },
    write_closing_bit: struct { block: u10, data: u64 },
};

const Description = struct { address_bits: u4, block_count: u11 };

// GBATEK, "GBA Cart Backup EEPROM".
fn description(part: Part) Description {
    return switch (part) {
        .rohm_9853 => .{ .address_bits = 6, .block_count = 64 },
        .rohm_9854 => .{ .address_bits = 14, .block_count = 1024 },
    };
}

pub fn powerOn(part: Part) Eeprom {
    return .{ .part = part, .blocks = @splat(@splat(0xFF)), .awaiting = .start_bit, .cycles_until_ready = 0 };
}

pub fn bytes(eeprom: *Eeprom) []u8 {
    return std.mem.sliceAsBytes(eeprom.blocks[0..description(eeprom.part).block_count]);
}

pub fn tick(eeprom: *Eeprom) void {
    eeprom.cycles_until_ready -|= 1;
}

pub fn read(eeprom: *Eeprom) u1 {
    const bit = eeprom.load();
    switch (eeprom.awaiting) {
        .reads => |*reads| {
            reads.bits <<= 1;
            reads.left -= 1;
            if (reads.left == 0) eeprom.awaiting = .start_bit;
        },
        else => {},
    }
    return bit;
}

pub fn load(eeprom: *const Eeprom) u1 {
    if (eeprom.cycles_until_ready != 0) return 0;
    return switch (eeprom.awaiting) {
        .reads => |reads| @truncate(reads.bits >> 67),
        else => 1,
    };
}

pub fn write(eeprom: *Eeprom, bit: u1) void {
    if (eeprom.cycles_until_ready != 0) return;
    switch (eeprom.awaiting) {
        .start_bit => if (bit == 1) {
            eeprom.awaiting = .command;
        },
        .command => {
            const address_bits = description(eeprom.part).address_bits;
            eeprom.awaiting = .{ .address = .{ .command = @fromBackingInt(@intCast(bit)), .received = 0, .bits_left = address_bits } };
        },
        .address => |*address| {
            address.received = address.received << 1 | bit;
            address.bits_left -= 1;
            if (address.bits_left != 0) return;
            const block: u10 = @intCast(address.received % description(eeprom.part).block_count);
            eeprom.awaiting = switch (address.command) {
                .read => .{ .read_closing_bit = block },
                .write => .{ .data = .{ .block = block, .received = 0, .bits_left = 64 } },
            };
        },
        .read_closing_bit => |block| {
            const held = std.mem.readInt(u64, &eeprom.blocks[block], .big);
            eeprom.awaiting = .{ .reads = .{ .bits = @as(u68, bits_before_a_block) << 64 | held, .left = 68 } };
        },
        .reads => {},
        .data => |*data| {
            data.received = data.received << 1 | bit;
            data.bits_left -= 1;
            if (data.bits_left == 0) eeprom.awaiting = .{ .write_closing_bit = .{ .block = data.block, .data = data.received } };
        },
        .write_closing_bit => |held| {
            std.mem.writeInt(u64, &eeprom.blocks[held.block], held.data, .big);
            eeprom.cycles_until_ready = write_cycles;
            eeprom.awaiting = .start_bit;
        },
    }
}

const expectEqual = std.testing.expectEqual;

const both_parts = [_]Part{ .rohm_9853, .rohm_9854 };

fn send(eeprom: *Eeprom, comptime Bits: type, bits: Bits) void {
    for (0..@bitSizeOf(Bits)) |sent| eeprom.write(@truncate(bits >> @intCast(@bitSizeOf(Bits) - 1 - sent)));
}

fn receive(eeprom: *Eeprom, comptime Bits: type) Bits {
    var bits: Bits = 0;
    for (0..@bitSizeOf(Bits)) |_| bits = bits << 1 | eeprom.read();
    return bits;
}

fn sendAddress(eeprom: *Eeprom, block: u14) void {
    switch (eeprom.part) {
        .rohm_9853 => send(eeprom, u6, @intCast(block)),
        .rohm_9854 => send(eeprom, u14, block),
    }
}

fn requestRead(eeprom: *Eeprom, block: u14) void {
    send(eeprom, u2, 0b11);
    sendAddress(eeprom, block);
    send(eeprom, u1, 0);
}

fn startWrite(eeprom: *Eeprom, block: u14, data: u64) void {
    send(eeprom, u2, 0b10);
    sendAddress(eeprom, block);
    send(eeprom, u64, data);
    send(eeprom, u1, 0);
}

fn waitUntilReady(eeprom: *Eeprom) void {
    for (0..write_cycles) |_| eeprom.tick();
}

fn writeBlock(eeprom: *Eeprom, block: u14, data: u64) void {
    startWrite(eeprom, block, data);
    waitUntilReady(eeprom);
}

fn readBlock(eeprom: *Eeprom, block: u14) u64 {
    requestRead(eeprom, block);
    return @truncate(receive(eeprom, u68));
}

test "the 9853 lends its 512 bytes and the 9854 its 8 KB, every byte 0xFF at power-on" {
    var small: Eeprom = .powerOn(.rohm_9853);
    var large: Eeprom = .powerOn(.rohm_9854);

    try expectEqual(.{ 512, 8 * 1024 }, .{ small.bytes().len, large.bytes().len });
    try expectEqual(.{ true, true }, .{ std.mem.allEqual(u8, small.bytes(), 0xFF), std.mem.allEqual(u8, large.bytes(), 0xFF) });
}

test "a read request is answered with four bits 0111 and then the block's 64" {
    for (both_parts) |part| {
        var eeprom: Eeprom = .powerOn(part);
        writeBlock(&eeprom, 5, 0xFEDC_BA98_7654_3210);

        requestRead(&eeprom, 5);

        try expectEqual(0x7_FEDC_BA98_7654_3210, receive(&eeprom, u68));
    }
}

test "a write replaces the eight bytes of its block, the first bit sent in bit 7 of the first, and no others" {
    for (both_parts) |part| {
        var eeprom: Eeprom = .powerOn(part);

        writeBlock(&eeprom, 5, 0x0123_4567_89AB_CDEF);

        try expectEqual(.{ 0xFF, 0xFF }, .{ eeprom.bytes()[39], eeprom.bytes()[48] });
        try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF }, eeprom.bytes()[40..48]);
    }
}

test "a save handed in is what a read request is answered with" {
    var eeprom: Eeprom = .powerOn(.rohm_9853);
    @memcpy(eeprom.bytes()[504..512], &[_]u8{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF });

    try expectEqual(0x0123_4567_89AB_CDEF, readBlock(&eeprom, 63));
}

test "zeroes before the start bit are ignored" {
    var eeprom: Eeprom = .powerOn(.rohm_9853);
    writeBlock(&eeprom, 5, 0x0123_4567_89AB_CDEF);

    send(&eeprom, u7, 0);

    try expectEqual(0x0123_4567_89AB_CDEF, readBlock(&eeprom, 5));
}

test "a request and a write are closed by a bit of either value" {
    var eeprom: Eeprom = .powerOn(.rohm_9853);

    send(&eeprom, u2, 0b10);
    send(&eeprom, u6, 5);
    send(&eeprom, u64, 0x0123_4567_89AB_CDEF);
    send(&eeprom, u1, 1);
    waitUntilReady(&eeprom);
    send(&eeprom, u2, 0b11);
    send(&eeprom, u6, 5);
    send(&eeprom, u1, 1);

    try expectEqual(0x7_0123_4567_89AB_CDEF, receive(&eeprom, u68));
}

test "the 9854 takes its 14-bit address modulo its 1,024 blocks" {
    var eeprom: Eeprom = .powerOn(.rohm_9854);

    writeBlock(&eeprom, 0x3C05, 0x0123_4567_89AB_CDEF);

    try expectEqual(0x0123_4567_89AB_CDEF, readBlock(&eeprom, 5));
}

test "a chip that owes no bits reads 1, and a read moves nothing" {
    var eeprom: Eeprom = .powerOn(.rohm_9853);
    writeBlock(&eeprom, 5, 0x0123_4567_89AB_CDEF);

    const idle = receive(&eeprom, u4);
    send(&eeprom, u2, 0b11);
    const within_a_request = receive(&eeprom, u4);
    send(&eeprom, u6, 5);
    send(&eeprom, u1, 0);

    try expectEqual(.{ 0xF, 0xF, 0x7_0123_4567_89AB_CDEF }, .{ idle, within_a_request, receive(&eeprom, u68) });
}

test "once its 68 bits are read the chip reads 1 and takes the next request" {
    var eeprom: Eeprom = .powerOn(.rohm_9853);
    writeBlock(&eeprom, 5, 0x0123_4567_89AB_CDEF);
    _ = readBlock(&eeprom, 5);

    try expectEqual(0xF, receive(&eeprom, u4));
    try expectEqual(0x0123_4567_89AB_CDEF, readBlock(&eeprom, 5));
}

test "bits written while read bits are owed are ignored" {
    var eeprom: Eeprom = .powerOn(.rohm_9853);
    writeBlock(&eeprom, 5, 0x0123_4567_89AB_CDEF);
    requestRead(&eeprom, 5);
    const first_bits = receive(&eeprom, u8);

    startWrite(&eeprom, 5, 0);

    try expectEqual(.{ 0x70, 0x123_4567_89AB_CDEF }, .{ first_bits, receive(&eeprom, u60) });
    try expectEqual(0x0123_4567_89AB_CDEF, readBlock(&eeprom, 5));
}

test "a write keeps the chip busy for 108,368 cycles, reading 0 and then 1" {
    for (both_parts) |part| {
        var eeprom: Eeprom = .powerOn(part);
        startWrite(&eeprom, 0, 0);

        for (0..108_368 - 1) |_| eeprom.tick();
        const before = eeprom.read();
        eeprom.tick();

        try expectEqual(.{ 0, 1 }, .{ before, eeprom.read() });
    }
}

test "bits written to a busy chip are ignored" {
    var eeprom: Eeprom = .powerOn(.rohm_9853);
    startWrite(&eeprom, 5, 0x0123_4567_89AB_CDEF);

    startWrite(&eeprom, 5, 0);
    requestRead(&eeprom, 5);
    waitUntilReady(&eeprom);

    try expectEqual(0xF, receive(&eeprom, u4));
    try expectEqual(0x0123_4567_89AB_CDEF, readBlock(&eeprom, 5));
}

test "loading shows the bit the next read gives, and moves nothing" {
    var eeprom: Eeprom = .powerOn(.rohm_9853);
    const idle = eeprom.load();
    writeBlock(&eeprom, 5, 0x0123_4567_89AB_CDEF);
    requestRead(&eeprom, 5);
    _ = eeprom.read();

    const loaded = .{ eeprom.load(), eeprom.load() };

    try expectEqual(.{ 1, .{ 1, 1 }, 0x7_0123_4567_89AB_CDEF }, .{ idle, loaded, receive(&eeprom, u67) });

    startWrite(&eeprom, 5, 0);
    try expectEqual(0, eeprom.load());
}
