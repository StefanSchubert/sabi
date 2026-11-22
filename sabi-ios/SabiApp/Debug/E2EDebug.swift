import Foundation

/// TEMPORARY diagnostic trace for the US3 E2E investigation (run 4: tank
/// creation not persisting). The simulator's unified log is NOT captured in
/// this xcodebuild setup, so the app appends to a file in its own container,
/// which the host can read after the run. **REMOVE AFTER DIAGNOSIS.**
enum E2EDebug {

    static func log(_ message: String) {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Sabi")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let line = "\(Date()) [\(Thread.current.isMainThread ? "main" : "bg")] \(message)\n"
        let url = base.appending(path: "e2e-debug.log")
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(data)
        } else {
            try? data.write(to: url)
        }
    }
}
