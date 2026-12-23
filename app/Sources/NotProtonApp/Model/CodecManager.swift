// Stages missing GStreamer video/audio decoders per CrossOver runner without modifying CrossOver.
//
// CrossOver ships a minimal GStreamer plugin set (17 plugins in 26.3), omitting containers and
// decoders such as Matroska/WebM, VP8/VP9, Opus, Vorbis, Theora, FLAC, AV1, MP3, and FFmpeg/libav
// (WMV/VC-1/WMA). Loading plugins directly out of a separate GStreamer.framework crashes dyld with
// two GStreamer/GLib cores in the same process. Staging copies only the missing plugins and their
// non-CrossOver codec dependencies into ~/Library/Application Support/notproton/codecs/ and
// symlinks GStreamer/GLib core libraries back to the cloned runner, keeping a single core and
// registry per runner and architecture.

import Foundation

struct GStreamerPackage: Sendable, Equatable {
    let minor: Int
    let version: String
    let file: String
    let sha256: String
    let bases: [URL]

    static let known: [GStreamerPackage] = [
        GStreamerPackage(
            minor: 24,
            version: "1.24.13",
            file: "gstreamer-1.0-1.24.13-universal.pkg",
            sha256: "a18458c7cd61e5f2c71bb17c6eb88d54493adb964ec30dd53d96244aac537839",
            bases: [URL(string: "https://gstreamer.freedesktop.org/data/pkg/osx/1.24.13/")!]
        ),
        GStreamerPackage(
            minor: 28,
            version: "1.28.10",
            file: "gstreamer-1.0-1.28.10-universal.pkg",
            sha256: "aefcfc170d13fdefc88823bfd0705da5e6cf7d9e99fd4c6f97145777aa3a67b9",
            bases: [URL(string: "https://gstreamer.freedesktop.org/data/pkg/osx/1.28.10/")!]
        ),
    ]

    static func package(forMinor minor: Int) -> GStreamerPackage? {
        known.first { $0.minor == minor }
    }
}

enum CodecArch: String, CaseIterable, Sendable, Equatable, Hashable {
    case x86_64
    case aarch64

    var machoArch: String {
        switch self {
        case .x86_64: "x86_64"
        case .aarch64: "arm64"
        }
    }
}

struct RunnerGStreamer: Sendable, Equatable {
    let build: String
    let arch: CodecArch
    let libDir: URL
    let minor: Int
}

enum CodecState: Sendable, Equatable {
    case noRunners
    case notInstalled(builds: [String])
    case ready(builds: [String], pluginCount: Int, enabled: Bool)
    case needsUpdate(readyBuilds: [String], missingBuilds: [String], enabled: Bool)

    var isInstalled: Bool {
        switch self {
        case .ready, .needsUpdate: true
        case .noRunners, .notInstalled: false
        }
    }

    var isEnabled: Bool {
        switch self {
        case .ready(_, _, let enabled), .needsUpdate(_, _, let enabled): enabled
        case .noRunners, .notInstalled: true
        }
    }
}

enum CodecManager {

    static let step = String(localized: "Install video codecs")
    static let removeStep = String(localized: "Remove video codecs")
    static let systemFrameworkLib = URL(filePath: "/Library/Frameworks/GStreamer.framework/Versions/1.0/lib")
    static let completeMarker = ".complete"

    // Curated container demuxers and audio/video decoders that stock CrossOver omits.
    // Any plugin already shipped by the runner is skipped automatically.
    // Ogg and FLAC are left out: they need libintl_* symbols, which CrossOver's libintl names g_libintl_*.
    static let plugins: [String] = [
        "libgstmatroska.dylib",
        "libgstvpx.dylib",
        "libgstopus.dylib",
        "libgstvorbis.dylib",
        "libgsttheora.dylib",
        "libgstdav1d.dylib",
        "libgstmpg123.dylib",
        "libgstlibav.dylib",
    ]

    // Core libraries that must always resolve to the runner's own copy so the process
    // never loads two GStreamer or GLib/GObject type registries.
    private static let crossOverCorePrefixes: [String] = [
        "libgst",
        "libglib",
        "libgobject",
        "libgmodule",
        "libgthread",
        "libgio",
        "libintl",
        "libffi",
        "libpcre",
    ]

