import Foundation
import Testing

@testable import NotProtonApp

@Suite("Codec manager")
struct CodecManagerTests {

    @Test("Parses GStreamer minor series from single-arch and universal otool output")
    func parsesMinorSeries() {
        let x86 = """
        /opt/cxoffice/lib64/libgstreamer-1.0.0.dylib:
        \t/opt/cxoffice/lib64/libgstreamer-1.0.0.dylib (compatibility version 2405.0.0, current version 2405.0.0)
        \t@rpath/libglib-2.0.0.dylib (compatibility version 7801.0.0, current version 7801.0.0)
        """
        #expect(CodecManager.parseMinorSeries(fromOtool: x86) == 24)

        let universal = """
        /Library/Frameworks/GStreamer.framework/Versions/1.0/lib/libgstreamer-1.0.0.dylib (architecture x86_64):
        \t@rpath/libgstreamer-1.0.0.dylib (compatibility version 2811.0.0, current version 2811.0.0)
        /Library/Frameworks/GStreamer.framework/Versions/1.0/lib/libgstreamer-1.0.0.dylib (architecture arm64):
        \t@rpath/libgstreamer-1.0.0.dylib (compatibility version 2811.0.0, current version 2811.0.0)
        """
        #expect(CodecManager.parseMinorSeries(fromOtool: universal) == 28)
        #expect(CodecManager.parseMinorSeries(fromOtool: "unrelated output") == nil)
    }

