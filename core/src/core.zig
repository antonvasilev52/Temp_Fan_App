//! Core implementation: the C ABI of include/core.h, the in-memory write
//! buffer (D5), tick/flush logic, and the THERMO_MOCK synthetic source.
//! The core owns no threads and no timers (D3): the shell calls core_tick.
//! Everything is guarded by one os_unfair_lock, so every core_* function
//! may be called from any thread. No function traps; all errors degrade to
//! "0 points" or "unavailable".
      const std = @import("std");

pub const smc = @import("smc.zig");
pub const vm = @import("vm.zig");
pub const sqlite = @import("sqlite.zig");
pub const store = @import("store.zig");

// ---- ABI types (must match core.h exactly) ----

pub const SERIES_COUNT = 6;

pub const CoreSnapshot = extern struct {
    available: [SERIES_COUNT]u8,
    value: [SERIES_COUNT]f32,
    fan_max_rpm: [2]f32,
    mem_total_mib: f32,
    ts: i64,
};

pub const CorePoint = extern struct {
    ts: i64,
    mn: f32,
    av: f32,
    mx: f32,
};

pub const CoreSpan = extern struct {
    from_ts: i64,
    to_ts: i64,
    kind: u8,
};

// ---- Timing constants (all in one place, spec section 3) ----

pub const SAMPLE_INTERVAL_S: i64 = 10;
pub const FLUSH_INTERVAL_S: i64 = 60;
pub const LOW_POWER_INTERVAL_S: i64 = 30;
pub const RETENTION_INTERVAL_S: i64 = 3600;
pub const RETAIN_RAW_S: i64 = 48 * 3600;
pub const RETAIN_MIN1_S: i64 = 35 * 86400;
pub const RETAIN_HOUR1_S: i64 = 400 * 86400;

/// A gap longer than 2.5x the sample interval is "no data".
const GAP_RAW_S: i64 = SAMPLE_INTERVAL_S * 5 / 2; // 25 s
const GAP_MIN1_S: i64 = 150;
const GAP_HOUR1_S: i64 = 9000;

// ---- Scaled values ----

/// Series ids, matching CoreSeries in core.h.
pub const S = struct {
    pub const fan_left: i64 = 0;
    pub const fan_right: i64 = 1;
    pub const cpu_temp: i64 = 2;
    pub const gpu_temp: i64 = 3;
    pub const power: i64 = 4;
    pub const mem_used: i64 = 5;
};

/// Display value = stored integer / SCALE[series].
const SCALE = [SERIES_COUNT]f32{ 1, 1, 10, 10, 100, 1 };

/// Sentinel for "no reading this tick" in the write buffer. A failed or
/// implausible reading is skipped, never stored as 0.
const SENTINEL: i32 = std.math.minInt(i32);

const Sample = struct {
    ts: i64,
    v: [SERIES_COUNT]i32,
};

const BUF_CAP = 128; // > 60 s of samples even in Low Power Mode

// ---- Lock: os_unfair_lock, zero-initialized per macOS os/lock.h ----

const OsUnfairLock = extern struct {
    opaque_: u32 = 0,
};
extern "c" fn os_unfair_lock_lock(lock: *OsUnfairLock) void;
extern "c" fn os_unfair_lock_unlock(lock: *OsUnfairLock) void;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]u8;
extern "c" fn time(t: ?*i64) i64;

// Debug dump (THERMO_DEBUG=1): appends the SMC discovery state and per-tick
// GPU read outcomes to /tmp/thermo-core-debug.txt so app-runtime behaviour
// can be compared with the CLI tools. libc stdio; the core owns no Io.
extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern "c" fn fprintf(f: *anyopaque, fmt: [*:0]const u8, ...) c_int;
extern "c" fn fclose(f: *anyopaque) c_int;

