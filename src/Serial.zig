const std = @import("std");
const Serial = @This();

control: Control,
mode_and_lines: ModeAndLines,
data_32: u32,
data_16: u16,
joy_bus_control: JoyBusControl,
joy_bus_status: JoyBusStatus,
si_high: bool,
bits_shifted: u6,
cycles_left: u7,

pub const Register = enum(u10) {
    data_32_low = 0x120,
    data_32_high = 0x122,
    multiplayer_data_2 = 0x124,
    multiplayer_data_3 = 0x126,
    control = 0x128,
    data_16 = 0x12A,
    mode_and_lines = 0x134,
    beside_mode_and_lines = 0x136,
    joy_bus_control = 0x140,
    beside_joy_bus_control = 0x142,
    joy_bus_receive_low = 0x150,
    joy_bus_receive_high = 0x152,
    joy_bus_send_low = 0x154,
    joy_bus_send_high = 0x156,
    joy_bus_status = 0x158,
    beside_joy_bus_status = 0x15A,
    _,

    pub fn at(aligned: u32) ?Register {
        return switch (@as(u10, @truncate(aligned))) {
            0x120...0x12E, 0x134...0x15E => |offset| @fromBackingInt(offset),
            else => null,
        };
    }
};

// GBATEK, "SIO Control Registers Summary", for what bits 2 and 3 are in each format.
const Control = packed struct(u16) {
    internal_clock: bool,
    fast_clock: bool,
    bit_2: bool,
    bit_3: bool,
    flags: u3,
    start: bool,
    unused: u4,
    format: Format,
    interrupt_enabled: bool,
    always_clear: bool,

    const Format = enum(u2) { normal_8, normal_32, multiplayer, uart };
    const receive_empty = 0b010;
};

// GBATEK, "SIO General-Purpose Mode".
const ModeAndLines = packed struct(u16) {
    data: Lines,
    outputs: Lines,
    si_interrupt_enabled: bool,
    always_clear: u5,
    joy_bus: bool,
    ignores_control_format: bool,
};

const Lines = packed struct(u4) { sc: bool, sd: bool, si: bool, so: bool };

// GBATEK, "SIO JOY BUS Mode".
const JoyBusControl = packed struct(u16) { host_commands: u3, unused: u3, reset_interrupt_enabled: bool, unused_high: u9 };
const JoyBusStatus = packed struct(u16) { unused_0: bool, received: bool, unused_2: bool, sending: bool, general_purpose: u2, unused_high: u10 };

const Mode = enum { normal_8, normal_32, multiplayer, uart, general_purpose, joy_bus };

// alyosha-tas, "Serial/serial_time" and "Serial/serial_time_start_bit"; mGBA suite, "SIO timing tests".
const cycles_before_first_period = 6;

pub fn powerOn() Serial {
    return .{
        .control = @fromBackingInt(0),
        .mode_and_lines = @fromBackingInt(0),
        .data_32 = 0,
        .data_16 = 0,
        .joy_bus_control = @fromBackingInt(0),
        .joy_bus_status = @fromBackingInt(0),
        .si_high = true,
        .bits_shifted = 0,
        .cycles_left = 0,
    };
}

// mGBA suite, "SIO register R/W tests", for which mode reaches the data and for what reads zero.
pub fn readRegister(serial: *const Serial, register: Register) ?u16 {
    return switch (register) {
        .data_32_low => if (serial.mode() == .normal_32) @truncate(serial.data_32) else 0,
        .data_32_high => if (serial.mode() == .normal_32) @truncate(serial.data_32 >> 16) else 0,
        .control => serial.controlRead(),
        .data_16 => if (serial.mode() == .uart) 0 else serial.data_16,
        .mode_and_lines => serial.modeAndLinesRead(),
        .joy_bus_control => @backingInt(serial.joy_bus_control),
        .joy_bus_status => @backingInt(serial.joy_bus_status),
        .multiplayer_data_2, .multiplayer_data_3 => 0,
        .joy_bus_receive_low, .joy_bus_receive_high, .joy_bus_send_low, .joy_bus_send_high => 0,
        .beside_mode_and_lines, .beside_joy_bus_control, .beside_joy_bus_status => 0,
        _ => null,
    };
}

