const std = @import("std");
const framer = @import("lorawan_framer.zig");

pub const Config = struct {
    tenant_id: []const u8,
    gateway_id: []const u8,
    uplink_url: []const u8,
    spool_limit_bytes: usize = 64 * 1024 * 1024,
    rtt_throttle_ms: i64 = 1200,
};

pub const BatchSample = struct {
    collar_id: u32,
    sheave_pass: u32,
    hoistway_snr_db: i8,
    samples: [128]i16,
    decimated: bool,
};

pub const DaemonState = struct {
    cfg: Config,
    ring: [64]BatchSample,
    head: usize = 0,
    count: usize = 0,
    last_uplink_rtt_ms: i64 = 180,
    spool_bytes: usize = 0,
    emi_filter: framer.EmiFilter = .{},

    pub fn init(cfg: Config) DaemonState {
        return .{ .cfg = cfg, .ring = undefined };
    }

    pub fn ingestPacket(self: *DaemonState, raw_frame: []const u8, rssi: i16, snr: i8) !void {
        const pkt = framer.decodeFrame(raw_frame) catch |err| {
            self.emi_filter.recordCorruption();
            return err;
        };

        if (self.emi_filter.isWardLeonardSpike(pkt.samples[0..pkt.sample_len])) {
            return error.WardLeonardEmiSpike;
        }

        var batch = BatchSample{
            .collar_id = pkt.collar_id,
            .sheave_pass = pkt.sheave_pass,
            .hoistway_snr_db = snr,
            .samples = [_]i16{0} ** 128,
            .decimated = false,
        };

        // Workaround: machine-room cellular uplinks stall Litestream WAL replication past 4GB.
        // When cellular RTT spikes or local spool fills, decimate 500Hz -> 250Hz on idle passes.
        const should_decimate = self.last_uplink_rtt_ms > self.cfg.rtt_throttle_ms or
            self.spool_bytes > (self.cfg.spool_limit_bytes * 3 / 4);

        if (should_decimate) {
            var j: usize = 0;
            var i: usize = 0;
            while (i < pkt.sample_len and j < 128) : (i += 2) {
                batch.samples[j] = pkt.samples[i];
                j += 1;
            }
            batch.decimated = true;
        } else {
            const copy_len = @min(pkt.sample_len, 128);
            @memcpy(batch.samples[0..copy_len], pkt.samples[0..copy_len]);
        }

        _ = rssi;
        self.pushRing(batch);
    }

    fn pushRing(self: *DaemonState, batch: BatchSample) void {
        const idx = (self.head + self.count) % self.ring.len;
        self.ring[idx] = batch;
        if (self.count == self.ring.len) {
            self.head = (self.head + 1) % self.ring.len;
        } else {
            self.count += 1;
            self.spool_bytes += @sizeOf(BatchSample);
        }
    }

    pub fn flushReady(self: *DaemonState, writer: anytype) !usize {
        var flushed: usize = 0;
        const start = std.time.milliTimestamp();

        while (self.count > 0) {
            const item = self.ring[self.head];
            try std.fmt.format(writer, "{{\"collar_id\":{d},\"pass\":{d},\"snr\":{d},\"decimated\":{}}}\n", .{
                item.collar_id,
                item.sheave_pass,
                item.hoistway_snr_db,
                item.decimated,
            });
            self.head = (self.head + 1) % self.ring.len;
            self.count -= 1;
            self.spool_bytes -|= @sizeOf(BatchSample);
            flushed += 1;
        }

        self.last_uplink_rtt_ms = @max(1, std.time.milliTimestamp() - start);
        return flushed;
    }
};

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();

    var state = DaemonState.init(.{
        .tenant_id = "cleveland-traction-04",
        .gateway_id = "gw-armv7-mr02",
        .uplink_url = "https://ord.camberline.internal/ingest",
    });

    var stdout_buf = std.ArrayList(u8).init(gpa.allocator());
    defer stdout_buf.deinit();

    const flushed = try state.flushReady(stdout_buf.writer());
    std.log.info("rope_collar_daemon ready; flushed={d}", .{flushed});
}