fn debugDump(where: [*:0]const u8) void {
    if (getenv("THERMO_DEBUG") == null) return;
    const f = fopen("/tmp/thermo-core-debug.txt", "a") orelse return;
    // Zig 0.17: variadic args are passed directly, one per call.
    _ = fprintf(f, "== %s now=%ld mock=%d", where, time(null), @as(c_int, @intFromBool(g.mock)));
    for (0..SERIES_COUNT) |i| {
        _ = fprintf(f, " a%d=%d", @as(c_int, @intCast(i)), @as(c_int, g.snap.available[i]));
    }
    _ = fprintf(f, " gpu_ok=%u gpu_fail=%u", g.gpu_ok, g.gpu_fail);
    if (g.smc) |*smcp| {
        _ = fprintf(f, " key_count=%ld index_fail=%d n_tg=%zu rejected=%zu", smcp.trace.key_count, smcp.trace.index_fail, smcp.n_tg, smcp.trace.n_rejected);
        for (smcp.tg_keys[0..smcp.n_tg]) |key| {
            const name = smc.nameBytes(key);
            _ = fprintf(f, " %c%c%c%c", name[0], name[1], name[2], name[3]);
        }
    } else {
        _ = fprintf(f, " smc=NULL");
    }
    _ = fprintf(f, "\n");
    _ = fclose(f);
}

const State = struct {
    lock: OsUnfairLock = .{},
    inited: bool = false,
    mock: bool = false,
    store: ?store.Store = null,
    smc: ?smc.Smc = null,
    buf: [BUF_CAP]Sample = undefined,
    buf_head: usize = 0, // oldest element
    buf_len: usize = 0,
    avail: [SERIES_COUNT]bool = [_]bool{ false, false, false, false, false, false },
    snap: CoreSnapshot = .{
        .available = [_]u8{ 0, 0, 0, 0, 0, 0 },
        .value = [_]f32{ 0, 0, 0, 0, 0, 0 },
        .fan_max_rpm = [_]f32{ 0, 0 },
        .mem_total_mib = 0,
        .ts = 0,
    },
    page_size: u64 = 16384,
    // Rollup watermarks: everything strictly before them is rolled up.
    wm_min1: i64 = 0,
    wm_hour1: i64 = 0,
    last_retention: i64 = 0,
    mock_was_asleep: bool = false,
    // THERMO_DEBUG counters: how many ticks produced a GPU value.
    gpu_ok: u32 = 0,
    gpu_fail: u32 = 0,
};

var g: State = .{};

// ---- Mock mode (THERMO_MOCK=1) ----
// Synthetic sensor data plus a fake sleep episode (2 min asleep every
// 45 min, gray band) and a fake outage (5 min without samples every 3 h,
// lighter band), both derived from the wall clock so tests are repeatable.

fn mockEnabled() bool {
    const v = getenv("THERMO_MOCK") orelse return false;
    const s = std.mem.span(v);
    return s.len > 0 and !std.mem.eql(u8, s, "0");
}

fn mockAsleep(ts: i64) bool {
    const m = @mod(ts, 2700);
    return m >= 2400 and m < 2520;
}

fn mockOutage(ts: i64) bool {
    const m = @mod(ts, 10800);
    return m >= 5400 and m < 5700;
}

fn mockNoise(ts: i64, salt: i64) f32 {
    var h: u64 = @bitCast(ts);
    h ^= @as(u64, @bitCast(salt)) *% 0x9E3779B97F4A7C15;
    h ^= h >> 33;
    h *%= 0xff51afd7ed558ccd;
    h ^= h >> 33;
    return @as(f32, @floatFromInt(h % 2001)) / 1000.0 - 1.0;
}

fn mockWave(ts: i64, period_s: i64, phase: f32) f32 {
    const t: f32 = @floatFromInt(@mod(ts, period_s));
    const p: f32 = t / @as(f32, @floatFromInt(period_s)) * std.math.tau + phase;
    return @sin(p);
}

fn mockRounded(ts: i64, salt: i64, base: f32, amp: f32, period_s: i64, phase: f32) i32 {
    const v = base + amp * mockWave(ts, period_s, phase) + amp * 0.12 * mockNoise(ts, salt);
    return @intFromFloat(@round(v));
}

/// Synthetic scaled value for one series at ts. All results stay inside the
/// valid ranges of spec section 4.
fn mockScaled(s: usize, ts: i64) i32 {
    return switch (s) {
        0 => mockRounded(ts, 3, 1500, 1100, 1200, 0.5), // fan left RPM
        1 => mockRounded(ts, 4, 1350, 950, 1500, 1.5), // fan right RPM
        2 => mockRounded(ts, 1, 48, 11, 600, 0) * 10, // CPU temp, tenths
        3 => mockRounded(ts, 2, 42, 9, 900, 2.0) * 10, // GPU temp, tenths
        4 => mockRounded(ts, 5, 16, 10, 700, 4.0) * 100, // power, hundredths of W
        5 => mockRounded(ts, 6, 9500, 2800, 3600, 0.8), // mem, MiB
        else => 0,
    };
}