    @Test("Extracts @rpath and @loader_path dependencies while excluding self")
    func parsesDependencies() {
        let out = """
        libgstmatroska.dylib:
        \t@rpath/libgstmatroska.dylib (compatibility version 0.0.0, current version 0.0.0)
        \t@rpath/libgstpbutils-1.0.0.dylib (compatibility version 2405.0.0, current version 2405.0.0)
        \t@loader_path/../libz.1.dylib (compatibility version 1.0.0, current version 1.3.1)
        \t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1351.0.0)
        """
        #expect(
            CodecManager.parseRpathDependencies(fromOtool: out, selfName: "libgstmatroska.dylib")
                == ["libgstpbutils-1.0.0.dylib", "libz.1.dylib"]
        )
    }

    @Test("Reads linked libraries and architectures without Apple's developer tools")
    func readsMachOWithoutDeveloperTools() throws {
        let binary = try #require(Bundle.allBundles.compactMap(\.executableURL).first { $0.path.contains("NotProtonAppTests") })
        let out = try #require(CodecManager.defaultOtool(binary))
        #expect(out.contains("\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0)"))
        #expect(CodecManager.defaultArchs(binary)?.isEmpty == false)

        let text = try scratchDirectory("codec-macho").appending(path: "text")
        defer { try? FileManager.default.removeItem(at: text.deletingLastPathComponent()) }
        try Data("not a binary".utf8).write(to: text)
        #expect(CodecManager.defaultOtool(text) == nil)
        #expect(CodecManager.defaultArchs(text) == nil)
    }

    @Test("Distinguishes CrossOver core libraries from codec libraries")
    func classifiesCrossOverCore() {
        #expect(CodecManager.isCrossOverCore("libgstreamer-1.0.0.dylib"))
        #expect(CodecManager.isCrossOverCore("libgstpbutils-1.0.0.dylib"))
        #expect(CodecManager.isCrossOverCore("libglib-2.0.0.dylib"))
        #expect(CodecManager.isCrossOverCore("libgobject-2.0.0.dylib"))
        #expect(CodecManager.isCrossOverCore("libintl.8.dylib"))
        #expect(CodecManager.isCrossOverCore("libffi.8.dylib"))

        #expect(!CodecManager.isCrossOverCore("libavcodec.60.dylib"))
        #expect(!CodecManager.isCrossOverCore("libvpx.9.dylib"))
        #expect(!CodecManager.isCrossOverCore("libopus.0.dylib"))
        #expect(!CodecManager.isCrossOverCore("libz.1.dylib"))
    }

    @Test("Detects both CrossOver 26.3 lib64 and CrossOver 27 dual-arch layouts")
    func inspectsRunnerLayouts() throws {
        let work = try scratchDirectory("codec-layout")
        defer { try? FileManager.default.removeItem(at: work) }
        let fm = FileManager.default

        let root26 = work.appending(path: "co26")
        try fm.createDirectory(at: root26.appending(path: "lib64"), withIntermediateDirectories: true)
        try Data().write(to: root26.appending(path: "lib64/libgstreamer-1.0.0.dylib"))

        let otool24: CodecManager.OtoolReader = { _ in
            "libgstreamer-1.0.0.dylib (compatibility version 2405.0.0, current version 2405.0.0)"
        }
        let targets26 = CodecManager.inspectRunner(build: "26.3.0.39832", root: root26, otool: otool24)
        #expect(targets26.count == 1)
        #expect(targets26.first?.arch == .x86_64)
        #expect(targets26.first?.minor == 24)

        let root27 = work.appending(path: "co27")
        for arch in ["x86_64", "aarch64"] {
            try fm.createDirectory(at: root27.appending(path: "lib/\(arch)"), withIntermediateDirectories: true)
            try Data().write(to: root27.appending(path: "lib/\(arch)/libgstreamer-1.0.0.dylib"))
        }
        let otool28: CodecManager.OtoolReader = { _ in
            "libgstreamer-1.0.0.dylib (compatibility version 2805.0.0, current version 2805.0.0)"
        }
        let targets27 = CodecManager.inspectRunner(build: "27.0.0.41428", root: root27, otool: otool28)
        #expect(Set(targets27.map(\.arch)) == [.x86_64, .aarch64])
        #expect(targets27.allSatisfy { $0.minor == 28 })
    }

    @Test("Stages missing plugins, symlinks CrossOver core transitively, skips existing plugins, and clears registry")
    func stagesCleanly() throws {
        let work = try scratchDirectory("codec-stage")
        defer { try? FileManager.default.removeItem(at: work) }
        let fm = FileManager.default

        let runnerLib = work.appending(path: "runner/lib64")
        let runnerPlugins = runnerLib.appending(path: "gstreamer-1.0")
        try fm.createDirectory(at: runnerPlugins, withIntermediateDirectories: true)
        for name in ["libgstreamer-1.0.0.dylib", "libgstpbutils-1.0.0.dylib", "libgsttag-1.0.0.dylib", "libglib-2.0.0.dylib"] {
            try Data("runner-\(name)".utf8).write(to: runnerLib.appending(path: name))
        }
        // Pretend the runner already ships libgstopus.dylib so staging must skip it.
        try Data("runner-opus".utf8).write(to: runnerPlugins.appending(path: "libgstopus.dylib"))

        let fwLib = work.appending(path: "framework/lib")
        let fwPlugins = fwLib.appending(path: "gstreamer-1.0")
        try fm.createDirectory(at: fwPlugins, withIntermediateDirectories: true)
        for name in ["libgstreamer-1.0.0.dylib", "libz.1.dylib", "libvpx.9.dylib"] {
            try Data("fw-\(name)".utf8).write(to: fwLib.appending(path: name))
        }
        for plug in ["libgstmatroska.dylib", "libgstvpx.dylib", "libgstopus.dylib"] {
            try Data("fw-\(plug)".utf8).write(to: fwPlugins.appending(path: plug))
        }

        let otool: CodecManager.OtoolReader = { url in
            switch url.lastPathComponent {
            case "libgstreamer-1.0.0.dylib":
                return "libgstreamer-1.0.0.dylib (compatibility version 2405.0.0, current version 2405.0.0)"
            case "libgstmatroska.dylib":
                return "@rpath/libgstpbutils-1.0.0.dylib\n@rpath/libz.1.dylib\n"
            case "libgstvpx.dylib":
                return "@rpath/libglib-2.0.0.dylib\n@rpath/libvpx.9.dylib\n"
            case "libgstpbutils-1.0.0.dylib":
                // Transitive CrossOver sibling dependency
                return "@rpath/libgsttag-1.0.0.dylib\n"
            default:
                return ""
            }
        }
        let archs: CodecManager.ArchReader = { _ in ["x86_64", "arm64"] }

        let codecs = work.appending(path: "codecs")
        let cache = work.appending(path: "cache")
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        let staleReg = CodecManager.registryFile(forBuild: "26.3.0.39832", arch: .x86_64, cache: cache)
        try Data("stale".utf8).write(to: staleReg)

        let runner = RunnerGStreamer(build: "26.3.0.39832", arch: .x86_64, libDir: runnerLib, minor: 24)
        let outcome = try CodecManager.stage(
            fromFrameworkLib: fwLib,
            for: runner,
            codecs: codecs,
            cache: cache,
            otool: otool,
            archs: archs
        )

        #expect(outcome.plugins == ["libgstmatroska.dylib", "libgstvpx.dylib"])
        #expect(outcome.copiedLibraries == 2) // libz, libvpx
        #expect(outcome.linkedLibraries == 3) // libgstpbutils, libgsttag, libglib

        let archDir = SupportPaths.codecsRoot(forBuild: "26.3.0.39832", codecs: codecs).appending(path: "x86_64")
        #expect(fm.fileExists(atPath: archDir.appending(path: ".complete").path(percentEncoded: false)))
        #expect(fm.fileExists(atPath: archDir.appending(path: "lib/gstreamer-1.0/libgstmatroska.dylib").path(percentEncoded: false)))
        #expect(!fm.fileExists(atPath: archDir.appending(path: "lib/gstreamer-1.0/libgstopus.dylib").path(percentEncoded: false)))

        // Core libraries must be symlinks pointing into the runner, never copies from the framework.
        for core in ["libgstpbutils-1.0.0.dylib", "libgsttag-1.0.0.dylib", "libglib-2.0.0.dylib"] {
            let link = archDir.appending(path: "lib/\(core)").path(percentEncoded: false)
            let dest = try fm.destinationOfSymbolicLink(atPath: link)
            #expect(dest == runnerLib.appending(path: core).path(percentEncoded: false))
        }
        // Stale registry cache must be cleared after staging.
        #expect(!fm.fileExists(atPath: staleReg.path(percentEncoded: false)))
    }

    @Test("Leaves out a plugin that needs a missing library, also through another one, and fails if none is left")
    func leavesOutUnusablePlugins() throws {
        let work = try scratchDirectory("codec-missing")
        defer { try? FileManager.default.removeItem(at: work) }
        let fm = FileManager.default
        let runnerLib = work.appending(path: "runner/lib64")
        let fwLib = work.appending(path: "framework/lib")
        for lib in [runnerLib, fwLib] {
            try fm.createDirectory(at: lib.appending(path: "gstreamer-1.0"), withIntermediateDirectories: true)
        }
        try Data().write(to: runnerLib.appending(path: "libgstpbutils-1.0.0.dylib"))
        for name in ["libgstreamer-1.0.0.dylib", "libz.1.dylib", "gstreamer-1.0/libgstmatroska.dylib",
                     "gstreamer-1.0/libgstvpx.dylib", "gstreamer-1.0/libgstopus.dylib"] {
            try Data().write(to: fwLib.appending(path: name))
        }
        let otool: CodecManager.OtoolReader = { url in
            switch url.lastPathComponent {
            case "libgstreamer-1.0.0.dylib": "libgstreamer-1.0.0.dylib (compatibility version 2405.0.0)"
            case "libgstmatroska.dylib": "@rpath/libz.1.dylib"
            case "libgstvpx.dylib": "@rpath/libvpx.9.dylib"
            case "libgstopus.dylib": "@rpath/libgstpbutils-1.0.0.dylib"
            case "libgstpbutils-1.0.0.dylib": "@rpath/libgsttag-1.0.0.dylib"
            default: ""
            }
        }
        let runner = RunnerGStreamer(build: "26.3.0.39832", arch: .x86_64, libDir: runnerLib, minor: 24)
        func stage() throws -> CodecManager.StageOutcome {
            try CodecManager.stage(fromFrameworkLib: fwLib, for: runner, codecs: work.appending(path: "codecs"),
                                   cache: work.appending(path: "cache"), otool: otool, archs: { _ in ["x86_64"] })
        }
        #expect(try stage().plugins == ["libgstmatroska.dylib"])

        try fm.removeItem(at: fwLib.appending(path: "libz.1.dylib"))
        let failure = #expect(throws: StepFailure.self) { try stage() }
        #expect(failure?.detail.contains("missing") == true)
    }

    @Test("Refuses mismatched GStreamer minor series")
    func refusesSeriesMismatch() throws {
        let work = try scratchDirectory("codec-mismatch")
        defer { try? FileManager.default.removeItem(at: work) }
        let fm = FileManager.default

        let runnerLib = work.appending(path: "runner/lib64")
        let fwLib = work.appending(path: "fw/lib")
        try fm.createDirectory(at: runnerLib, withIntermediateDirectories: true)
        try fm.createDirectory(at: fwLib.appending(path: "gstreamer-1.0"), withIntermediateDirectories: true)
        try Data().write(to: fwLib.appending(path: "libgstreamer-1.0.0.dylib"))

        let otool: CodecManager.OtoolReader = { _ in
            "libgstreamer-1.0.0.dylib (compatibility version 2811.0.0, current version 2811.0.0)"
        }
        let runner = RunnerGStreamer(build: "26.3.0.39832", arch: .x86_64, libDir: runnerLib, minor: 24)
        #expect(throws: StepFailure.self) {
            try CodecManager.stage(
                fromFrameworkLib: fwLib,
                for: runner,
                codecs: work.appending(path: "codecs"),
                cache: work.appending(path: "cache"),
                otool: otool,
                archs: { _ in ["x86_64", "arm64"] }
            )
        }
    }

    @Test("Tracks state transitions and respects OffSwitch and removal")
    func tracksStateAndRemoval() throws {
        let work = try scratchDirectory("codec-state")
        defer { try? FileManager.default.removeItem(at: work) }
        let fm = FileManager.default

        let runners = work.appending(path: "runners")
        let codecs = work.appending(path: "codecs")
        let cache = work.appending(path: "cache")
        let downloads = work.appending(path: "downloads")
        let offMarker = work.appending(path: "codecs-off")

        let build26 = try #require(SupportedRunners.build(id: "26.3.0.39832"))
        let root26 = SupportPaths.clonedRoot(forBuild: build26.id, runners: runners)
        try fm.createDirectory(at: root26.appending(path: "lib64"), withIntermediateDirectories: true)
        try Data().write(to: root26.appending(path: "lib64/libgstreamer-1.0.0.dylib"))

        let otool24: CodecManager.OtoolReader = { _ in
            "libgstreamer-1.0.0.dylib (compatibility version 2405.0.0, current version 2405.0.0)"
        }

        #expect(CodecManager.state(builds: [], runners: runners, codecs: codecs, offMarker: offMarker, otool: otool24) == .noRunners)
        #expect(
            CodecManager.state(builds: [build26], runners: runners, codecs: codecs, offMarker: offMarker, otool: otool24)
                == .notInstalled(builds: [build26.id])
        )

        let stagedDir = SupportPaths.codecsRoot(forBuild: build26.id, codecs: codecs).appending(path: "x86_64")
        try fm.createDirectory(at: stagedDir.appending(path: "lib/gstreamer-1.0"), withIntermediateDirectories: true)
        try Data().write(to: stagedDir.appending(path: "lib/gstreamer-1.0/libgstmatroska.dylib"))
        try Data("series=1.24\n".utf8).write(to: stagedDir.appending(path: ".complete"))

        #expect(
            CodecManager.state(builds: [build26], runners: runners, codecs: codecs, offMarker: offMarker, otool: otool24)
                == .ready(builds: [build26.id], pluginCount: 1, enabled: true)
        )

        try OffSwitch.set(false, marker: offMarker)
        #expect(
            CodecManager.state(builds: [build26], runners: runners, codecs: codecs, offMarker: offMarker, otool: otool24)
                == .ready(builds: [build26.id], pluginCount: 1, enabled: false)
        )

        try CodecManager.removeAll(codecs: codecs, cache: cache, downloads: downloads, offMarker: offMarker)
        #expect(
            CodecManager.state(builds: [build26], runners: runners, codecs: codecs, offMarker: offMarker, otool: otool24)
                == .notInstalled(builds: [build26.id])
        )
    }

    @Test("Pinned GStreamer packages exist for 1.24 and 1.28 with valid SHA-256 hashes")
    func pinnedPackagesValid() {
        for minor in [24, 28] {
            let pkg = GStreamerPackage.package(forMinor: minor)
            #expect(pkg != nil)
            #expect(pkg?.sha256.count == 64)
            #expect(pkg?.bases.first?.scheme == "https")
        }
    }

    @Test("Resolves framework lib from GStreamer.framework bundle, lib folder, or rejects invalid folders")
    func resolvesFrameworkLibPaths() throws {
        let work = try scratchDirectory("codec-resolve")
        defer { try? FileManager.default.removeItem(at: work) }
        let fm = FileManager.default

        let bundle = work.appending(path: "GStreamer.framework")
        let libDir = bundle.appending(path: "Versions/1.0/lib")
        try fm.createDirectory(at: libDir, withIntermediateDirectories: true)
        try Data().write(to: libDir.appending(path: "libgstreamer-1.0.0.dylib"))

        let scratch = work.appending(path: "extract")
        #expect(try CodecManager.resolveFrameworkLib(fromUserSelected: bundle, work: scratch) == libDir)
        #expect(try CodecManager.resolveFrameworkLib(fromUserSelected: libDir, work: scratch) == libDir)

        let empty = work.appending(path: "empty")
        try fm.createDirectory(at: empty, withIntermediateDirectories: true)
        #expect(throws: StepFailure.self) {
            try CodecManager.resolveFrameworkLib(fromUserSelected: empty, work: scratch)
        }
    }

    @Test("remove(forBuild:) removes staged codecs and registry caches for that build only")
    func removesSingleBuild() throws {
        let work = try scratchDirectory("codec-remove-build")
        defer { try? FileManager.default.removeItem(at: work) }
        let fm = FileManager.default

        let codecs = work.appending(path: "codecs")
        let cache = work.appending(path: "cache")
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)

        for build in ["26.3.0.39832", "27.0.0.41428"] {
            let dir = SupportPaths.codecsRoot(forBuild: build, codecs: codecs).appending(path: "x86_64/lib/gstreamer-1.0")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: CodecManager.registryFile(forBuild: build, arch: .x86_64, cache: cache))
        }

        CodecManager.remove(forBuild: "26.3.0.39832", codecs: codecs, cache: cache)

        #expect(!fm.fileExists(atPath: SupportPaths.codecsRoot(forBuild: "26.3.0.39832", codecs: codecs).path(percentEncoded: false)))
        #expect(!fm.fileExists(atPath: CodecManager.registryFile(forBuild: "26.3.0.39832", arch: .x86_64, cache: cache).path(percentEncoded: false)))
        #expect(fm.fileExists(atPath: SupportPaths.codecsRoot(forBuild: "27.0.0.41428", codecs: codecs).path(percentEncoded: false)))
        #expect(fm.fileExists(atPath: CodecManager.registryFile(forBuild: "27.0.0.41428", arch: .x86_64, cache: cache).path(percentEncoded: false)))
    }
}
