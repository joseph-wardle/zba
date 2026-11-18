const std = @import("std");

pub const ProgramStatus = packed struct(u32) {
    mode: Mode,
    mode_bit_4: enum(u1) { set = 1 } = .set,
    thumb: bool,
    fiq_disabled: bool,
    irq_disabled: bool,
    reserved: u20,
    overflow: bool,
    carry: bool,
    zero: bool,
    negative: bool,

    /// The low four bits of M[4:0]
    pub const Mode = enum(u4) {
        user = 0b0000,
        fiq = 0b0001,
        irq = 0b0010,
        supervisor = 0b0011,
        abort = 0b0111,
        undefined = 0b1011,
        system = 0b1111,
        _,
    };

    pub fn fromWord(word: u32) ProgramStatus {
        return @fromBackingInt(word | (1 << @bitOffsetOf(ProgramStatus, "mode_bit_4")));
    }
};

const expectEqual = std.testing.expectEqual;

// ARM DDI 0029G, Figure 2-6.
test "each flag and control bit is at its documented position" {
    const nothing_set: u32 = 0x0000_0010;

    try expectEqual(true, ProgramStatus.fromWord(1 << 31).negative);
    try expectEqual(true, ProgramStatus.fromWord(1 << 30).zero);
    try expectEqual(true, ProgramStatus.fromWord(1 << 29).carry);
    try expectEqual(true, ProgramStatus.fromWord(1 << 28).overflow);
    try expectEqual(0xFFFFF, ProgramStatus.fromWord(0x0FFF_FF00).reserved);
    try expectEqual(true, ProgramStatus.fromWord(1 << 7).irq_disabled);
    try expectEqual(true, ProgramStatus.fromWord(1 << 6).fiq_disabled);
    try expectEqual(true, ProgramStatus.fromWord(1 << 5).thumb);

    const clear = ProgramStatus.fromWord(nothing_set);
    try expectEqual(false, clear.negative or clear.zero or clear.carry or clear.overflow);
    try expectEqual(false, clear.irq_disabled or clear.fiq_disabled or clear.thumb);
    try expectEqual(0, clear.reserved);
}

// ARM DDI 0029G, Table 2-2.
test "the documented mode encodings select the named modes" {
    const Mode = ProgramStatus.Mode;

    try expectEqual(Mode.user, ProgramStatus.fromWord(0b10000).mode);
    try expectEqual(Mode.fiq, ProgramStatus.fromWord(0b10001).mode);
    try expectEqual(Mode.irq, ProgramStatus.fromWord(0b10010).mode);
    try expectEqual(Mode.supervisor, ProgramStatus.fromWord(0b10011).mode);
    try expectEqual(Mode.abort, ProgramStatus.fromWord(0b10111).mode);
    try expectEqual(Mode.undefined, ProgramStatus.fromWord(0b11011).mode);
    try expectEqual(Mode.system, ProgramStatus.fromWord(0b11111).mode);
}

test "mode bit 4 reads as one whatever is written" {
    try expectEqual(0x13, @backingInt(ProgramStatus.fromWord(0x03)));
}

test "every other bit survives conversion, for all sixteen mode patterns" {
    for (0..16) |pattern| {
        const mode_bits: u32 = @intCast(pattern);

        for ([_]u32{ 0x0000_0000, 0xFFFF_FFE0, 0xA5A5_A5A0, 0x5A5A_5A40 }) |upper_bits| {
            const word = upper_bits | mode_bits;
            try expectEqual(word | 0x10, @backingInt(ProgramStatus.fromWord(word)));
            try expectEqual(pattern, @backingInt(ProgramStatus.fromWord(word).mode));
        }
    }
}
