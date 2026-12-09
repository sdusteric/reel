import AVFoundation
import CoreMedia
import Foundation
import ReelCore

public enum ClipExportError: Error, LocalizedError, Equatable, Sendable, CustomStringConvertible {
    case invalidRange
    case unsupportedFormat(String)
    case destinationExists(String)
    case invalidDestination(String)
    case exportFailed(String)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .invalidRange:
            return "Clip range must start at or after 0 and end after start."
        case .unsupportedFormat(let ext):
            let name = ext.isEmpty ? "unknown container" : ".\(ext)"
            return "Lossless clip export does not support \(name)."
        case .destinationExists(let path):
            return "Destination already exists: \(path) (pass --force to overwrite)."
        case .invalidDestination(let reason):
            return "Invalid destination: \(reason)"
        case .exportFailed(let reason):
            return "Clip export failed: \(reason)"
        }
    }
}

/// Lossless passthrough exporter for an A-B loop segment using AVAssetExportSession.
public enum ClipExporter {
    public static func fileName(stem: String, range: ClosedRange<MediaTime>, fileExtension: String) -> String {
        "\(stem) \(clock(range.lowerBound)) to \(clock(range.upperBound)).\(fileExtension)"
    }

    public static func availableURL(in directory: URL, name: String) -> URL {
        Screenshot.availableURL(in: directory, name: name)
    }

    public static func outputFileType(for url: URL) -> AVFileType? {
        switch url.pathExtension.lowercased() {
        case "mp4": return .mp4
        case "mov": return .mov
        case "m4v": return .m4v
        case "m4a": return .m4a
        default: return nil
        }
    }

    public static func export(
        source: URL,
        range: ClosedRange<MediaTime>,
        to destination: URL,
        overwrite: Bool = false
    ) async throws -> URL {
        guard range.lowerBound >= .zero,
              range.upperBound > range.lowerBound else {
            throw ClipExportError.invalidRange
        }

        let startTime = CMTime(value: range.lowerBound.microseconds, timescale: 1_000_000)
        let endTime = CMTime(value: range.upperBound.microseconds, timescale: 1_000_000)
        guard CMTimeCompare(endTime, startTime) > 0 else {
            throw ClipExportError.invalidRange
        }

        let sourceExt = source.pathExtension
        let destExt = destination.pathExtension
        let effectiveExt = destExt.isEmpty ? sourceExt : destExt
        guard let targetType = outputFileType(for: destination) ?? (destExt.isEmpty ? outputFileType(for: source) : nil) else {
            throw ClipExportError.unsupportedFormat(effectiveExt)
        }

        let resolvedSource = source.standardizedFileURL.resolvingSymlinksInPath()
        let resolvedDest = destination.standardizedFileURL.resolvingSymlinksInPath()
        if resolvedDest == resolvedSource {
            throw ClipExportError.invalidDestination("destination cannot be the source file")
        }

        let fileManager = FileManager.default
        let destPath = destination.path(percentEncoded: false)
        var isDirectory: ObjCBool = false
        if destination.hasDirectoryPath {
            throw ClipExportError.invalidDestination("destination cannot be a directory")
        }
        let existsBefore = fileManager.fileExists(atPath: destPath, isDirectory: &isDirectory)
        if existsBefore {
            if isDirectory.boolValue {
                throw ClipExportError.invalidDestination("destination cannot be a directory")
            }
            if !overwrite {
                throw ClipExportError.destinationExists(destPath)
            }
        }

        let asset = AVURLAsset(url: source)
        let assetDuration = (try? await asset.load(.duration)) ?? .invalid
        if assetDuration.isNumeric, assetDuration.seconds > 0, CMTimeCompare(startTime, assetDuration) >= 0 {
            throw ClipExportError.invalidRange
        }
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw ClipExportError.unsupportedFormat(effectiveExt)
        }
        let compatible = await session.compatibleFileTypes
        guard compatible.contains(targetType) else {
            throw ClipExportError.unsupportedFormat(effectiveExt)
        }

        let directory = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let stagingExt = effectiveExt.isEmpty ? "mp4" : effectiveExt
        let stagingURL = directory.appending(
            path: ".clip-\(UUID().uuidString).\(stagingExt)",
            directoryHint: .notDirectory
        )
        session.timeRange = CMTimeRange(start: startTime, end: endTime)

        do {
            try await session.export(to: stagingURL, as: targetType)
            try Task.checkCancellation()
            if overwrite, fileManager.fileExists(atPath: destPath) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: stagingURL)
            } else {
                try fileManager.moveItem(at: stagingURL, to: destination)
            }
        } catch let error as CancellationError {
            try? fileManager.removeItem(at: stagingURL)
            throw error
        } catch let error as ClipExportError {
            try? fileManager.removeItem(at: stagingURL)
            throw error
        } catch {
            try? fileManager.removeItem(at: stagingURL)
            throw ClipExportError.exportFailed(error.localizedDescription)
        }
        return destination
    }

    public static func exportToDirectory(source: URL, range: ClosedRange<MediaTime>, directory: URL) async throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stem = source.deletingPathExtension().lastPathComponent
        let ext = source.pathExtension.lowercased()
        let name = fileName(stem: stem, range: range, fileExtension: ext.isEmpty ? "mp4" : ext)
        let destination = availableURL(in: directory, name: name)
        return try await export(source: source, range: range, to: destination, overwrite: false)
    }

    private static func clock(_ position: MediaTime) -> String {
        let raw = position.seconds.isFinite ? position.seconds : 0
        let total = min(max(0, Int(raw.rounded(.down))), 359_999)
        return String(format: "%02d-%02d-%02d", total / 3_600, total / 60 % 60, total % 60)
    }
}