    enum Phase: Sendable {
        case downloading(PinnedDownload.Progress)
        case extracting
        case staging(String)
        case finished

        var percent: Int? {
            if case .downloading(let progress) = self { progress.percent } else { nil }
        }

        var label: String {
            switch self {
            case .downloading(let progress): progress.label
            case .extracting: String(localized: "Extracting GStreamer")
            case .staging(let build): String(localized: "Staging codecs for \(SupportedRunners.displayVersion(forID: build))")
            case .finished: String(localized: "Done")
            }
        }
    }

    struct StageOutcome: Sendable, Equatable {
        let build: String
        let arch: CodecArch
        let plugins: [String]
        let copiedLibraries: Int
        let linkedLibraries: Int
    }

    typealias OtoolReader = @Sendable (URL) -> String?
    typealias ArchReader = @Sendable (URL) -> Set<String>?

    // Reads the files itself, since otool and lipo only exist with Apple's developer tools.
    static let defaultOtool: OtoolReader = { url in
        MachOBuild.linkedLibraries(of: url)?
            .map { "\t\($0.name) (compatibility version \($0.compatibility).0.0)" }
            .joined(separator: "\n")
    }

    static let defaultArchs: ArchReader = { url in
        guard let types = MachOBuild.cpuTypes(of: url) else { return nil }
        return Set(types.compactMap { $0 == MachOBuild.arm64 ? "arm64" : $0 == MachOBuild.x86_64 ? "x86_64" : nil })
    }

    static func isCrossOverCore(_ libraryName: String) -> Bool {
        crossOverCorePrefixes.contains { libraryName.hasPrefix($0) }
    }

    // GStreamer encodes 1.MINOR.PATCH in Mach-O compatibility version as (MINOR * 100 + PATCH + 1),
    // e.g. 2405.0.0 -> minor 24 (1.24.4), 2805.0.0 -> minor 28 (1.28.4).
    static func parseMinorSeries(fromOtool output: String) -> Int? {
        for line in output.split(whereSeparator: \.isNewline) {
            guard line.contains("libgstreamer-1.0"),
                  let match = line.firstMatch(of: #/compatibility version (\d+)\./#),
                  let compat = Int(match.1),
                  compat >= 100
            else { continue }
            return compat / 100
        }
        return nil
    }

    static func parseRpathDependencies(fromOtool output: String, selfName: String) -> [String] {
        var deps: [String] = []
        var seen: Set<String> = [selfName]
        for line in output.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("@rpath/") || trimmed.hasPrefix("@loader_path/") else { continue }
            guard let token = trimmed.split(whereSeparator: \.isWhitespace).first else { continue }
            guard let slash = token.lastIndex(of: "/") else { continue }
            let name = String(token[token.index(after: slash)...])
            guard name.hasSuffix(".dylib"), seen.insert(name).inserted else { continue }
            deps.append(name)
        }
        return deps
    }

    static func gstreamerMinor(inLibDir libDir: URL, otool: OtoolReader = defaultOtool) -> Int? {
        let core = libDir.appending(path: "libgstreamer-1.0.0.dylib")
        guard FileManager.default.fileExists(atPath: core.path(percentEncoded: false)),
              let out = otool(core)
        else { return nil }
        return parseMinorSeries(fromOtool: out)
    }

    static func inspectRunner(
        build: String,
        root: URL,
        otool: OtoolReader = defaultOtool
    ) -> [RunnerGStreamer] {
        let fm = FileManager.default
        var found: [RunnerGStreamer] = []

        for arch in CodecArch.allCases {
            let dir = root.appending(path: "lib/\(arch.rawValue)")
            let core = dir.appending(path: "libgstreamer-1.0.0.dylib")
            if fm.fileExists(atPath: core.path(percentEncoded: false)),
               let minor = gstreamerMinor(inLibDir: dir, otool: otool)
            {
                found.append(RunnerGStreamer(build: build, arch: arch, libDir: dir, minor: minor))
            }
        }

        // CrossOver 26.3 single-arch layout: lib64/ holds x86_64 only.
        if found.isEmpty {
            let lib64 = root.appending(path: "lib64")
            let core = lib64.appending(path: "libgstreamer-1.0.0.dylib")
            if fm.fileExists(atPath: core.path(percentEncoded: false)),
               let minor = gstreamerMinor(inLibDir: lib64, otool: otool)
            {
                found.append(RunnerGStreamer(build: build, arch: .x86_64, libDir: lib64, minor: minor))
            }
        }

        return found
    }

