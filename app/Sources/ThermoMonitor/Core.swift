import Foundation
import CCore

/// Thin, thread-safe wrapper over the C ABI in `core.h` (spec section 8).
///
/// The core is internally synchronized with one mutex (D3), so every call may
/// run on any thread. No allocation crosses the boundary in the core's
/// direction: the shell always supplies the buffers.
enum Core {

    /// Mirrors `CoreSeries` in core.h.
    enum Series: Int, CaseIterable {
        case fanLeft = 0
        case fanRight = 1
        case cpuTemp = 2
        case gpuTemp = 3
        case power = 4
        case memUsed = 5
    }

    /// Latest sensor values (spec section 8, `CoreSnapshot`).
    struct Snapshot {
        var available: [Bool]
        var value: [Double]      // display units: RPM, degC, W, MiB
        var fanMaxRPM: [Double]  // F0Mx, F1Mx; 0 if unknown
        var memTotalMiB: Double
        var ts: Date
    }

    struct Point {
        var date: Date
        var mn: Double
        var av: Double
        var mx: Double
    }

    struct Gap {
        var start: Date
        var end: Date
        var asleep: Bool  // kind 1 = Mac asleep, 0 = no data
    }

    // MARK: - Lifecycle and sampling

    @discardableResult
    static func initDB(path: String) -> Int32 {
        path.withCString { core_init($0) }
    }

    static func shutdown() {
        core_shutdown()
    }

    static func tick(_ now: Date) {
        core_tick(Int64(now.timeIntervalSince1970))
    }

    static func flush(_ now: Date) {
        core_flush(Int64(now.timeIntervalSince1970))
    }

    static func willSleep(_ now: Date) {
        core_on_will_sleep(Int64(now.timeIntervalSince1970))
    }

    static func didWake(_ now: Date) {
        core_on_did_wake(Int64(now.timeIntervalSince1970))
    }

    // MARK: - Reading

    static func snapshot() -> Snapshot {
        var raw = CoreSnapshot()
        core_snapshot(&raw)
        let available = withUnsafeBytes(of: raw.available) {
            Array($0.bindMemory(to: UInt8.self))
        }.map { $0 != 0 }
        let values = withUnsafeBytes(of: raw.value) {
            Array($0.bindMemory(to: Float.self))
        }.map { Double($0) }
        let fanMax = withUnsafeBytes(of: raw.fan_max_rpm) {
            Array($0.bindMemory(to: Float.self))
        }.map { Double($0) }
        return Snapshot(
            available: available,
            value: values,
            fanMaxRPM: fanMax,
            memTotalMiB: Double(raw.mem_total_mib),
            ts: Date(timeIntervalSince1970: TimeInterval(raw.ts))
        )
    }

    /// Series points in `[from, to)`, ascending. `maxPoints` sizes the SQL
    /// buckets; the buffer capacity is intentionally larger so the unflushed
    /// write buffer can be merged in and the newest data stays visible
    /// (spec section 6).
    static func query(_ series: Series, from: Date, to: Date, maxPoints: Int) -> [Point] {
        let count = max(1, maxPoints)
        var buffer = [CorePoint](repeating: CorePoint(), count: count + 160)
        let written = buffer.withUnsafeMutableBufferPointer { pointer -> Int in
            Int(core_query(
                cSeries(series),
                Int64(from.timeIntervalSince1970),
                Int64(to.timeIntervalSince1970),
                count,
                pointer.baseAddress,
                pointer.count
            ))
        }
        guard written > 0 else { return [] }
        return buffer.prefix(written).map { point in
            Point(
                date: Date(timeIntervalSince1970: TimeInterval(point.ts)),
                mn: Double(point.mn),
                av: Double(point.av),
                mx: Double(point.mx)
            )
        }
    }

    /// Gap spans in `[from, to)`; kind 1 = asleep, kind 2 = no data.
    static func gaps(from: Date, to: Date, cap: Int = 256) -> [Gap] {
        var buffer = [CoreSpan](repeating: CoreSpan(), count: max(1, cap))
        let written = buffer.withUnsafeMutableBufferPointer { pointer -> Int in
            Int(core_gaps(
                Int64(from.timeIntervalSince1970),
                Int64(to.timeIntervalSince1970),
                pointer.baseAddress,
                pointer.count
            ))
        }
        guard written > 0 else { return [] }
        return buffer.prefix(written).map { span in
            Gap(
                start: Date(timeIntervalSince1970: TimeInterval(span.from_ts)),
                end: Date(timeIntervalSince1970: TimeInterval(span.to_ts)),
                asleep: span.kind == 1
            )
        }
    }

    // MARK: - Helpers

    /// Constructing the imported C enum directly would depend on whether the
    /// SDK spells its raw value `Int32` or `UInt32`. A C enum is four bytes,
    /// so a bit cast of the index is stable across both spellings.
    private static func cSeries(_ series: Series) -> CoreSeries {
        unsafeBitCast(Int32(series.rawValue), to: CoreSeries.self)
    }
}
