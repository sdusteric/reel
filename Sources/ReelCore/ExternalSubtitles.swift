import Foundation

/// A subtitle file found next to a video (design section 8.1).
public struct ExternalSubtitle: Sendable, Hashable {
    public var url: URL
    public var format: SubtitleFormat
    /// The first language token, as written ("zh-Hans", "chs", "en").
    public var language: String?
    /// Further language tokens of a bilingual file ("cht&eng" gives "cht" then "eng").
    public var extraLanguages: [String]
    public var isForced: Bool
    public var isHearingImpaired: Bool
    public var isDefault: Bool
    /// Why the file is listed but cannot be shown in M2 (VobSub, .sup).
    public var unsupportedReason: String?

    public init(
        url: URL,
        format: SubtitleFormat,
        language: String? = nil,
        extraLanguages: [String] = [],
        isForced: Bool = false,
        isHearingImpaired: Bool = false,
        isDefault: Bool = false,
        unsupportedReason: String? = nil
    ) {
        self.url = url
        self.format = format
        self.language = language
        self.extraLanguages = extraLanguages
        self.isForced = isForced
        self.isHearingImpaired = isHearingImpaired
        self.isDefault = isDefault
        self.unsupportedReason = unsupportedReason
    }

    public var isSupported: Bool { unsupportedReason == nil }

    /// The menu track for this file. Language tokens like `chs` become `zh-Hans`.
    public var track: SubtitleTrack {
        SubtitleTrack(
            id: .external(url),
            language: language.flatMap(LanguageTag.init)?.description ?? language,
            format: format,
            isDefault: isDefault,
            isForced: isForced,
            isHearingImpaired: isHearingImpaired,
            unsupportedReason: unsupportedReason
        )
    }
}

/// Sidecar discovery: the video's folder plus `Subs/` and `Subtitles/` one level down, files
/// whose name starts with the video's stem (case-insensitive) followed by a dot.
public enum ExternalSubtitles {
    public static let supportedExtensions: Set<String> = ["srt", "ass", "ssa", "vtt"]
    public static let subfolderNames: Set<String> = ["subs", "subtitles"]
    static let vobSubReason = "VobSub files are not supported yet"
    static let supReason = "PGS .sup files are not supported yet"

    /// Folders to list for `video`. Callers list each one (non-recursively) and pass every file
    /// to `discover`. Only folders inside the user's chosen file's folder are touched.
    public static func searchFolders(for video: URL) -> [URL] {
        let folder = video.deletingLastPathComponent()
        return [folder] + ["Subs", "Subtitles", "subs", "subtitles"].map {
            folder.appending(path: $0, directoryHint: .isDirectory)
        }
    }

    /// Lists the search folders with `fileManager` and runs `discover`. Also checks
    /// `Subs/<stem>/` and `Subtitles/<stem>/` (case-insensitive) for per-video subtitle packs.
    /// Missing folders are skipped.
    public static func scan(for video: URL, fileManager: FileManager = .default) -> [ExternalSubtitle] {
        let stem = video.deletingPathExtension().lastPathComponent.lowercased()
        var seen = Set<String>()
        var files: [URL] = []
        for folder in searchFolders(for: video) {
            let folderPath = folder.path(percentEncoded: false)
            guard let names = try? fileManager.contentsOfDirectory(atPath: folderPath) else { continue }
            // Deduplicate only existing folders by (device, inode) so case-insensitive APFS does
            // not scan "Subs" and "subs" twice, while case-sensitive volumes scan both.
            let key: String
            if let attrs = try? fileManager.attributesOfItem(atPath: folderPath),
               let dev = attrs[.systemNumber] as? NSNumber,
               let ino = attrs[.systemFileNumber] as? NSNumber {
                key = "\(dev.uint64Value):\(ino.uint64Value)"
            } else {
                key = folder.standardizedFileURL.path(percentEncoded: false)
            }
            guard seen.insert(key).inserted else { continue }
            let isSubFolder = subfolderNames.contains(folder.lastPathComponent.lowercased())
            for name in names {
                let entry = folder.appending(path: name, directoryHint: .notDirectory)
                if isSubFolder, name.lowercased() == stem {
                    var isDir: ObjCBool = false
                    let nestedPath = entry.path(percentEncoded: false)
                    if fileManager.fileExists(atPath: nestedPath, isDirectory: &isDir), isDir.boolValue,
                       let nestedNames = try? fileManager.contentsOfDirectory(atPath: nestedPath) {
                        files += nestedNames.map { entry.appending(path: $0, directoryHint: .notDirectory) }
                        continue
                    }
                }
                files.append(entry)
            }
        }
        return discover(for: video, candidates: files)
    }

