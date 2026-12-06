import SwiftUI

/// Two-series sparkline for the last couple of minutes of traffic.
struct Sparkline: View {
    var up: [Double]
    var down: [Double]
    var height: CGFloat = 54
    var showGrid: Bool = true

    private var maxValue: Double {
        max(1.0, (up + down).max() ?? 1.0)
    }

    var body: some View {
        GeometryReader { geo in
            let size = CGSize(width: geo.size.width, height: geo.size.height)
            ZStack {
                if showGrid {
                    Path { path in
                        for row in 1...3 {
                            let y = size.height * CGFloat(row) / 4
                            path.move(to: CGPoint(x: 0, y: y))
                            path.addLine(to: CGPoint(x: size.width, y: y))
                        }
                    }
                    .stroke(Color.white.opacity(0.06), lineWidth: 0.7)
                }

                area(series: up, size: size)
                    .fill(LinearGradient(colors: [Theme.accent.opacity(0.28), Theme.accent.opacity(0.02)],
                                         startPoint: .top, endPoint: .bottom))
                line(series: up, size: size)
                    .stroke(Theme.accent, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))

                area(series: down, size: size)
                    .fill(LinearGradient(colors: [Theme.accentSoft.opacity(0.26), Theme.accentSoft.opacity(0.02)],
                                         startPoint: .top, endPoint: .bottom))
                line(series: down, size: size)
                    .stroke(Theme.accentSoft, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            }
        }
        .frame(height: height)
    }

    private func points(series: [Double], size: CGSize) -> [CGPoint] {
        guard series.count > 1 else { return [] }
        let step = size.width / CGFloat(series.count - 1)
        let scale = size.height / CGFloat(maxValue)
        return series.enumerated().map { index, value in
            CGPoint(x: CGFloat(index) * step,
                    y: size.height - CGFloat(max(0, value)) * scale)
        }
    }

    private func line(series: [Double], size: CGSize) -> Path {
        var path = Path()
        let pts = points(series: series, size: size)
        guard let first = pts.first else { return path }
        path.move(to: first)
        for pt in pts.dropFirst() { path.addLine(to: pt) }
        return path
    }

    private func area(series: [Double], size: CGSize) -> Path {
        var path = line(series: series, size: size)
        let pts = points(series: series, size: size)
        guard let first = pts.first, let last = pts.last else { return path }
        path.addLine(to: CGPoint(x: last.x, y: size.height))
        path.addLine(to: CGPoint(x: first.x, y: size.height))
        path.closeSubpath()
        return path
    }
}

/// Live throughput card: current rates, 2-minute history, session totals.
struct TrafficCard: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L10n.s("实时速率", "Live throughput"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer()
                if !model.isConnected {
                    Text(L10n.s("隧道未连接", "Tunnel stopped"))
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.35))
                }
            }

            HStack(alignment: .top, spacing: 18) {
                rateColumn(title: L10n.s("上行", "Uplink"),
                           value: model.upRate,
                           color: Theme.accent,
                           arrow: "arrow.up")
                Divider().frame(height: 34).overlay(Color.white.opacity(0.08))
                rateColumn(title: L10n.s("下行", "Downlink"),
                           value: model.downRate,
                           color: Theme.accentSoft,
                           arrow: "arrow.down")
            }

            Sparkline(up: model.trafficHistory.map(\.up),
                      down: model.trafficHistory.map(\.down))
                .accessibilityLabel(L10n.s("最近两分钟速率曲线", "Last two minutes of throughput"))

            HStack(spacing: 14) {
                Label(AppModel.formatBytes(model.snapshot.totalRxBytes),
                      systemImage: "arrow.up.circle")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.4))
                Label(AppModel.formatBytes(model.snapshot.totalTxBytes),
                      systemImage: "arrow.down.circle")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.4))
                Spacer()
                if model.snapshot.uptimeMs > 0 {
                    Text(L10n.s("已运行 ", "up ") + durationText)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.3))
                }
            }
        }
        .glassCard(padding: 16)
    }

    private var durationText: String {
        let seconds = model.snapshot.uptimeMs / 1000
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        return "\(minutes / 60)h\(minutes % 60)m"
    }

    private func rateColumn(title: String, value: Double, color: Color, arrow: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: arrow)
                    .font(.system(size: 9, weight: .bold))
                Text(title)
                    .font(.system(size: 11))
            }
            .foregroundStyle(color.opacity(0.85))

            Text(AppModel.formatRate(value))
                .font(.system(size: 19, weight: .semibold, design: .monospaced))
                .foregroundStyle(model.isConnected ? .white : .white.opacity(0.35))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
