// The fallback for a download URLSession could not make

import Foundation

final class CurlDownload: @unchecked Sendable {
    private let executable: String
    private let percent: @Sendable (Int) -> Void
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    init(executable: String, percent: @escaping @Sendable (Int) -> Void) {
        self.executable = executable
        self.percent = percent
    }

    // The HTTP status, 200 for a complete file, or nil when the host could not be reached.
    func fetch(_ url: URL, to file: URL, deadline: TimeInterval) async throws -> Int? {
        let status = await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) { self.run(url, to: file, deadline: deadline) }.value
        } onCancel: {
            lock.withLock {
                cancelled = true
                if process?.isRunning == true { process?.terminate() }
            }
        }
        try Task.checkCancellation()
        return status
    }

    // Goes on where a dropped connection left off, for as long as each try adds something.
    private func run(_ url: URL, to file: URL, deadline: TimeInterval) -> Int? {
        let end = Date.now.addingTimeInterval(deadline)
        var shown = 0
        while true {
            let before = size(of: file)
            let left = end.timeIntervalSinceNow
            guard left > 1, let (exit, status) = attempt(url, to: file, limit: Int(left), shown: &shown) else { return nil }
            if exit == 0 { return 200 }
            if status >= 400 { return status }
            guard size(of: file) > before else { return nil }
        }
    }

    private func attempt(_ url: URL, to file: URL, limit: Int, shown: inout Int) -> (exit: Int32, status: Int)? {
        let curl = Process(), out = Pipe(), err = Pipe()
        curl.executableURL = URL(filePath: executable)
        // -q leaves out the user's .curlrc, which could change any of this.
        curl.arguments = [
            "-q", "--fail", "--location", "--proto", "=https", "--connect-timeout", "15",
            "--speed-limit", "1", "--speed-time", "20", "--max-time", String(limit),
            "--continue-at", "-", "--progress-bar", "--write-out", "%{http_code}",
            "--output", file.path(percentEncoded: false), url.absoluteString,
        ]
        curl.standardInput = FileHandle.nullDevice
        curl.standardOutput = out
        curl.standardError = err
        let started = lock.withLock {
            guard !cancelled, (try? curl.run()) != nil else { return false }
            process = curl
            return true
        }
        guard started else { return nil }

        while case let data = err.fileHandleForReading.availableData, !data.isEmpty {
            // curl shows 100% for a moment before it knows the size
            guard let last = String(decoding: data, as: UTF8.self).matches(of: /([0-9]+)\.[0-9]%/).last,
                  let value = Int(last.1), value > shown, value < 100 else { continue }
            shown = value
            percent(value)
        }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        curl.waitUntilExit()
        return (curl.terminationStatus, Int(text) ?? 0)
    }

    private func size(of file: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.size] as? Int) ?? 0
    }
}
