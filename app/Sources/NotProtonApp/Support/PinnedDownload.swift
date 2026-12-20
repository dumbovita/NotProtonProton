// Download one hash pinned file from a list of CDN hosts

import Foundation

enum PinnedDownload {

    enum Progress: Sendable {
        case reusing
        case fetching(host: String, percent: Int? = nil)

        var label: String {
            switch self {
            case .reusing: String(localized: "Preparing")
            case .fetching(let host, let percent):
                String(localized: "Downloading from \(host)") + (percent.map { " (\($0)%)" } ?? "")
            }
        }
    }

    // The async download call never delivers URLSessionDownloadDelegate's byte counts.
    private final class ByteCount: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let report: @Sendable (Int) -> Void
        private let lock = NSLock()
        private var shown = 0
        private var observation: NSKeyValueObservation?

        init(report: @escaping @Sendable (Int) -> Void) { self.report = report }

        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            observation = task.observe(\.countOfBytesReceived) { [weak self] task, _ in
                self?.received(task.countOfBytesReceived, of: task.countOfBytesExpectedToReceive)
            }
        }

        private func received(_ bytes: Int64, of total: Int64) {
            guard total > 0, bytes < total else { return }
            let percent = Int(bytes * 100 / total)
            let isNew = lock.withLock {
                defer { shown = max(shown, percent) }
                return percent > shown
            }
            if isNew { report(percent) }
        }
    }

    static let session = session(deadline: 30 * 60)

    static func session(deadline: TimeInterval, protocols: [AnyClass] = []) -> URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForResource = deadline
        config.protocolClasses = protocols + (config.protocolClasses ?? [])
        return URLSession(configuration: config)
    }

    static func obtain(
        file: String,
        sha256: String,
        bases: [URL],
        into downloads: URL,
        step: String,
        from source: String = "Valve",
        session: URLSession = PinnedDownload.session,
        report: @escaping @Sendable (Progress) -> Void = { _ in }
    ) async throws -> URL {
        let archive = downloads.appending(path: file)
        if Digest.sha256IfPresent(archive) == sha256 {
            report(.reusing)
            return archive
        }

        var refusals: [String] = []
        var kinds: Set<Refusal> = []
        for base in bases {
            let host = base.host() ?? base.absoluteString
            report(.fetching(host: host))
            let body: URL, response: URLResponse
            do {
                (body, response) = try await session.download(
                    from: base.appending(path: file),
                    delegate: ByteCount { report(.fetching(host: host, percent: $0)) })
            } catch {
                if Task.isCancelled { throw CancellationError() }
                refusals.append("\(host): \(error.localizedDescription)")
                kinds.insert(.unreachable)
                continue
            }
            defer { try? FileManager.default.removeItem(at: body) }

            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                refusals.append("\(host) answered \(http.statusCode)")
                kinds.insert([404, 410].contains(http.statusCode) ? .gone : .answered)
                continue
            }

            let got = try Digest.sha256(of: body)
            guard got == sha256 else {
                refusals.append("\(host) served \(got.prefix(16)) rather than \(sha256.prefix(16))")
                kinds.insert(.mismatch)
                continue
            }

            do {
                try FileManager.default.createDirectory(
                    at: downloads, withIntermediateDirectories: true
                )
                try? FileManager.default.removeItem(at: archive)
                try FileManager.default.moveItem(at: body, to: archive)
            } catch {
                throw StepFailure(
                    step: step,
                    detail: String(localized: "\(downloads.path(percentEncoded: false)) could not be written. ")
                        + error.localizedDescription
                )
            }
            return archive
        }

        AppLog.note("\(file) refused by all \(bases.count) hosts: \(refusals.joined(separator: ". "))")
        throw StepFailure(step: step, detail: reason(kinds, from: source))
    }

    private enum Refusal {
        case unreachable
        case mismatch
        case answered
        case gone
    }

    private static func reason(_ kinds: Set<Refusal>, from source: String) -> String {
        if kinds == [.mismatch] {
            return String(localized: "Something is wrong with the downloaded files. Please check for a NotProton update.")
        }
        // The names are pinned in this build, so trying again never finds a removed file.
        if kinds == [.gone] {
            return String(localized: "\(source) no longer offers the files this version of NotProton needs. Please check for a NotProton update.")
        }
        if kinds == [.unreachable] {
            return String(localized: "NotProton could not reach \(source)'s servers. Please check your internet connection and try again.")
        }
        return String(localized: "NotProton could not download the files it needs from \(source). Please try again later.")
    }
}
