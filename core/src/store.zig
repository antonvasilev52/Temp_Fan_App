//! SQLite persistence: schema, inserts, rollups, retention, tiered queries
//! and gap detection. All timing constants live in core.zig and are passed
//! in. Uses INSERT OR REPLACE everywhere so a wall-clock jump cannot break
//! the primary keys.
const std = @import("std");
const sqlite = @import("sqlite.zig");

pub const SCHEMA_VERSION: i64 = 1;

pub const Tier = enum { raw, min1, hour1 };

pub const GapSpan = struct {
    from_ts: i64,
    to_ts: i64,
    kind: u8, // 1 = asleep, 2 = no data
};

pub const Event = struct { ts: i64, kind: i64 };

pub const Error = sqlite.Error;

/// Finest tier that covers the range (spec section 6).
pub fn tierForSpan(span_s: i64) Tier {
    if (span_s <= 48 * 3600) return .raw;
    if (span_s <= 35 * 86400) return .min1;
    return .hour1;
}

pub const Store = struct {
    conn: sqlite.Connection,

    /// Opens (creating if needed) and configures the connection. If the file
    /// is unreadable or fails quick_check, it is renamed to
    /// `<path>.corrupt-<unix>.sqlite` and a fresh one is started.
    pub fn open(path: [*:0]const u8, now_unix: i64) Error!Store {
        var conn = sqlite.Connection.open(path) catch return try recover(path, now_unix);
        if (!conn.quickCheckOk()) {
            conn.close();
            return try recover(path, now_unix);
        }
        try configure(&conn);
        return .{ .conn = conn };
    }

    fn recover(path: [*:0]const u8, now_unix: i64) Error!Store {
        renameCorrupt(path, now_unix);
        var conn = try sqlite.Connection.open(path);
        try configure(&conn);
        return .{ .conn = conn };
    }

    fn configure(conn: *sqlite.Connection) Error!void {
        try conn.exec("PRAGMA journal_mode=WAL");
        try conn.exec("PRAGMA synchronous=NORMAL");
        try conn.exec("PRAGMA cache_size=-512");
        try conn.exec("PRAGMA busy_timeout=2000");
    }

    /// Renames `path` to `<path>.corrupt-<unix>.sqlite`. Best effort: if
    /// even the rename fails the file is unlinked so a fresh one can be made.
    /// The WAL/SHM sidecars are removed too: a fresh database created at
    /// `path` must never replay stale frames from the corrupt one's WAL.
    fn renameCorrupt(path: [*:0]const u8, now_unix: i64) void {
        const base = std.mem.span(path);
        var buf: [1088]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&buf, "{s}.corrupt-{d}.sqlite", .{ base, now_unix }, 0) catch return;
        // libc calls; the core owns no Io instance.
        const rc = rename(path, name.ptr);
        if (rc != 0) _ = unlink(path);
        var side: [1104]u8 = undefined;
        const wal = std.fmt.bufPrintSentinel(&side, "{s}-wal", .{base}, 0) catch null;
        if (wal) |w| _ = unlink(w.ptr);
        const shm = std.fmt.bufPrintSentinel(&side, "{s}-shm", .{base}, 0) catch null;
        if (shm) |m| _ = unlink(m.ptr);
    }

    extern "c" fn rename(old: [*:0]const u8, new: [*:0]const u8) c_int;
    extern "c" fn unlink(path: [*:0]const u8) c_int;

    pub fn close(self: *Store) void {
        self.conn.close();
    }

    pub fn ensureSchema(self: *Store) Error!void {
        try self.conn.exec(
            \\CREATE TABLE IF NOT EXISTS raw   (sid INTEGER NOT NULL, ts INTEGER NOT NULL, v INTEGER NOT NULL,
            \\                 PRIMARY KEY (sid, ts)) WITHOUT ROWID;
        );
        try self.conn.exec(
            \\CREATE TABLE IF NOT EXISTS min1  (sid INTEGER NOT NULL, ts INTEGER NOT NULL,
            \\                 mn INTEGER NOT NULL, av INTEGER NOT NULL, mx INTEGER NOT NULL, n INTEGER NOT NULL,
            \\                 PRIMARY KEY (sid, ts)) WITHOUT ROWID;
        );
        try self.conn.exec(
            \\CREATE TABLE IF NOT EXISTS hour1 (sid INTEGER NOT NULL, ts INTEGER NOT NULL,
            \\                 mn INTEGER NOT NULL, av INTEGER NOT NULL, mx INTEGER NOT NULL, n INTEGER NOT NULL,
            \\                 PRIMARY KEY (sid, ts)) WITHOUT ROWID;
        );
        try self.conn.exec("CREATE TABLE IF NOT EXISTS events (ts INTEGER NOT NULL, kind INTEGER NOT NULL);");
        const v = try self.conn.userVersion();
        if (v < SCHEMA_VERSION) try self.conn.setUserVersion(SCHEMA_VERSION);
    }

    pub fn begin(self: *Store) Error!void {
        try self.conn.exec("BEGIN IMMEDIATE");
    }

    pub fn commit(self: *Store) Error!void {
        try self.conn.exec("COMMIT");
    }

    pub fn rollback(self: *Store) void {
        self.conn.exec("ROLLBACK") catch {};
    }

    pub fn insertRaw(self: *Store, sid: i64, ts: i64, v: i64) Error!void {
        var st = try self.conn.prepare("INSERT OR REPLACE INTO raw (sid, ts, v) VALUES (?1, ?2, ?3)");
        defer st.finalize();
        try st.bindInt64(1, sid);
        try st.bindInt64(2, ts);
        try st.bindInt64(3, v);
        _ = try st.step();
    }

    pub fn insertEvent(self: *Store, ts: i64, kind: i64) Error!void {
        var st = try self.conn.prepare("INSERT INTO events (ts, kind) VALUES (?1, ?2)");
        defer st.finalize();
        try st.bindInt64(1, ts);
        try st.bindInt64(2, kind);
        _ = try st.step();
    }

    /// min1 rollup for raw rows in [from_ts, to_ts): one row per series and
    /// minute, av = ROUND(AVG(v)). Idempotent (INSERT OR REPLACE) and it
    /// never creates empty buckets.
    pub fn rollupMinutes(self: *Store, from_ts: i64, to_ts: i64) Error!void {
        if (from_ts >= to_ts) return;
        var st = try self.conn.prepare(
            \\INSERT OR REPLACE INTO min1 (sid, ts, mn, av, mx, n)
            \\SELECT sid, ts/60*60, MIN(v), ROUND(AVG(v)), MAX(v), COUNT(*)
            \\FROM raw WHERE ts >= ?1 AND ts < ?2 GROUP BY sid, ts/60*60
        );
        defer st.finalize();
        try st.bindInt64(1, from_ts);
        try st.bindInt64(2, to_ts);
        while (try st.step()) {}
    }

    /// hour1 rollup from min1 for completed hours in [from_ts, to_ts), with
    /// av as the weighted average SUM(av*n)/SUM(n) and n = SUM(n).
    pub fn rollupHours(self: *Store, from_ts: i64, to_ts: i64) Error!void {
        if (from_ts >= to_ts) return;
        var st = try self.conn.prepare(
            \\INSERT OR REPLACE INTO hour1 (sid, ts, mn, av, mx, n)
            \\SELECT sid, ts/3600*3600, MIN(mn), ROUND(SUM(av*n)*1.0/SUM(n)), MAX(mx), SUM(n)
            \\FROM min1 WHERE ts >= ?1 AND ts < ?2 GROUP BY sid, ts/3600*3600
        );
        defer st.finalize();
        try st.bindInt64(1, from_ts);
        try st.bindInt64(2, to_ts);
        while (try st.step()) {}
    }

    /// Retention: raw 48 h, min1 35 days, hour1 400 days.
    pub fn retention(self: *Store, now_unix: i64) Error!void {
        var buf: [128]u8 = undefined;
        inline for (.{ "raw", "min1", "hour1" }) |table| {
            const keep_s: i64 = comptime if (std.mem.eql(u8, table, "raw"))
                48 * 3600
            else if (std.mem.eql(u8, table, "min1"))
                35 * 86400
            else
                400 * 86400;
            const sql = std.fmt.bufPrintSentinel(
                &buf,
                "DELETE FROM " ++ table ++ " WHERE ts < {d};",
                .{now_unix - keep_s},
                0,
            ) catch unreachable;
            try self.conn.exec(sql);
        }
    }

    /// Highest ts stored in a tier (0 when empty). Used to seed rollup
    /// watermarks after a restart.
    pub fn maxTs(self: *Store, tier: Tier) Error!i64 {
        const table = tableName(tier);
        var buf: [64]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&buf, "SELECT MAX(ts) FROM {s}", .{table}, 0) catch unreachable;
        var st = try self.conn.prepare(sql);
        defer st.finalize();
        if (!try st.step()) return 0;
        return st.columnInt64(0);
    }

    pub fn rawRowCount(self: *Store) Error!i64 {
        var st = try self.conn.prepare("SELECT COUNT(*) FROM raw");
        defer st.finalize();
        if (!try st.step()) return 0;
        return st.columnInt64(0);
    }

    /// Bucketed series query. `bucket` must be a multiple of the tier
    /// interval. Writes at most out.len points, ascending ts; returns the
    /// number written. Aggregate tiers use the weighted average so that
    /// global min/max/average computed over the returned points stay exact.
    pub fn queryTier(
        self: *Store,
        sid: i64,
        from_ts: i64,
        to_ts: i64,
        tier: Tier,
        bucket: i64,
        out: []Point,
    ) Error!usize {
        if (from_ts >= to_ts or out.len == 0) return 0;
        const table = tableName(tier);
        var buf: [256]u8 = undefined;
        const sql = switch (tier) {
            .raw => std.fmt.bufPrintSentinel(
                &buf,
                "SELECT ts/?3*?3, MIN(v), ROUND(AVG(v)), MAX(v) FROM raw WHERE sid = ?1 AND ts >= ?2 AND ts < ?4 GROUP BY ts/?3*?3 ORDER BY 1",
                .{},
                0,
            ) catch unreachable,
            else => std.fmt.bufPrintSentinel(
                &buf,
                "SELECT ts/?3*?3, MIN(mn), ROUND(SUM(av*n)*1.0/SUM(n)), MAX(mx) FROM {s} WHERE sid = ?1 AND ts >= ?2 AND ts < ?4 GROUP BY ts/?3*?3 ORDER BY 1",
                .{table},
                0,
            ) catch unreachable,
        };
        var st = try self.conn.prepare(sql);
        defer st.finalize();
        try st.bindInt64(1, sid);
        try st.bindInt64(2, from_ts);
        try st.bindInt64(3, bucket);
        try st.bindInt64(4, to_ts);
        var n: usize = 0;
        while (try st.step()) {
            out[n] = .{
                .ts = st.columnInt64(0),
                .mn = @floatFromInt(st.columnInt64(1)),
                .av = @floatFromInt(st.columnInt64(2)),
                .mx = @floatFromInt(st.columnInt64(3)),
            };
            n += 1;
            if (n == out.len) break;
        }
        return n;
    }

    /// Streaming gap detection: distinct ts values of `tier` in
    /// [from_ts, to_ts); a spacing above `gap_threshold_s` becomes a span
    /// (prev, next). Returns spans appended to `out` (caller cap applies).
    pub fn dataGapSpans(
        self: *Store,
        from_ts: i64,
        to_ts: i64,
        tier: Tier,
        gap_threshold_s: i64,
        out: []GapSpan,
    ) Error!usize {
        if (from_ts >= to_ts or out.len == 0) return 0;
        const table = tableName(tier);
        var buf: [96]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(
            &buf,
            "SELECT DISTINCT ts FROM {s} WHERE ts >= ?1 AND ts < ?2 ORDER BY 1",
            .{table},
            0,
        ) catch unreachable;
        var st = try self.conn.prepare(sql);
        defer st.finalize();
        try st.bindInt64(1, from_ts);
        try st.bindInt64(2, to_ts);
        var n: usize = 0;
        var prev: i64 = 0;
        var have_prev = false;
        while (try st.step()) {
            const ts = st.columnInt64(0);
            if (have_prev and ts - prev > gap_threshold_s) {
                out[n] = .{ .from_ts = prev, .to_ts = ts, .kind = 2 };
                n += 1;
                if (n == out.len) break;
            }
            prev = ts;
            have_prev = true;
        }
        return n;
    }

    /// Asleep spans from paired will-sleep (1) / did-wake (2) events that
    /// overlap [from_ts, to_ts). Looks a little before `from_ts` so a span
    /// straddling the window start is found. Returns spans appended to `out`.
    pub fn asleepSpans(self: *Store, from_ts: i64, to_ts: i64, out: []GapSpan) Error!usize {
        if (out.len == 0) return 0;
        var st = try self.conn.prepare(
            "SELECT ts, kind FROM events WHERE ts >= ?1 AND ts < ?2 ORDER BY ts",
        );
        defer st.finalize();
        try st.bindInt64(1, from_ts - 2 * 86400); // a sleep span is hours at most
        try st.bindInt64(2, to_ts);
        var n: usize = 0;
        var sleep_start: i64 = 0;
        var sleeping = false;
        while (try st.step()) {
            const ts = st.columnInt64(0);
            const kind = st.columnInt64(1);
            switch (kind) {
                1 => {
                    if (!sleeping) {
                        sleeping = true;
                        sleep_start = ts;
                    }
                },
                2 => {
                    if (sleeping) {
                        sleeping = false;
                        if (ts > from_ts and sleep_start < to_ts and n < out.len) {
                            out[n] = .{ .from_ts = sleep_start, .to_ts = ts, .kind = 1 };
                            n += 1;
                        }
                    }
                },
                else => {},
            }
        }
        return n;
    }

    /// Events in [from_ts, to_ts), ascending (used by tests and the probe).
    pub fn events(self: *Store, from_ts: i64, to_ts: i64, out: []Event) Error!usize {
        var st = try self.conn.prepare(
            "SELECT ts, kind FROM events WHERE ts >= ?1 AND ts < ?2 ORDER BY ts",
        );
        defer st.finalize();
        try st.bindInt64(1, from_ts);
        try st.bindInt64(2, to_ts);
        var n: usize = 0;
        while (try st.step()) {
            out[n] = .{ .ts = st.columnInt64(0), .kind = st.columnInt64(1) };
            n += 1;
            if (n == out.len) break;
        }
        return n;
    }
};

