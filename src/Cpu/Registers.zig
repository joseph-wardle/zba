const std = @import("std");
const Registers = @This();

general: [@typeInfo(Physical).@"enum".field_names.len]u32,
cpsr: ProgramStatus,
spsr: [@typeInfo(Saved).@"enum".field_names.len]ProgramStatus,

/// Hardware leaves every register indeterminate until reset
pub const power_on: Registers = .{
    .general = @splat(0),
    .cpsr = .fromWord(0),
    .spsr = @splat(.fromWord(0)),
};

pub fn read(self: *const Registers, number: u4) u32 {
    return self.general[@backingInt(physical(self.cpsr.mode, number))];
}

pub fn write(self: *Registers, number: u4, value: u32) void {
    self.general[@backingInt(physical(self.cpsr.mode, number))] = value;
}

pub fn readUser(self: *const Registers, number: u4) u32 {
    return self.general[@backingInt(physical(.user, number))];
}

pub fn writeUser(self: *Registers, number: u4, value: u32) void {
    self.general[@backingInt(physical(.user, number))] = value;
}

pub fn readSpsr(self: *const Registers) ProgramStatus {
    return if (saved(self.cpsr.mode)) |own| self.spsr[@backingInt(own)] else self.cpsr;
}

pub fn writeSpsr(self: *Registers, status: ProgramStatus) void {
    if (saved(self.cpsr.mode)) |own| self.spsr[@backingInt(own)] = status;
}

const Physical = enum(u5) {
    r0,
    r1,
    r2,
    r3,
    r4,
    r5,
    r6,
    r7,
    r8,
    r9,
    r10,
    r11,
    r12,
    r13,
    r14,
    r15,
    r8_fiq,
    r9_fiq,
    r10_fiq,
    r11_fiq,
    r12_fiq,
    r13_fiq,
    r14_fiq,
    r13_svc,
    r14_svc,
    r13_abt,
    r14_abt,
    r13_irq,
    r14_irq,
    r13_und,
    r14_und,
};

fn physical(mode: ProgramStatus.Mode, number: u4) Physical {
    const unbanked: Physical = @fromBackingInt(@as(u5, number));

    return switch (mode) {
        .user, .system, _ => unbanked,
        .fiq => switch (number) {
            8 => .r8_fiq,
            9 => .r9_fiq,
            10 => .r10_fiq,
            11 => .r11_fiq,
            12 => .r12_fiq,
            13 => .r13_fiq,
            14 => .r14_fiq,
            else => unbanked,
        },
        .supervisor => switch (number) {
            13 => .r13_svc,
            14 => .r14_svc,
            else => unbanked,
        },
        .abort => switch (number) {
            13 => .r13_abt,
            14 => .r14_abt,
            else => unbanked,
        },
        .irq => switch (number) {
            13 => .r13_irq,
            14 => .r14_irq,
            else => unbanked,
        },
        .undefined => switch (number) {
            13 => .r13_und,
            14 => .r14_und,
            else => unbanked,
        },
    };
}

const Saved = enum(u3) {
    spsr_fiq,
    spsr_svc,
    spsr_abt,
    spsr_irq,
    spsr_und,
};

fn saved(mode: ProgramStatus.Mode) ?Saved {
    return switch (mode) {
        .user, .system, _ => null,
        .fiq => .spsr_fiq,
        .supervisor => .spsr_svc,
        .abort => .spsr_abt,
        .irq => .spsr_irq,
        .undefined => .spsr_und,
    };
}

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

// ARM DDI 0029G, Figure 2-3.
test "each mode pattern has its own banked registers and shares the rest with User" {
    const from_user: u32 = 0x100;
    const from_mode: u32 = 0x200;

    for (0..16) |pattern| {
        const mode: ProgramStatus.Mode = @fromBackingInt(@as(u4, @intCast(pattern)));
        const first_banked: u4 = switch (pattern) {
            0b0001 => 8,
            0b0010, 0b0011, 0b0111, 0b1011 => 13,
            else => 15,
        };

        var registers: Registers = .power_on;
        for (all_numbers) |number| registers.write(number, from_user + number);

        registers.cpsr.mode = mode;
        for (all_numbers) |number| {
            const banked = number >= first_banked and number < 15;
            try expectEqual(if (banked) 0 else from_user + number, registers.read(number));
        }
        for (all_numbers) |number| registers.write(number, from_mode + number);

        registers.cpsr.mode = .user;
        for (all_numbers) |number| {
            const banked = number >= first_banked and number < 15;
            try expectEqual((if (banked) from_user else from_mode) + number, registers.read(number));
        }

        registers.cpsr.mode = mode;
        for (all_numbers) |number| try expectEqual(from_mode + number, registers.read(number));
    }
}

