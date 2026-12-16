//! Smoke test: drives the real C ABI exactly like the shell does
//! (init -> snapshot -> ticks -> flush -> queries -> shutdown) and prints
//! what the core actually sees. Dev tool, not part of the app.
const std = @import("std");
const core = @import("core");

extern "c" fn unlink(path: [*:0]const u8) c_int;
extern "c" fn time(t: ?*i64) i64;

fn now() i64 {
    return time(null);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var out_buffer: [8192]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &out_buffer);
    const out = &stdout_file_writer.interface;

    const db = "/tmp/thermo-smoke.sqlite";
    _ = unlink(db);

    const rc = core.core_init(db);
    try out.print("core_init -> {d}\n", .{rc});

    var snap: core.CoreSnapshot = undefined;
    core.core_snapshot(&snap);
    try out.print("available : ", .{});
    for (snap.available) |a| try out.print("{d}", .{a});
    try out.print("\n", .{});
    try out.print("values    : fanL={d:.0} fanR={d:.0} cpu={d:.2} gpu={d:.2} pwr={d:.2} mem={d:.0}\n", .{
        snap.value[0], snap.value[1], snap.value[2], snap.value[3], snap.value[4], snap.value[5],
    });
    try out.print("fan_max   : {d:.0} / {d:.0}   mem_total: {d:.0} MiB\n", .{
        snap.fan_max_rpm[0], snap.fan_max_rpm[1], snap.mem_total_mib,
    });

    var i: usize = 0;
    while (i < 3) : (i += 1) {
        core.core_tick(now());
        io.sleep(std.Io.Duration.fromSeconds(1), .awake) catch {};
    }
    core.core_flush(now());

    try out.print("\nqueries over the last 10 min:\n", .{});
    for (0..core.SERIES_COUNT) |s| {
        var pts: [64]core.CorePoint = undefined;
        const n = core.core_query(
            @intCast(s),
            now() - 600,
            now() + 1,
            100,
            &pts,
            pts.len,
        );
        try out.print("  series {d}: {d} points", .{ s, n });
        if (n > 0) try out.print("  latest av={d:.2}", .{pts[n - 1].av});
        try out.print("\n", .{});
    }

    core.core_shutdown();
    try out.print("done\n", .{});
    try out.flush();
}
