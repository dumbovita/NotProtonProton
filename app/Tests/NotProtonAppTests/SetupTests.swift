import Foundation
import Testing

@testable import NotProtonApp

@MainActor
@Suite("Start page")
struct SetupTests {

    private let root = FileManager.default.temporaryDirectory.appending(path: "np-setup-\(UUID().uuidString)")

    private func app(_ path: String, identifier: String) throws -> URL {
        let bundle = root.appending(path: path)
        let macOS = bundle.appending(path: "Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": identifier], format: .xml, options: 0)
        try plist.write(to: bundle.appending(path: "Contents/Info.plist"))
        return bundle
    }

    @Test("Steam is found where it was installed, not in the Trash or its own data folder")
    func findsSteam() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let data = root.appending(path: "Steam")
        let trashed = try app(".Trash/Steam.app", identifier: SteamRepair.valveIdentifier)
        let inner = try app("Steam/Steam.AppBundle/Steam", identifier: SteamRepair.valveIdentifier)
        let other = try app("Games/Other.app", identifier: "com.example.other")
        let wanted = try app("Games/Steam.app", identifier: SteamRepair.valveIdentifier)
        let gone = root.appending(path: "Gone/Steam.app")

        #expect(AppLocator.steam(among: [gone, trashed, inner, other, wanted], steamData: data) == wanted)
        #expect(AppLocator.steam(among: [gone, trashed, inner, other], steamData: data) == nil)
    }

    @Test("The access check leaves nothing behind and reports a refusal")
    func steamAccess() throws {
        let steam = try app("Steam.app", identifier: SteamRepair.valveIdentifier)
        let macOS = steam.appending(path: "Contents/MacOS").path(percentEncoded: false)
        let files = FileManager.default
        defer {
            try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: macOS)
            try? files.removeItem(at: root)
        }

        #expect(AppLocator.steamAccess(steam) == .allowed)
        #expect(try files.contentsOfDirectory(atPath: macOS).isEmpty)

        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: macOS)
        #expect(AppLocator.steamAccess(steam) == .refused(.appManagement))
    }

    @Test("The start page opens until NotProton is installed or the page is skipped")
    func needsSetup() throws {
        let suite = "np-setup-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let version = root.appending(path: "dylib.version")

        #expect(SystemStatus.needsSetup(defaults, versionFile: version))
        SystemStatus().skipSetup(defaults)
        #expect(!SystemStatus.needsSetup(defaults, versionFile: version))
        SystemStatus.forgetSetup(defaults)
        #expect(SystemStatus.needsSetup(defaults, versionFile: version))
        try Data("1".utf8).write(to: version)
        #expect(!SystemStatus.needsSetup(defaults, versionFile: version))
    }

    @Test("An install adds missing codecs, unless the user removed or turned them off")
    func codecsWithInstall() {
        let missing = CodecState.notInstalled(builds: ["a"])
        #expect(CodecManager.installsWithSteam(missing, removedByUser: false))
        #expect(!CodecManager.installsWithSteam(missing, removedByUser: true))
        #expect(!CodecManager.installsWithSteam(.noRunners, removedByUser: false))
        #expect(!CodecManager.installsWithSteam(.ready(builds: ["a"], pluginCount: 8, enabled: true), removedByUser: false))
        #expect(CodecManager.installsWithSteam(
            .needsUpdate(readyBuilds: ["a"], missingBuilds: ["b"], enabled: true), removedByUser: false))
        #expect(!CodecManager.installsWithSteam(
            .needsUpdate(readyBuilds: ["a"], missingBuilds: ["b"], enabled: false), removedByUser: false))
    }
}
