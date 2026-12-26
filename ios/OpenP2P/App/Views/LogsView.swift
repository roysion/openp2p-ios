import SwiftUI

/// Live log tail from the extension (or from disk when the tunnel is stopped).
struct LogsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var loading = false
    @State private var autoScroll = true
    @State private var exportURL: URL?
    @State private var confirmingClear = false
    @State private var diagURL: URL?
    @State private var buildingDiag = false

    private var lines: [String] {
        model.logText
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background
                VStack(spacing: 12) {
                    controls
                    logCard
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
            .navigationTitle(L10n.s("日志", "Logs"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if let url = exportURL {
                            ShareLink(item: url) {
                                Label(L10n.s("分享日志 txt", "Share log .txt"),
                                      systemImage: "doc.text")
                            }
                        } else {
                            Button {
                                Task { exportURL = await model.exportLogFile() }
                            } label: {
                                Label(L10n.s("导出日志 txt", "Export log .txt"),
                                      systemImage: "doc.badge.arrow.up")
                            }
                        }
                        if let url = diagURL {
                            ShareLink(item: url) {
                                Label(L10n.s("分享诊断包", "Share diagnostics"),
                                      systemImage: "waveform.path.ecg")
                            }
                        } else {
                            Button {
                                Task {
                                    buildingDiag = true
                                    diagURL = await model.exportDiagnostics()
                                    buildingDiag = false
                                }
                            } label: {
                                Label(L10n.s("导出诊断（隧道 + 路由 + 日志）",
                                             "Export diagnostics (tunnels + routes + logs)"),
                                      systemImage: "waveform.path.ecg")
                            }
                        }
                    } label: {
                        if buildingDiag {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                }
            }
            .task { await refresh() }
            .onChange(of: model.logText) { _ in exportURL = nil; diagURL = nil }
            .confirmationDialog(L10n.s("清空日志？", "Clear all logs?"),
                                isPresented: $confirmingClear,
                                titleVisibility: .visible) {
                Button(L10n.s("清空", "Clear"), role: .destructive) {
                    Task {
                        await model.clearLogs()
                        exportURL = nil
                    }
                }
                Button(L10n.s("取消", "Cancel"), role: .cancel) {}
            } message: {
                Text(L10n.s("会清空核心日志、轮转备份和隧道诊断记录，已导出的 txt 不受影响。",
                            "Removes the core log, its rotated backup and the tunnel diagnostics. Exported .txt files are untouched."))
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button {
                Task { await refresh() }
            } label: {
                HStack(spacing: 5) {
                    if loading {
                        ProgressView().controlSize(.mini).tint(.white)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                    Text(L10n.s("刷新", "Refresh"))
                        .font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.white.opacity(0.07)))
            }
            .buttonStyle(.plain)

            Text("\(lines.count) " + L10n.s("行", "lines"))
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.4))

            Button {
                confirmingClear = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "trash")
                    Text(L10n.s("清空", "Clear"))
                        .font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.white.opacity(0.07)))
                .foregroundStyle(Theme.danger.opacity(0.9))
            }
            .buttonStyle(.plain)
            .disabled(lines.isEmpty)
            .opacity(lines.isEmpty ? 0.4 : 1)

            Spacer()

            Text(model.isConnected ? L10n.s("隧道运行中", "Tunnel running")
                                   : L10n.s("隧道未连接", "Tunnel stopped"))
                .font(.system(size: 11))
                .foregroundStyle(model.isConnected ? Theme.online : .white.opacity(0.4))
        }
        .padding(.top, 6)
    }

    private var logCard: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if model.logText.isEmpty {
                        Text(L10n.s("暂无日志。开启连接后，客户端会把运行日志写在这里，可一键导出。",
                                    "No log yet. Once the tunnel runs, the client writes its log here and you can export it."))
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.4))
                            .padding(.vertical, 24)
                            .frame(maxWidth: .infinity)
                    } else {
                        ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                            Text(line)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(color(for: line))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(index)
                        }
                    }
                }
                .padding(12)
            }
            .onChange(of: lines.count) { _ in
                guard autoScroll, !lines.isEmpty else { return }
                withAnimation(.linear(duration: 0.1)) {
                    proxy.scrollTo(lines.count - 1, anchor: .bottom)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.black.opacity(0.35))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Theme.cardStroke, lineWidth: 1)
            )
        }
    }

    private func color(for line: String) -> Color {
        let lower = line.lowercased()
        if lower.contains("fatal") || lower.contains("[core]")
            || lower.contains("[error]") || lower.contains(" error") { return Theme.danger.opacity(0.9) }
        if lower.contains("[app]") { return Theme.accentSoft.opacity(0.9) }
        if lower.contains("[ext]") { return .white.opacity(0.85) }
        if lower.contains("[warn]") || lower.contains(" warn") { return Theme.relay.opacity(0.9) }
        if lower.contains("[debug]") { return .white.opacity(0.4) }
        return .white.opacity(0.72)
    }

    private func refresh() async {
        loading = true
        await model.loadLog()
        loading = false
    }
}
