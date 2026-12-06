import Foundation

/// Append-only session log. Always under /tmp so .app can write it.
enum DebugLog {
    /// Set once at startup (the OBS plugin logs to its own file).
    nonisolated(unsafe) static var path = "/tmp/supercast-viewer-debug.log"

    private static let lock = NSLock()
    private static var ready = false

    static func line(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul")
        let stamp = formatter.string(from: Date())
        let row = "[\(stamp) KST] \(message)\n"

        lock.lock()
        defer { lock.unlock() }
        if !ready {
            ready = true
            let header = "=== SuperCast Viewer debug ===\n"
            FileManager.default.createFile(atPath: path, contents: Data(header.utf8), attributes: nil)
            fputs("debug log → \(path)\n", stderr)
        }
        guard let fh = FileHandle(forWritingAtPath: path) else {
            fputs(row, stderr)
            return
        }
        defer { try? fh.close() }
        fh.seekToEndOfFile()
        fh.write(Data(row.utf8))
        fputs(row, stderr)
    }
}
