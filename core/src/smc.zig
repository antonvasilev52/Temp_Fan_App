//! SMC sensor access via the AppleSMC IOKit service. Reading needs no root.
//! Layout and constants follow public open-source implementations (macmon,
//! smcFanControl, iSMC). One connection, opened once, kept for the app
//! lifetime. All failures return null / false; the core never traps.
const std = @import("std");

pub const kern_return_t = c_int;
pub const mach_port_t = u32;

// ---- IOKit / mach externs (hand-declared, section 11 of the spec) ----
extern "c" fn IOServiceGetMatchingService(main_port: mach_port_t, matching: mach_port_t) mach_port_t;
extern "c" fn IOServiceMatching(name: [*:0]const u8) mach_port_t;
extern "c" fn IOServiceOpen(service: mach_port_t, owning_task: mach_port_t, kind: u32, connect: *mach_port_t) kern_return_t;
extern "c" fn IOServiceClose(service: mach_port_t) kern_return_t;
extern "c" fn IOObjectRelease(object: mach_port_t) kern_return_t;
extern "c" fn IOConnectCallStructMethod(
    connection: mach_port_t,
    selector: u32,
    input: *const anyopaque,
    input_size: usize,
    output: *anyopaque,
    output_size: *usize,
) kern_return_t;
extern "c" var mach_task_self_: mach_port_t;

// ---- Request/response struct: C layout, 80 bytes (spec section 5) ----
pub const Vers = extern struct {
    major: u8,
    minor: u8,
    build: u8,
    reserved: u8,
    release: u16,
};

pub const PLimit = extern struct {
    version: u16,
    length: u16,
    cpu: u32,
    gpu: u32,
    mem: u32,
};

pub const KeyInfo = extern struct {
    data_size: u32,
    data_type: u32,
    data_attr: u8,
};

pub const KeyData = extern struct {
    key: u32,
    vers: Vers,
    p_limit: PLimit,
    key_info: KeyInfo,
    result: u8,
    status: u8,
    data8: u8,
    data32: u32,
    bytes: [32]u8,
};

comptime {
    std.debug.assert(@sizeOf(KeyData) == 80);
}

const SMC_SELECTOR: u32 = 2; // CallSMC
const CMD_READ_KEYINFO: u8 = 9;
const CMD_READ_BYTES: u8 = 5;
const CMD_READ_INDEX: u8 = 8;
const RESULT_KEY_NOT_FOUND: u8 = 0x84;

pub fn fourcc(s: *const [4]u8) u32 {
    return (@as(u32, s[0]) << 24) | (@as(u32, s[1]) << 16) | (@as(u32, s[2]) << 8) | @as(u32, s[3]);
}

/// Inverse of `fourcc`: the printable four-character name of an SMC u32.
/// The driver packs names most-significant character first, so a plain
/// `@bitCast` would print them reversed (e.g. `#KEY` as `YEK#`).
pub fn nameBytes(v: u32) [4]u8 {
    return .{ @truncate(v >> 24), @truncate(v >> 16), @truncate(v >> 8), @truncate(v) };
}

fn typeFourcc(s: *const [4]u8) u32 {
    return fourcc(s);
}

// SMC fourccs: the float type is spelled "flt " on some keys and " flt" on
// others (spec section 5 writes it space-padded). Accept both spellings;
// milestone M0 (sensor-probe) shows which one this machine actually reports.
const TYPE_FLT = typeFourcc("flt ");
const TYPE_FLT_ALT = typeFourcc(" flt");
const TYPE_UI8 = typeFourcc("ui8 ");
const TYPE_UI8_ALT = typeFourcc(" ui8");
const TYPE_UI16 = typeFourcc("ui16");
const TYPE_UI32 = typeFourcc("ui32");
const TYPE_SP78 = typeFourcc("sp78");
const TYPE_FPE2 = typeFourcc("fpe2");

const MAX_CACHED_KEYS = 96;

const CachedInfo = struct {
    key: u32 = 0,
    size: u8 = 0,
    type: u32 = 0,
};

/// Diagnostics for the THERMO_DEBUG dump: why discoverTgKeys found what it
/// found. Zero values mean "not reached".
pub const DiscoveryTrace = struct {
    key_count: i64 = -1, // #KEY value; -1 = the read itself failed
    index_fail: i32 = -1, // first enumeration index that failed; -1 = none
    accepted: [16]u32 = @splat(0), // Tg* keys kept
    n_accepted: usize = 0,
    rejected: [16]u32 = @splat(0), // Tg* keys dropped (type not float)
    n_rejected: usize = 0,
};