    static func state(
        builds: [RunnerBuild] = RunnerStore.installedBuilds(),
        runners: URL = SupportPaths.runners,
        codecs: URL = SupportPaths.codecs,
        offMarker: URL = SupportPaths.codecsOff,
        otool: OtoolReader = defaultOtool
    ) -> CodecState {
        guard !builds.isEmpty else { return .noRunners }
        let fm = FileManager.default
        var readyBuilds: [String] = []
        var missingBuilds: [String] = []
        var pluginCount = 0

        for build in builds {
            let root = SupportPaths.clonedRoot(forBuild: build.id, runners: runners)
            let targets = inspectRunner(build: build.id, root: root, otool: otool)
            guard !targets.isEmpty else { continue }

            var allStaged = true
            var buildPlugins = 0
            for target in targets {
                let archDir = SupportPaths.codecsRoot(forBuild: build.id, codecs: codecs)
                    .appending(path: target.arch.rawValue)
                let marker = archDir.appending(path: completeMarker)
                let pluginsDir = archDir.appending(path: "lib/gstreamer-1.0")
                guard fm.fileExists(atPath: marker.path(percentEncoded: false)),
                      let contents = try? String(contentsOf: marker, encoding: .utf8),
                      contents.contains("series=1.\(target.minor)\n"),
                      let entries = try? fm.contentsOfDirectory(atPath: pluginsDir.path(percentEncoded: false))
                else {
                    allStaged = false
                    break
                }
                let count = entries.filter { $0.hasSuffix(".dylib") }.count
                guard count > 0 else {
                    allStaged = false
                    break
                }
                buildPlugins = max(buildPlugins, count)
            }

            if allStaged {
                readyBuilds.append(build.id)
                pluginCount = max(pluginCount, buildPlugins)
            } else {
                missingBuilds.append(build.id)
            }
        }

        if readyBuilds.isEmpty {
            return .notInstalled(builds: missingBuilds)
        }
        let enabled = OffSwitch.isEnabled(marker: offMarker)
        if missingBuilds.isEmpty {
            return .ready(builds: readyBuilds, pluginCount: pluginCount, enabled: enabled)
        }
        return .needsUpdate(readyBuilds: readyBuilds, missingBuilds: missingBuilds, enabled: enabled)
    }

    // Codecs the user removed or turned off stay that way when NotProton is installed again.
    static func installsWithSteam(_ state: CodecState, removedByUser: Bool) -> Bool {
        guard !removedByUser else { return false }
        switch state {
        case .notInstalled: return true
        case .needsUpdate(_, _, let enabled): return enabled
        case .noRunners, .ready: return false
        }
    }

