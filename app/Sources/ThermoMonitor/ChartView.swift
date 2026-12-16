import Charts
import SwiftUI

/// Gradient area chart with a catmullRom line, hover tooltip driven by
/// `chartXSelection`, and gray "Mac asleep" / lighter "No data" bands for
/// gaps (spec sections 7 and 9). Lines break at gaps and never interpolate
/// across them: every segment is its own `series:` value.
struct ChartView: View {
    let series: [ChartSeries]
    let gaps: [GapBand]
    let range: RangeKind
    let yDomain: ClosedRange<Double>
    let showsArea: Bool

    @State private var selection: Date?

    private var unit: String { series.first?.unit ?? "" }

    var body: some View {
        VStack(spacing: 6) {
            chart
                .frame(maxHeight: .infinity)
            if !gaps.isEmpty {
                gapLegend
            }
        }
        .onDisappear { selection = nil }
    }

    // MARK: - Chart

    private var chart: some View {
        Chart {
            gapMarks
            if showsArea {
                areaMarks
            }
            lineMarks
            selectionMarks
        }
        .chartXSelection(value: $selection)
        // Y domains (spec section 9): temp 0...100, fan 0...max RPM,
        // power 0...visible max (>= 10 W) rounded up, memory 0...total.
        .chartYScale(domain: yDomain)
        .chartXAxis { xAxis }
        .chartYAxis { yAxis }
        .chartYAxisLabel(unit, position: .top, alignment: .leading)
        .chartPlotStyle { plot in
            plot.background(Color.primary.opacity(0.04))
        }
    }

    // MARK: - Marks

    @ChartContentBuilder
    private var gapMarks: some ChartContent {
        ForEach(gaps) { band in
            RectangleMark(
                xStart: .value("Start", band.start),
                xEnd: .value("End", band.end),
                yStart: .value("Low", yDomain.lowerBound),
                yEnd: .value("High", yDomain.upperBound)
            )
            .foregroundStyle(
                band.asleep ? Color.gray.opacity(0.32) : Color.gray.opacity(0.14)
            )
            .annotation(position: .overlay) {
                // Only label bands wide enough to hold the text.
                if band.end.timeIntervalSince(band.start) > range.seconds * 0.3 {
                    Text(band.asleep ? "Mac asleep" : "No data")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ChartContentBuilder
    private var areaMarks: some ChartContent {
        ForEach(markPoints) { mark in
            AreaMark(
                x: .value("Time", mark.date),
                y: .value("Value", mark.value),
                series: .value("Segment", mark.segmentKey)
            )
            .foregroundStyle(areaGradient(mark.color))
            .interpolationMethod(.catmullRom)
        }
    }

    @ChartContentBuilder
    private var lineMarks: some ChartContent {
        ForEach(markPoints) { mark in
            LineMark(
                x: .value("Time", mark.date),
                y: .value("Value", mark.value),
                series: .value("Segment", mark.segmentKey)
            )
            .foregroundStyle(mark.color)
            .lineStyle(StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            .interpolationMethod(.catmullRom)
        }
    }

    @ChartContentBuilder
    private var selectionMarks: some ChartContent {
        if let date = selection {
            RuleMark(x: .value("Time", date))
                .foregroundStyle(.secondary)
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                .annotation(position: .top, spacing: 5) {
                    tooltip(date)
                }

            ForEach(series) { item in
                if let point = nearest(item.points, to: date) {
                    PointMark(
                        x: .value("Time", point.date),
                        y: .value("Value", point.av)
                    )
                    .foregroundStyle(item.color)
                    .symbolSize(56)
                }
            }
        }
    }

    // MARK: - Axes

    private var xAxis: some AxisContent {
        AxisMarks(values: .stride(by: range.xStride.0, count: range.xStride.1)) { _ in
            AxisGridLine()
                .foregroundStyle(Color.primary.opacity(0.07))
            AxisValueLabel(format: range.xLabelFormat)
        }
    }

    private var yAxis: some AxisContent {
        AxisMarks(position: .leading) { _ in
            AxisGridLine()
                .foregroundStyle(Color.primary.opacity(0.07))
            AxisValueLabel()
        }
    }

    // MARK: - Tooltip

    private func tooltip(_ date: Date) -> some View {
        VStack(spacing: 2) {
            ForEach(series) { item in
                if let point = nearest(item.points, to: date) {
                    Text(MonitorViewModel.format(point.av, item.unit))
                        .foregroundStyle(item.color)
                }
            }
            Text(date.formatted(.dateTime.hour().minute()))
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 11, weight: .semibold))
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.35), lineWidth: 0.5)
        )
    }

    // MARK: - Gap legend

    private var gapLegend: some View {
        HStack(spacing: 14) {
            if gaps.contains(where: \.asleep) {
                legendSwatch(Color.gray.opacity(0.45), text: "Mac asleep")
            }
            if gaps.contains(where: { !$0.asleep }) {
                legendSwatch(Color.gray.opacity(0.25), text: "No data")
            }
        }
        .font(.system(size: 10))
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func legendSwatch(_ color: Color, text: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2)
                .fill(color)
                .frame(width: 12, height: 8)
            Text(text)
        }
    }

    // MARK: - Data helpers

    /// One flat list for the mark loops: cheap to build (a few hundred
    /// points) and keeps the chart content's type checking trivial.
    private var markPoints: [MarkPoint] {
        var result: [MarkPoint] = []
        for item in series {
            for segment in item.segments {
                for point in segment {
                    result.append(MarkPoint(
                        date: point.date,
                        value: point.av,
                        color: item.color,
                        segmentKey: "\(item.id)-\(point.segment)"
                    ))
                }
            }
        }
        return result
    }

    private func areaGradient(_ color: Color) -> LinearGradient {
        LinearGradient(
            colors: [color.opacity(0.45), color.opacity(0.02)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private func nearest(_ points: [ChartPoint], to date: Date) -> ChartPoint? {
        var best: ChartPoint? = nil
        var bestDistance = TimeInterval.greatestFiniteMagnitude
        for point in points {
            let distance = abs(point.date.timeIntervalSince(date))
            if distance < bestDistance {
                best = point
                bestDistance = distance
            }
        }
        return best
    }
}

/// Precomputed mark input; the id keeps series + segment + timestamp unique.
private struct MarkPoint: Identifiable {
    let date: Date
    let value: Double
    let color: Color
    let segmentKey: String
    let id: String

    init(date: Date, value: Double, color: Color, segmentKey: String) {
        self.date = date
        self.value = value
        self.color = color
        self.segmentKey = segmentKey
        self.id = "\(segmentKey)-\(date.timeIntervalSince1970)"
    }
}
