//! Minimal SQLite wrapper. D4: Zig 0.17 has no @cImport, so the ~10 needed
//! SQLite functions are declared by hand as extern. System libsqlite3 is
//! linked by the build script. One connection, one mutex at the core level.
const std = @import("std");

pub const Db = opaque {};
pub const Stmt = opaque {};

pub const SQLITE_OK: c_int = 0;
pub const SQLITE_BUSY: c_int = 5;
pub const SQLITE_ROW: c_int = 100;
pub const SQLITE_DONE: c_int = 101;

pub const SQLITE_OPEN_READWRITE: c_int = 0x00000002;
pub const SQLITE_OPEN_CREATE: c_int = 0x00000004;

pub const Error = error{ SqliteError, SqliteBusy };

extern "c" fn sqlite3_open_v2(
    filename: [*:0]const u8,
    ppDb: *?*Db,
    flags: c_int,
    zVfs: ?[*:0]const u8,
) c_int;
extern "c" fn sqlite3_close_v2(db: ?*Db) c_int;
extern "c" fn sqlite3_exec(
    db: *Db,
    sql: [*:0]const u8,
    callback: ?*const anyopaque,
    userdata: ?*anyopaque,
    errmsg: ?*?[*:0]u8,
) c_int;
extern "c" fn sqlite3_prepare_v2(
    db: *Db,
    zSql: [*]const u8,
    nByte: c_int,
    ppStmt: *?*Stmt,
    pzTail: ?*?[*]const u8,
) c_int;
extern "c" fn sqlite3_finalize(stmt: ?*Stmt) c_int;
extern "c" fn sqlite3_step(stmt: *Stmt) c_int;
extern "c" fn sqlite3_reset(stmt: *Stmt) c_int;
extern "c" fn sqlite3_clear_bindings(stmt: *Stmt) c_int;
extern "c" fn sqlite3_bind_int64(stmt: *Stmt, idx: c_int, value: i64) c_int;
extern "c" fn sqlite3_bind_int(stmt: *Stmt, idx: c_int, value: c_int) c_int;
extern "c" fn sqlite3_column_int64(stmt: *Stmt, idx: c_int) i64;
extern "c" fn sqlite3_column_text(stmt: *Stmt, idx: c_int) ?[*:0]const u8;
extern "c" fn sqlite3_errmsg(db: *Db) ?[*:0]const u8;
extern "c" fn sqlite3_libversion() [*:0]const u8;

pub fn libVersion() []const u8 {
    return std.mem.span(sqlite3_libversion());
}

pub const Connection = struct {
    db: *Db,

    pub fn open(path: [*:0]const u8) Error!Connection {
        var db: ?*Db = null;
        const rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, null);
        if (rc != SQLITE_OK) {
            if (db) |d| _ = sqlite3_close_v2(d);
            return Error.SqliteError;
        }
        return .{ .db = db.? };
    }

    pub fn close(self: *Connection) void {
        _ = sqlite3_close_v2(self.db);
        self.db = undefined;
    }

    /// Runs one SQL string (literals are null-terminated in Zig).
    pub fn exec(self: *Connection, sql: [:0]const u8) Error!void {
        const rc = sqlite3_exec(self.db, sql.ptr, null, null, null);
        return mapRc(rc);
    }

    pub fn prepare(self: *Connection, sql: []const u8) Error!Statement {
        var stmt: ?*Stmt = null;
        // nByte includes the terminator; our SQL strings are literals or
        // bufPrint output followed by an explicit 0 byte.
        const rc = sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len + 1), &stmt, null);
        if (rc != SQLITE_OK) {
            if (stmt) |s| _ = sqlite3_finalize(s);
            try mapRc(rc);
            return error.SqliteError; // mapRc only succeeds for SQLITE_OK
        }
        return .{ .stmt = stmt.? };
    }

    pub fn quickCheckOk(self: *Connection) bool {
        var stmt: ?*Stmt = null;
        const sql = "PRAGMA quick_check(1)";
        if (sqlite3_prepare_v2(self.db, sql, sql.len + 1, &stmt, null) != SQLITE_OK) return false;
        defer _ = sqlite3_finalize(stmt);
        const s = stmt orelse return false;
        if (sqlite3_step(s) != SQLITE_ROW) return false;
        const col = sqlite3_column_text(s, 0) orelse return false;
        return std.mem.eql(u8, std.mem.span(col), "ok");
    }

    /// PRAGMA user_version (schema version).
    pub fn userVersion(self: *Connection) Error!i64 {
        var st = try self.prepare("PRAGMA user_version");
        defer st.finalize();
        if (!try st.step()) return 0;
        return st.columnInt64(0);
    }

    pub fn setUserVersion(self: *Connection, version: i64) Error!void {
        var buf: [64]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&buf, "PRAGMA user_version = {d};", .{version}, 0) catch
            return error.SqliteError;
        try self.exec(sql);
    }
};

pub const Statement = struct {
    stmt: *Stmt,

    pub fn finalize(self: *Statement) void {
        _ = sqlite3_finalize(self.stmt);
        self.stmt = undefined;
    }

    pub fn bindInt64(self: *Statement, idx: c_int, value: i64) Error!void {
        return mapRc(sqlite3_bind_int64(self.stmt, idx, value));
    }

    pub fn bindInt(self: *Statement, idx: c_int, value: c_int) Error!void {
        return mapRc(sqlite3_bind_int(self.stmt, idx, value));
    }

    /// Returns true when a row is available.
    pub fn step(self: *Statement) Error!bool {
        const rc = sqlite3_step(self.stmt);
        return switch (rc) {
            SQLITE_ROW => true,
            SQLITE_DONE => false,
            SQLITE_BUSY => Error.SqliteBusy,
            else => Error.SqliteError,
        };
    }

    pub fn reset(self: *Statement) void {
        _ = sqlite3_reset(self.stmt);
        _ = sqlite3_clear_bindings(self.stmt);
    }

    pub fn columnInt64(self: *Statement, idx: c_int) i64 {
        return sqlite3_column_int64(self.stmt, idx);
    }
};

fn mapRc(rc: c_int) Error!void {
    return switch (rc) {
        SQLITE_OK => {},
        SQLITE_BUSY => Error.SqliteBusy,
        else => Error.SqliteError,
    };
}

test "sqlite in-memory open, exec, prepare" {
    var conn = try Connection.open(":memory:");
    defer conn.close();
    try conn.exec("CREATE TABLE t (a INTEGER); INSERT INTO t VALUES (42);");
    var st = try conn.prepare("SELECT a FROM t");
    defer st.finalize();
    try std.testing.expect(try st.step());
    try std.testing.expectEqual(@as(i64, 42), st.columnInt64(0));
    try std.testing.expect(!try st.step());
}

test "quick check on healthy database" {
    var conn = try Connection.open(":memory:");
    defer conn.close();
    try conn.exec("CREATE TABLE t (a INTEGER);");
    try std.testing.expect(conn.quickCheckOk());
}

test "bind to a non-existent parameter index fails" {
    var conn = try Connection.open(":memory:");
    defer conn.close();
    try conn.exec("CREATE TABLE t (a INTEGER);");
    var st = try conn.prepare("INSERT INTO t VALUES (?1)");
    defer st.finalize();
    // SQLITE_RANGE: index 2 has no parameter in this statement.
    try std.testing.expectError(Error.SqliteError, st.bindInt64(2, 1));
    try std.testing.expectError(Error.SqliteError, st.bindInt(2, 1));
}