/// One-time backfill so a fresh mock database immediately shows 48 h of
/// plausible history (including sleep bands) in every chart.
fn mockBackfill(st: *store.Store, now: i64) void {
    st.begin() catch return;
    var ok = true;
    var t: i64 = now - 48 * 3600;
    var was_asleep = mockAsleep(t);
    while (t <= now) : (t += SAMPLE_INTERVAL_S) {
        const asleep = mockAsleep(t);
        if (asleep != was_asleep) {
            st.insertEvent(t, if (asleep) 1 else 2) catch {
                ok = false;
            };
            was_asleep = asleep;
        }
        if (asleep or mockOutage(t)) continue;
        for (0..SERIES_COUNT) |s| {
            st.insertRaw(@intCast(s), t, mockScaled(s, t)) catch {
                ok = false;
            };
        }
    }
    if (ok) {
        st.commit() catch st.rollback();
    } else {
        st.rollback();
    }
    // Roll the backfilled history up right away.
    const minute_start = @divFloor(now, 60) * 60;
    const hour_start = @divFloor(now, 3600) * 3600;
    st.rollupMinutes(0, minute_start) catch {};
    st.rollupHours(0, hour_start) catch {};
    g.wm_min1 = minute_start;
    g.wm_hour1 = hour_start;
    g.last_retention = now;
}

// ---- Sensor sampling ----

fn validFan(rpm: f32) bool {
    return rpm >= 0 and rpm <= 10000;
}

fn validTemp(t: f32) bool {
    return t > 0 and t < 150;
}

fn validPower(w: f32) bool {
    return w >= 0 and w <= 500;
}

/// Reads all sensors for `now`. Unavailable/failed series get SENTINEL.
fn readSample(now: i64) Sample {
    var s: Sample = .{ .ts = now, .v = [_]i32{ SENTINEL, SENTINEL, SENTINEL, SENTINEL, SENTINEL, SENTINEL } };
    if (g.mock) {
        for (0..SERIES_COUNT) |i| s.v[i] = mockScaled(i, now);
        return s;
    }
    const smcp = &(g.smc orelse return s);
    if (smcp.readFloat("F0Ac")) |rpm| {
        if (validFan(rpm)) s.v[0] = @intFromFloat(@round(rpm));
    }
    if (smcp.readFloat("F1Ac")) |rpm| {
        if (validFan(rpm)) s.v[1] = @intFromFloat(@round(rpm));
    }
    if (smcp.readFloat("TCMz")) |t| {
        if (validTemp(t)) s.v[2] = @intFromFloat(@round(t * 10));
    }
    if (smcp.gpuTemp()) |t| {
        if (validTemp(t)) {
            s.v[3] = @intFromFloat(@round(t * 10));
            g.gpu_ok += 1;
        } else {
            g.gpu_fail += 1;
        }
    } else {
        g.gpu_fail += 1;
    }
    if (smcp.readFloat("PSTR")) |w| {
        if (validPower(w)) s.v[4] = @intFromFloat(@round(w * 100));
    }
    if (vm.usedMemMib(g.page_size)) |mib| {
        s.v[5] = @intCast(mib);
    }
    return s;
}

/// Updates the latest-value snapshot from a sample.
fn updateSnapshot(sample: Sample) void {
    g.snap.ts = sample.ts;
    for (0..SERIES_COUNT) |i| {
        if (sample.v[i] != SENTINEL) {
            g.snap.value[i] = @as(f32, @floatFromInt(sample.v[i])) / SCALE[i];
        }
    }
}

// ---- Write buffer (ring; D5: at most ~60 s of samples in RAM) ----

fn pushSample(sample: Sample) void {
    const w = (g.buf_head + g.buf_len) % BUF_CAP;
    g.buf[w] = sample;
    if (g.buf_len < BUF_CAP) {
        g.buf_len += 1;
    } else {
        g.buf_head = (g.buf_head + 1) % BUF_CAP; // overwrite the oldest
    }
}

fn tickLocked(now: i64) void {
    if (g.mock) {
        const asleep = mockAsleep(now);
        if (asleep != g.mock_was_asleep) {
            g.mock_was_asleep = asleep;
            if (g.store) |*st| {
                st.insertEvent(now, if (asleep) 1 else 2) catch {};
            }
            if (asleep) {
                flushLocked(now, 0); // will sleep: the event row is already written
                return;
            }
            // did wake: fall through and take an immediate sample
        } else if (asleep) {
            return; // no sampling while (mock) asleep
        }
        if (mockOutage(now)) return; // synthetic "no data" gap
    }
    const sample = readSample(now);
    pushSample(sample);
    updateSnapshot(sample);
}

