import SwiftUI

/// Detail screen: header with icon, title, current value and a back button,
/// a 1 Day / 1 Month / 1 Year segmented control, the chart and a stats row
/// (spec section 9).
struct DetailView: View {
    @ObservedObject var viewModel: MonitorViewModel
    let series: Core.Series

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            rangePicker
            chartSection
            if let stats = viewModel.detailData?.stats, !stats.isEmpty {
                statsRow(stats)
            }
        }
        .padding(16)
    }

    // MARK: - Header

    private var color: Color { MonitorViewModel.color(for: series) }

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                viewModel.showList()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(color)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(color.opacity(0.15)))
                    .overlay(Circle().strokeBorder(color.opacity(0.5), lineWidth: 1))
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 1) {
                Text(MonitorViewModel.title(for: series))
                    .font(.system(size: 16, weight: .semibold))
                Text(MonitorViewModel.subtitle(for: series))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Text(MonitorViewModel.currentValue(for: series, snapshot: viewModel.snapshot))
                .font(.system(size: 16, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.5)
        }
    }

    // MARK: - Range

    private var rangePicker: some View {
        Picker("Range", selection: $viewModel.range) {
            ForEach(RangeKind.allCases) { kind in
                Text(kind.title).tag(kind)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    // MARK: - Chart

    @ViewBuilder
    private var chartSection: some View {
        if let data = viewModel.detailData, !data.isEmpty {
            ChartView(
                series: data.series,
                gaps: data.gaps,
                range: viewModel.range,
                yDomain: data.yDomain,
                // The fan detail draws two lines (spec section 9).
                showsArea: series != .fanLeft
            )
            .frame(height: 192)
        } else {
            VStack(spacing: 4) {
                Spacer()
                Image(systemName: "chart.xyaxis")
                    .font(.system(size: 18))
                    .foregroundStyle(.tertiary)
                Text("No data in this range yet")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .frame(height: 192)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
        }
    }

    // MARK: - Stats

    private func statsRow(_ stats: [StatBlock]) -> some View {
        HStack(spacing: 0) {
            ForEach(stats) { stat in
                if stat.id != stats.first?.id {
                    Divider()
                        .frame(height: 44)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(stat.color)
                            .frame(width: 7, height: 7)
                        Text(stat.title)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Text(stat.value)
                        .font(.system(size: 15, weight: .semibold))
                        .monospacedDigit()
                    Text("(\(stat.time))")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)
            }
        }
    }
}