pub fn writeRegister(serial: *Serial, register: Register, value: u16, mask: u16) void {
    switch (register) {
        .data_32_low => if (serial.mode() == .normal_32) {
            serial.data_32 = serial.data_32 & 0xFFFF_0000 | merged(@truncate(serial.data_32), value, mask);
        },
        .data_32_high => if (serial.mode() == .normal_32) {
            serial.data_32 = serial.data_32 & 0x0000_FFFF | @as(u32, merged(@truncate(serial.data_32 >> 16), value, mask)) << 16;
        },
        .control => {
            const was_started = serial.control.start;
            serial.control = @fromBackingInt(merged(@backingInt(serial.control), value, mask));
            serial.control.flags = 0;
            serial.control.always_clear = false;
            if (serial.control.start and !was_started) {
                serial.bits_shifted = 0;
                serial.cycles_left = serial.period() + cycles_before_first_period;
            }
        },
        .data_16 => if (serial.mode() != .uart) {
            serial.data_16 = merged(serial.data_16, value, mask);
        },
        .mode_and_lines => {
            serial.mode_and_lines = @fromBackingInt(merged(@backingInt(serial.mode_and_lines), value, mask));
            serial.mode_and_lines.always_clear = 0;
        },
        .joy_bus_control => {
            const written: JoyBusControl = @fromBackingInt(merged(@backingInt(serial.joy_bus_control), value, mask));
            serial.joy_bus_control.reset_interrupt_enabled = written.reset_interrupt_enabled;
        },
        .joy_bus_send_low, .joy_bus_send_high => serial.joy_bus_status.sending = true,
        .joy_bus_status => {
            const written: JoyBusStatus = @fromBackingInt(merged(@backingInt(serial.joy_bus_status), value, mask));
            serial.joy_bus_status.general_purpose = written.general_purpose;
        },
        else => {},
    }
}

pub fn tick(serial: *Serial) bool {
    const si_raises = serial.tickSiInterrupt();
    const transfer_raises = serial.tickTransfer();
    return si_raises or transfer_raises;
}

// GBATEK, "SIO General-Purpose Mode": "Interrupts can be requested when SI changes from HIGH to LOW". No other mode drives SI.
fn tickSiInterrupt(serial: *Serial) bool {
    const was_high = serial.si_high;
    serial.si_high = serial.lines().si;
    return was_high and !serial.si_high and serial.mode_and_lines.si_interrupt_enabled;
}

// GBATEK, "SIO Normal Mode": bits are "shifted-out (MSB first), and received bits are shifted-in simultaneously".
fn tickTransfer(serial: *Serial) bool {
    if (!serial.shifting()) return false;
    serial.cycles_left -= 1;
    if (serial.cycles_left != 0) return false;
    serial.cycles_left = serial.period();

    const si: u1 = @intFromBool(serial.lines().si);
    const eight_bits = serial.mode() == .normal_8;
    if (eight_bits) {
        const low_byte: u8 = @truncate(serial.data_16);
        serial.data_16 = serial.data_16 & 0xFF00 | (low_byte << 1 | si);
    } else {
        serial.data_32 = serial.data_32 << 1 | si;
    }
    const length: u6 = if (eight_bits) 8 else 32;
    serial.bits_shifted += 1;
    if (serial.bits_shifted < length) return false;

    serial.control.start = false;
    return serial.control.interrupt_enabled;
}

fn shifting(serial: *const Serial) bool {
    const normal = serial.mode() == .normal_8 or serial.mode() == .normal_32;
    return normal and serial.control.start and serial.control.internal_clock;
}

fn period(serial: *const Serial) u7 {
    return if (serial.control.fast_clock) 8 else 64;
}

// GBATEK, "SIO Control Registers Summary".
fn mode(serial: *const Serial) Mode {
    if (serial.mode_and_lines.ignores_control_format) {
        return if (serial.mode_and_lines.joy_bus) .joy_bus else .general_purpose;
    }
    return switch (serial.control.format) {
        .normal_8 => .normal_8,
        .normal_32 => .normal_32,
        .multiplayer => .multiplayer,
        .uart => .uart,
    };
}