pub const Point = struct { ts: i64, mn: f32, av: f32, mx: f32 };

fn tableName(tier: Tier) []const u8 {
    return switch (tier) {
        .raw => "raw",
        .min1 => "min1",
        .hour1 => "hour1",
    };
}

test "tier selection" {
    try std.testing.expectEqual(Tier.raw, tierForSpan(48 * 3600));
    try std.testing.expectEqual(Tier.raw, tierForSpan(3600));
    try std.testing.expectEqual(Tier.min1, tierForSpan(35 * 86400));
    try std.testing.expectEqual(Tier.min1, tierForSpan(49 * 3600));
    try std.testing.expectEqual(Tier.hour1, tierForSpan(36 * 86400));
}

test "schema creation on an in-memory database" {
    var s = try Store.open(":memory:", 1000);
    defer s.close();
    try s.ensureSchema();
    try std.testing.expectEqual(@as(i64, SCHEMA_VERSION), try s.conn.userVersion());
    try std.testing.expectEqual(@as(i64, 0), try s.rawRowCount());
}

test "raw insert, min1 and hour1 rollups with weighted average" {
    var s = try Store.open(":memory:", 1000);
    defer s.close();
    try s.ensureSchema();

    // Minute starting at t=0: values 10, 20, 30 -> mn 10, av 20, mx 30, n 3.
    try s.insertRaw(2, 0, 10);
    try s.insertRaw(2, 20, 20);
    try s.insertRaw(2, 40, 30);
    // Next minute: single value 100.
    try s.insertRaw(2, 60, 100);
    // Another series in the same minute, must not mix.
    try s.insertRaw(3, 10, 1);

    try s.rollupMinutes(0, 120);
    // Re-run: rollups are idempotent.
    try s.rollupMinutes(0, 120);

    var pts: [16]Point = undefined;
    var n = try s.queryTier(2, 0, 3600, .min1, 60, &pts);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(i64, 0), pts[0].ts);
    try std.testing.expectEqual(@as(f32, 10), pts[0].mn);
    try std.testing.expectEqual(@as(f32, 20), pts[0].av);
    try std.testing.expectEqual(@as(f32, 30), pts[0].mx);
    try std.testing.expectEqual(@as(f32, 100), pts[1].mx);

    // hour1: weighted average over the two minutes = (20*3 + 100*1) / 4 = 40.
    try s.rollupHours(0, 7200);
    n = try s.queryTier(2, 0, 7200, .hour1, 3600, &pts);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(f32, 10), pts[0].mn);
    try std.testing.expectEqual(@as(f32, 40), pts[0].av);
    try std.testing.expectEqual(@as(f32, 100), pts[0].mx);

    // Series 3 has its own bucket.
    n = try s.queryTier(3, 0, 3600, .min1, 60, &pts);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(f32, 1), pts[0].mn);
}