    /// The external subtitles for `video` among `candidates`, in a stable order: the video's
    /// folder first, then `Subs/` and `Subtitles/`, then `Subs/<stem>/` and `Subtitles/<stem>/`,
    /// each sorted by name.
    public static func discover(for video: URL, candidates: [URL]) -> [ExternalSubtitle] {
        let folder = video.deletingLastPathComponent().standardizedFileURL
        let folderPath = folder.path(percentEncoded: false)
        let stem = video.deletingPathExtension().lastPathComponent.lowercased()
        var byPath: [String: ExternalSubtitle] = [:]
        var order: [(depth: Int, name: String, key: String)] = []
        var siblingsByParent: [String: Set<String>] = [:]
        for candidate in candidates {
            let parentKey = candidate.deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false).lowercased()
            siblingsByParent[parentKey, default: []].insert(candidate.lastPathComponent.lowercased())
        }
        for candidate in candidates {
            let parent = candidate.deletingLastPathComponent().standardizedFileURL
            let parentPath = parent.path(percentEncoded: false)
            let grandParent = parent.deletingLastPathComponent().standardizedFileURL
            let depth: Int
            let matchStem: Bool
            if parentPath == folderPath {
                depth = 0
                matchStem = true
            } else if grandParent.path(percentEncoded: false) == folderPath,
                      subfolderNames.contains(parent.lastPathComponent.lowercased()) {
                depth = 1
                matchStem = true
            } else if grandParent.deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false) == folderPath,
                      subfolderNames.contains(grandParent.lastPathComponent.lowercased()),
                      parent.lastPathComponent.lowercased() == stem {
                depth = 2
                matchStem = false
            } else {
                continue
            }
            let name = candidate.lastPathComponent
            let siblings = siblingsByParent[parentPath.lowercased()] ?? []
            guard !name.hasPrefix("."),
                  let subtitle = parse(name: name, url: candidate, stem: stem, matchStem: matchStem, siblings: siblings) else {
                continue
            }
            let key = candidate.standardizedFileURL.path(percentEncoded: false)
            guard byPath[key] == nil else { continue }
            byPath[key] = subtitle
            order.append((depth, name, key))
        }
        return order
            .sorted { ($0.depth, $0.name.lowercased()) < ($1.depth, $1.name.lowercased()) }
            .compactMap { byPath[$0.key] }
    }

    /// Parses one file name, or nil when it does not belong to `stem`. When `matchStem` is false
    /// (a file inside `Subs/<stem>/`), any supported subtitle file matches and language/flag tokens
    /// are parsed from its full base name.
    static func parse(
        name: String,
        url: URL,
        stem: String,
        matchStem: Bool = true,
        siblings: Set<String>
    ) -> ExternalSubtitle? {
        let ext = (name as NSString).pathExtension.lowercased()
        let base = (name as NSString).deletingPathExtension
        let lowerBase = base.lowercased()
        if matchStem {
            guard lowerBase == stem || lowerBase.hasPrefix(stem + ".") else { return nil }
        }
        let format: SubtitleFormat
        var reason: String?
        switch ext {
        case _ where supportedExtensions.contains(ext):
            guard let parsed = SubtitleFormat(fileExtension: ext) else { return nil }
            format = parsed
        case "idx":
            format = .vobsub
            reason = vobSubReason
        case "sub":
            // A .sub without a sibling .idx is MicroDVD text, which Reel does not read; skip it.
            // With an .idx, the .idx stands for the pair.
            return nil
        case "sup":
            format = .sup
            reason = supReason
        default:
            return nil
        }
        if ext == "idx", !siblings.contains((base + ".sub").lowercased()) { return nil }
        let rest: Substring = matchStem ? base.dropFirst(stem.count) : Substring(base)
        let tokens: [String] = matchStem
            ? rest.split(separator: ".").map(String.init)
            : nestedTokens(from: rest)
        var subtitle = ExternalSubtitle(url: url, format: format, unsupportedReason: reason)
        var languages: [String] = []
        var chineseScriptHint: String?
        var maybeHindi = false
        for token in tokens {
            let lower = token.lowercased()
            switch lower {
            case "forced": subtitle.isForced = true
            case "sdh", "cc": subtitle.isHearingImpaired = true
            case "hi":
                subtitle.isHearingImpaired = true
                maybeHindi = true
            case "default": subtitle.isDefault = true
            case "simplified", "hans":
                chineseScriptHint = "zh-Hans"
            case "traditional", "hant":
                chineseScriptHint = "zh-Hant"
            default:
                for part in token.split(whereSeparator: { $0 == "&" || $0 == "+" || $0 == "," }).map(String.init) {
                    if LanguageTag(part) != nil {
                        languages.append(part)
                    } else if let named = languageCodeForName(part) {
                        languages.append(named)
                    }
                }
            }
        }
        // "movie.hi.srt" with no other language is Hindi; "movie.en.hi.srt" is hearing impaired.
        if maybeHindi, languages.isEmpty {
            languages = ["hi"]
            subtitle.isHearingImpaired = false
        }
        if let scriptHint = chineseScriptHint,
           let first = languages.first,
           LanguageTag(first)?.isChinese == true,
           LanguageTag(first)?.chineseScript == nil {
            languages[0] = scriptHint
        }
        subtitle.language = languages.first
        subtitle.extraLanguages = Array(languages.dropFirst())
        return subtitle
    }

    private static func nestedTokens(from base: Substring) -> [String] {
        // Keep hyphenated BCP-47 tags (`zh-TW`, `pt-BR`, `zh-Hans`) intact when valid; otherwise
        // split on `-` too so `English-SDH` and `Chinese-Simplified` parse cleanly.
        let primary = base.split(whereSeparator: { [".", "_", " ", "(", ")", "[", "]"].contains($0) }).map(String.init)
        var out: [String] = []
        var index = 0
        while index < primary.count {
            let token = primary[index]
            if index + 1 < primary.count {
                let joined = "\(token)_\(primary[index + 1])"
                if LanguageTag(joined) != nil {
                    out.append(joined)
                    index += 2
                    continue
                }
            }
            if LanguageTag(token) != nil {
                out.append(token)
            } else {
                out.append(contentsOf: token.split(separator: "-").map(String.init))
            }
            index += 1
        }
        return out
    }

    private static let namedLanguages: [String: String] = [
        "english": "en", "chinese": "zh", "mandarin": "cmn", "cantonese": "yue",
        "japanese": "ja", "korean": "ko", "spanish": "es", "french": "fr",
        "german": "de", "italian": "it", "portuguese": "pt", "russian": "ru",
        "arabic": "ar", "hindi": "hi", "dutch": "nl", "polish": "pl",
        "turkish": "tr", "vietnamese": "vi", "thai": "th", "indonesian": "id",
        "swedish": "sv", "norwegian": "no", "danish": "da", "finnish": "fi",
        "czech": "cs", "hungarian": "hu", "romanian": "ro", "greek": "el",
        "hebrew": "he", "ukrainian": "uk", "malay": "ms",
    ]

    private static func languageCodeForName(_ token: String) -> String? {
        namedLanguages[token.lowercased()]
    }
}
