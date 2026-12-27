const std = @import("std");

pub const FrameHeaderSize = 10;

pub const DecodedPacket = struct {
    collar_id: u32,
    sheave_pass: u32,
    sample_len: usize,
    samples: [128]i16,
};

pub const DecodeError = error{
    FrameTooShort,
    BadMagic,
    CrcMismatch,
    PayloadTruncated,
};

pub const EmiFilter = struct {
    total_frames: u32 = 0,
    corrupted_frames: u32 = 0,

    pub fn recordCorruption(self: *EmiFilter) void {
        self.total_frames +%= 1;
        self.corrupted_frames +%= 1;
    }

    pub fn shouldRequestSf10Fallback(self: *const EmiFilter) bool {
        if (self.total_frames < 20) return false;
        return (self.corrupted_frames * 100) / self.total_frames > 18;
    }

    // 1970s Ward-Leonard DC motor-generator sets emit sharp 120Hz brush-arcing transients
    // that saturate the Hall-effect front end for 1-2 samples.
    pub fn isWardLeonardSpike(_: *EmiFilter, samples: []const i16) bool {
        if (samples.len < 4) return false;
        var spike_count: usize = 0;
        for (samples) |s| {
            if (s > 31000 or s < -31000) spike_count += 1;
        }
        return spike_count >= 2 and spike_count <= 4;
    }
};

pub fn crc16Ccitt(data: []const u8) u16 {
    var crc: u16 = 0xFFFF;
    for (data) |b| {
        crc ^= @as(u16, b) << 8;
        var i: u8 = 0;
        while (i < 8) : (i += 1) {
            if ((crc & 0x8000) != 0) {
                crc = (crc << 1) ^ 0x1021;
            } else {
                crc <<= 1;
            }
        }
    }
    return crc;
}

pub fn decodeFrame(buf: []const u8) DecodeError!DecodedPacket {
    if (buf.len < FrameHeaderSize + 2) return error.FrameTooShort;
    if (buf[0] != 0xCB or buf[1] != 0x4D) return error.BadMagic;

    const collar_id = std.mem.readInt(u32, buf[2..6], .big);
    const sheave_pass = std.mem.readInt(u32, buf[6..10], .big);
    const payload_bytes = buf.len - FrameHeaderSize - 2;
    if (payload_bytes % 2 != 0 or payload_bytes == 0) return error.PayloadTruncated;

    const expected_crc = std.mem.readInt(u16, buf[buf.len - 2 ..][0..2], .big);
    const actual_crc = crc16Ccitt(buf[0 .. buf.len - 2]);
    if (expected_crc != actual_crc) return error.CrcMismatch;

    const sample_count = @min(payload_bytes / 2, 128);
    var pkt = DecodedPacket{
        .collar_id = collar_id,
        .sheave_pass = sheave_pass,
        .sample_len = sample_count,
        .samples = [_]i16{0} ** 128,
    };

    var i: usize = 0;
    while (i < sample_count) : (i += 1) {
        const off = FrameHeaderSize + (i * 2);
        pkt.samples[i] = std.mem.readInt(i16, buf[off .. off + 2][0..2], .little);
    }

    return pkt;
}
