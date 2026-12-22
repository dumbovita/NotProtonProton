import Foundation
import Testing

@testable import NotProtonApp

// The pin is the only thing between a substituted download and code that gets unpacked and
// run, and it had no test of its own. Hosts are file URLs, so none of this needs the network.
@Suite("Pinned download")
struct PinnedDownloadTests {

    // The progress closure is Sendable, so what it records has to be too.
    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        func add(_ s: String) { lock.lock(); seen.append(s); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return seen }
    }

    // A host directory holding one file under the name the download asks for.
    private func host(_ root: URL, named: String, serving bytes: String) throws -> URL {
        let dir = root.appending(path: "host-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(bytes.utf8).write(to: dir.appending(path: named))
        return dir
    }

    private func obtain(
        bases: [URL], into downloads: URL, sha256: String, file: String = "package.tar"
    ) async throws -> URL {
        try await PinnedDownload.obtain(
            file: file, sha256: sha256, bases: bases, into: downloads, step: "test"
        )
    }

    @Test("Bytes that match the pin are kept")
    func keepsMatchingBytes() async throws {
        let work = try scratchDirectory("pinned")
        defer { try? FileManager.default.removeItem(at: work) }

        let body = "the real package"
        let serving = try host(work, named: "package.tar", serving: body)
        let downloads = work.appending(path: "downloads")

        let got = try await obtain(
            bases: [serving], into: downloads, sha256: Digest.sha256(of: Data(body.utf8))
        )

        #expect(try String(contentsOf: got, encoding: .utf8) == body)
    }

    @Test("Bytes that do not match the pin are refused and nothing is left behind")
    func refusesMismatchedBytes() async throws {
        let work = try scratchDirectory("pinned")
        defer { try? FileManager.default.removeItem(at: work) }

        let serving = try host(work, named: "package.tar", serving: "a substituted package")
        let downloads = work.appending(path: "downloads")
        let wanted = Digest.sha256(of: Data("the real package".utf8))

        await #expect(throws: StepFailure.self) {
            _ = try await obtain(bases: [serving], into: downloads, sha256: wanted)
        }

        // The point is not only that it threw. Bytes left in the downloads directory
        // would be picked up as cached and reused by the next run.
        #expect(
            FileManager.default.fileExists(
                atPath: downloads.appending(path: "package.tar").path(percentEncoded: false)
            ) == false,
            "the rejected body was kept and would be reused as a cached download"
        )
    }

    @Test("A host serving the wrong bytes is passed over for one that does not")
    func fallsThroughToAHonestHost() async throws {
        let work = try scratchDirectory("pinned")
        defer { try? FileManager.default.removeItem(at: work) }

        let body = "the real package"
        let liar = try host(work, named: "package.tar", serving: "a substituted package")
        let honest = try host(work, named: "package.tar", serving: body)
        let downloads = work.appending(path: "downloads")

        let got = try await obtain(
            bases: [liar, honest], into: downloads, sha256: Digest.sha256(of: Data(body.utf8))
        )

        #expect(try String(contentsOf: got, encoding: .utf8) == body)
    }

    @Test("A download that cannot be saved is not blamed on the network")
    func saveFailureIsNotUnreachable() async throws {
        let work = try scratchDirectory("pinned")
        defer { try? FileManager.default.removeItem(at: work) }

        let body = "the real package"
        let first = try host(work, named: "package.tar", serving: body)
        let second = try host(work, named: "package.tar", serving: body)
        let downloads = work.appending(path: "downloads")
        try Data("not a folder".utf8).write(to: downloads)
        let reported = Reports()

        let failure = try await #require(throws: StepFailure.self) {
            _ = try await PinnedDownload.obtain(
                file: "package.tar", sha256: Digest.sha256(of: Data(body.utf8)),
                bases: [first, second], into: downloads, step: "test",
                report: { reported.add($0.label) })
        }

        #expect(!failure.detail.contains("could not reach"))
        #expect(failure.detail.contains(downloads.path(percentEncoded: false)))
        #expect(reported.all.count == 1)
    }

    @Test("A download has an overall deadline, not only an idle one")
    func downloadsHaveADeadline() {
        #expect(PinnedDownload.session.configuration.timeoutIntervalForResource <= 60 * 60)
    }

    private final class Trickle: URLProtocol, @unchecked Sendable {
        private var timer: DispatchSourceTimer?

        override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "trickle.invalid" }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let timer = DispatchSource.makeTimerSource()
            timer.schedule(deadline: .now(), repeating: .milliseconds(100))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.client?.urlProtocol(self, didLoad: Data("x".utf8))
            }
            timer.resume()
            self.timer = timer
        }

        override func stopLoading() { timer?.cancel() }
    }

    @Test("A host that never finishes is given up on for the next one")
    func stalledHostIsPassedOver() async throws {
        let work = try scratchDirectory("pinned")
        defer { try? FileManager.default.removeItem(at: work) }

        let body = "the real package"
        let honest = try host(work, named: "package.tar", serving: body)
        let got = try await PinnedDownload.obtain(
            file: "package.tar", sha256: Digest.sha256(of: Data(body.utf8)),
            bases: [URL(string: "https://trickle.invalid/")!, honest],
            into: work.appending(path: "downloads"), step: "test",
            session: PinnedDownload.session(deadline: 1, protocols: [Trickle.self]))

        #expect(try String(contentsOf: got, encoding: .utf8) == body)
    }

    private final class Answering: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { request.url?.host()?.hasSuffix("status.invalid") == true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let code = Int(request.url!.host()!.prefix(3))!
            client?.urlProtocol(self, didReceive: HTTPURLResponse(
                url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("x".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    @Test("A file every host removed asks for an update, and a busy host does not",
          arguments: [([404, 410], true), ([404, 503], false)])
    func removedFileAsksForAnUpdate(codes: [Int], update: Bool) async throws {
        let work = try scratchDirectory("pinned")
        defer { try? FileManager.default.removeItem(at: work) }
        let failure = await #expect(throws: StepFailure.self) {
            _ = try await PinnedDownload.obtain(
                file: "package.tar", sha256: "none",
                bases: codes.map { URL(string: "https://\($0).status.invalid/")! },
                into: work.appending(path: "downloads"), step: "test",
                session: PinnedDownload.session(deadline: 5, protocols: [Answering.self]))
        }
        #expect(failure?.detail.contains("check for a NotProton update") == update)
    }

    // Sends half of what it promised, then waits to be cancelled.
    private final class Halfway: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "half.invalid" }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Length": "200000"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(count: 100_000))
        }
        override func stopLoading() {}
    }

    @Test("A download reports how far it is, and cancelling it does not try the next host")
    func reportsProgressAndCancels() async throws {
        let work = try scratchDirectory("pinned")
        defer { try? FileManager.default.removeItem(at: work) }
        let body = "the real package"
        let honest = try host(work, named: "package.tar", serving: body)
        let reported = Reports()

        let download = Task {
            try await PinnedDownload.obtain(
                file: "package.tar", sha256: Digest.sha256(of: Data(body.utf8)),
                bases: [URL(string: "https://half.invalid/")!, honest],
                into: work.appending(path: "downloads"), step: "test",
                session: PinnedDownload.session(deadline: 30, protocols: [Halfway.self]),
                report: { reported.add($0.label) })
        }
        for _ in 0..<100 where reported.all.count < 2 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(reported.all.last == "Downloading from half.invalid (50%)")
        download.cancel()
        await #expect(throws: CancellationError.self) { _ = try await download.value }
    }

    // Stands in for curl: each call appends to the output file, as --continue-at does.
    private func fakeCurl(in root: URL, _ body: String) throws -> String {
        let script = root.appending(path: "curl")
        try """
        #!/bin/sh
        while [ $# -gt 1 ]; do [ "$1" = --output ] && out=$2; shift; done
        \(body)
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path(percentEncoded: false))
        return script.path(percentEncoded: false)
    }

    private func viaCurl(_ root: URL, _ body: String, report: @escaping @Sendable (PinnedDownload.Progress) -> Void = { _ in }) async throws -> URL {
        try await PinnedDownload.obtain(
            file: "file.bin", sha256: Digest.sha256(of: Data("first second".utf8)),
            bases: [URL(string: "https://trickle.invalid/")!], into: root.appending(path: "downloads"), step: "Test",
            session: PinnedDownload.session(deadline: 2, protocols: [Trickle.self]),
            curl: try fakeCurl(in: root, body), report: report)
    }

    @Test("curl takes over a stalled download and goes on after a dropped connection")
    func curlTakesOver() async throws {
        let root = try scratchDirectory("pinned")
        defer { try? FileManager.default.removeItem(at: root) }
        let seen = Reports()
        let got = try await viaCurl(root, """
            if [ ! -s "$out" ]; then printf '100.0%%\\r 41.5%%\\r' >&2; printf 'first ' >> "$out"; printf 200; exit 18; fi
            printf '70.2%%\\r' >&2; printf second >> "$out"; printf 206
            """) { seen.add($0.label) }
        #expect(try String(contentsOf: got, encoding: .utf8) == "first second")
        #expect(seen.all.contains { $0.contains("41%") } && seen.all.contains { $0.contains("70%") })
        #expect(!seen.all.contains { $0.contains("100%") })
    }

    @Test("A curl that gets nowhere ends the download, and wrong bytes from it are refused",
          arguments: ["exit 28", "printf 404; exit 22", "printf wrong > \"$out\"; printf 200"])
    func curlFailureIsRefused(body: String) async throws {
        let root = try scratchDirectory("pinned")
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: StepFailure.self) { _ = try await viaCurl(root, body) }
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "downloads/file.bin").path(percentEncoded: false)))
    }

    @Test("A busy server is tried again and the download goes on, but not forever")
    func curlWaitsForBusyServer() async throws {
        let root = try scratchDirectory("pinned")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try #require(URL(string: "https://busy.invalid/file.bin"))
        let tries = root.appending(path: "tries").path(percentEncoded: false)
        let curl = try fakeCurl(in: root, """
            echo >> '\(tries)'
            case $(wc -l < '\(tries)' | tr -d ' ') in
              1) printf 'first ' >> "$out"; printf 206; exit 92 ;;
              2 | 3) printf 503; exit 22 ;;
              *) printf second >> "$out"; printf 206 ;;
            esac
            """)
        let file = root.appending(path: "file.bin")
        #expect(try await CurlDownload(executable: curl, pauses: [0, 0]) { _ in }.fetch(url, to: file, deadline: 60) == 200)
        #expect(try String(contentsOf: file, encoding: .utf8) == "first second")

        try FileManager.default.removeItem(atPath: tries)
        try FileManager.default.removeItem(at: file)
        #expect(try await CurlDownload(executable: curl, pauses: [0]) { _ in }.fetch(url, to: file, deadline: 60) == 503)
    }

    @Test("A server that is busy from the first request on gets curl's retries, without its error page in the file")
    func busyFirstAnswerGoesToCurl() async throws {
        let root = try scratchDirectory("pinned")
        defer { try? FileManager.default.removeItem(at: root) }
        let got = try await PinnedDownload.obtain(
            file: "file.bin", sha256: Digest.sha256(of: Data("first second".utf8)),
            bases: [URL(string: "https://503.status.invalid/")!], into: root.appending(path: "downloads"), step: "Test",
            session: PinnedDownload.session(deadline: 60, protocols: [Answering.self]),
            curl: try fakeCurl(in: root, "printf 'first second' >> \"$out\"; printf 200"))
        #expect(try String(contentsOf: got, encoding: .utf8) == "first second")
    }

    @Test("Cancelling stops curl")
    func cancelStopsCurl() async throws {
        let root = try scratchDirectory("pinned")
        defer { try? FileManager.default.removeItem(at: root) }
        let began = AsyncStream<Void>.makeStream()
        let run = Task {
            try await viaCurl(root, "printf '12.0%%\\r' >&2; exec sleep 60") {
                if $0.label.contains("12%") { began.continuation.yield() }
            }
        }
        for await _ in began.stream { break }
        let start = Date.now
        run.cancel()
        await #expect(throws: CancellationError.self) { _ = try await run.value }
        #expect(Date.now.timeIntervalSince(start) < 10)
    }

    @Test("An archive already on disk that matches is not fetched again")
    func reusesMatchingArchive() async throws {
        let work = try scratchDirectory("pinned")
        defer { try? FileManager.default.removeItem(at: work) }

        let body = "the real package"
        let downloads = work.appending(path: "downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try Data(body.utf8).write(to: downloads.appending(path: "package.tar"))

        // No hosts at all, so anything that reaches the network cannot succeed.
        let reported = Reports()
        let got = try await PinnedDownload.obtain(
            file: "package.tar",
            sha256: Digest.sha256(of: Data(body.utf8)),
            bases: [],
            into: downloads,
            step: "test",
            report: { reported.add($0.label) }
        )

        #expect(reported.all == ["Preparing"])
        #expect(try String(contentsOf: got, encoding: .utf8) == body)
    }

    // Two phase enums show this wording, so one copy is what both depend on. The host has to
    // survive into the label: a fallthrough to a second host is only visible through it.
    @Test("A fetch reports the host the bytes came from")
    func reportsTheHostFetchedFrom() async throws {
        let work = try scratchDirectory("pinned")
        defer { try? FileManager.default.removeItem(at: work) }

        let body = "the real package"
        let serving = try host(work, named: "package.tar", serving: body)
        let reported = Reports()

        _ = try await PinnedDownload.obtain(
            file: "package.tar",
            sha256: Digest.sha256(of: Data(body.utf8)),
            bases: [serving],
            into: work.appending(path: "downloads"),
            step: "test",
            report: { reported.add($0.label) }
        )

        let label = try #require(reported.all.first)
        #expect(reported.all.count == 1)
        #expect(label.hasPrefix("Downloading from "))
        #expect(label.contains(serving.lastPathComponent))
    }
}
