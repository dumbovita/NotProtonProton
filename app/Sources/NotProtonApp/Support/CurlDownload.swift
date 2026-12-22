// The fallback for a download URLSession could not make

import Foundation

final class CurlDownload: @unchecked Sendable {
    private let executable: String
    private let percent: @Sendable (Int) -> Void
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    // Answers of a server that is only busy, so the download is worth going on with.
    private static let busy: Set = [408, 429, 500, 502, 503, 504]
    private let pauses: [TimeInterval]

    init(
        executable: String, pauses: [TimeInterval] = [2, 5, 10, 20, 30], percent: @escaping @Sendable (Int) -> Void
    ) {
        self.executable = executable
        self.pauses = pauses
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

    // Goes on where a dropped connection left off. Tries that add nothing are spaced out by the pauses, and
    // the download ends once those run out.
    private func run(_ url: URL, to file: URL, deadline: TimeInterval) -> Int? {
        let end = Date.now.addingTimeInterval(deadline)
        var shown = 0, idle = 0
        while true {
            let before = size(of: file)
            let left = end.timeIntervalSinceNow
            guard left > 1, let (exit, status) = attempt(url, to: file, limit: Int(left), shown: &shown) else { return nil }
            if exit == 0 { return 200 }
            if size(of: file) > before {
                idle = 0
                continue
            }
            let mayPass = Self.busy.contains(status) || (status < 400 && before > 0)
            guard mayPass, idle < pauses.count, pause(pauses[idle]) else { return status >= 400 ? status : nil }
            idle += 1
        }
    }

    private func pause(_ seconds: TimeInterval) -> Bool {
        let end = Date.now.addingTimeInterval(seconds)
        while Date.now < end {
            if lock.withLock({ cancelled }) { return false }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return true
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