test "rollups never create empty buckets" {
    var s = try Store.open(":memory:", 1000);
    defer s.close();
    try s.ensureSchema();
    // Only minute 100 has data; minutes 0..99 stay absent.
    try s.insertRaw(1, 6000, 5);
    try s.rollupMinutes(0, 6600);
    var pts: [16]Point = undefined;
    const n = try s.queryTier(1, 0, 6600, .min1, 60, &pts);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(i64, 6000), pts[0].ts);
}

test "retention deletes old rows only" {
    var s = try Store.open(":memory:", 1000);
    defer s.close();
    try s.ensureSchema();
    const now: i64 = 100 * 86400;
    try s.insertRaw(1, now - 49 * 3600, 1); // older than 48 h: deleted
    try s.insertRaw(1, now - 47 * 3600, 2); // kept
    try s.insertRaw(1, now, 3); // kept
    try s.retention(now);
    try std.testing.expectEqual(@as(i64, 2), try s.rawRowCount());
}

test "data gap spans and asleep spans" {
    var s = try Store.open(":memory:", 1000);
    defer s.close();
    try s.ensureSchema();
    // Samples every 10 s around a 5-minute hole.
    var t: i64 = 1000;
    while (t < 1100) : (t += 10) try s.insertRaw(1, t, 1);
    t = 1400;
    while (t < 1500) : (t += 10) try s.insertRaw(1, t, 2);
    // Sleep event pair.
    try s.insertEvent(2000, 1);
    try s.insertEvent(2600, 2);
    t = 2600;
    while (t < 2700) : (t += 10) try s.insertRaw(1, t, 3);

    var spans: [16]GapSpan = undefined;
    var n = try s.dataGapSpans(0, 3000, .raw, 25, &spans);
    try std.testing.expectEqual(@as(usize, 2), n); // hole and sleep window
    try std.testing.expectEqual(@as(i64, 1090), spans[0].from_ts);
    try std.testing.expectEqual(@as(i64, 1400), spans[0].to_ts);
    try std.testing.expectEqual(@as(u8, 2), spans[0].kind);
    try std.testing.expectEqual(@as(i64, 1490), spans[1].from_ts);
    try std.testing.expectEqual(@as(i64, 2600), spans[1].to_ts);

    var sleeps: [16]GapSpan = undefined;
    n = try s.asleepSpans(0, 3000, &sleeps);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(i64, 2000), sleeps[0].from_ts);
    try std.testing.expectEqual(@as(i64, 2600), sleeps[0].to_ts);
    try std.testing.expectEqual(@as(u8, 1), sleeps[0].kind);
}