    static func stage(
        fromFrameworkLib frameworkLib: URL,
        for runner: RunnerGStreamer,
        codecs: URL = SupportPaths.codecs,
        cache: URL = SupportPaths.gstreamerCache,
        otool: OtoolReader = defaultOtool,
        archs: ArchReader = defaultArchs
    ) throws -> StageOutcome {
        let fm = FileManager.default
        guard let sourceMinor = gstreamerMinor(inLibDir: frameworkLib, otool: otool) else {
            throw StepFailure(
                step: step,
                detail: String(localized: "The GStreamer library at \(frameworkLib.path(percentEncoded: false)) could not be read.")
            )
        }
        guard sourceMinor == runner.minor else {
            throw StepFailure(
                step: step,
                detail: String(localized: "CrossOver \(SupportedRunners.displayVersion(forID: runner.build)) uses GStreamer 1.\(runner.minor), but the supplied GStreamer is 1.\(sourceMinor).")
            )
        }

        let sourcePluginsDir = frameworkLib.appending(path: "gstreamer-1.0")
        guard fm.fileExists(atPath: sourcePluginsDir.path(percentEncoded: false)) else {
            throw StepFailure(
                step: step,
                detail: String(localized: "No GStreamer plugins were found in \(sourcePluginsDir.path(percentEncoded: false)).")
            )
        }

        let runnerPluginsDir = runner.libDir.appending(path: "gstreamer-1.0")
        let buildRoot = SupportPaths.codecsRoot(forBuild: runner.build, codecs: codecs)
        try fm.createDirectory(at: buildRoot, withIntermediateDirectories: true)

        // Clean leftover failed staging folders from prior interrupted runs.
        let prefix = ".\(runner.arch.rawValue).incoming."
        if let leftovers = try? fm.contentsOfDirectory(at: buildRoot, includingPropertiesForKeys: nil) {
            for entry in leftovers where entry.lastPathComponent.hasPrefix(prefix) {
                try? fm.removeItem(at: entry)
            }
        }

        let temp = buildRoot.appending(path: "\(prefix)\(UUID().uuidString)")
        let tempLib = temp.appending(path: "lib")
        let tempPlugins = tempLib.appending(path: "gstreamer-1.0")
        try fm.createDirectory(at: tempPlugins, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }

        var stagedPlugins: [String] = []
        var pending: [String] = []
        var missingLibrary: String?

        for plugin in plugins {
            // Never shadow a plugin the runner already ships.
            if fm.fileExists(atPath: runnerPluginsDir.appending(path: plugin).path(percentEncoded: false)) {
                continue
            }
            let src = sourcePluginsDir.appending(path: plugin)
            guard fm.fileExists(atPath: src.path(percentEncoded: false)) else { continue }
            if let slices = archs(src), !slices.contains(runner.arch.machoArch) {
                throw StepFailure(
                    step: step,
                    detail: String(localized: "\(plugin) does not support \(runner.arch.rawValue).")
                )
            }
            if let lib = missingDependency(of: src, frameworkLib: frameworkLib, runnerLib: runner.libDir, otool: otool) {
                AppLog.note("codecs: left out \(plugin) for \(runner.build) \(runner.arch.rawValue), \(lib) is missing")
                missingLibrary = lib
                continue
            }
            let dst = tempPlugins.appending(path: plugin)
            try fm.copyItem(at: src, to: dst)
            stagedPlugins.append(plugin)
            if let out = otool(dst) {
                pending.append(contentsOf: parseRpathDependencies(fromOtool: out, selfName: plugin))
            }
        }

        guard !stagedPlugins.isEmpty else {
            if let missingLibrary {
                throw StepFailure(
                    step: step,
                    detail: String(localized: "None of the video codecs can be used, because \(missingLibrary) is missing.")
                )
            }
            throw StepFailure(
                step: step,
                detail: String(localized: "No missing codec plugins were found in the GStreamer package.")
            )
        }

        var seen: Set<String> = []
        var copiedLibs = 0
        var linkedLibs = 0

        var index = 0
        while index < pending.count {
            let lib = pending[index]
            index += 1
            guard seen.insert(lib).inserted else { continue }

            let dst = tempLib.appending(path: lib)
            if isCrossOverCore(lib) {
                let runnerLib = runner.libDir.appending(path: lib)
                guard fm.fileExists(atPath: runnerLib.path(percentEncoded: false)) else { continue }
                try fm.createSymbolicLink(at: dst, withDestinationURL: runnerLib)
                linkedLibs += 1
                // Follow CrossOver's own transitive @rpath deps (e.g. libgstpbutils -> libgsttag)
                // because dyld resolves @rpath against tempLib first.
                if let out = otool(runnerLib) {
                    pending.append(contentsOf: parseRpathDependencies(fromOtool: out, selfName: lib))
                }
            } else {
                let frameworkDep = frameworkLib.appending(path: lib)
                guard fm.fileExists(atPath: frameworkDep.path(percentEncoded: false)) else { continue }
                try fm.copyItem(at: frameworkDep, to: dst)
                copiedLibs += 1
                if let out = otool(dst) {
                    pending.append(contentsOf: parseRpathDependencies(fromOtool: out, selfName: lib))
                }
            }
        }

        let markerContents = [
            "series=1.\(runner.minor)",
            "build=\(runner.build)",
            "arch=\(runner.arch.rawValue)",
            "plugins=\(stagedPlugins.count)",
        ].joined(separator: "\n") + "\n"
        try Data(markerContents.utf8).write(to: temp.appending(path: completeMarker))

        let finalDir = buildRoot.appending(path: runner.arch.rawValue)
        var replaced: URL?
        if fm.fileExists(atPath: finalDir.path(percentEncoded: false)) {
            let old = buildRoot.appending(path: ".\(runner.arch.rawValue).replaced.\(UUID().uuidString)")
            try fm.moveItem(at: finalDir, to: old)
            replaced = old
        }
        do {
            try fm.moveItem(at: temp, to: finalDir)
        } catch {
            if let replaced { try? fm.moveItem(at: replaced, to: finalDir) }
            throw error
        }
        if let replaced { try? fm.removeItem(at: replaced) }

        // Force a fresh registry scan on the next launch.
        try? fm.removeItem(at: registryFile(forBuild: runner.build, arch: runner.arch, cache: cache))

        return StageOutcome(
            build: runner.build,
            arch: runner.arch,
            plugins: stagedPlugins,
            copiedLibraries: copiedLibs,
            linkedLibraries: linkedLibs
        )
    }

