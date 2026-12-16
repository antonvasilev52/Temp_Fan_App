//! Memory statistics via host_statistics64(HOST_VM_INFO64). "Memory used"
//! approximates Activity Monitor's Memory Used:
//!   (internal - purgeable + wire + compressor) * page_size
//! page_size comes from the system (vm_kernel_page_size, 16 KiB on Apple
//! Silicon), never hard-coded. Total RAM comes from sysctl hw.memsize.
const std = @import("std");

const kern_return_t = c_int;
const mach_port_t = u32;
const integer_t = i32;
const natural_t = u32;
const mach_msg_type_number_t = natural_t;

const HOST_VM_INFO64: integer_t = 4;
const HOST_VM_INFO64_COUNT: mach_msg_type_number_t = @sizeOf(vm_statistics64) / @sizeOf(integer_t);

extern "c" var mach_task_self_: mach_port_t;
extern "c" fn mach_host_self() mach_port_t;
extern "c" fn host_statistics64(
    host: mach_port_t,
    flavor: integer_t,
    info_out: *vm_statistics64,
    count_out: *mach_msg_type_number_t,
) kern_return_t;
extern "c" fn sysctlbyname(
    name: [*:0]const u8,
    oldp: ?*anyopaque,
    oldlenp: ?*usize,
    newp: ?*const anyopaque,
    newlen: usize,
) c_int;
/// Exported by libsystem_kernel; verified 8 bytes on arm64, 16384 on AS.
extern "c" var vm_kernel_page_size: u64;

/// Layout from mach/vm_statistics.h (macOS 15 SDK): natural_t fields and
/// uint64_t counters, 8-byte overall alignment. 152 bytes.
const vm_statistics64 = extern struct {
    free_count: natural_t,
    active_count: natural_t,
    inactive_count: natural_t,
    wire_count: natural_t,
    zero_fill_count: u64,
    reactivations: u64,
    pageins: u64,
    pageouts: u64,
    faults: u64,
    cow_faults: u64,
    lookups: u64,
    hits: u64,
    purges: u64,
    purgeable_count: natural_t,
    speculative_count: natural_t,
    decompressions: u64,
    compressions: u64,
    swapins: u64,
    swapouts: u64,
    compressor_page_count: natural_t,
    throttled_count: natural_t,
    external_page_count: natural_t,
    internal_page_count: natural_t,
    total_uncompressed_pages_in_compressor: u64,
};

comptime {
    std.debug.assert(@sizeOf(vm_statistics64) == 152);
    std.debug.assert(HOST_VM_INFO64_COUNT == 38);
}

pub fn pageSize() u64 {
    const ps = vm_kernel_page_size;
    if (ps >= 4096 and ps <= 65536 and (ps & (ps - 1)) == 0) return ps;
    return 16384; // defensive fallback; never reached on supported hosts
}

/// Total physical RAM in MiB, or null if sysctl fails.
pub fn totalMemMib() ?f32 {
    var memsize: u64 = 0;
    var len: usize = @sizeOf(u64);
    const rc = sysctlbyname("hw.memsize", &memsize, &len, null, 0);
    if (rc != 0 or memsize == 0) return null;
    return @as(f32, @floatFromInt(memsize)) / (1024.0 * 1024.0);
}

/// Memory used in MiB (approximating Activity Monitor), or null on failure.
pub fn usedMemMib(page_size: u64) ?u32 {
    var stats = std.mem.zeroes(vm_statistics64);
    var count: mach_msg_type_number_t = HOST_VM_INFO64_COUNT;
    const host = mach_host_self(); // send right; released below
    defer _ = mach_port_deallocate(mach_task_self_, host);
    const rc = host_statistics64(host, HOST_VM_INFO64, &stats, &count);
    if (rc != 0) return null;

    const internal: u64 = stats.internal_page_count;
    const purgeable: u64 = @min(stats.purgeable_count, internal);
    const wire: u64 = stats.wire_count;
    const compressor: u64 = stats.compressor_page_count;
    const used_bytes = (internal - purgeable + wire + compressor) * page_size;
    const mib: u64 = used_bytes / (1024 * 1024);
    if (mib > std.math.maxInt(u32)) return null;
    return @intCast(mib);
}

extern "c" fn mach_port_deallocate(task: mach_port_t, name: mach_port_t) kern_return_t;

test "page size and total memory are sane" {
    const ps = pageSize();
    try std.testing.expectEqual(@as(u64, 16384), ps);
    const total = totalMemMib();
    try std.testing.expect(total != null);
    try std.testing.expect(total.? > 1024 and total.? < 1024 * 1024);
}

test "used memory is plausible" {
    const used = usedMemMib(pageSize());
    try std.testing.expect(used != null);
    // Any running Mac uses more than 64 MiB and less than 1 TiB.
    try std.testing.expect(used.? > 64 and used.? < 1024 * 1024);
}