// mGBA suite, "SIO register R/W tests", for each mode's levels; a line the port does not drive is pulled high.
// GBATEK, "SIO Normal Mode", "Cable Protocol", for a transfer's SC and SO.
fn lines(serial: *const Serial) Lines {
    const outputs = serial.mode_and_lines.outputs;
    const data = serial.mode_and_lines.data;
    return switch (serial.mode()) {
        .normal_8, .normal_32 => |normal| normal: {
            const shifting_now = serial.shifting();
            const top_bit = if (normal == .normal_8) serial.data_16 & 0x80 != 0 else serial.data_32 >> 31 != 0;
            break :normal .{
                .sc = !shifting_now or serial.cycles_left <= serial.period() / 2,
                .sd = false,
                .si = true,
                .so = if (shifting_now) top_bit else serial.control.bit_3,
            };
        },
        .multiplayer, .uart => .{ .sc = true, .sd = true, .si = true, .so = true },
        .general_purpose => @fromBackingInt(@backingInt(data) | ~@backingInt(outputs)),
        .joy_bus => .{ .sc = false, .sd = false, .si = true, .so = true },
    };
}

// GBATEK, "SIO Normal Mode", "SIO Multi-Player Mode" and "SIO UART Mode".
fn controlRead(serial: *const Serial) u16 {
    var read = serial.control;
    switch (read.format) {
        .normal_8, .normal_32 => read.bit_2 = serial.lines().si,
        .multiplayer => {
            read.bit_2 = serial.lines().si;
            read.bit_3 = serial.lines().sd;
        },
        .uart => read.flags = Control.receive_empty,
    }
    return @backingInt(read);
}

fn modeAndLinesRead(serial: *const Serial) u16 {
    var read = serial.mode_and_lines;
    read.data = serial.lines();
    return @backingInt(read);
}

fn merged(old: u16, value: u16, mask: u16) u16 {
    return (old & ~mask) | (value & mask);
}

const expectEqual = std.testing.expectEqual;

const normal_8 = 0x0000;
const normal_32 = 0x1000;
const multiplayer = 0x2000;
const uart = 0x3000;
const general_purpose = 0x8000;
const joy_bus = 0xC000;

const sc_level = 0x0001;
const si_level = 0x0004;
const so_level = 0x0008;
const si_output = 0x0040;
const si_interrupt = 0x0100;

fn inMode(control: u16, mode_and_lines: u16) Serial {
    var serial: Serial = .powerOn();
    serial.writeRegister(.mode_and_lines, mode_and_lines, 0xFFFF);
    serial.writeRegister(.control, control, 0xFFFF);
    return serial;
}

fn readAfterWriting(serial: *Serial, register: Register, value: u16) u16 {
    serial.writeRegister(register, value, 0xFFFF);
    return serial.readRegister(register).?;
}

// mGBA suite, "SIO register R/W tests".
test "the control keeps bits 0 to 3 and 7 to 14 of a write in every mode, and reads bit 5 set in UART format" {
    for ([_]struct { format: u16, mode_and_lines: u16, read: u16 }{
        .{ .format = normal_8, .mode_and_lines = 0, .read = 0x4F8F },
        .{ .format = normal_32, .mode_and_lines = 0, .read = 0x5F8F },
        .{ .format = multiplayer, .mode_and_lines = 0, .read = 0x6F8F },
        .{ .format = uart, .mode_and_lines = 0, .read = 0x7FAF },
        .{ .format = normal_8, .mode_and_lines = general_purpose, .read = 0x4F8F },
        .{ .format = normal_8, .mode_and_lines = joy_bus, .read = 0x4F8F },
    }) |row| {
        var serial = inMode(normal_8, row.mode_and_lines);

        try expectEqual(row.read, readAfterWriting(&serial, .control, 0xCFFF | row.format));
    }
}

test "written clear, the control's bit 2 reads SI in normal and multiplayer formats and its bit 3 SD in multiplayer, each high at rest" {
    for ([_]struct { format: u16, read: u16 }{
        .{ .format = normal_8, .read = 0x0004 },
        .{ .format = normal_32, .read = 0x1004 },
        .{ .format = multiplayer, .read = 0x200C },
        .{ .format = uart, .read = 0x3020 },
    }) |row| {
        var serial: Serial = .powerOn();

        try expectEqual(row.read, readAfterWriting(&serial, .control, row.format));
    }
}