    // The first library that a plugin needs, directly or through another library, and nothing provides.
    private static func missingDependency(
        of plugin: URL, frameworkLib: URL, runnerLib: URL, otool: OtoolReader
    ) -> String? {
        var seen: Set<String> = []
        var files = [plugin]
        while let file = files.popLast() {
            guard let out = otool(file) else { continue }
            for lib in parseRpathDependencies(fromOtool: out, selfName: file.lastPathComponent) where seen.insert(lib).inserted {
                let source = (isCrossOverCore(lib) ? runnerLib : frameworkLib).appending(path: lib)
                guard FileManager.default.fileExists(atPath: source.path(percentEncoded: false)) else { return lib }
                files.append(source)
            }
        }
        return nil
    }

    static func registryFile(
        forBuild build: String,
        arch: CodecArch,
        cache: URL = SupportPaths.gstreamerCache
    ) -> URL {
        cache.appending(path: "registry-\(build)-\(arch.rawValue).bin")
    }

    // Expands an official GStreamer macOS .pkg in user space (no admin prompt) and merges its
    // component payloads into a single lib/ directory matching GStreamer.framework/Versions/1.0/lib.
    static func extractFrameworkLib(fromPackage package: URL, into work: URL) throws -> URL {
        let fm = FileManager.default
        let expanded = work.appending(path: "expanded")
        let mergedLib = work.appending(path: "lib")
        let mergedPlugins = mergedLib.appending(path: "gstreamer-1.0")
        try? fm.removeItem(at: expanded)
        try? fm.removeItem(at: mergedLib)
        try fm.createDirectory(at: mergedPlugins, withIntermediateDirectories: true)

        try Shell.check("/usr/sbin/pkgutil", [
            "--expand-full",
            package.path(percentEncoded: false),
            expanded.path(percentEncoded: false),
        ])

        let components = (try? fm.contentsOfDirectory(at: expanded, includingPropertiesForKeys: nil)) ?? []
        for component in components where component.pathExtension == "pkg" {
            let payload = component.appending(path: "Payload")
            let candidates = [
                payload.appending(path: "Versions/1.0/lib"),
                payload.appending(path: "Library/Frameworks/GStreamer.framework/Versions/1.0/lib"),
                payload.appending(path: "lib"),
            ]
            for lib in candidates where fm.fileExists(atPath: lib.path(percentEncoded: false)) {
                try mergeDylibs(from: lib, into: mergedLib)
                let subPlugins = lib.appending(path: "gstreamer-1.0")
                if fm.fileExists(atPath: subPlugins.path(percentEncoded: false)) {
                    try mergeDylibs(from: subPlugins, into: mergedPlugins)
                }
            }
        }

        guard fm.fileExists(atPath: mergedLib.appending(path: "libgstreamer-1.0.0.dylib").path(percentEncoded: false)) else {
            throw StepFailure(
                step: step,
                detail: String(localized: "\(package.lastPathComponent) does not contain a GStreamer runtime.")
            )
        }
        return mergedLib
    }