pub const Smc = struct {
    conn: mach_port_t = 0,
    infos: [MAX_CACHED_KEYS]CachedInfo = @splat(CachedInfo{}),
    n_infos: usize = 0,
    tg_keys: [64]u32 = @splat(0),
    n_tg: usize = 0,
    trace: DiscoveryTrace = .{},

    /// Opens the AppleSMC user client and discovers the Tg* temperature
    /// keys. Returns null when the service is unavailable.
    pub fn init() ?Smc {
        const service = IOServiceGetMatchingService(0, IOServiceMatching("AppleSMC"));
        if (service == 0) return null;
        defer _ = IOObjectRelease(service);
        var conn: mach_port_t = 0;
        const rc = IOServiceOpen(service, mach_task_self_, 0, &conn);
        if (rc != 0 or conn == 0) return null;
        var self = Smc{ .conn = conn };
        self.discoverTgKeys();
        return self;
    }

    pub fn deinit(self: *Smc) void {
        if (self.conn != 0) _ = IOServiceClose(self.conn);
        self.conn = 0;
    }

    fn call(self: *Smc, in: *const KeyData, out: *KeyData) bool {
        var out_size: usize = @sizeOf(KeyData);
        const rc = IOConnectCallStructMethod(self.conn, SMC_SELECTOR, in, @sizeOf(KeyData), out, &out_size);
        if (rc != 0) return false;
        if (out_size != @sizeOf(KeyData)) return false;
        return out.result == 0;
    }

    /// Step A of the two-step read: fetch and cache data_size/data_type.
    fn keyInfo(self: *Smc, key: u32) ?CachedInfo {
        for (self.infos[0..self.n_infos]) |info| {
            if (info.key == key) return info;
        }
        var in = std.mem.zeroes(KeyData);
        var out = std.mem.zeroes(KeyData);
        in.key = key;
        in.data8 = CMD_READ_KEYINFO;
        if (!self.call(&in, &out)) return null;
        if (out.key_info.data_size == 0 or out.key_info.data_size > 32) return null;
        const info = CachedInfo{
            .key = key,
            .size = @intCast(out.key_info.data_size),
            .type = out.key_info.data_type,
        };
        // When the cache is full, still answer the query (one uncached SMC
        // call) instead of failing every subsequent key read forever.
        if (self.n_infos < MAX_CACHED_KEYS) {
            self.infos[self.n_infos] = info;
            self.n_infos += 1;
        }
        return info;
    }

    /// Step B: read the value bytes. Returns the slice of `buf` holding the
    /// value plus the cached type, or null on any failure (including
    /// result 0x84, key not found).
    pub fn readKey(self: *Smc, key: u32, buf: *[32]u8) ?struct { bytes: []u8, type: u32 } {
        const info = self.keyInfo(key) orelse return null;
        var in = std.mem.zeroes(KeyData);
        var out = std.mem.zeroes(KeyData);
        in.key = key;
        in.key_info.data_size = info.size;
        in.data8 = CMD_READ_BYTES;
        if (!self.call(&in, &out)) return null;
        // result != 0 (e.g. 0x84 key not found) is handled by call(); a key
        // that reports success but no bytes is still a failure.
        if (info.size == 0) return null;
        @memcpy(buf[0..info.size], out.bytes[0..info.size]);
        return .{ .bytes = buf[0..info.size], .type = info.type };
    }

    /// Convenience: decode a key as f32 in its natural unit.
    pub fn readFloat(self: *Smc, key: *const [4]u8) ?f32 {
        var buf: [32]u8 = undefined;
        const r = self.readKey(fourcc(key), &buf) orelse return null;
        return decodeFloat(r.bytes, r.type);
    }

    /// Key name (FourCC) at enumeration `index`, or null on failure.
    pub fn keyAtIndex(self: *Smc, index: u32) ?u32 {
        var in = std.mem.zeroes(KeyData);
        var out = std.mem.zeroes(KeyData);
        in.data8 = CMD_READ_INDEX;
        in.data32 = index;
        if (!self.call(&in, &out)) return null;
        return out.key;
    }

    fn discoverTgKeys(self: *Smc) void {
        var buf: [32]u8 = undefined;
        const count_raw = self.readKey(fourcc("#KEY"), &buf) orelse return;
        const count = decodeFloat(count_raw.bytes, count_raw.type) orelse return;
        self.trace.key_count = @intFromFloat(count);
        if (count <= 0 or count > 10000) return;
        var i: u32 = 0;
        while (i < @as(u32, @intFromFloat(count))) : (i += 1) {
            const key = self.keyAtIndex(i) orelse {
                self.trace.index_fail = @intCast(i);
                return;
            };
            const name = nameBytes(key);
            if (name[0] == 'T' and name[1] == 'g' and self.n_tg < self.tg_keys.len) {
                // Keep only float-typed Tg* keys (spec section 5.4).
                if (self.keyInfo(key)) |info| {
                    if (info.type == TYPE_FLT or info.type == TYPE_FLT_ALT) {
                        self.tg_keys[self.n_tg] = key;
                        self.n_tg += 1;
                        if (self.trace.n_accepted < self.trace.accepted.len) {
                            self.trace.accepted[self.trace.n_accepted] = key;
                            self.trace.n_accepted += 1;
                        }
                    } else if (self.trace.n_rejected < self.trace.rejected.len) {
                        self.trace.rejected[self.trace.n_rejected] = key;
                        self.trace.n_rejected += 1;
                    }
                }
            }
        }
    }

    /// Maximum over all discovered Tg* keys with a plausible value.
    pub fn gpuTemp(self: *Smc) ?f32 {
        var best: ?f32 = null;
        for (self.tg_keys[0..self.n_tg]) |key| {
            var buf: [32]u8 = undefined;
            const r = self.readKey(key, &buf) orelse continue;
            const v = decodeFloat(r.bytes, r.type) orelse continue;
            if (v <= 0 or v >= 150) continue;
            best = if (best) |b| (if (v > b) v else b) else v;
        }
        return best;
    }
};

