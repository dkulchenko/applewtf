import Foundation

enum Log {
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    /// Agent output goes to stderr, which the LaunchAgent redirects to ~/Library/Logs/applewtf.log.
    static func write(_ message: String) {
        FileHandle.standardError.write(Data("\(stamp.string(from: Date())) \(message)\n".utf8))
    }
}