    private static func mergeDylibs(from source: URL, into destination: URL) throws {
        let fm = FileManager.default
        let entries = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
        for entry in entries where entry.pathExtension == "dylib" {
            let target = destination.appending(path: entry.lastPathComponent)
            guard !fm.fileExists(atPath: target.path(percentEncoded: false)) else { continue }
            // Resolve symlinks to concrete files so copying out of temporary expanded sub-packages
            // never leaves dangling relative links.
            let resolved = entry.resolvingSymlinksInPath()
            guard fm.fileExists(atPath: resolved.path(percentEncoded: false)) else { continue }
            try fm.copyItem(at: resolved, to: target)
        }
    }

    static func resolveFrameworkLib(fromUserSelected url: URL, work: URL) throws -> URL {
        let fm = FileManager.default
        if url.pathExtension.lowercased() == "pkg" {
            return try extractFrameworkLib(fromPackage: url, into: work)
        }
        let candidates = [
            url.appending(path: "Versions/1.0/lib"),
            url.appending(path: "lib"),
            url,
        ]
        for candidate in candidates {
            let core = candidate.appending(path: "libgstreamer-1.0.0.dylib")
            if fm.fileExists(atPath: core.path(percentEncoded: false)) {
                return candidate
            }
        }
        throw StepFailure(
            step: step,
            detail: String(localized: "\(url.lastPathComponent) is not a GStreamer runtime package or framework.")
        )
    }