/// Decodes a value by SMC data type. Floats are little-endian; integer and
/// fixed-point types are big-endian (defensive support per spec section 5.5).
pub fn decodeFloat(bytes: []const u8, data_type: u32) ?f32 {
    if (bytes.len == 0) return null;
    switch (data_type) {
        TYPE_FLT, TYPE_FLT_ALT => {
            if (bytes.len < 4) return null;
            const bits = std.mem.readInt(u32, bytes[0..4], .little);
            return @as(f32, @bitCast(bits));
        },
        TYPE_UI8, TYPE_UI8_ALT => {
            return @floatFromInt(bytes[0]);
        },
        TYPE_UI16 => {
            if (bytes.len < 2) return null;
            return @floatFromInt(std.mem.readInt(u16, bytes[0..2], .big));
        },
        TYPE_UI32 => {
            if (bytes.len < 4) return null;
            return @floatFromInt(std.mem.readInt(u32, bytes[0..4], .big));
        },
        TYPE_SP78 => {
            // Signed fixed point: 1 sign, 7 integer, 8 fractional bits.
            if (bytes.len < 2) return null;
            const raw: i16 = @bitCast(std.mem.readInt(u16, bytes[0..2], .big));
            return @as(f32, @floatFromInt(raw)) / 256.0;
        },
        TYPE_FPE2 => {
            // Fixed point with 2 fractional bits, big-endian, size varies.
            if (bytes.len > 4) return null;
            var raw: u32 = 0;
            for (bytes) |b| raw = (raw << 8) | b;
            return @as(f32, @floatFromInt(raw)) / 4.0;
        },
        else => return null,
    }
}

test "KeyData is 80 bytes" {
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(KeyData));
}

test "fourcc" {
    try std.testing.expectEqual(@as(u32, 0x46304163), fourcc("F0Ac"));
    try std.testing.expectEqual(@as(u32, 0x234B4559), fourcc("#KEY"));
    // nameBytes is the exact inverse, used for printing and Tg* matching.
    const a = nameBytes(fourcc("F0Ac"));
    const b = nameBytes(fourcc("#KEY"));
    try std.testing.expectEqualStrings("F0Ac", &a);
    try std.testing.expectEqualStrings("#KEY", &b);
}

test "decode every data type" {
    // " flt ": little-endian f32, 46.5 degC.
    var f: [4]u8 = undefined;
    std.mem.writeInt(u32, &f, @bitCast(@as(f32, 46.5)), .little);
    try std.testing.expectApproxEqAbs(@as(f32, 46.5), decodeFloat(&f, TYPE_FLT).?, 0.001);
    // ui8: fan count 2.
    try std.testing.expectEqual(@as(f32, 2), decodeFloat(&[_]u8{2}, TYPE_UI8).?);
    // ui16 big-endian.
    try std.testing.expectEqual(@as(f32, 0x1234), decodeFloat(&[_]u8{ 0x12, 0x34 }, TYPE_UI16).?);
    // ui32 big-endian: #KEY count.
    try std.testing.expectEqual(@as(f32, 512), decodeFloat(&[_]u8{ 0, 0, 2, 0 }, TYPE_UI32).?);
    // sp78: 0x2E80 = 46.5 (signed, 8 fractional bits).
    try std.testing.expectApproxEqAbs(@as(f32, 46.5), decodeFloat(&[_]u8{ 0x2E, 0x80 }, TYPE_SP78).?, 0.001);
    // sp78 negative: 0xFF00 = -1.0.
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), decodeFloat(&[_]u8{ 0xFF, 0x00 }, TYPE_SP78).?, 0.001);
    // fpe2: 0x2AAC (10924) / 4 = 2731.
    try std.testing.expectApproxEqAbs(@as(f32, 2731), decodeFloat(&[_]u8{ 0x2A, 0xAC }, TYPE_FPE2).?, 0.01);
    // Unknown type and empty input fail, never trap.
    try std.testing.expect(decodeFloat(&f, 0x12345678) == null);
    try std.testing.expect(decodeFloat(&[_]u8{}, TYPE_UI8) == null);
}
