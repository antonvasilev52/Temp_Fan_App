import Foundation
import Combine
import SwiftUI

// MARK: - Display models

struct ListRow: Identifiable {
    let id: Int
    let icon: String
    let title: String
    let color: Color
    let value: String
    let bars: [Double]          // capsule bar fractions, 0...1
    let detail: Core.Series     // which detail screen a click opens
}

struct ChartPoint: Identifiable {
    let date: Date
    let mn: Double
    let av: Double
    let mx: Double
    let segment: Int             // lines break between segments, never cross gaps
    var id: TimeInterval { date.timeIntervalSince1970 }
}

struct ChartSeries: Identifiable {
    let id: Int
    let title: String
    let color: Color
    let unit: String             // degC, RPM, W, GB
    let points: [ChartPoint]     // flat, for tooltip lookup and stats
    let segments: [[ChartPoint]] // grouped by segment: lines break at gaps
}

struct GapBand: Identifiable {
    let start: Date
    let end: Date
    let asleep: Bool             // true = "Mac asleep" (gray), false = "No data"
    var id: TimeInterval { start.timeIntervalSince1970 }
}

struct StatBlock: Identifiable {
    let title: String
    let value: String
    let time: String
    let color: Color
    var id: String { title }
}

struct DetailData {
    var series: [ChartSeries]
    var gaps: [GapBand]
    var stats: [StatBlock]
    var yDomain: ClosedRange<Double>

    var isEmpty: Bool { series.allSatisfy { $0.points.isEmpty } }
}

/// Detail range: rolling window ending now (spec section 9).
enum RangeKind: Int, CaseIterable, Identifiable {
    case day = 0
    case month = 1
    case year = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .day: return "1 Day"
        case .month: return "1 Month"
        case .year: return "1 Year"
        }
    }

    var seconds: TimeInterval {
        switch self {
        case .day: return 86_400
        case .month: return 30 * 86_400
        case .year: return 365 * 86_400
        }
    }

    /// X-axis ticks: every 6 h, 5 days and 1 month respectively.
    var xStride: (Calendar.Component, Int) {
        switch self {
        case .day: return (.hour, 6)
        case .month: return (.day, 5)
        case .year: return (.month, 1)
        }
    }

    var xLabelFormat: Date.FormatStyle {
        switch self {
        case .day: return .dateTime.hour().minute()
        case .month: return .dateTime.month(.abbreviated).day()
        case .year: return .dateTime.month(.abbreviated)
        }
    }

    /// Expected spacing of the points `core_query` returns: the SQL bucket
    /// size (span / maxPoints rounded up to the tier interval — the same math
    /// core.zig does). Raw 10 s samples come back bucketed (240 s apart at
    /// 360 points for a day), so a threshold based on the native interval
    /// would split every point into its own segment and the line would vanish.
    /// 1.5x breaks the line whenever a whole bucket is missing between two
    /// points, which is exactly where the core also draws a gap band.
    func pointThreshold(maxPoints: Int) -> TimeInterval {
        let native: TimeInterval
        switch self {
        case .day: native = 10    // raw tier
        case .month: native = 60  // min1 tier
        case .year: native = 3600 // hour1 tier
        }
        let raw = max(seconds / Double(maxPoints), native)
        let bucket = (raw / native).rounded(.up) * native
        return bucket * 1.5
    }
}

// MARK: - View model

/// Drives both screens of the popover. Queries run on a background queue
/// (the core is thread-safe); published state is only ever mutated on main.
final class MonitorViewModel: ObservableObject {

    enum Screen: Equatable {
        case list
        case detail(Core.Series)
    }

    @Published private(set) var screen: Screen = .list
    @Published private(set) var rows: [ListRow] = []
    @Published private(set) var footerText = "All systems normal"
    @Published private(set) var footerColor = Color.green
    @Published private(set) var snapshot: Core.Snapshot
    @Published private(set) var detailData: DetailData?

    @Published var range: RangeKind = .day {
        didSet { refresh() }
    }

    private let workQueue = DispatchQueue(
        label: "com.tempfan.thermomonitor.query", qos: .userInitiated
    )

    init() {
        snapshot = Core.snapshot()
    }

    // MARK: Refresh (spec section 9)

