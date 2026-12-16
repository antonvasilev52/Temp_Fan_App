//! sensor-probe: milestone M0 CLI. Dumps discovered SMC keys and values so
//! the sensor mapping (TCMz, Tg*, PSTR, F0Ac, F1Ac, FNum, F0Mx, F1Mx) can be
//! verified on the target machine. Read-only; needs no root.
const std = @import("std");
const core = @import("core");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var stdout_buffer: [8192]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_file_writer.interface;

    try out.print("sensor-probe  (sqlite {s}, page size {d} B)\n", .{
        core.sqlite.libVersion(),
        core.vm.pageSize(),
    });

    // ---- SMC ----
    var smc_instance: ?core.smc.Smc = core.smc.Smc.init();
    if (smc_instance) |*smcp| {
        defer smcp.deinit();
        try out.print("\n== AppleSMC ==\n", .{});
        try dumpAllKeys(out, smcp);
        try out.print("\n-- series keys --\n", .{});
        try printSeriesKey(out, smcp, "TCMz", "CPU temperature");
        try printSeriesKey(out, smcp, "PSTR", "system total power");
        try printSeriesKey(out, smcp, "F0Ac", "fan 0 speed");
        try printSeriesKey(out, smcp, "F1Ac", "fan 1 speed (may not exist)");
        try printSeriesKey(out, smcp, "FNum", "fan count");
        try printSeriesKey(out, smcp, "F0Mx", "fan 0 max RPM");
        try printSeriesKey(out, smcp, "F1Mx", "fan 1 max RPM");
        try out.print("discovered Tg* keys (GPU temperature candidates): {d}\n", .{smcp.n_tg});
        for (smcp.tg_keys[0..smcp.n_tg]) |key| {
            var buf: [32]u8 = undefined;
            const name: [4]u8 = core.smc.nameBytes(key);
            const value: f32 = if (smcp.readKey(key, &buf)) |r|
                (core.smc.decodeFloat(r.bytes, r.type) orelse 0)
            else
                0;
            try out.print("  {s}  {d:.2} degC\n", .{ &name, value });
        }
    } else {
        try out.print("\n== AppleSMC ==  NOT AVAILABLE\n", .{});
    }

    // ---- Memory ----
    try out.print("\n== Memory ==\n", .{});
    if (core.vm.totalMemMib()) |total| {
        try out.print("hw.memsize            {d:.0} MiB\n", .{total});
    } else {
        try out.print("hw.memsize            FAILED\n", .{});
    }
    if (core.vm.usedMemMib(core.vm.pageSize())) |used| {
        try out.print("memory used           {d} MiB  (compare with Activity Monitor)\n", .{used});
    } else {
        try out.print("memory used           FAILED\n", .{});
    }

    try out.print("\nDone. Verify the series keys above before relying on them.\n", .{});
    try out.flush();
}

fn printSeriesKey(out: *std.Io.Writer, smcp: *core.smc.Smc, key: *const [4]u8, label: []const u8) !void {
    var buf: [32]u8 = undefined;
    if (smcp.readKey(core.smc.fourcc(key), &buf)) |r| {
        const value = core.smc.decodeFloat(r.bytes, r.type) orelse return error.BadValue;
        try out.print("{s}  {s}  {d:.3}   ({s})\n", .{ key, typeName(r.type), value, label });
    } else {
        try out.print("{s}  ----  (missing)  ({s})\n", .{ key, label });
    }
}

fn typeName(t: u32) [4]u8 {
    return core.smc.nameBytes(t);
}

fn dumpAllKeys(out: *std.Io.Writer, smcp: *core.smc.Smc) !void {
    var buf: [32]u8 = undefined;
    const count_value = blk: {
        const r = smcp.readKey(core.smc.fourcc("#KEY"), &buf) orelse {
            try out.print("#KEY not readable; cannot enumerate\n", .{});
            return;
        };
        break :blk core.smc.decodeFloat(r.bytes, r.type) orelse 0;
    };
    if (count_value <= 0 or count_value > 10000) {
        try out.print("#KEY implausible ({d}); cannot enumerate\n", .{count_value});
        return;
    }
    const count: u32 = @intFromFloat(count_value);
    try out.print("{d} keys:\n", .{count});
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const key_u32 = smcp.keyAtIndex(i) orelse {
            try out.print("  [{d}] index read failed\n", .{i});
            continue;
        };
        const key = core.smc.nameBytes(key_u32);
        if (smcp.readKey(key_u32, &buf)) |r| {
            const value = core.smc.decodeFloat(r.bytes, r.type);
            if (value) |v| {
                try out.print("  {s}  {s}  {d:.3}\n", .{ key, typeName(r.type), v });
            } else {
                try out.print("  {s}  {s}  <{d} bytes>\n", .{ key, typeName(r.type), r.bytes.len });
            }
        } else {
            try out.print("  {s}  (unreadable)\n", .{key});
        }
    }
}