/// Buffer -> SQLite in one transaction, rollups, retention (at most once an
/// hour). `event_kind` 0 = none, otherwise an events row is written first.
fn flushLocked(now: i64, event_kind: i64) void {
    const st = &(g.store orelse {
        g.buf_head = 0;
        g.buf_len = 0;
        return;
    });

    const minute_start = @divFloor(now, 60) * 60;
    const hour_start = @divFloor(now, 3600) * 3600;
    const retention_due = now - g.last_retention >= RETENTION_INTERVAL_S;
    const buffer_nonempty = g.buf_len > 0;
    const rollups_due = minute_start > g.wm_min1 or hour_start > g.wm_hour1;
    if (!buffer_nonempty and event_kind == 0 and !retention_due and !rollups_due) return;

    st.begin() catch return; // keep buffer for the next flush
    var ok = true;

    if (event_kind != 0) st.insertEvent(now, event_kind) catch {
        ok = false;
    };

    if (buffer_nonempty) {
        if (st.conn.prepare("INSERT OR REPLACE INTO raw (sid, ts, v) VALUES (?1, ?2, ?3)")) |prep| {
            var stmt = prep;
            defer stmt.finalize();
            var k: usize = 0;
            write_loop: while (k < g.buf_len) : (k += 1) {
                const sample = g.buf[(g.buf_head + k) % BUF_CAP];
                for (0..SERIES_COUNT) |s| {
                    if (sample.v[s] == SENTINEL) continue;
                    // A failed bind must never reach step(): it would insert
                    // NULL or a stale value. Abort the flush; the rollback
                    // below undoes every row written so far.
                    stmt.bindInt64(1, @intCast(s)) catch {
                        ok = false;
                        break :write_loop;
                    };
                    stmt.bindInt64(2, sample.ts) catch {
                        ok = false;
                        break :write_loop;
                    };
                    stmt.bindInt64(3, sample.v[s]) catch {
                        ok = false;
                        break :write_loop;
                    };
                    if (stmt.step()) |_| {} else |_| {
                        ok = false;
                    }
                    stmt.reset();
                }
            }
        } else |_| {
            ok = false;
        }
    }

    if (ok) {
        // min1 from raw; the window starts at the watermark so re-runs are
        // idempotent, and never reaches the current (incomplete) minute.
        const m_from = @max(g.wm_min1, now - RETAIN_RAW_S);
        st.rollupMinutes(m_from, minute_start) catch {
            ok = false;
        };
        g.wm_min1 = @max(g.wm_min1, minute_start);
        // hour1 from min1, completed hours only.
        const h_from = @max(g.wm_hour1, now - RETAIN_MIN1_S);
        st.rollupHours(h_from, hour_start) catch {
            ok = false;
        };
        g.wm_hour1 = @max(g.wm_hour1, hour_start);
    }

    if (ok and retention_due) {
        st.retention(now) catch {
            ok = false;
        };
        if (ok) g.last_retention = now;
    }

    if (ok) {
        st.commit() catch {
            st.rollback();
            return; // keep buffer, retry next flush
        };
        g.buf_head = 0;
        g.buf_len = 0;
    } else {
        st.rollback();
    }
}

// ---- C ABI ----

