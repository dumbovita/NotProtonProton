// Download one hash pinned file from a list of CDN hosts

import Foundation

enum PinnedDownload {

    enum Progress: Sendable {
        case reusing
        case fetching(host: String, percent: Int? = nil)

        var percent: Int? {
            if case .fetching(_, let percent) = self { percent } else { nil }
        }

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
        // Without any bytes for this long, curl gets its turn.
        config.timeoutIntervalForRequest = 15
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
        // For the file and what the caller unpacks from it
        room: Int64 = 0,
        session: URLSession = PinnedDownload.session,
        curl: String = "/usr/bin/curl",
        report: @escaping @Sendable (Progress) -> Void = { _ in }
    ) async throws -> URL {
        try DiskSpace.require(room, at: downloads, step: step)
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
            let url = base.appending(path: file)
            let percent: @Sendable (Int) -> Void = { report(.fetching(host: host, percent: $0)) }
            var body = URL.temporaryDirectory.appending(path: "np-download-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: body) }
            var status: Int?
            do {
                let (fetched, response) = try await session.download(from: url, delegate: ByteCount(report: percent))
                body = fetched
                status = (response as? HTTPURLResponse)?.statusCode
                // With no other host left to ask, a busy one is worth waiting for, which curl's retries do.
                if let busy = status, CurlDownload.busy.contains(busy), base == bases.last, url.scheme == "https" {
                    AppLog.note("\(file): \(host) answered \(busy). Trying curl")
                    try? FileManager.default.removeItem(at: body)
                    status = try await CurlDownload(executable: curl, percent: percent)
                        .fetch(url, to: body, deadline: session.configuration.timeoutIntervalForResource) ?? busy
                }
            } catch {
                if Task.isCancelled { throw CancellationError() }
                refusals.append("\(host): \(error.localizedDescription)")
                // A network filter can stall URLSession for every site while curl still gets through.
                if url.scheme == "https" {
                    AppLog.note("\(file): \(error.localizedDescription) Trying curl")
                    status = try await CurlDownload(executable: curl, percent: percent)
                        .fetch(url, to: body, deadline: session.configuration.timeoutIntervalForResource)
                }
                guard status != nil else {
                    kinds.insert(.unreachable)
                    continue
                }
            }

            if let status, status != 200 {
                refusals.append("\(host) answered \(status)")
                kinds.insert([404, 410].contains(status) ? .gone : .answered)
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
            return String(localized: "Something is wrong with the downloaded files. Please look for a newer version of NotProton on GitHub.")
        }
        // The names are pinned in this build, so trying again never finds a removed file.
        if kinds == [.gone] {
            return String(localized: "\(source) no longer offers the files this version of NotProton needs. Please look for a newer version of NotProton on GitHub.")
        }
        if kinds == [.unreachable] {
            return String(localized: "NotProton could not reach \(source)'s servers. Please check your internet connection and try again.")
        }
        return String(localized: "NotProton could not download the files it needs from \(source). Please try again later.")
    }
}