test "written set, the control's bit 2 reads low while general-purpose mode drives SI low" {
    const serial = inMode(normal_8 | 0x0004, general_purpose | si_output);

    try expectEqual(0x0000, serial.readRegister(.control).?);
}

// mGBA suite, "SIO register R/W tests".
test "the mode register reads back bits 4 to 8, 14 and 15, and each mode's line levels in bits 0 to 3" {
    for ([_]struct { control: u16, written: u16, read: u16 }{
        .{ .control = normal_8, .written = 0x3FFF, .read = 0x01F5 },
        .{ .control = normal_32, .written = 0x3FFF, .read = 0x01F5 },
        .{ .control = multiplayer, .written = 0x3FFF, .read = 0x01FF },
        .{ .control = uart, .written = 0x3FFF, .read = 0x01FF },
        .{ .control = normal_8, .written = 0xBFFF, .read = 0x81FF },
        .{ .control = normal_8, .written = 0xFFFF, .read = 0xC1FC },
    }) |row| {
        var serial = inMode(row.control, 0);

        try expectEqual(row.read, readAfterWriting(&serial, .mode_and_lines, row.written));
    }
}

test "bit 14 of the mode register selects nothing while bit 15 is clear" {
    var serial = inMode(multiplayer, 0);

    try expectEqual(0x400F, readAfterWriting(&serial, .mode_and_lines, 0x4000));
}

test "SO at rest in normal mode is the control's bit 3" {
    const serial = inMode(normal_8 | so_high_at_rest, 0);

    try expectEqual(0x000D, serial.readRegister(.mode_and_lines).?);
}

test "a general-purpose line reads its data bit as an output and high as an input" {
    for ([_]struct { written: u16, read: u16 }{
        .{ .written = 0x8000, .read = 0x800F },
        .{ .written = 0x80F6, .read = 0x80F6 },
        .{ .written = 0x8030, .read = 0x803C },
        .{ .written = 0x80C3, .read = 0x80C3 },
    }) |row| {
        var serial: Serial = .powerOn();

        try expectEqual(row.read, readAfterWriting(&serial, .mode_and_lines, row.written));
    }
}

// mGBA suite, "SIO register R/W tests".
test "the 32-bit data is reached only in 32-bit normal mode and the 16-bit data in every mode but UART" {
    for ([_]struct { control: u16, mode_and_lines: u16, data_32: u16, data_16: u16 }{
        .{ .control = normal_8, .mode_and_lines = 0, .data_32 = 0, .data_16 = 0xFFFF },
        .{ .control = normal_32, .mode_and_lines = 0, .data_32 = 0xFFFF, .data_16 = 0xFFFF },
        .{ .control = multiplayer, .mode_and_lines = 0, .data_32 = 0, .data_16 = 0xFFFF },
        .{ .control = uart, .mode_and_lines = 0, .data_32 = 0, .data_16 = 0 },
        .{ .control = normal_32, .mode_and_lines = general_purpose, .data_32 = 0, .data_16 = 0xFFFF },
        .{ .control = normal_32, .mode_and_lines = joy_bus, .data_32 = 0, .data_16 = 0xFFFF },
    }) |row| {
        var serial = inMode(row.control, row.mode_and_lines);

        try expectEqual(row.data_32, readAfterWriting(&serial, .data_32_low, 0xFFFF));
        try expectEqual(row.data_32, readAfterWriting(&serial, .data_32_high, 0xFFFF));
        try expectEqual(row.data_16, readAfterWriting(&serial, .data_16, 0xFFFF));
    }
}

