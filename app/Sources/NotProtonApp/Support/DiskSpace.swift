import Foundation

enum DiskSpace {

    static func require(
        _ bytes: Int64, at folder: URL, step: String, free: (URL) -> Int64? = DiskSpace.free
    ) throws {
        // A volume that does not say how much is free must not block an install.
        guard let left = free(folder), left < bytes else { return }
        let needed = bytes.formatted(.byteCount(style: .file))
        throw StepFailure(
            step: step,
            detail: String(localized: "This needs about \(needed) of free disk space, but only \(left.formatted(.byteCount(style: .file))) is left. Free up some space, then try again.")
        )
    }

    static func free(at folder: URL) -> Int64? {
        // The folder may not have been made yet, its volume is the one of the nearest parent.
        var place = folder.standardizedFileURL
        while place.path(percentEncoded: false) != "/",
              !FileManager.default.fileExists(atPath: place.path(percentEncoded: false)) {
            place.deleteLastPathComponent()
        }
        let values = try? place.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // The first counts what macOS can clear by itself, but is 0 on volumes that are not APFS.
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }
}
