import Foundation
import Testing
@testable import NotProtonApp

struct MacDefaultsTests {
    private static func entry(_ game: String, _ tool: String) -> String {
        "\t\t\"\(game)\"\n\t\t{\n\t\t\t\"name\"\t\t\"\(tool)\"\n\t\t\t\"config\"\t\t\"\"\n\t\t\t\"priority\"\t\t\"250\"\n\t\t}\n"
    }

    private static func config(_ entries: [String]) -> String {
        "\"Steam\"\n{\n\t\"CompatToolMapping\"\n\t{\n" + entries.joined()
            + "\t}\n\t\"Accounts\"\n\t{\n\t\t\"10\"\n\t\t{\n\t\t\t\"name\"\t\t\"notproton\"\n\t\t}\n\t}\n}\n"
    }

    @Test("Only Mac games on a NotProton tool go back to the default")
    func switchesMacGames() {
        let windowsOnly = Self.entry("20", "notproton-26.3")
        let foreign = Self.entry("30", "GE-Proton9-1")
        let everyGame = Self.entry("0", "notproton-26.3")
        let before = Self.config([everyGame, Self.entry("10", "notproton-26.3"), windowsOnly, foreign, Self.entry("40", "np-native")])
        #expect(MacDefaults.removingTools(from: before, games: ["10", "30", "40"])
            == Self.config([everyGame, windowsOnly, foreign]))
    }

    @Test("A file that isn't laid out the way Steam writes it is left alone", arguments: [
        "", "\"Steam\"\n{\n}\n", "\"CompatToolMapping\"\n{\n\"10\"\n{\n\"name\"\t\"notproton\"\n",
        "\"CompatToolMapping\"\n{\n\"10\"\n{\n\"name\"\t\"notproton\"\n\"x\"\n{\n}\n}\n}\n",
        "\"CompatToolMapping\" { \"10\" { \"name\" \"notproton\" } }",
    ])
    func leavesOddFiles(text: String) {
        #expect(MacDefaults.removingTools(from: text, games: ["10"]) == text)
    }

    @Test("The file keeps its permissions, and a failing helper changes nothing", arguments: [true, false])
    func rewritesTheFile(helperWorks: Bool) throws {
        let files = FileManager.default
        let root = try scratchDirectory("mac-defaults")
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: root.appending(path: "config"), withIntermediateDirectories: true)
        let config = root.appending(path: "config/config.vdf")
        let before = Self.config([Self.entry("10", "notproton"), Self.entry("20", "notproton")])
        try Data(before.utf8).write(to: config)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: config.path(percentEncoded: false))
        let helper = root.appending(path: "appinfo")
        try Data("#!/bin/sh\necho mac=5,10\necho windows=10,20\nexit \(helperWorks ? 0 : 1)\n".utf8).write(to: helper)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path(percentEncoded: false))

        if helperWorks {
            try MacDefaults.restore(steamData: root, helper: helper)
        } else {
            #expect(throws: (any Error).self) { try MacDefaults.restore(steamData: root, helper: helper) }
        }
        #expect(try String(contentsOf: config, encoding: .utf8)
            == (helperWorks ? Self.config([Self.entry("20", "notproton")]) : before))
        let mode = try files.attributesOfItem(atPath: config.path(percentEncoded: false))[.posixPermissions] as? Int
        #expect(mode == 0o700)
    }
}