test "data a mode does not reach is kept for the mode that does" {
    var serial = inMode(normal_32, 0);
    serial.writeRegister(.data_32_low, 0x5678, 0xFFFF);
    serial.writeRegister(.data_32_high, 0x1234, 0xFFFF);
    serial.writeRegister(.data_16, 0x9ABC, 0xFFFF);

    serial.writeRegister(.control, uart, 0xFFFF);
    try expectEqual(.{ 0, 0, 0 }, .{
        serial.readRegister(.data_32_low).?,
        serial.readRegister(.data_32_high).?,
        serial.readRegister(.data_16).?,
    });
    serial.writeRegister(.data_32_low, 0, 0xFFFF);
    serial.writeRegister(.data_32_high, 0, 0xFFFF);
    serial.writeRegister(.data_16, 0, 0xFFFF);
    serial.writeRegister(.control, normal_32, 0xFFFF);

    try expectEqual(.{ 0x5678, 0x1234, 0x9ABC }, .{
        serial.readRegister(.data_32_low).?,
        serial.readRegister(.data_32_high).?,
        serial.readRegister(.data_16).?,
    });
}

// mGBA suite, "SIO register R/W tests".
test "multiplayer data 2 and 3, the JOY BUS data and the halves beside three registers read zero in every mode" {
    for ([_]struct { u16, u16 }{
        .{ normal_8, 0 }, .{ normal_32, 0 }, .{ multiplayer, 0 }, .{ uart, 0 }, .{ 0, general_purpose }, .{ 0, joy_bus },
    }) |selected| {
        for ([_]Register{
            .multiplayer_data_2,    .multiplayer_data_3,   .beside_mode_and_lines, .beside_joy_bus_control,
            .joy_bus_receive_low,   .joy_bus_receive_high, .joy_bus_send_low,      .joy_bus_send_high,
            .beside_joy_bus_status,
        }) |register| {
            var serial = inMode(selected[0], selected[1]);

            try expectEqual(0, readAfterWriting(&serial, register, 0xFFFF));
        }
    }
}

test "the addresses between the registers read as nothing" {
    const serial: Serial = .powerOn();

    for ([_]u32{ 0x12C, 0x12E, 0x138, 0x13E, 0x144, 0x14E, 0x15C, 0x15E }) |offset| {
        try expectEqual(null, serial.readRegister(Register.at(offset).?));
    }
}

test "addresses outside 0x120 to 0x12E and 0x134 to 0x15E are not the port's" {
    for ([_]u32{ 0x11E, 0x130, 0x132, 0x160 }) |offset| {
        try expectEqual(null, Register.at(offset));
    }
}

// mGBA suite, "SIO register R/W tests".
test "the JOY BUS control reads back bit 6 alone" {
    var serial: Serial = .powerOn();

    try expectEqual(0x0040, readAfterWriting(&serial, .joy_bus_control, 0xFFFF));
    serial.writeRegister(.joy_bus_control, 0x0000, 0xFF00);
    try expectEqual(0x0040, serial.readRegister(.joy_bus_control).?);
    try expectEqual(0x0000, readAfterWriting(&serial, .joy_bus_control, 0xFFBF));
}

test "the JOY BUS status reads back bits 4 and 5" {
    var serial: Serial = .powerOn();

    try expectEqual(0x0030, readAfterWriting(&serial, .joy_bus_status, 0xFFFF));
    serial.writeRegister(.joy_bus_status, 0x0000, 0xFF00);
    try expectEqual(0x0030, serial.readRegister(.joy_bus_status).?);
    try expectEqual(0x0010, readAfterWriting(&serial, .joy_bus_status, 0x0010));
}

test "a write to either half of the JOY BUS send data sets bit 3 of the status, which a write does not clear" {
    for ([_]Register{ .joy_bus_send_low, .joy_bus_send_high }) |half| {
        var serial: Serial = .powerOn();

        serial.writeRegister(half, 0x0000, 0xFFFF);

        try expectEqual(0x0008, readAfterWriting(&serial, .joy_bus_status, 0x0000));
    }
}

test "a write to the data lands only in the lanes of its mask" {
    for ([_]Register{ .data_32_low, .data_32_high, .data_16 }) |register| {
        var serial = inMode(normal_32, 0);

        serial.writeRegister(register, 0xFFFF, 0x00FF);
        try expectEqual(0x00FF, serial.readRegister(register).?);
        serial.writeRegister(register, 0x1234, 0xFF00);

        try expectEqual(0x12FF, serial.readRegister(register).?);
    }
}

