import Foundation
import Testing
@testable import NotProtonApp

@Suite("Disk space")
struct DiskSpaceTests {

    private let folder = URL.temporaryDirectory

    @Test("Too little space is refused with both sizes")
    func tooLittle() throws {
        let failure = try #require(throws: StepFailure.self) {
            try DiskSpace.require(1_000_000_000, at: folder, step: "Copy") { _ in 200_000_000 }
        }
        #expect(failure.step == "Copy")
        #expect(failure.detail.contains("1 GB"))
        #expect(failure.detail.contains("200 MB"))
    }

    @Test("Enough space and an unknown amount both go on", arguments: [1_000_000_000, nil] as [Int64?])
    func goesOn(free: Int64?) throws {
        try DiskSpace.require(1_000_000_000, at: folder, step: "Copy") { _ in free }
    }

    @Test("A folder that is not there yet reports the space of its volume")
    func missingFolder() throws {
        let missing = folder.appending(path: "np-\(UUID().uuidString)/a/b")
        #expect(try #require(DiskSpace.free(at: missing)) > 0)
    }

    @Test("A download that cannot fit is not started")
    func downloadRefused() async throws {
        let downloads = folder.appending(path: "np-\(UUID().uuidString)")
        await #expect(throws: StepFailure.self) {
            _ = try await PinnedDownload.obtain(
                file: "a.zip", sha256: "", bases: [], into: downloads, step: "Fetch", room: .max)
        }
        #expect(!FileManager.default.fileExists(atPath: downloads.path(percentEncoded: false)))
    }
}