    /// Snapshot + queries. Called on popover open and on every tick while the
    /// popover is open; never while it is closed.
    func refresh() {
        let screen = self.screen
        let range = self.range
        workQueue.async { [weak self] in
            guard let self = self else { return }
            let snap = Core.snapshot()
            let rows = Self.buildRows(snapshot: snap)
            let footer = Self.buildFooter()
            var detail: DetailData? = nil
            if case .detail(let series) = screen {
                detail = Self.buildDetail(series: series, range: range, snapshot: snap)
            }
            DispatchQueue.main.async {
                self.snapshot = snap
                self.rows = rows
                self.footerText = footer.text
                self.footerColor = footer.color
                self.detailData = detail
            }
        }
    }

    func openDetail(_ series: Core.Series) {
        screen = .detail(series)
        detailData = nil
        refresh()
    }

    func showList() {
        screen = .list
        detailData = nil
    }

    // MARK: - List screen

    private static func buildRows(snapshot: Core.Snapshot) -> [ListRow] {
        var rows: [ListRow] = []
        let value = snapshot.value

        if snapshot.available[Core.Series.cpuTemp.rawValue] {
            rows.append(ListRow(
                id: Core.Series.cpuTemp.rawValue,
                icon: "thermometer.medium",
                title: "CPU Temperature",
                color: .orange,
                value: format(value[2], "°C"),
                bars: [clamp(value[2] / 100)],
                detail: .cpuTemp
            ))
        }
        if snapshot.available[Core.Series.gpuTemp.rawValue] {
            rows.append(ListRow(
                id: Core.Series.gpuTemp.rawValue,
                icon: "thermometer.medium",
                title: "GPU Temperature",
                color: .orange,
                value: format(value[3], "°C"),
                bars: [clamp(value[3] / 100)],
                detail: .gpuTemp
            ))
        }

        // Fan Speed: both fans in one row (spec section 9).
        let hasLeft = snapshot.available[Core.Series.fanLeft.rawValue]
        let hasRight = snapshot.available[Core.Series.fanRight.rawValue]
        if hasLeft || hasRight {
            var parts: [String] = []
            var bars: [Double] = []
            if hasLeft {
                parts.append(String(format: "%.0f", value[0]))
                bars.append(clamp(value[0] / max(snapshot.fanMaxRPM[0], 1)))
            }
            if hasRight {
                parts.append(String(format: "%.0f", value[1]))
                bars.append(clamp(value[1] / max(snapshot.fanMaxRPM[1], 1)))
            }
            rows.append(ListRow(
                id: Core.Series.fanLeft.rawValue,
                icon: "fanblades",
                title: "Fan Speed",
                color: .teal,
                value: parts.joined(separator: " / ") + " RPM",
                bars: bars,
                detail: .fanLeft
            ))
        }

        if snapshot.available[Core.Series.power.rawValue] {
            let ceiling = max(powerPeak24h(), 10)
            rows.append(ListRow(
                id: Core.Series.power.rawValue,
                icon: "bolt.fill",
                title: "Power Draw",
                color: .purple,
                value: format(value[4], "W"),
                bars: [clamp(value[4] / ceiling)],
                detail: .power
            ))
        }

        if snapshot.available[Core.Series.memUsed.rawValue] {
            let total = max(snapshot.memTotalMiB, 1)
            rows.append(ListRow(
                id: Core.Series.memUsed.rawValue,
                icon: "memorychip",
                title: "Memory",
                color: .blue,
                value: String(
                    format: "%.1f / %.0f GB",
                    locale: .current,
                    value[5] / 1024,
                    total / 1024
                ),
                bars: [clamp(value[5] / total)],
                detail: .memUsed
            ))
        }

        return rows
    }

    /// Power bar ceiling: max(24 h peak, 10 W) (spec section 9).
    private static func powerPeak24h() -> Double {
        let to = Date()
        let from = to.addingTimeInterval(-86_400)
        return Core.query(.power, from: from, to: to, maxPoints: 240).map(\.mx).max() ?? 0
    }

