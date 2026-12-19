import Foundation

// Puts games that have a Mac version back on Steam's default, once NotProton's tools are gone.
enum MacDefaults {
    static func restore(steamData: URL, helper: URL = SupportPaths.appinfo) throws {
        let config = steamData.appending(path: "config/config.vdf").resolvingSymlinksInPath()
        let text = try String(contentsOf: config, encoding: .utf8)
        let file = steamData.appending(path: "appcache/appinfo.vdf").path(percentEncoded: false)
        let cache = FileManager.default.fileExists(atPath: file)
            ? file : steamData.appending(path: "appcache/appinfo").path(percentEncoded: false)
        let listed = try Shell.check(helper.path(percentEncoded: false), [cache, "--platforms"])
        let mac = listed.split(separator: "\n").first { $0.hasPrefix("mac=") }?.dropFirst(4).split(separator: ",") ?? []
        let changed = removingTools(from: text, games: Set(mac.map(String.init)))
        guard changed != text else { return }
        try Data(changed.utf8).write(to: config, options: .atomic)
    }

    // Drops whole CompatToolMapping entries and keeps every other byte. Any layout Steam doesn't write is left as is.
    static func removingTools(from text: String, games: Set<String>) -> String {
        let lines = text.components(separatedBy: "\n")
        func token(_ index: Int) -> String {
            index < lines.count ? lines[index].trimmingCharacters(in: .whitespaces) : ""
        }
        guard let start = lines.indices.first(where: { token($0) == "\"CompatToolMapping\"" }),
              token(start + 1) == "{" else { return text }
        var kept = Array(lines[...(start + 1)])
        var at = start + 2
        while token(at) != "}" {
            guard token(at).hasPrefix("\""), token(at + 1) == "{",
                  let end = lines.indices.dropFirst(at + 2).first(where: { !token($0).hasPrefix("\"") }),
                  token(end) == "}" else { return text }
            let game = token(at).trimmingCharacters(in: ["\""])
            let tool = (at + 2..<end).map { token($0).components(separatedBy: "\"") }
                .first { $0.count == 5 && $0[1] == "name" }?[3]
            if !games.contains(game) || !SupportPaths.Steam.isNotProtonTool(tool ?? "") {
                kept += lines[at...end]
            }
            at = end + 1
        }
        return (kept + lines[at...]).joined(separator: "\n")
    }
}