test "a write to one byte of the control keeps the other" {
    var serial = inMode(normal_32 | 0x4F00, 0);

    serial.writeRegister(.control, 0xFF0A, 0x00FF);
    try expectEqual(0x5F0E, serial.readRegister(.control).?);
    serial.writeRegister(.control, 0x11FF, 0xFF00);

    try expectEqual(0x110E, serial.readRegister(.control).?);
}

test "a write to one byte of the mode register keeps the other" {
    var serial = inMode(normal_8, 0x0100);

    serial.writeRegister(.mode_and_lines, 0xFFF0, 0x00FF);
    try expectEqual(0x01F5, serial.readRegister(.mode_and_lines).?);
    serial.writeRegister(.mode_and_lines, 0x40FF, 0xFF00);

    try expectEqual(0x40F5, serial.readRegister(.mode_and_lines).?);
}

test "the interrupt is raised once as general-purpose mode's SI goes from high to low with bit 8 set" {
    var serial = inMode(normal_8, general_purpose | si_interrupt | si_output | si_level);
    try expectEqual(false, serial.tick());

    serial.writeRegister(.mode_and_lines, general_purpose | si_interrupt | si_output, 0xFFFF);

    try expectEqual(.{ true, false }, .{ serial.tick(), serial.tick() });
}

test "SI falls when a low output replaces its pulled-up input, and when general-purpose mode is entered driving it low" {
    for ([_]u16{ general_purpose | si_interrupt, si_interrupt | si_output, joy_bus | si_interrupt | si_output }) |before| {
        var serial = inMode(normal_8, before);
        try expectEqual(false, serial.tick());

        serial.writeRegister(.mode_and_lines, general_purpose | si_interrupt | si_output, 0xFFFF);

        try expectEqual(true, serial.tick());
    }
}

test "a falling SI raises nothing with bit 8 clear, and nothing as SI rises" {
    var serial = inMode(normal_8, general_purpose | si_output | si_level);
    _ = serial.tick();

    serial.writeRegister(.mode_and_lines, general_purpose | si_output, 0xFFFF);
    try expectEqual(false, serial.tick());
    serial.writeRegister(.mode_and_lines, general_purpose | si_interrupt | si_output | si_level, 0xFFFF);

    try expectEqual(false, serial.tick());
}

const internal_clock = 0x0001;
const fast_clock = 0x0002;
const so_high_at_rest = 0x0008;
const start = 0x0080;
const interrupt_enabled = 0x4000;

fn tickTimes(serial: *Serial, count: usize) bool {
    var raised = false;
    for (0..count) |_| raised = serial.tick() or raised;
    return raised;
}

fn started(serial: *const Serial) bool {
    return serial.readRegister(.control).? & start != 0;
}

// alyosha-tas, "Serial/serial_time", "serial_time_2M" and "serial_time_start_bit"; mGBA suite, "SIO timing tests".
test "a transfer on the internal clock clears the start bit after 8 or 32 periods of 64 cycles, or of 8 with bit 1 set, the first 6 cycles longer" {
    for ([_]struct { control: u16, cycles: usize }{
        .{ .control = normal_8, .cycles = 6 + 8 * 64 },
        .{ .control = normal_8 | fast_clock, .cycles = 6 + 8 * 8 },
        .{ .control = normal_32, .cycles = 6 + 32 * 64 },
        .{ .control = normal_32 | fast_clock, .cycles = 6 + 32 * 8 },
    }) |row| {
        var serial = inMode(row.control | internal_clock | start, 0);

        _ = tickTimes(&serial, row.cycles - 1);
        try expectEqual(true, started(&serial));
        _ = tickTimes(&serial, 1);

        try expectEqual(false, started(&serial));
    }
}

test "the interrupt is raised on the cycle a transfer ends, with bit 14 set" {
    for ([_]struct { enabled: u16, raised: bool }{
        .{ .enabled = interrupt_enabled, .raised = true },
        .{ .enabled = 0, .raised = false },
    }) |row| {
        var serial = inMode(row.enabled | normal_8 | fast_clock | internal_clock | start, 0);

        try expectEqual(false, tickTimes(&serial, 6 + 8 * 8 - 1));

        try expectEqual(.{ row.raised, false }, .{ serial.tick(), serial.tick() });
    }
}

