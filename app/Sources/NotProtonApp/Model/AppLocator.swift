// Finds Steam and CrossOver for the start page, and checks if macOS lets NotProton change Steam

import AppKit

enum SteamAccess: Equatable, Sendable {
    case unknown
    case allowed
    case refused(Remedy)
}

enum AppLocator {

    static func registered(_ identifier: String) -> [URL] {
        NSWorkspace.shared.urlsForApplications(withBundleIdentifier: identifier)
    }

    // LaunchServices also lists copies in the Trash or on a mounted disk image, and the client
    // Steam keeps in its own data folder.
    static func isInstalled(_ app: URL, steamData: URL = SupportPaths.Steam.userData) -> Bool {
        guard FileManager.default.fileExists(atPath: app.path(percentEncoded: false)) else { return false }
        let parts = app.standardizedFileURL.pathComponents
        guard !parts.contains(".Trash"), !parts.contains(".Trashes"),
            !parts.starts(with: steamData.standardizedFileURL.pathComponents) else { return false }
        return (try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly != true
    }

    @MainActor
    static func steam(
        among found: [URL] = registered(SteamRepair.valveIdentifier), steamData: URL = SupportPaths.Steam.userData
    ) -> URL? {
        found.first {
            isInstalled($0, steamData: steamData)
                && SystemStatus.steamChoiceRefusal($0, current: SupportPaths.Steam.defaultApp, insert: nil) == nil
        }
    }

    static func crossOver(among found: [URL] = registered("com.codeweavers.CrossOver")) -> URL? {
        found.first {
            isInstalled($0) && CrossOverSource.looksLikeCrossOver($0) && CrossOverSource.inspect(bundle: $0).isUsable
        }
    }

    // macOS has no call that reports App Management. This adds a file where the installer
    // adds the dylib, and a refusal also puts NotProton in the System Settings list.
    static func steamAccess(_ app: URL = SupportPaths.Steam.app) -> SteamAccess {
        let probe = app.appending(path: "Contents/MacOS/.notproton-\(UUID().uuidString)")
        do {
            try Data().write(to: probe)
            try FileManager.default.removeItem(at: probe)
            return .allowed
        } catch {
            AppLog.note("steam is not writable: \(error.localizedDescription)")
            return .refused(Remedy(forPath: probe.path(percentEncoded: false)))
        }
    }
}