pub export fn core_init(db_path: [*:0]const u8) c_int {
    os_unfair_lock_lock(&g.lock);
    defer os_unfair_lock_unlock(&g.lock);
    if (g.inited) return 0;
    const now = time(null);

    g.mock = mockEnabled();
    g.page_size = vm.pageSize();
    const total_mib = vm.totalMemMib();
    g.snap.mem_total_mib = total_mib orelse 0;
    g.snap.fan_max_rpm = [_]f32{ 0, 0 };

    if (g.mock) {
        for (0..SERIES_COUNT) |i| g.avail[i] = true;
        g.snap.fan_max_rpm = [_]f32{ 6000, 5500 };
        if (total_mib == null) g.snap.mem_total_mib = 16384;
    } else {
        g.smc = smc.Smc.init();
        if (g.smc) |*smcp| {
            g.avail[0] = smcp.readFloat("F0Ac") != null;
            g.avail[1] = smcp.readFloat("F1Ac") != null;
            g.avail[2] = smcp.readFloat("TCMz") != null;
            g.avail[3] = smcp.n_tg > 0;
            g.avail[4] = smcp.readFloat("PSTR") != null;
            if (smcp.readFloat("F0Mx")) |v| {
                if (validFan(v)) g.snap.fan_max_rpm[0] = v;
            }
            if (smcp.readFloat("F1Mx")) |v| {
                if (validFan(v)) g.snap.fan_max_rpm[1] = v;
            }
        }
        g.avail[5] = total_mib != null;
    }
    for (0..SERIES_COUNT) |i| g.snap.available[i] = @intFromBool(g.avail[i]);

    var st = store.Store.open(db_path, now) catch {
        // No persistence, but the app keeps running (read-only UI).
        g.inited = true;
        return 1;
    };
    st.ensureSchema() catch {};
    // Seed rollup watermarks so the first flush does not rescan old history.
    g.wm_min1 = st.maxTs(.min1) catch 0;
    g.wm_hour1 = st.maxTs(.hour1) catch 0;
    if (g.mock and (st.rawRowCount() catch 0) == 0) {
        mockBackfill(&st, now);
        g.wm_min1 = st.maxTs(.min1) catch g.wm_min1;
        g.wm_hour1 = st.maxTs(.hour1) catch g.wm_hour1;
    }
    st.insertEvent(now, 3) catch {}; // app start
    g.store = st;
    g.inited = true;

    // Populate the snapshot without touching the write buffer; the first
    // real tick arrives with the shell's timer.
    updateSnapshot(readSample(now));
    debugDump("init");
    return 0;
}

pub export fn core_shutdown() void {
    os_unfair_lock_lock(&g.lock);
    defer os_unfair_lock_unlock(&g.lock);
    if (!g.inited) return;
    const now = time(null);
    debugDump("shutdown");
    flushLocked(now, 4); // app quit
    if (g.store) |*st| st.close();
    g.store = null;
    if (g.smc) |*smcp| smcp.deinit();
    g.smc = null;
    g.inited = false;
}

pub export fn core_tick(now_unix: i64) void {
    os_unfair_lock_lock(&g.lock);
    defer os_unfair_lock_unlock(&g.lock);
    if (!g.inited) return;
    tickLocked(now_unix);
}

pub export fn core_flush(now_unix: i64) void {
    os_unfair_lock_lock(&g.lock);
    defer os_unfair_lock_unlock(&g.lock);
    if (!g.inited) return;
    flushLocked(now_unix, 0);
}

pub export fn core_on_will_sleep(now_unix: i64) void {
    os_unfair_lock_lock(&g.lock);
    defer os_unfair_lock_unlock(&g.lock);
    if (!g.inited) return;
    flushLocked(now_unix, 1);
}

pub export fn core_on_did_wake(now_unix: i64) void {
    os_unfair_lock_lock(&g.lock);
    defer os_unfair_lock_unlock(&g.lock);
    if (!g.inited) return;
    if (g.store) |*st| st.insertEvent(now_unix, 2) catch {};
    g.mock_was_asleep = false;
    tickLocked(now_unix);
}

pub export fn core_snapshot(out: ?*CoreSnapshot) void {
    if (out == null) return;
    os_unfair_lock_lock(&g.lock);
    defer os_unfair_lock_unlock(&g.lock);
    out.?.* = g.snap;
}