// alyosha-tas, "Serial/serial_read_data", for the ones and the high byte.
test "each period shifts the low byte of the 16-bit data left once and takes SI, high with nothing attached" {
    var serial = inMode(normal_8, 0);
    serial.writeRegister(.data_16, 0x0A50, 0xFFFF);
    serial.writeRegister(.control, normal_8 | fast_clock | internal_clock | start, 0xFFFF);

    _ = tickTimes(&serial, 6 + 8 - 1);
    try expectEqual(0x0A50, serial.readRegister(.data_16).?);
    _ = tickTimes(&serial, 1);
    try expectEqual(0x0AA1, serial.readRegister(.data_16).?);
    _ = tickTimes(&serial, 7 * 8);

    try expectEqual(0x0AFF, serial.readRegister(.data_16).?);
}

test "a 32-bit transfer shifts the 32-bit data" {
    var serial = inMode(normal_32, 0);
    serial.writeRegister(.data_32_low, 0x5678, 0xFFFF);
    serial.writeRegister(.data_32_high, 0x1234, 0xFFFF);
    serial.writeRegister(.control, normal_32 | fast_clock | internal_clock | start, 0xFFFF);

    _ = tickTimes(&serial, 6 + 8);
    try expectEqual(.{ 0xACF1, 0x2468 }, .{ serial.readRegister(.data_32_low).?, serial.readRegister(.data_32_high).? });
    _ = tickTimes(&serial, 31 * 8);

    try expectEqual(.{ 0xFFFF, 0xFFFF }, .{ serial.readRegister(.data_32_low).?, serial.readRegister(.data_32_high).? });
}

test "during a transfer SO is the data's top bit and SC is low until the second half of each period, and both rest once it ends" {
    for ([_]struct { control: u16, data: Register, top_bit: u16, period: usize, bits: usize }{
        .{ .control = normal_8 | fast_clock, .data = .data_16, .top_bit = 0x0080, .period = 8, .bits = 8 },
        .{ .control = normal_8, .data = .data_16, .top_bit = 0x0080, .period = 64, .bits = 8 },
        .{ .control = normal_32 | fast_clock, .data = .data_32_high, .top_bit = 0x8000, .period = 8, .bits = 32 },
    }) |row| {
        var serial = inMode(row.control, 0);
        serial.writeRegister(row.data, row.top_bit, 0xFFFF);
        serial.writeRegister(.control, row.control | so_high_at_rest | internal_clock | start, 0xFFFF);

        try expectEqual(si_level | so_level, serial.readRegister(.mode_and_lines).?);
        _ = tickTimes(&serial, 6 + row.period / 2);
        try expectEqual(si_level | so_level | sc_level, serial.readRegister(.mode_and_lines).?);
        _ = tickTimes(&serial, row.period / 2);
        try expectEqual(si_level, serial.readRegister(.mode_and_lines).?);
        _ = tickTimes(&serial, row.period / 2);
        try expectEqual(si_level | sc_level, serial.readRegister(.mode_and_lines).?);
        _ = tickTimes(&serial, row.period / 2 + (row.bits - 2) * row.period - 1);
        try expectEqual(si_level | sc_level, serial.readRegister(.mode_and_lines).?);
        _ = tickTimes(&serial, 1);

        try expectEqual(si_level | so_level | sc_level, serial.readRegister(.mode_and_lines).?);
    }
}

test "a transfer waits while the clock is external, its lines at rest, and goes on from where it was once the clock is internal" {
    var serial = inMode(normal_8 | fast_clock | internal_clock | start, 0);
    _ = tickTimes(&serial, 6 + 3 * 8 + 2);

    serial.writeRegister(.control, normal_8 | fast_clock | start, 0xFFFF);
    try expectEqual(false, tickTimes(&serial, 10_000));
    try expectEqual(.{ true, si_level | sc_level }, .{ started(&serial), serial.readRegister(.mode_and_lines).? });
    serial.writeRegister(.control, normal_8 | fast_clock | internal_clock | start, 0xFFFF);
    _ = tickTimes(&serial, 6 + 4 * 8 - 1);
    try expectEqual(true, started(&serial));
    _ = tickTimes(&serial, 1);

    try expectEqual(false, started(&serial));
}

