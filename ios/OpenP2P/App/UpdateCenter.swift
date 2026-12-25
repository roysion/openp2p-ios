import Combine
import Foundation

/// Watches this project's GitHub Releases for a newer build, downloads the
/// attached `.ipa` with live progress, and hands the finished file over so the
/// UI can open a share sheet.
///
/// Why a bare `.ipa` and a share sheet: the app ships signed with a development
/// certificate that authorises exactly one device, so updates cannot arrive
/// through TestFlight or the App Store. The user re-signs the download in their
/// own signing tool — the share sheet is the hand-off to that tool.
///
/// The class is deliberately *not* @MainActor: `URLSessionDownloadDelegate`
/// delivers its callbacks on a background queue, and actor-isolating the stored
/// download state would make those callbacks unreadable. Every `@Published`
/// write goes through `publish(_:)`, which hops to the main queue.
final class UpdateCenter: NSObject, ObservableObject {

    // MARK: - Types

    enum Phase: Equatable {
        case idle
        case checking
        /// No newer build: carries the currently installed version.
        case upToDate(String)
        case available(Release)
        /// Fraction 0...1 of the download.
        case downloading(Double)
        case downloaded(URL)
        case failed(String)
    }

    struct Release: Equatable, Identifiable {
        let tag: String
        let version: String
        let notes: String
        let pageURL: URL?
        let assetURL: URL
        let assetName: String
        let size: Int64

        var id: String { tag }
    }

    enum UpdateError: LocalizedError {
        case badResponse
        case http(Int)
        case noRelease
        case noAsset

        var errorDescription: String? {
            switch self {
            case .badResponse:
                return L10n.s("服务器返回了无法识别的响应", "Unexpected response from the server")
            case .http(let code):
                return L10n.s("服务器返回 HTTP \(code)", "Server returned HTTP \(code)")
            case .noRelease:
                return L10n.s("还没有已发布的版本", "No release has been published yet")
            case .noAsset:
                return L10n.s("这个版本没有附带 IPA 文件", "This release has no IPA attached")
            }
        }
    }

    // MARK: - Configuration

    /// Public repository, so the unauthenticated API is enough (60 req/hour,
    /// which one launch check does not come close to).
    static let owner = "roysion"
    static let repository = "openp2p-ios"

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    static var currentBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }

    // MARK: - Published state

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var lastChecked: Date?

    // MARK: - Download plumbing

    private let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        return queue
    }()

    private lazy var downloadSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 900
        return URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
    }()

    /// Touched from `download(_:)` on the main thread and from the delegate on
    /// `delegateQueue`, hence the lock.
    private let stateLock = NSLock()
    private var pendingRelease: Release?
    private var destination: URL?

    // MARK: - Check

    /// Fetches the newest release and decides whether it is newer than this build.
    func check() async {
        publish(.checking)
        do {
            let release = try await fetchLatest()
            DispatchQueue.main.async { self.lastChecked = Date() }
            if Self.isNewer(release.version, than: Self.currentVersion) {
                publish(.available(release))
            } else {
                publish(.upToDate(Self.currentVersion))
            }
        } catch {
            publish(.failed(error.localizedDescription))
        }
    }

    private func fetchLatest() async throws -> Release {
        guard let url = URL(string:
            "https://api.github.com/repos/\(Self.owner)/\(Self.repository)/releases/latest") else {
            throw UpdateError.badResponse
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("OpenP2P-iOS/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 25

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw UpdateError.badResponse }
        guard http.statusCode != 404 else { throw UpdateError.noRelease }
        guard http.statusCode == 200 else { throw UpdateError.http(http.statusCode) }

        let payload = try JSONDecoder().decode(Payload.self, from: data)

        // Prefer an asset that looks like this app's IPA; anything else is a
        // source archive or a checksum file.
        let ipas = payload.assets.filter { $0.name.lowercased().hasSuffix(".ipa") }
        guard let asset = ipas.first(where: { $0.name.lowercased().contains("openp2p") })
                ?? ipas.first,
              let assetURL = URL(string: asset.url) else {
            throw UpdateError.noAsset
        }

        let version = Self.normalizedVersion(payload.tag)
        return Release(tag: payload.tag,
                       version: version,
                       notes: payload.notes ?? "",
                       pageURL: payload.page.flatMap(URL.init(string:)),
                       assetURL: assetURL,
                       assetName: asset.name,
                       size: asset.size)
    }

    // MARK: - Download

    /// Starts the IPA download. Progress arrives through `phase`.
    func download(_ release: Release) {
        let name = release.assetName.isEmpty ? "OpenP2P.ipa" : release.assetName
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenP2PUpdate", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: target)

        stateLock.lock()
        pendingRelease = release
        destination = target
        stateLock.unlock()

        publish(.downloading(0))

        var request = URLRequest(url: release.assetURL)
        request.setValue("OpenP2P-iOS/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        downloadSession.downloadTask(with: request).resume()
    }

    /// Re-surfaces a finished download (the share sheet was dismissed).
    func revealDownloadedFile() {
        stateLock.lock()
        let target = destination
        stateLock.unlock()
        guard let target, FileManager.default.fileExists(atPath: target.path) else { return }
        publish(.downloaded(target))
    }

    func reset() {
        publish(.idle)
    }

    // MARK: - Publish helpers

    private func publish(_ newPhase: Phase) {
        DispatchQueue.main.async { self.phase = newPhase }
    }

    // MARK: - Version comparison

    /// "v1.2.0" / "1.2" / "1.2.0-beta.1" -> [1, 2, 0]
    static func numericComponents(_ version: String) -> [Int] {
        var text = version.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        if let cut = text.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            text = String(text[text.startIndex..<cut])
        }
        return text.split(separator: ".").map { Int($0) ?? 0 }
    }

    static func normalizedVersion(_ tag: String) -> String {
        var text = tag.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        return text
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = numericComponents(candidate)
        let b = numericComponents(current)
        for index in 0..<max(a.count, b.count) {
            let left = index < a.count ? a[index] : 0
            let right = index < b.count ? b[index] : 0
            if left != right { return left > right }
        }
        return false
    }
}

// MARK: - GitHub payload

private extension UpdateCenter {

    struct Payload: Decodable {
        struct Asset: Decodable {
            let name: String
            let url: String
            let size: Int64

            enum CodingKeys: String, CodingKey {
                case name
                case url = "browser_download_url"
                case size
            }
        }

        let tag: String
        let notes: String?
        let page: String?
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tag = "tag_name"
            case notes = "body"
            case page = "html_url"
            case assets
        }
    }
}

// MARK: - URLSession delegate

extension UpdateCenter: URLSessionDownloadDelegate {

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        publish(.downloading(min(max(fraction, 0), 1)))
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode >= 400 {
            publish(.failed("HTTP \(http.statusCode)"))
            return
        }
        stateLock.lock()
        let target = destination
        stateLock.unlock()
        guard let target else { return }

        let manager = FileManager.default
        try? manager.removeItem(at: target)
        do {
            // The session deletes `location` as soon as this returns, so the move
            // has to happen inline rather than in a later task.
            try manager.moveItem(at: location, to: target)
            publish(.downloaded(target))
        } catch {
            do {
                try manager.copyItem(at: location, to: target)
                publish(.downloaded(target))
            } catch {
                publish(.failed(error.localizedDescription))
            }
        }
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let error else { return }   // success path reports itself above
        publish(.failed(error.localizedDescription))
    }
}
