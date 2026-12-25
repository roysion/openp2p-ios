import SwiftUI
import UIKit

/// The update prompt on the dashboard.
///
/// It only takes space when there is something to do — a newer release, a
/// download in flight, or a file finished and waiting for the share sheet. An
/// up-to-date check renders nothing, which keeps the home screen unchanged when
/// nothing is happening.
struct UpdateCardView: View {
    @EnvironmentObject private var model: AppModel

    @ViewBuilder
    var body: some View {
        switch model.update.phase {
        case .idle:
            EmptyView()
        case .upToDate:
            EmptyView()
        case .checking:
            checkingCard
        case .available(let release):
            availableCard(release)
        case .downloading(let fraction):
            downloadingCard(fraction)
        case .downloaded(let file):
            downloadedCard(file)
        case .failed(let message):
            failedCard(message)
        }
    }

    // MARK: - States

    private var checkingCard: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).tint(Theme.accent)
            Text(L10n.s("正在检查更新…", "Checking for updates…"))
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.6))
            Spacer()
        }
        .glassCard(padding: 14)
    }

    private func availableCard(_ release: UpdateCenter.Release) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                Text(L10n.s("发现新版本", "New version available"))
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Text(release.version)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Theme.accent.opacity(0.16)))
                    .foregroundStyle(Theme.accent)
            }

            if !release.notes.isEmpty {
                Text(trimmed(release.notes))
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Text(L10n.s("当前 \(UpdateCenter.currentVersion)", "installed \(UpdateCenter.currentVersion)"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.4))
                Spacer()
                if release.size > 0 {
                    Text(AppModel.formatBytes(release.size))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.4))
                }
            }

            HStack(spacing: 10) {
                Button {
                    model.downloadUpdate(release)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.to.line")
                        Text(L10n.s("下载 IPA", "Download IPA"))
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .frame(maxWidth: 170)

                if let page = release.pageURL {
                    Link(destination: page) {
                        Text(L10n.s("发布说明", "Release"))
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Color.white.opacity(0.06)))
                            .foregroundStyle(Theme.accent)
                    }
                }
            }
        }
        .glassCard(padding: 16)
    }

    private func downloadingCard(_ fraction: Double) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                Text(L10n.s("正在下载 IPA", "Downloading IPA"))
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("\(Int((fraction * 100).rounded()))%")
                    .font(Theme.monoFont)
                    .foregroundStyle(.white.opacity(0.65))
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.08))
                    Capsule()
                        .fill(Theme.accent)
                        .frame(width: max(4, geo.size.width * CGFloat(fraction)))
                        .animation(.easeOut(duration: 0.18), value: fraction)
                }
            }
            .frame(height: 6)

            Text(L10n.s("下载完成后会自动打开分享菜单，直接发送到签名工具即可。",
                        "The share sheet opens automatically when the download finishes."))
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.4))
                .fixedSize(horizontal: false, vertical: true)
        }
        .glassCard(padding: 16)
    }

    private func downloadedCard(_ file: URL) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.online)
                Text(L10n.s("下载完成", "Download finished"))
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(file.lastPathComponent)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.4))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Text(L10n.s("分享菜单已弹出，选签名工具就能导入。关掉菜单后可以再点一次。",
                        "The share sheet was opened — pick your signing tool. Tap again after dismissing it."))
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button {
                    model.shareItem = AppModel.ShareItem(url: file)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.and.arrow.up")
                        Text(L10n.s("再次分享", "Share again"))
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .frame(maxWidth: 170)

                Button {
                    model.update.reset()
                } label: {
                    Text(L10n.s("关闭", "Dismiss"))
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.white.opacity(0.06)))
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .glassCard(padding: 16)
    }

    private func failedCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.relay)
                Text(L10n.s("检查更新失败", "Update check failed"))
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
            }
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .fixedSize(horizontal: false, vertical: true)
            Button {
                Task { await model.checkForUpdate() }
            } label: {
                Text(L10n.s("重试", "Retry"))
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Theme.accent.opacity(0.16)))
                    .foregroundStyle(Theme.accent)
            }
        }
        .glassCard(padding: 16)
    }

    // MARK: - Helpers

    /// Release notes are markdown-ish and often long; the card shows the first
    /// few lines and the release page holds the rest.
    private func trimmed(_ notes: String) -> String {
        let flat = notes
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n")
            .prefix(4)
            .joined(separator: "\n")
        return flat.count > 320 ? String(flat.prefix(320)) + "…" : flat
    }
}

/// Bridge to `UIActivityViewController`. The downloaded IPA is handed to whatever
/// the user has installed: a signing tool, Files, AirDrop.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