test "corrupt database is renamed and replaced" {
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    var cache = try cwd.createDirPathOpen(io, ".zig-cache", .{});
    defer cache.close(io);

    const name = ".zig-cache/store-test-corrupt.sqlite";
    var corrupt_buf: [128]u8 = undefined;
    const corrupt = try std.fmt.bufPrint(&corrupt_buf, "{s}.corrupt-12345.sqlite", .{name});

    // Start from a clean slate: earlier runs (failing or passing) can leave
    // the recovered database and its WAL/SHM sidecars behind.
    for ([_][]const u8{ name, name ++ "-wal", name ++ "-shm", corrupt }) |f| {
        cwd.deleteFile(io, f) catch {};
    }

    // Garbage that is definitely not a SQLite file.
    try cwd.writeFile(io, .{ .sub_path = name, .data = "not a database at all" });

    {
        var s = try Store.open(name, 12345);
        defer s.close();
        try s.ensureSchema();
        try s.insertRaw(1, 1, 1);
        try std.testing.expectEqual(@as(i64, 1), try s.rawRowCount());
    }

    // The corrupt file must have been moved aside under the expected name,
    // and a healthy fresh database must exist at the original path.
    try cwd.access(io, corrupt, .{});

    {
        // Reopening the recovered (healthy) database keeps its data: a second
        // connection must not trigger another rename/replace cycle.
        var s2 = try Store.open(name, 99999);
        defer s2.close();
        try s2.ensureSchema();
        try std.testing.expectEqual(@as(i64, 1), try s2.rawRowCount());
    }

    // Both connections are closed now, so SQLite has dropped the sidecars.
    cwd.deleteFile(io, name) catch {};
    cwd.deleteFile(io, name ++ "-wal") catch {};
    cwd.deleteFile(io, name ++ "-shm") catch {};
    cwd.deleteFile(io, corrupt) catch {};
}
