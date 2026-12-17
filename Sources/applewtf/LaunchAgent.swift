import Foundation

/// The per-user LaunchAgent that keeps `applewtf agent` running in the GUI session.
enum LaunchAgent {
    private static var domain: String { "gui/\(getuid())" }
    private static var service: String { "\(domain)/\(Paths.label)" }

    static var isInstalled: Bool { FileManager.default.fileExists(atPath: Paths.launchAgentPlist) }

    /// The agent's PID if launchd reports it running.
    static var runningPID: Int? {
        let (status, output) = launchctl(["print", service])
        guard status == 0 else { return nil }
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, parts[0] == "pid", let pid = Int(parts[1]) { return pid }
        }
        return nil
    }

    static func writePlist() throws {
        let plist: [String: Any] = [
            "Label": Paths.label,
            "ProgramArguments": [Paths.installedBinary, "agent"],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false], // restart after a crash, not after a clean exit
            "LimitLoadToSessionType": "Aqua",         // only in a logged-in GUI session
            "StandardOutPath": Paths.logFile,
            "StandardErrorPath": Paths.logFile,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try FileManager.default.createDirectory(
            atPath: (Paths.launchAgentPlist as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: Paths.launchAgentPlist), options: .atomic)
    }

    static func start() -> Bool {
        _ = launchctl(["enable", service])
        return launchctl(["bootstrap", domain, Paths.launchAgentPlist]).status == 0
    }

    static func stop() {
        _ = launchctl(["bootout", service])
        for _ in 0..<40 where runningPID != nil { usleep(50_000) }
    }

    static func restart() -> Bool {
        launchctl(["kickstart", "-k", service]).status == 0
    }

    @discardableResult
    private static func launchctl(_ args: [String]) -> (status: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = args
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do { try task.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return (task.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
