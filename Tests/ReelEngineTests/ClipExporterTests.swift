import Foundation
import ReelCore
import ReelEngine
import Testing

@Suite struct ClipExporterTests {
    @Test func fileNameAndAvailableURLAvoidCollisions() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "reel-clip-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let range = MediaTime(seconds: 65)...MediaTime(seconds: 130)
        let name = ClipExporter.fileName(stem: "Sample", range: range, fileExtension: "mp4")
        #expect(name == "Sample 00-01-05 to 00-02-10.mp4")

        let first = ClipExporter.availableURL(in: dir, name: name)
        #expect(first.lastPathComponent == name)
        try Data("one".utf8).write(to: first)

        let second = ClipExporter.availableURL(in: dir, name: name)
        #expect(second.lastPathComponent == "Sample 00-01-05 to 00-02-10 2.mp4")
    }

    @Test func exportsLosslessClipFromMP4Fixture() async throws {
        let source = try Fixture.syncH264.url()
        let outDir = FileManager.default.temporaryDirectory.appending(path: "reel-clip-out-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: outDir) }

        let env = ReelEnvironment(["REEL_HOME": outDir.path(percentEncoded: false)])
        let output = try await ClipExporter.exportToDirectory(
            source: source,
            range: MediaTime(seconds: 1.0)...MediaTime(seconds: 3.0),
            directory: env.clipsDirectory
        )

        let attrs = try FileManager.default.attributesOfItem(atPath: output.path(percentEncoded: false))
        let bytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        #expect(bytes > 0)

        let probe = try MediaSource(url: output)
        #expect(probe.videoStreamIndex != nil)
        let duration = probe.duration?.seconds ?? 0
        #expect(duration >= 1.5 && duration <= 3.0)
    }

    @Test func protectsDirectoriesSourceAndExistingDestinations() async throws {
        let source = try Fixture.syncH264.url()
        let workDir = FileManager.default.temporaryDirectory.appending(path: "reel-clip-guard-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let copiedSource = workDir.appending(path: "source.mp4")
        try FileManager.default.copyItem(at: source, to: copiedSource)

        await #expect(throws: ClipExportError.invalidDestination("destination cannot be a directory")) {
            _ = try await ClipExporter.export(
                source: copiedSource,
                range: MediaTime(seconds: 0.5)...MediaTime(seconds: 1.5),
                to: workDir
            )
        }

        await #expect(throws: ClipExportError.invalidDestination("destination cannot be the source file")) {
            _ = try await ClipExporter.export(
                source: copiedSource,
                range: MediaTime(seconds: 0.5)...MediaTime(seconds: 1.5),
                to: copiedSource,
                overwrite: true
            )
        }

        await #expect(throws: ClipExportError.unsupportedFormat("mkv")) {
            _ = try await ClipExporter.export(
                source: copiedSource,
                range: MediaTime(seconds: 0.5)...MediaTime(seconds: 1.5),
                to: workDir.appending(path: "clip.mkv")
            )
        }

        let existing = workDir.appending(path: "existing.mp4")
        try Data("keep".utf8).write(to: existing)
        await #expect(throws: ClipExportError.destinationExists(existing.path(percentEncoded: false))) {
            _ = try await ClipExporter.export(
                source: copiedSource,
                range: MediaTime(seconds: 0.5)...MediaTime(seconds: 1.5),
                to: existing
            )
        }
        #expect((try? Data(contentsOf: existing)) == Data("keep".utf8))
    }

    @Test func rejectsInvalidRangeAndUnsupportedFormat() async throws {
        let source = try Fixture.syncH264.url()
        let outDir = FileManager.default.temporaryDirectory.appending(path: "reel-clip-err-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outDir) }

        await #expect(throws: ClipExportError.invalidRange) {
            _ = try await ClipExporter.export(
                source: source,
                range: MediaTime(seconds: 3.0)...MediaTime(seconds: 3.0),
                to: outDir.appending(path: "bad.mp4")
            )
        }

        await #expect(throws: ClipExportError.invalidRange) {
            _ = try await ClipExporter.export(
                source: source,
                range: MediaTime(seconds: -2.0)...MediaTime(seconds: 1.0),
                to: outDir.appending(path: "neg.mp4")
            )
        }

        await #expect(throws: ClipExportError.invalidRange) {
            _ = try await ClipExporter.export(
                source: source,
                range: MediaTime(seconds: 100.0)...MediaTime(seconds: 110.0),
                to: outDir.appending(path: "oob.mp4")
            )
        }

        let mkv = try Fixture.hevc10.url()
        await #expect(throws: ClipExportError.unsupportedFormat("mkv")) {
            _ = try await ClipExporter.export(
                source: mkv,
                range: MediaTime(seconds: 0.5)...MediaTime(seconds: 1.5),
                to: outDir.appending(path: "fail.mkv"),
                overwrite: true
            )
        }

        let preserved = outDir.appending(path: "existing.mp4")
        try Data("keep-on-fail".utf8).write(to: preserved)
        await #expect(throws: (any Error).self) {
            _ = try await ClipExporter.export(
                source: mkv,
                range: MediaTime(seconds: 0.5)...MediaTime(seconds: 1.5),
                to: preserved,
                overwrite: true
            )
        }
        #expect((try? Data(contentsOf: preserved)) == Data("keep-on-fail".utf8))
    }
}