test "bit 14 is read as the transfer ends" {
    var serial = inMode(normal_8 | fast_clock | internal_clock | start, 0);
    _ = tickTimes(&serial, 6 + 4 * 8);

    serial.writeRegister(.control, interrupt_enabled | normal_8 | fast_clock | internal_clock | start, 0xFFFF);

    try expectEqual(true, tickTimes(&serial, 4 * 8));
}

test "a start in a mode that is not normal waits, and runs once the mode is" {
    for ([_]struct { control: u16, mode_and_lines: u16 }{
        .{ .control = multiplayer, .mode_and_lines = 0 },
        .{ .control = uart, .mode_and_lines = 0 },
        .{ .control = normal_8, .mode_and_lines = general_purpose },
        .{ .control = normal_8, .mode_and_lines = joy_bus },
    }) |row| {
        var serial = inMode(row.control | interrupt_enabled | fast_clock | internal_clock | start, row.mode_and_lines);
        try expectEqual(false, tickTimes(&serial, 10_000));
        try expectEqual(true, started(&serial));

        serial.writeRegister(.mode_and_lines, 0, 0xFFFF);
        serial.writeRegister(.control, normal_8 | fast_clock | internal_clock | start, 0xFFFF);
        _ = tickTimes(&serial, 6 + 8 * 8);

        try expectEqual(false, started(&serial));
    }
}

test "clearing the start bit stops a transfer where it is, and setting it begins a new one" {
    var serial = inMode(normal_8, 0);
    serial.writeRegister(.data_16, 0x0000, 0xFFFF);
    serial.writeRegister(.control, normal_8 | fast_clock | internal_clock | start, 0xFFFF);
    _ = tickTimes(&serial, 6 + 8);

    serial.writeRegister(.control, normal_8 | fast_clock | internal_clock, 0xFFFF);
    _ = tickTimes(&serial, 10_000);
    try expectEqual(0x0001, serial.readRegister(.data_16).?);
    serial.writeRegister(.control, normal_8 | fast_clock | internal_clock | start, 0xFFFF);
    _ = tickTimes(&serial, 6 + 8 * 8 - 1);

    try expectEqual(.{ 0x00FF, true }, .{ serial.readRegister(.data_16).?, started(&serial) });
}

test "writing the start bit set while it is set does not begin the transfer again" {
    var serial = inMode(normal_8 | fast_clock | internal_clock | start, 0);
    _ = tickTimes(&serial, 6 + 4 * 8);

    serial.writeRegister(.control, normal_8 | fast_clock | internal_clock | start, 0xFFFF);
    _ = tickTimes(&serial, 4 * 8);

    try expectEqual(false, started(&serial));
}

test "a change of clock rate takes hold at the next period" {
    var serial = inMode(normal_8 | internal_clock | start, 0);
    _ = tickTimes(&serial, 6 + 64 + 1);

    serial.writeRegister(.control, normal_8 | fast_clock | internal_clock | start, 0xFFFF);
    _ = tickTimes(&serial, 63 + 6 * 8 - 1);
    try expectEqual(true, started(&serial));
    _ = tickTimes(&serial, 1);

    try expectEqual(false, started(&serial));
}

test "a transfer ends at the first shift that finds the bits shifted at or past the length the mode has then" {
    for ([_]struct { shifted_as_32: usize, shifted_as_8: usize }{
        .{ .shifted_as_32 = 2, .shifted_as_8 = 6 },
        .{ .shifted_as_32 = 9, .shifted_as_8 = 1 },
    }) |row| {
        var serial = inMode(normal_32 | fast_clock | internal_clock | start, 0);
        _ = tickTimes(&serial, 6 + row.shifted_as_32 * 8);

        serial.writeRegister(.control, normal_8 | fast_clock | internal_clock | start, 0xFFFF);
        _ = tickTimes(&serial, row.shifted_as_8 * 8 - 1);
        try expectEqual(true, started(&serial));
        _ = tickTimes(&serial, 1);

        try expectEqual(false, started(&serial));
    }
}
