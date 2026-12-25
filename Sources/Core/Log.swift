import Foundation

/// A plain activity log at ~/Library/Logs/plexsat.log.
///
/// The app has no window, so this is the only record of what it did while
/// nobody was looking: when each pass ran, what it moved, and why it stopped.
public enum Log {
    private static let lock = NSLock()
    private static let limit = 1 << 20

    public static func write(_ message: String, to url: URL = ConfigStore.logURL) {
        lock.lock(); defer { lock.unlock() }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = Data("\(f.string(from: Date()))  \(message)\n".utf8)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        // Start over rather than grow without bound.
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > limit {
            try? FileManager.default.removeItem(at: url)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: url)
        }
    }
}