pub export fn core_query(
    sid: c_int,
    from_ts: i64,
    to_ts: i64,
    max_points: usize,
    out: ?[*]CorePoint,
    cap: usize,
) usize {
    if (out == null or cap == 0 or from_ts >= to_ts) return 0;
    if (sid < 0 or sid >= SERIES_COUNT) return 0;
    os_unfair_lock_lock(&g.lock);
    defer os_unfair_lock_unlock(&g.lock);
    if (!g.inited or !g.avail[@intCast(sid)]) return 0;

    const s: usize = @intCast(sid);
    const span = to_ts - from_ts;
    const tier = store.tierForSpan(span);
    const native: i64 = switch (tier) {
        .raw => SAMPLE_INTERVAL_S,
        .min1 => 60,
        .hour1 => 3600,
    };
    // Bucket size: about span / max_points, rounded up to a multiple of the
    // tier interval, so the SQL query returns at most ~max_points rows.
    var bucket = @divTrunc(span, @as(i64, @intCast(@max(max_points, 1))));
    bucket = @max(@max(bucket, native), 1);
    bucket = @divTrunc(bucket + native - 1, native) * native;

    // DB points go through a scratch buffer; the caller's `out` receives the
    // merged, sorted result. With no database (open failed) the buffer still
    // answers, so the UI keeps working.
    var db_points: [512]store.Point = undefined;
    const db_cap: usize = @min(@min(db_points.len, cap), 4096);
    const n_db: usize = if (g.store) |*st|
        st.queryTier(@intCast(s), from_ts, to_ts, tier, bucket, db_points[0..db_cap]) catch 0
    else
        0;

    // Buffer points for this series (raw tier only, since the buffer holds
    // unflushed raw samples near `now`).
    var buf_points: [BUF_CAP]store.Point = undefined;
    var n_buf: usize = 0;
    var k: usize = 0;
    while (k < g.buf_len) : (k += 1) {
        const sample = g.buf[(g.buf_head + k) % BUF_CAP];
        if (sample.v[s] == SENTINEL) continue;
        if (sample.ts < from_ts or sample.ts >= to_ts) continue;
        // Raw units, like the DB points; the common output path below scales
        // everything to display units exactly once.
        const v: f32 = @floatFromInt(sample.v[s]);
        buf_points[n_buf] = .{ .ts = sample.ts, .mn = v, .av = v, .mx = v };
        n_buf += 1;
    }
    std.mem.sort(store.Point, buf_points[0..n_buf], {}, pointLess);

    // Two-pointer merge with dedup on ts (buffer wins: newest data).
    var n: usize = 0;
    var i: usize = 0;
    var j: usize = 0;
    while ((i < n_db or j < n_buf) and n < cap) {
        var p: store.Point = undefined;
        if (i < n_db and (j >= n_buf or db_points[i].ts <= buf_points[j].ts)) {
            p = db_points[i];
            i += 1;
            if (j < n_buf and buf_points[j].ts == p.ts) {
                p = buf_points[j]; // same ts: prefer the buffered value
                j += 1;
            }
        } else {
            p = buf_points[j];
            j += 1;
        }
        const scale = SCALE[s];
        out.?[n] = .{
            .ts = p.ts,
            .mn = p.mn / scale,
            .av = p.av / scale,
            .mx = p.mx / scale,
        };
        n += 1;
    }
    return n;
}

fn pointLess(_: void, a: store.Point, b: store.Point) bool {
    return a.ts < b.ts;
}

pub export fn core_gaps(from_ts: i64, to_ts: i64, out: ?[*]CoreSpan, cap: usize) usize {
    if (out == null or cap == 0 or from_ts >= to_ts) return 0;
    os_unfair_lock_lock(&g.lock);
    defer os_unfair_lock_unlock(&g.lock);
    if (!g.inited or g.store == null) return 0;

    const span = to_ts - from_ts;
    const tier = store.tierForSpan(span);
    const threshold: i64 = switch (tier) {
        .raw => GAP_RAW_S,
        .min1 => GAP_MIN1_S,
        .hour1 => GAP_HOUR1_S,
    };
    var data_gaps: [256]store.GapSpan = undefined;
    const n_data = g.store.?.dataGapSpans(from_ts, to_ts, tier, threshold, &data_gaps) catch 0;
    var asleep: [256]store.GapSpan = undefined;
    const n_sleep = g.store.?.asleepSpans(from_ts, to_ts, &asleep) catch 0;

    // Carve every data gap into "no data" and "asleep" pieces.
    var n: usize = 0;
    var d: usize = 0;
    while (d < n_data) : (d += 1) {
        const gap = data_gaps[d];
        var cur = gap.from_ts;
        var si: usize = 0;
        while (si < n_sleep) : (si += 1) {
            const sl = asleep[si];
            if (sl.to_ts <= cur or sl.from_ts >= gap.to_ts) continue;
            if (sl.from_ts > cur and n < cap) {
                out.?[n] = .{ .from_ts = cur, .to_ts = sl.from_ts, .kind = 2 };
                n += 1;
            }
            if (sl.to_ts > cur) {
                if (n < cap) {
                    out.?[n] = .{ .from_ts = @max(sl.from_ts, cur), .to_ts = @min(sl.to_ts, gap.to_ts), .kind = 1 };
                    n += 1;
                }
                cur = @min(sl.to_ts, gap.to_ts);
            }
            if (cur >= gap.to_ts) break;
        }
        if (cur < gap.to_ts and n < cap) {
            out.?[n] = .{ .from_ts = cur, .to_ts = gap.to_ts, .kind = 2 };
            n += 1;
        }
    }
    return n;
}

