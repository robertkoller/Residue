const std = @import("std");
const net = std.net;

// gateway_ziggurat: BeagleBone Black (ARMv7) Modbus poller & WireGuard shipper.
// Workaround for eMMC flash wear at 11 packinghouses: buffer telemetry in a
// RAM ring buffer and only flush to SQLite WAL every 60s or when WAN is down >90s.

pub const TelemetryFrame = extern struct {
    timestamp_unix: i64,
    room_id: u16,
    o2_x100: u16,
    co2_x100: u16,
    ethylene_ppb: u32,
    supply_air_fx10: i16,
    return_air_fx10: i16,
    pressure_pa_x10: i16,
    flags: u16,
};

pub fn RingBuffer(comptime T: type, comptime capacity: usize) type {
    return struct {
        items: [capacity]T = undefined,
        head: usize = 0,
        tail: usize = 0,
        count: usize = 0,

        const Self = @This();

        pub fn push(self: *Self, item: T) void {
            self.items[self.head] = item;
            self.head = (self.head + 1) % capacity;
            if (self.count == capacity) {
                self.tail = (self.tail + 1) % capacity;
            } else {
                self.count += 1;
            }
        }

        pub fn drainBatch(self: *Self, out: []T) usize {
            var n: usize = 0;
            while (n < out.len and self.count > 0) : (n += 1) {
                out[n] = self.items[self.tail];
                self.tail = (self.tail + 1) % capacity;
                self.count -= 1;
            }
            return n;
        }
    };
}

pub fn modbusCrc16(buf: []const u8) u16 {
    var crc: u16 = 0xFFFF;
    for (buf) |byte| {
        crc ^= @as(u16, byte);
        var bit: u4 = 0;
        while (bit < 8) : (bit += 1) {
            if ((crc & 0x0001) != 0) {
                crc = (crc >> 1) ^ 0xA001;
            } else {
                crc >>= 1;
            }
        }
    }
    return crc;
}

pub fn decodeRegisterFrame(room_id: u16, raw_regs: [6]u16, now_unix: i64) TelemetryFrame {
    return TelemetryFrame{
        .timestamp_unix = now_unix,
        .room_id = room_id,
        .o2_x100 = raw_regs[0],
        .co2_x100 = raw_regs[1],
        .ethylene_ppb = @as(u32, raw_regs[2]) * 10,
        .supply_air_fx10 = @bitCast(raw_regs[3]),
        .return_air_fx10 = @bitCast(raw_regs[4]),
        .pressure_pa_x10 = @bitCast(raw_regs[5]),
        .flags = 0,
    };
}

pub const ShipperConfig = struct {
    wg_endpoint_ip: []const u8 = "10.44.0.1",
    wg_port: u16 = 5510,
    emmc_flush_interval_sec: i64 = 60,
    wan_outage_spool_sec: i64 = 90,
};

pub fn sendOverWireGuard(cfg: ShipperConfig, batch: []const TelemetryFrame) !void {
    const addr = try net.Address.parseIp4(cfg.wg_endpoint_ip, cfg.wg_port);
    const sock = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.DGRAM, 0);
    defer std.posix.close(sock);

    const bytes = std.mem.sliceAsBytes(batch);
    _ = try std.posix.sendto(sock, bytes, 0, &addr.any, addr.getOsSockLen());
}

pub fn flushToSqliteSpool(batch: []const TelemetryFrame, writer: anytype) !void {
    // Caller opens SQLite with PRAGMA synchronous = NORMAL and wal_autocheckpoint = 0
    // to avoid hammering BBB eMMC during multi-day rural DSL cuts.
    for (batch) |frame| {
        try writer.print(
            "INSERT INTO spool_frames(ts, room_id, o2, co2, eth_ppb) VALUES ({d},{d},{d},{d},{d});\n",
            .{ frame.timestamp_unix, frame.room_id, frame.o2_x100, frame.co2_x100, frame.ethylene_ppb },
        );
    }
}

test "modbus crc16 matches known holding register request" {
    const req = [_]u8{ 0x01, 0x03, 0x00, 0x00, 0x00, 0x06 };
    try std.testing.expectEqual(@as(u16, 0x0BC5), modbusCrc16(&req));
}

test "ring buffer overwrites oldest frame on overflow" {
    var rb = RingBuffer(u32, 2){};
    rb.push(10);
    rb.push(20);
    rb.push(30);
    var out: [2]u32 = undefined;
    const n = rb.drainBatch(&out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(u32, 20), out[0]);
    try std.testing.expectEqual(@as(u32, 30), out[1]);
}