    private static func buildFooter() -> (text: String, color: Color) {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return ("All systems normal", .green)
        case .fair: return ("Fair", .yellow)
        case .serious: return ("Serious", .orange)
        case .critical: return ("Critical", .red)
        @unknown default: return ("Unknown", .gray)
        }
    }

    // MARK: - Detail screen

    private static func buildDetail(
        series: Core.Series,
        range: RangeKind,
        snapshot: Core.Snapshot
    ) -> DetailData {
        let to = Date()
        let from = to.addingTimeInterval(-range.seconds)
        // Spec section 9: about chart width in px / 2, roughly 300...400.
        let maxPoints = 360

        // The fan detail draws both fans as two lines (spec section 9).
        let plotted: [Core.Series] = (series == .fanLeft) ? [.fanLeft, .fanRight] : [series]

        let gaps = Core.gaps(from: from, to: to, cap: 256).map {
            GapBand(start: $0.start, end: $0.end, asleep: $0.asleep)
        }
        let threshold = range.pointThreshold(maxPoints: maxPoints)

        var chartSeries: [ChartSeries] = []
        for candidate in plotted where snapshot.available[candidate.rawValue] {
            let presentation = self.presentation(for: candidate)
            let points = Core.query(candidate, from: from, to: to, maxPoints: maxPoints)
            let scaled = points.map { point -> Core.Point in
                var p = point
                if candidate == .memUsed {
                    // Memory is displayed in GB (spec section 9).
                    p.mn /= 1024
                    p.av /= 1024
                    p.mx /= 1024
                }
                return p
            }
            let flat = segments(scaled, threshold: threshold)
            chartSeries.append(ChartSeries(
                id: candidate.rawValue,
                title: presentation.title,
                color: presentation.color,
                unit: presentation.unit,
                points: flat,
                segments: groupBySegment(flat)
            ))
        }

        let primary = chartSeries.first?.points ?? []
        let unit = chartSeries.first?.unit ?? ""
        let stats = buildStats(points: primary, unit: unit)
        let domain = yDomain(
            for: series,
            snapshot: snapshot,
            points: primary
        )
        return DetailData(series: chartSeries, gaps: gaps, stats: stats, yDomain: domain)
    }

    /// Splits a point series into segments so lines never bridge missing
    /// data (spec section 7): a new segment starts when two points are more
    /// than 1.5 buckets apart, i.e. at least one whole bucket is absent
    /// between them. Bands are not consulted here — band spans are carved at
    /// row granularity and can overlap bucket-start timestamps even when both
    /// buckets carry data, which would shred every segment to single points.
    private static func segments(
        _ points: [Core.Point],
        threshold: TimeInterval
    ) -> [ChartPoint] {
        var segment = 0
        var previous: Date? = nil
        var result: [ChartPoint] = []
        for point in points {
            if let last = previous, point.date.timeIntervalSince(last) > threshold {
                segment += 1
            }
            result.append(ChartPoint(
                date: point.date,
                mn: point.mn,
                av: point.av,
                mx: point.mx,
                segment: segment
            ))
            previous = point.date
        }
        return result
    }

    /// Groups points by their segment so each segment can become its own
    /// `series:` value in the marks (lines never cross a gap).
    private static func groupBySegment(_ points: [ChartPoint]) -> [[ChartPoint]] {
        guard !points.isEmpty else { return [] }
        let dictionary = Dictionary(grouping: points, by: \.segment)
        return dictionary.keys.sorted().compactMap { dictionary[$0] }
    }

    private static func buildStats(points: [ChartPoint], unit: String) -> [StatBlock] {
        guard !points.isEmpty else { return [] }
        let lowest = points.min { $0.mn < $1.mn }!
        // max(by:) takes an increasing-order predicate; `>` here would make
        // "Highest" return the point with the smallest max.
        let highest = points.max { $0.mx < $1.mx }!
        let average = points.map(\.av).reduce(0, +) / Double(points.count)
        // "time of occurrence": bucket start is acceptable (spec section 9).
        let closest = points.min { abs($0.av - average) < abs($1.av - average) }!
        return [
            StatBlock(
                title: "Lowest",
                value: format(lowest.mn, unit),
                time: timeString(lowest.date),
                color: .blue
            ),
            StatBlock(
                title: "Highest",
                value: format(highest.mx, unit),
                time: timeString(highest.date),
                color: .pink
            ),
            StatBlock(
                title: "Average",
                value: format(average, unit),
                time: timeString(closest.date),
                color: .gray
            ),
        ]
    }

    /// Y domains (spec section 9): temp 0...100, fan 0...max RPM, power 0 to
    /// the visible max (at least 10 W) rounded up, memory 0...total.
    private static func yDomain(
        for series: Core.Series,
        snapshot: Core.Snapshot,
        points: [ChartPoint]
    ) -> ClosedRange<Double> {
        switch series {
        case .cpuTemp, .gpuTemp:
            return 0...100
        case .fanLeft:
            let observed = points.map(\.mx).max() ?? 0
            let knownMax = max(snapshot.fanMaxRPM[0], snapshot.fanMaxRPM[1])
            if knownMax > 0 { return 0...knownMax }
            let fallback = (max(observed, 1000) * 1.1 / 100).rounded(.up) * 100
            return 0...fallback
        case .power:
            let observed = points.map(\.mx).max() ?? 0
            let ceiling = max(observed, 10)
            return 0...(max((ceiling / 5).rounded(.up), 2) * 5)
        case .memUsed:
            return 0...max(snapshot.memTotalMiB / 1024, 1)
        case .fanRight:
            let observed = points.map(\.mx).max() ?? 0
            let known = snapshot.fanMaxRPM[1]
            if known > 0 { return 0...known }
            return 0...max(observed * 1.1, 1000)
        }
    }

    // MARK: - Presentation helpers (shared with the views)

    static func presentation(for series: Core.Series) -> (title: String, color: Color, unit: String) {
        switch series {
        case .fanLeft: return ("Left fan", .teal, "RPM")
        case .fanRight: return ("Right fan", .green, "RPM")
        case .cpuTemp: return ("CPU", .orange, "°C")
        case .gpuTemp: return ("GPU", .orange, "°C")
        case .power: return ("Power", .purple, "W")
        case .memUsed: return ("Memory", .blue, "GB")
        }
    }

    static func title(for series: Core.Series) -> String {
        switch series {
        case .fanLeft, .fanRight: return "Fan Speed"
        case .cpuTemp: return "CPU Temperature"
        case .gpuTemp: return "GPU Temperature"
        case .power: return "Power Draw"
        case .memUsed: return "Memory"
        }
    }

    static func subtitle(for series: Core.Series) -> String {
        switch series {
        case .fanLeft, .fanRight: return "Rotations per minute"
        case .cpuTemp, .gpuTemp: return "Current temperature"
        case .power: return "System total power"
        case .memUsed: return "Memory used"
        }
    }

    static func icon(for series: Core.Series) -> String {
        switch series {
        case .fanLeft, .fanRight: return "fanblades"
        case .cpuTemp, .gpuTemp: return "thermometer.medium"
        case .power: return "bolt.fill"
        case .memUsed: return "memorychip"
        }
    }

    static func color(for series: Core.Series) -> Color {
        presentation(for: series).color
    }

    /// Current value text for the detail header (same wording as the row).
    static func currentValue(for series: Core.Series, snapshot: Core.Snapshot) -> String {
        let value = snapshot.value
        switch series {
        case .cpuTemp:
            return format(value[2], "°C")
        case .gpuTemp:
            return format(value[3], "°C")
        case .power:
            return format(value[4], "W")
        case .memUsed:
            let total = max(snapshot.memTotalMiB, 1)
            return String(
                format: "%.1f / %.0f GB",
                locale: .current,
                value[5] / 1024,
                total / 1024
            )
        case .fanLeft, .fanRight:
            var parts: [String] = []
            if snapshot.available[Core.Series.fanLeft.rawValue] {
                parts.append(String(format: "%.0f", value[0]))
            }
            if snapshot.available[Core.Series.fanRight.rawValue] {
                parts.append(String(format: "%.0f", value[1]))
            }
            return parts.joined(separator: " / ") + " RPM"
        }
    }

    // MARK: - Formatting

    static func format(_ value: Double, _ unit: String) -> String {
        switch unit {
        case "W":
            return String(format: "%.1f W", locale: .current, value)
        case "GB":
            return String(format: "%.1f GB", locale: .current, value)
        default:
            return String(format: "%.0f %@", locale: .current, value, unit)
        }
    }

    static func timeString(_ date: Date) -> String {
        date.formatted(.dateTime.hour().minute())
    }

    private static func clamp(_ fraction: Double) -> Double {
        min(max(fraction, 0), 1)
    }
}