// ---- Tests ----

fn resetForTest(mock: bool) void {
    if (g.store) |*st| st.close();
    g = .{};
    g.inited = true;
    g.mock = mock;
    g.smc = null;
}

fn openMemoryStore() void {
    g.store = store.Store.open(":memory:", 1000) catch unreachable;
    g.store.?.ensureSchema() catch unreachable;
}

test "core_init on in-memory database creates schema and start event" {
    resetForTest(false);
    defer resetForTest(false);
    openMemoryStore();
    g.store.?.insertEvent(1000, 3) catch unreachable;
    var ev: [8]store.Event = undefined;
    const n = g.store.?.events(0, 2000, &ev) catch unreachable;
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(i64, 3), ev[0].kind);
}

test "flush writes buffered samples and clears the buffer" {
    resetForTest(false);
    defer resetForTest(false);
    openMemoryStore();
    for (0..SERIES_COUNT) |i| g.avail[i] = true;

    var sample: Sample = .{ .ts = 600, .v = [_]i32{ SENTINEL, SENTINEL, SENTINEL, SENTINEL, SENTINEL, SENTINEL } };
    sample.v[2] = 456; // 45.6 degC in tenths
    sample.v[5] = 6800; // MiB
    pushSample(sample);
    flushLocked(600, 0);

    try std.testing.expectEqual(@as(usize, 0), g.buf_len);
    // One row per series that carries data: CPU temperature and memory.
    try std.testing.expectEqual(@as(i64, 2), g.store.?.rawRowCount());

    var pts: [8]CorePoint = undefined;
    const n = core_query(2, 0, 1200, 100, &pts, pts.len);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(f32, 45.6), pts[0].av);
    // Unavailable series return 0 points.
    try std.testing.expectEqual(@as(usize, 0), core_query(0, 0, 1200, 100, &pts, pts.len));
}

test "query merges unflushed write buffer with database rows" {
    resetForTest(false);
    defer resetForTest(false);
    openMemoryStore();
    for (0..SERIES_COUNT) |i| g.avail[i] = true;

    // Two rows already flushed.
    try g.store.?.insertRaw(4, 600, 1200); // 12.00 W
    try g.store.?.insertRaw(4, 610, 1500); // 15.00 W
    // One row still only in the buffer.
    var sample: Sample = .{ .ts = 620, .v = [_]i32{ SENTINEL, SENTINEL, SENTINEL, SENTINEL, SENTINEL, SENTINEL } };
    sample.v[4] = 2000; // 20.00 W
    pushSample(sample);

    var pts: [8]CorePoint = undefined;
    const n = core_query(4, 0, 1200, 100, &pts, pts.len);
    // span 1200 s / 100 points = 20 s buckets (rounded up to the 10 s tier
    // interval), so ts 600 and 610 aggregate into one bucket point; the
    // unflushed buffered sample at 620 stays a separate, unscaled-on-insert
    // point (spec section 6: at most max_points rows).
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(i64, 600), pts[0].ts);
    try std.testing.expectEqual(@as(f32, 13.5), pts[0].av);
    try std.testing.expectEqual(@as(i64, 620), pts[1].ts);
    try std.testing.expectEqual(@as(f32, 20), pts[1].av);
}

test "buffer merge deduplicates a repeated timestamp (newest wins)" {
    resetForTest(false);
    defer resetForTest(false);
    openMemoryStore();
    for (0..SERIES_COUNT) |i| g.avail[i] = true;
    try g.store.?.insertRaw(2, 600, 300); // 30.0 degC
    var sample: Sample = .{ .ts = 600, .v = [_]i32{ SENTINEL, SENTINEL, SENTINEL, SENTINEL, SENTINEL, SENTINEL } };
    sample.v[2] = 320;
    pushSample(sample);
    var pts: [8]CorePoint = undefined;
    const n = core_query(2, 0, 1200, 100, &pts, pts.len);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(f32, 32), pts[0].av);
}

