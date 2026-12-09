import Foundation
import ReelCore
import ReelEngine

/// `reelctl clip <file> --from <s> --to <s> [--out path] [--json]`
enum ClipCommand {
    struct Report: Encodable {
        var source: String
        var output: String
        var startSeconds: Double
        var endSeconds: Double
        var bytes: Int64
    }

    private static let maxSeconds = 1e11

    static func run(_ arguments: CommandArguments) async throws -> Int32 {
        let allowedFlags: Set<String> = ["--force", "--json"]
        if let unknown = arguments.flags.first(where: { !allowedFlags.contains($0) }) {
            throw UsageError("unknown option: \(unknown)")
        }
        let allowedOptions: Set<String> = ["--from", "--to", "--out"]
        if let unknown = arguments.options.keys.first(where: { !allowedOptions.contains($0) }) {
            throw UsageError("unknown option: \(unknown)")
        }
        guard arguments.positional.count == 1 else {
            throw UsageError("clip takes exactly one input file")
        }
        let source = try arguments.file()
        guard let fromText = arguments.options["--from"],
              let fromSeconds = Double(fromText),
              fromSeconds.isFinite,
              fromSeconds >= 0,
              fromSeconds <= maxSeconds else {
            throw UsageError("--from needs a finite non-negative number of seconds")
        }
        guard let toText = arguments.options["--to"],
              let toSeconds = Double(toText),
              toSeconds.isFinite,
              toSeconds > fromSeconds,
              toSeconds <= maxSeconds else {
            throw UsageError("--to needs a finite number of seconds greater than --from")
        }

        let range = MediaTime(seconds: fromSeconds)...MediaTime(seconds: toSeconds)
        let output: URL
        if let outPath = arguments.options["--out"] {
            output = try await ClipExporter.export(
                source: source,
                range: range,
                to: URL(filePath: outPath).standardizedFileURL,
                overwrite: arguments.flags.contains("--force")
            )
        } else {
            output = try await ClipExporter.exportToDirectory(
                source: source,
                range: range,
                directory: ReelEnvironment().clipsDirectory
            )
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: output.path(percentEncoded: false))
        let bytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let report = Report(
            source: source.path(percentEncoded: false),
            output: output.path(percentEncoded: false),
            startSeconds: fromSeconds,
            endSeconds: toSeconds,
            bytes: bytes
        )

        if arguments.json {
            try printJSON(report)
        } else {
            print("\(report.output) (\(report.bytes) bytes)")
        }
        return 0
    }
}
