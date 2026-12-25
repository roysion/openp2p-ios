import Foundation

/// A tiny append-only trace shared by the app and the tunnel extension.
///
/// Why this exists: `os.Logger` output only reaches the system console, which
/// nobody can read on a phone that is not tethered to a Mac. Every branch of
/// `startTunnel` that can end in a silent `.disconnected` therefore writes a
/// line here, into the App Group container, and the Logs screen shows it next to
/// the core log. Without this a failed extension looks exactly like a phone that
/// ignored the tap.
///
/// Two products live side by side:
///
///   diagnostics/<profileID>.log      rolling trace, capped at `maxBytes`
///   diagnostics/<profileID>.error    the last fatal reason, one short sentence
///
/// The error file is separate because the panel that shows it must not have to
/// parse the trace: the extension clears it on entry and writes it on the way
/// out of a failure, so "empty" means "the last start got past boot".
enum TunnelDiagnostics {

    static let maxBytes: UInt64 = 128 * 1024

    /// Kept short on purpose: this line is rendered on one card row.
    static let maxErrorLength = 600

    // MARK: - Paths

    private static func directory() -> URL {
        let dir = AppGroup.container.appendingPathComponent("diagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func logURL(_ profileID: UUID?) -> URL {
        directory().appendingPathComponent("\(profileID?.uuidString ?? "shared").log")
    }

    private static func errorURL(_ profileID: UUID?) -> URL {
        directory().appendingPathComponent("\(profileID?.uuidString ?? "shared").error")
    }

    // MARK: - Trace

    /// Appends one timestamped line. Never throws and never fails loudly:
    /// diagnostics must not be able to break the tunnel they describe.
    static func log(_ scope: String, _ message: String, profileID: UUID?) {
        let stamp = timestamp()
        let line = "\(stamp) [\(scope)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        let url = logURL(profileID)
        // Trim before opening for append: rewriting the file while a second
        // handle points at it would leave that handle writing into an inode
        // nobody can read any more.
        trimIfNeeded(url)

        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Last `maxBytes` of the trace, oldest first.
    ///
    /// The `shared` trace is included because the two failures that happen
    /// before the extension knows which profile it is looking at - a missing App
    /// Group container and an undecodable configuration - can only be written
    /// there.
    static func tail(profileID: UUID?, maxBytes: Int = 48 * 1024) -> String {
        let half = max(8 * 1024, maxBytes / 2)
        let head = readTail(logURL(nil), maxBytes: half)
        guard let profileID else { return head }
        let body = readTail(logURL(profileID), maxBytes: half)
        return head + body
    }

    private static func readTail(_ url: URL, maxBytes: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let limit = UInt64(max(1024, maxBytes))
        let offset = size > limit ? size - limit : 0
        try? handle.seek(toOffset: offset)
        let data = (try? handle.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    static func clear(profileID: UUID?) {
        try? FileManager.default.removeItem(at: logURL(profileID))
        try? FileManager.default.removeItem(at: errorURL(profileID))
    }

    // MARK: - Last failure

    /// Records the reason the tunnel could not come up. Called from the
    /// extension only.
    static func recordFailure(_ text: String, profileID: UUID?) {
        let clipped = String(text.prefix(maxErrorLength))
        let body = "\(timestamp()) \(clipped)"
        guard let data = body.data(using: .utf8) else { return }
        try? data.write(to: errorURL(profileID), options: .atomic)
    }

    /// Reads the last fatal reason, or nil when the last start got past boot.
    ///
    /// The profile-specific note wins; the shared one covers the failures that
    /// happen before the extension knows which profile it is looking at.
    static func lastFailure(profileID: UUID?) -> String? {
        var candidates: [URL] = []
        if let profileID { candidates.append(errorURL(profileID)) }
        candidates.append(errorURL(nil))
        for url in candidates {
            guard let data = try? Data(contentsOf: url),
                  let text = String(data: data, encoding: .utf8) else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    static func clearFailure(profileID: UUID?) {
        try? FileManager.default.removeItem(at: errorURL(profileID))
        try? FileManager.default.removeItem(at: errorURL(nil))
    }

    // MARK: - Helpers

    /// `NSError` domain and code are the only stable part of an iOS failure, so
    /// every log line keeps them alongside the human text.
    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm:ss.SSS"
        return formatter.string(from: Date())
    }

    /// Keeps the trace bounded without ever losing the newest lines.
    private static func trimIfNeeded(_ url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? UInt64, size > maxBytes else { return }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        let offset = size - maxBytes
        try? handle.seek(toOffset: offset)
        let data = (try? handle.readToEnd()) ?? Data()
        try? handle.close()
        guard let text = String(data: data, encoding: .utf8) else { return }
        // Drop the first partial line so the file never starts mid-sentence.
        let body = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let kept = body.count > 1 ? String(body[1]) : text
        try? kept.data(using: .utf8)?.write(to: url, options: .atomic)
    }
}
