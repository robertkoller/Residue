const std = @import("std");

// Keep static binary under 400KB (-Doptimize=ReleaseSmall) for LTE OTA updates
// to truck-cab gateways. No heap allocations in the hot LoRaWAN/BLE parse path.

pub const FRAME_MAGIC_0: u8 = 0x4C; // 'L'
pub const FRAME_MAGIC_1: u8 = 0x43; // 'C'
pub const FRAME_LEN: usize = 18;

pub const DecodeError = error{
    InvalidLength,
    BadMagic,
    CrcMismatch,
};

pub const CollarFrame = struct {
    collar_mac: [6]u8,
    tare_weight_kg: f32,
    headspace_kpa: u16,
    rssi_dbm: i8,
    battery_mv: u16,
    prv_venting: bool,
    frost_alarm: bool,
    seq: u16,
};

pub fn crc16Ccitt(data: []const u8) u16 {
    var crc: u16 = 0xFFFF;
    for (data) |b| {
        crc ^= @as(u16, b) << 8;
        var bit: u4 = 0;
        while (bit < 8) : (bit += 1) {
            if ((crc & 0x8000) != 0) {
                crc = (crc << 1) ^ 0x1021;
            } else {
                crc = crc << 1;
            }
        }
    }
    return crc;
}

pub fn decodePacket(buf: []const u8) DecodeError!CollarFrame {
    if (buf.len != FRAME_LEN) return DecodeError.InvalidLength;
    if (buf[0] != FRAME_MAGIC_0 or buf[1] != FRAME_MAGIC_1) return DecodeError.BadMagic;

    const expected_crc = std.mem.readInt(u16, buf[16..18], .big);
    const actual_crc = crc16Ccitt(buf[0..16]);
    if (expected_crc != actual_crc) return DecodeError.CrcMismatch;

    var mac: [6]u8 = undefined;
    @memcpy(&mac, buf[2..8]);

    // Signed decagrams (0.01 kg) from neck-collar strain gauge
    const tare_dag = std.mem.readInt(i16, buf[8..10], .big);
    const pressure_kpa = std.mem.readInt(u16, buf[10..12], .big);
    const rssi: i8 = @bitCast(buf[12]);
    const batt_raw = buf[13];
    const flags = buf[14];
    const seq = @as(u16, buf[15]);

    return CollarFrame{
        .collar_mac = mac,
        .tare_weight_kg = @as(f32, @floatFromInt(tare_dag)) * 0.01,
        .headspace_kpa = pressure_kpa,
        .rssi_dbm = rssi,
        .battery_mv = @as(u16, batt_raw) * 20,
        .prv_venting = (flags & 0x01) != 0,
        .frost_alarm = (flags & 0x02) != 0,
        .seq = seq,
    };
}

pub fn writeNdjsonLine(writer: anytype, frame: CollarFrame, recorded_epoch_ms: i64) !void {
    try writer.print(
        "{{\"collar_mac\":\"{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\"," +
            "\"tare_weight_kg\":{d:.2},\"headspace_kpa\":{d},\"rssi_dbm\":{d}," +
            "\"battery_mv\":{d},\"prv_venting\":{},\"frost_alarm\":{},\"recorded_ms\":{d}}}\n",
        .{
            frame.collar_mac[0],
            frame.collar_mac[1],
            frame.collar_mac[2],
            frame.collar_mac[3],
            frame.collar_mac[4],
            frame.collar_mac[5],
            frame.tare_weight_kg,
            frame.headspace_kpa,
            frame.rssi_dbm,
            frame.battery_mv,
            frame.prv_venting,
            frame.frost_alarm,
            recorded_epoch_ms,
        },
    );
}

pub fn main() !void {
    const stdin = std.io.getStdIn().reader();
    const stdout = std.io.getStdOut().writer();
    var pkt_buf: [FRAME_LEN]u8 = undefined;

    // TODO(tomas): batch-insert directly into cab SQLite WAL via C-ABI sqlite3_step
    // instead of piping NDJSON to the Android sync service.
    while (true) {
        const n = try stdin.readAll(&pkt_buf);
        if (n == 0) break;
        if (n < FRAME_LEN) continue;

        const frame = decodePacket(&pkt_buf) catch |err| {
            std.debug.print("neck_collar_ingestor: drop frame err={s}\n", .{@errorName(err)});
            continue;
        };

        const now_ms = std.time.milliTimestamp();
        try writeNdjsonLine(stdout, frame, now_ms);
    }
}

test "decode valid neck collar frame" {
    var raw = [_]u8{
        0x4C, 0x43,
        0xA4, 0xC1, 0x38, 0x09, 0x11, 0xFE,
        0x0C, 0xE4, // 3300 dag = 33.00 kg
        0x00, 0x96, // 150 kPa
        0x98,       // -104 dBm
        0xB4,       // 3600 mV
        0x01,       // prv_venting = true
        0x2A,       // seq 42
        0x00, 0x00,
    };
    const crc = crc16Ccitt(raw[0..16]);
    std.mem.writeInt(u16, raw[16..18], crc, .big);

    const f = try decodePacket(&raw);
    try std.testing.expectApproxEqAbs(@as(f32, 33.00), f.tare_weight_kg, 0.001);
    try std.testing.expectEqual(@as(u16, 150), f.headspace_kpa);
    try std.testing.expect(f.prv_venting);
    try std.testing.expect(!f.frost_alarm);
}