// ARM DDI 0029G, 2.6.
test "all mode patterns together reach exactly 31 general registers" {
    var registers: Registers = .power_on;
    var next_value: u32 = 1;
    for (0..16) |pattern| {
        registers.cpsr.mode = @fromBackingInt(@as(u4, @intCast(pattern)));
        for (all_numbers) |number| {
            registers.write(number, next_value);
            next_value += 1;
        }
    }

    var survived: [1 + 16 * 16]bool = @splat(false);
    for (0..16) |pattern| {
        registers.cpsr.mode = @fromBackingInt(@as(u4, @intCast(pattern)));
        for (all_numbers) |number| survived[registers.read(number)] = true;
    }
    try expectEqual(31, std.mem.count(bool, &survived, &.{true}));
}

test "the User registers are reachable from every mode pattern without changing mode" {
    const from_user: u32 = 0x100;
    const from_mode: u32 = 0x200;
    const through_user_access: u32 = 0x300;

    for (0..16) |pattern| {
        const mode: ProgramStatus.Mode = @fromBackingInt(@as(u4, @intCast(pattern)));

        var registers: Registers = .power_on;
        for (all_numbers) |number| registers.write(number, from_user + number);

        registers.cpsr.mode = mode;
        for (all_numbers) |number| registers.write(number, from_mode + number);
        var seen_by_mode: [16]u32 = undefined;
        for (all_numbers) |number| seen_by_mode[number] = registers.read(number);

        registers.cpsr.mode = .user;
        var seen_by_user: [16]u32 = undefined;
        for (all_numbers) |number| seen_by_user[number] = registers.read(number);

        registers.cpsr.mode = mode;
        for (all_numbers) |number| try expectEqual(seen_by_user[number], registers.readUser(number));

        for (all_numbers) |number| registers.writeUser(number, through_user_access + number);
        try expectEqual(mode, registers.cpsr.mode);
        for (all_numbers) |number| {
            const shared = seen_by_mode[number] == seen_by_user[number];
            const expected = if (shared) through_user_access + number else seen_by_mode[number];
            try expectEqual(expected, registers.read(number));
        }

        registers.cpsr.mode = .user;
        for (all_numbers) |number| try expectEqual(through_user_access + number, registers.read(number));
    }
}

const modes_with_spsr = [_]ProgramStatus.Mode{ .fiq, .irq, .supervisor, .abort, .undefined };

// ARM DDI 0029G, Figure 2-3.
test "each exception mode keeps its own SPSR across mode changes" {
    var registers: Registers = .power_on;

    for (modes_with_spsr, 1..) |mode, tag| {
        registers.cpsr.mode = mode;
        registers.writeSpsr(.fromWord(0xF000_00D0 | @as(u32, @intCast(tag)) << 8));
    }

    for (modes_with_spsr, 1..) |mode, tag| {
        registers.cpsr.mode = mode;
        try expectEqual(0xF000_00D0 | @as(u32, @intCast(tag)) << 8, @backingInt(registers.readSpsr()));
    }
}

test "a mode pattern without an SPSR reads the CPSR and ignores writes" {
    for (0..16) |pattern| {
        const mode: ProgramStatus.Mode = @fromBackingInt(@as(u4, @intCast(pattern)));
        if (std.mem.findScalar(ProgramStatus.Mode, &modes_with_spsr, mode) != null) continue;

        var registers: Registers = .power_on;
        for (modes_with_spsr) |mode_with_spsr| {
            registers.cpsr.mode = mode_with_spsr;
            registers.writeSpsr(.fromWord(0x5000_0000));
        }

        registers.cpsr = .fromWord(0xA0FF_FFE0);
        registers.cpsr.mode = mode;
        const cpsr = registers.cpsr;
        try expectEqual(cpsr, registers.readSpsr());

        registers.writeSpsr(.fromWord(0x3000_001F));
        try expectEqual(cpsr, registers.cpsr);
        for (modes_with_spsr) |mode_with_spsr| {
            registers.cpsr.mode = mode_with_spsr;
            try expectEqual(0x5000_0010, @backingInt(registers.readSpsr()));
        }
    }
}

const all_numbers = [16]u4{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