    static func install(
        builds: [RunnerBuild] = RunnerStore.installedBuilds(),
        runners: URL = SupportPaths.runners,
        codecs: URL = SupportPaths.codecs,
        downloads: URL = SupportPaths.gstreamerDownloads,
        cache: URL = SupportPaths.gstreamerCache,
        systemFramework: URL = CodecManager.systemFrameworkLib,
        offMarker: URL = SupportPaths.codecsOff,
        otool: OtoolReader = defaultOtool,
        archs: ArchReader = defaultArchs,
        report: @escaping @Sendable (Phase) -> Void = { _ in }
    ) async throws -> [StageOutcome] {
        let targets = builds.flatMap {
            inspectRunner(build: $0.id, root: SupportPaths.clonedRoot(forBuild: $0.id, runners: runners), otool: otool)
        }
        guard !targets.isEmpty else {
            throw StepFailure(
                step: step,
                detail: String(localized: "Set up a CrossOver compatibility tool before installing video codecs.")
            )
        }

        let byMinor = Dictionary(grouping: targets, by: \.minor)
        let systemMinor = gstreamerMinor(inLibDir: systemFramework, otool: otool)
        var outcomes: [StageOutcome] = []

        for minor in byMinor.keys.sorted() {
            let group = byMinor[minor] ?? []
            if systemMinor == minor {
                for target in group {
                    try Task.checkCancellation()
                    report(.staging(target.build))
                    outcomes.append(try stage(
                        fromFrameworkLib: systemFramework,
                        for: target,
                        codecs: codecs,
                        cache: cache,
                        otool: otool,
                        archs: archs
                    ))
                }
                continue
            }

            guard let pkg = GStreamerPackage.package(forMinor: minor) else {
                throw StepFailure(
                    step: step,
                    detail: String(localized: "No pinned GStreamer 1.\(minor) runtime is configured. Install GStreamer 1.\(minor) manually or choose a local package.")
                )
            }

            let archive = try await PinnedDownload.obtain(
                file: pkg.file,
                sha256: pkg.sha256,
                bases: pkg.bases,
                into: downloads,
                step: step,
                from: "GStreamer",
                // The package is about 190 MB, and all of it is unpacked.
                room: 1_000_000_000,
                // 180 MB from a host that often serves about 100 KB/s, which the default 30 minutes barely covers.
                session: PinnedDownload.session(deadline: 3 * 60 * 60)
            ) { report(.downloading($0)) }

            try Task.checkCancellation()
            report(.extracting)
            let work = downloads.appending(path: ".extract-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }

            let frameworkLib = try extractFrameworkLib(fromPackage: archive, into: work)
            for target in group {
                try Task.checkCancellation()
                report(.staging(target.build))
                outcomes.append(try stage(
                    fromFrameworkLib: frameworkLib,
                    for: target,
                    codecs: codecs,
                    cache: cache,
                    otool: otool,
                    archs: archs
                ))
            }
        }

        try? OffSwitch.set(true, marker: offMarker)
        report(.finished)
        return outcomes
    }

    static func installFromLocal(
        _ url: URL,
        builds: [RunnerBuild] = RunnerStore.installedBuilds(),
        runners: URL = SupportPaths.runners,
        codecs: URL = SupportPaths.codecs,
        downloads: URL = SupportPaths.gstreamerDownloads,
        cache: URL = SupportPaths.gstreamerCache,
        offMarker: URL = SupportPaths.codecsOff,
        otool: OtoolReader = defaultOtool,
        archs: ArchReader = defaultArchs,
        report: @Sendable (Phase) -> Void = { _ in }
    ) throws -> [StageOutcome] {
        let targets = builds.flatMap {
            inspectRunner(build: $0.id, root: SupportPaths.clonedRoot(forBuild: $0.id, runners: runners), otool: otool)
        }
        guard !targets.isEmpty else {
            throw StepFailure(
                step: step,
                detail: String(localized: "Set up a CrossOver compatibility tool before installing video codecs.")
            )
        }

        report(.extracting)
        let work = downloads.appending(path: ".local-extract-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let frameworkLib = try resolveFrameworkLib(fromUserSelected: url, work: work)
        guard let sourceMinor = gstreamerMinor(inLibDir: frameworkLib, otool: otool) else {
            throw StepFailure(
                step: step,
                detail: String(localized: "Could not read the GStreamer version from \(url.lastPathComponent).")
            )
        }

        let matching = targets.filter { $0.minor == sourceMinor }
        guard !matching.isEmpty else {
            let needed = Set(targets.map { "1.\($0.minor)" }).sorted().joined(separator: ", ")
            throw StepFailure(
                step: step,
                detail: String(localized: "\(url.lastPathComponent) is GStreamer 1.\(sourceMinor), but your installed CrossOver builds need \(needed).")
            )
        }

        var outcomes: [StageOutcome] = []
        for target in matching {
            report(.staging(target.build))
            outcomes.append(try stage(
                fromFrameworkLib: frameworkLib,
                for: target,
                codecs: codecs,
                cache: cache,
                otool: otool,
                archs: archs
            ))
        }
        try? OffSwitch.set(true, marker: offMarker)
        report(.finished)
        return outcomes
    }

    static func remove(
        forBuild build: String,
        codecs: URL = SupportPaths.codecs,
        cache: URL = SupportPaths.gstreamerCache
    ) {
        let fm = FileManager.default
        try? fm.removeItem(at: SupportPaths.codecsRoot(forBuild: build, codecs: codecs))
        for arch in CodecArch.allCases {
            try? fm.removeItem(at: registryFile(forBuild: build, arch: arch, cache: cache))
        }
    }

    static func removeAll(
        codecs: URL = SupportPaths.codecs,
        cache: URL = SupportPaths.gstreamerCache,
        downloads: URL = SupportPaths.gstreamerDownloads,
        offMarker: URL = SupportPaths.codecsOff
    ) throws {
        let fm = FileManager.default
        for url in [codecs, cache, downloads, offMarker] {
            if fm.fileExists(atPath: url.path(percentEncoded: false)) {
                try WriteRefused.catching(url) { try fm.removeItem(at: url) }
            }
        }
    }

    static func totalBytes(in codecs: URL = SupportPaths.codecs) -> Int64 {
        PrefixStore.directoryBytes(codecs, metric: .allocated)
    }
}