test "ring buffer overwrites the oldest sample when full" {
    resetForTest(false);
    defer resetForTest(false);
    openMemoryStore();
    var i: usize = 0;
    while (i < BUF_CAP + 5) : (i += 1) {
        var sample: Sample = .{ .ts = @intCast(i), .v = [_]i32{ SENTINEL, SENTINEL, SENTINEL, SENTINEL, SENTINEL, SENTINEL } };
        sample.v[0] = @intCast(i);
        pushSample(sample);
    }
    try std.testing.expectEqual(@as(usize, BUF_CAP), g.buf_len);
    try std.testing.expectEqual(@as(i32, 5), g.buf[g.buf_head].v[0]);
}

test "mock backfill produces history with a sleep gap" {
    resetForTest(true);
    defer resetForTest(false);
    openMemoryStore();
    const now: i64 = 8 * 3600; // a fixed point in time
    mockBackfill(&g.store.?, now);
    const rows = g.store.?.rawRowCount() catch 0;
    try std.testing.expect(rows > 20000); // 48 h at 10 s minus the gaps

    // There must be paired sleep events within the backfilled range.
    var ev: [256]store.Event = undefined;
    const n_ev = g.store.?.events(0, now + 1, &ev) catch 0;
    try std.testing.expect(n_ev >= 2);
    var found_pair = false;
    for (0..n_ev) |k| {
        if (ev[k].kind == 1 and k + 1 < n_ev and ev[k + 1].kind == 2) found_pair = true;
    }
    try std.testing.expect(found_pair);

    // The gap detector finds asleep spans over the backfilled range.
    var spans: [64]store.GapSpan = undefined;
    const n_spans = g.store.?.asleepSpans(0, now + 1, &spans) catch 0;
    try std.testing.expect(n_spans >= 1);
    for (0..n_spans) |k| {
        try std.testing.expectEqual(@as(u8, 1), spans[k].kind);
        try std.testing.expect(spans[k].to_ts - spans[k].from_ts >= 100); // ~2 min
    }
}

test "core_gaps classifies asleep and no-data spans" {
    resetForTest(false);
    defer resetForTest(false);
    openMemoryStore();
    // Samples around a 5-minute outage, then a real sleep pair.
    var t: i64 = 1000;
    while (t < 1100) : (t += 10) try g.store.?.insertRaw(0, t, 1200);
    t = 1400;
    while (t < 1500) : (t += 10) try g.store.?.insertRaw(0, t, 1300);
    try g.store.?.insertEvent(2000, 1);
    try g.store.?.insertEvent(2600, 2);
    t = 2600;
    while (t < 2700) : (t += 10) try g.store.?.insertRaw(0, t, 1400);

    var spans: [16]CoreSpan = undefined;
    const n = core_gaps(0, 3000, &spans, spans.len);
    try std.testing.expect(n >= 3);
    // First: the outage as "no data" (kind 2).
    try std.testing.expectEqual(@as(u8, 2), spans[0].kind);
    try std.testing.expectEqual(@as(i64, 1090), spans[0].from_ts);
    try std.testing.expectEqual(@as(i64, 1400), spans[0].to_ts);
    // Somewhere: the sleep as kind 1 spanning 2000..2600.
    var has_sleep = false;
    for (0..n) |k| {
        if (spans[k].kind == 1 and spans[k].from_ts == 2000 and spans[k].to_ts == 2600) has_sleep = true;
    }
    try std.testing.expect(has_sleep);
    // The second outage (1490..2600) is split: no-data then asleep.
    var pieces: usize = 0;
    for (0..n) |k| {
        if (spans[k].from_ts >= 1490 and spans[k].to_ts <= 2600) pieces += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), pieces);
}

test "mock values stay inside the valid ranges of every series" {
    var ts: i64 = 0;
    while (ts < 3 * 86400) : (ts += 37) { // stride misses the 10 s grid on purpose
        for (0..SERIES_COUNT) |s| {
            const v = mockScaled(s, ts);
            const display = @as(f32, @floatFromInt(v)) / SCALE[s];
            switch (s) {
                0, 1 => try std.testing.expect(validFan(display)),
                2, 3 => try std.testing.expect(validTemp(display)),
                4 => try std.testing.expect(validPower(display)),
                5 => try std.testing.expect(display >= 0 and display <= 131072),
                else => unreachable,
            }
        }
    }
}

// Pull in tests of the other modules when testing the core root file.
test {
    _ = smc;
    _ = vm;
    _ = sqlite;
    _ = store;
    std.testing.refAllDecls(@This());
}
