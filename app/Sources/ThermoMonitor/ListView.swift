import SwiftUI

/// List screen: icon in a colored circle, title, value, capsule bar, chevron.
struct ListView: View {
    @ObservedObject var viewModel: MonitorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "thermometer.medium")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.pink)
                Text("System")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
            }
            .padding(.horizontal, 4)

            ScrollView(showsIndicators: false) {
                VStack(spacing: 7) {
                    if viewModel.rows.isEmpty {
                        Text("No sensors available")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                    } else {
                        ForEach(viewModel.rows) { row in
                            Button {
                                viewModel.openDetail(row.detail)
                            } label: {
                                RowView(row: row)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)

            // Footer: thermal state (spec section 9).
            HStack(spacing: 8) {
                Circle()
                    .fill(viewModel.footerColor)
                    .frame(width: 8, height: 8)
                Text(viewModel.footerText)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.top, 2)
            .padding(.horizontal, 4)
        }
        .padding(14)
    }
}

private struct RowView: View {
    let row: ListRow

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(row.color.opacity(0.16))
                    .frame(width: 36, height: 36)
                Circle()
                    .strokeBorder(row.color.opacity(0.55), lineWidth: 1)
                    .frame(width: 36, height: 36)
                Image(systemName: row.icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(row.color)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(row.title)
                        .font(.system(size: 14, weight: .medium))
                    Spacer(minLength: 8)
                    Text(row.value)
                        .font(.system(size: 14, weight: .semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                bars
            }

            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.055))
        )
        .contentShape(Rectangle())
    }

    private var bars: some View {
        VStack(spacing: 3) {
            ForEach(0..<row.bars.count, id: \.self) { index in
                BarView(fraction: row.bars[index], color: row.color)
            }
        }
    }
}

private struct BarView: View {
    let fraction: Double
    let color: Color

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.12))
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [color.opacity(0.75), color],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(6, geometry.size.width * fraction))
            }
        }
        .frame(height: 6)
    }
}
