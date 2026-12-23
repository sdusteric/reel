import AppKit
import ReelCore
import SwiftUI

/// The panels that open above the controller (design 9.7). One at a time.
nonisolated public enum ControllerPanel: Hashable, Sendable {
    case subtitles, audio, speed
}

/// Keys a panel handles while it is open: Up and Down move, Return chooses, Esc closes. The app's
/// key handler forwards them, since the content view holds first responder.
nonisolated public enum PanelKey: Sendable {
    case up, down, confirm, escape
}

/// Loading/results state of the inline online subtitle finder inside the Subtitles panel.
nonisolated public enum OnlineSubtitleState: Equatable, Sendable {
    case idle
    case searching
    case results([OnlineSubtitleResult])
    case failed(String)
}

extension EnvironmentValues {
    @Entry var reelShot = false
}

enum PanelMetrics {
    static let trackWidth: CGFloat = 320
    static let speedWidth: CGFloat = 280
    static let padding: CGFloat = 6
    static let cornerRadius: CGFloat = 16
    static let rowRadius: CGFloat = 10
    static let rowHeight: CGFloat = 30
    static let twoLineRowHeight: CGFloat = 42
    static let checkColumn: CGFloat = 22
    /// Row insets (mockup `.prow`: 5 10 5 6) and the gap after the check column, so labels sit
    /// 40 pt in from the panel edge, under the header's 16 pt inset plus the check column.
    static let rowLeading: CGFloat = 6
    static let rowTrailing: CGFloat = 10
    static let rowVertical: CGFloat = 5
    static let checkGap: CGFloat = 6
    /// Where row labels start inside the panel padding.
    static var labelInset: CGFloat { rowLeading + checkColumn + checkGap }
    static let separatorMargin: CGFloat = 5
    static let stepperFill = 0.08
    static let stepperDivider = 0.15
    static let stepperGlyph = 0.8
    static let actionIconSize: CGFloat = 14
    static let actionIconOpacity = 0.6
    /// More tracks than this and the list scrolls.
    static let scrollThreshold = 9
    static let maximumHeightFraction: CGFloat = 0.6
    /// Header, separators and the footer rows, subtracted from the 60% budget for the list.
    static let fixedHeight: CGFloat = 190

    static func width(for panel: ControllerPanel) -> CGFloat {
        panel == .speed ? speedWidth : trackWidth
    }

    /// The scrolling list's height: its rows, or what is left of 60% of the window.
    static func listHeight(rows: [TrackRow], windowHeight: CGFloat) -> CGFloat {
        let content = rows.reduce(CGFloat(0)) { $0 + ($1.detail == nil ? rowHeight : twoLineRowHeight) }
        let budget = max(120, windowHeight * maximumHeightFraction - fixedHeight)
        return min(content, budget)
    }
}

/// One row of the subtitle or audio panel and of the matching menu.
struct TrackRow: Identifiable, Equatable {
    enum Choice: Equatable {
        case subtitle(SubtitleSelection)
        case audio(Int)
    }

    var id: String
    var title: String
    var detail: String?
    var tag: String?
    var isSelected: Bool
    var isEnabled = true
    var choice: Choice

    var height: CGFloat { detail == nil ? PanelMetrics.rowHeight : PanelMetrics.twoLineRowHeight }
}

/// Labels and selection for the panels, from the engine's `TrackState`.
enum TrackPanelContent {
    /// Off first, then the embedded tracks in container order, then external files.
    static func subtitleRows(_ tracks: TrackState?) -> [TrackRow] {
        guard let tracks, !tracks.subtitles.isEmpty else { return [] }
        var rows = [TrackRow(
            id: "subtitle-off",
            title: "Off",
            isSelected: tracks.selectedSubtitle == .off,
            choice: .subtitle(.off)
        )]
        for (offset, track) in tracks.subtitles.enumerated() {
            let label = track.label(ordinal: offset + 1)
            let selection = SubtitleSelection(track.id)
            rows.append(TrackRow(
                id: "subtitle-\(track.id)",
                title: label.title,
                detail: label.detail,
                tag: label.tag,
                isSelected: tracks.selectedSubtitle == selection,
                isEnabled: track.isSupported,
                choice: .subtitle(selection)
            ))
        }
        return rows
    }

    /// `failures` lists audio tracks whose decoder would not open: they show their reason and
    /// cannot be chosen (as subtitles do, 8.7 and 9.14).
    static func audioRows(_ tracks: TrackState?, failures: [Int: String] = [:]) -> [TrackRow] {
        guard let tracks else { return [] }
        return tracks.audio.enumerated().map { offset, track in
            let label = track.label(ordinal: offset + 1)
            let reason = failures[track.streamIndex]
            return TrackRow(
                id: "audio-\(track.streamIndex)",
                title: label.title,
                detail: reason ?? label.detail,
                tag: label.tag,
                isSelected: tracks.selectedAudio == track.streamIndex,
                isEnabled: reason == nil,
                choice: .audio(track.streamIndex)
            )
        }
    }

    /// "7 tracks", "1 track".
    static func countText(_ count: Int) -> String {
        "\(count) \(count == 1 ? "track" : "tracks")"
    }

    /// The first line of a track's label for the OSD and VoiceOver: "Chinese (Simplified), ASS".
    static func shortName(_ label: TrackLabel) -> String {
        "\(label.title), \(label.tag)"
    }
}

/// Chooses the view for the open panel.
struct PanelHost: View {
    let model: PlayerModel
    let panel: ControllerPanel
    let windowHeight: CGFloat

    var body: some View {
        switch panel {
        case .subtitles:
            if model.onlineSubtitlesOpen {
                OnlineSubtitlePanelView(model: model, windowHeight: windowHeight)
            } else {
                TrackPanelView(model: model, panel: panel, windowHeight: windowHeight)
            }
        case .audio:
            TrackPanelView(model: model, panel: panel, windowHeight: windowHeight)
        case .speed:
            SpeedPanelView(model: model)
        }
    }
}

/// The subtitle and audio panels: a header with the track count, the rows, steppers and, for
/// subtitles, Add Subtitle File (design 9.7, mockups png/02, 03 and 18).
struct TrackPanelView: View {
    let model: PlayerModel
    let panel: ControllerPanel
    let windowHeight: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    private var isSubtitles: Bool { panel == .subtitles }
    private var rows: [TrackRow] { model.panelRows }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelHeader(
                title: isSubtitles ? "Subtitles" : "Audio",
                count: trackCount > 0 ? TrackPanelContent.countText(trackCount) : nil
            )
            if rows.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text(isSubtitles ? "No subtitles in this file or next to it." : "No audio tracks in this file.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(ChromeStyle.secondaryText(colorScheme))
                    if isSubtitles {
                        Text("Drop an .srt, .ass, or .vtt file onto the video, or add one below.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(ChromeStyle.secondaryText(colorScheme).opacity(0.82))
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
                .padding(.top, 2)
                .padding(.bottom, 10)
            } else {
                list
            }
            if isSubtitles {
                if !rows.isEmpty {
                    PanelSeparator()
                    PanelStepperRow(
                        label: "Delay",
                        value: SubtitleStyle.delayText(model.subtitleDelay),
                        minus: { model.stepSubtitleDelay(by: -$0) },
                        plus: { model.stepSubtitleDelay(by: $0) }
                    )
                    PanelStepperRow(
                        label: "Size",
                        value: model.subtitleStyle.sizeLabel,
                        minus: { _ in model.stepSubtitleSize(by: -1) },
                        plus: { _ in model.stepSubtitleSize(by: 1) }
                    )
                }
                PanelSeparator()
                if model.canSearchSubtitlesOnline {
                    PanelActionRow(symbol: "magnifyingglass", title: "Find Subtitles Online\u{2026}") {
                        model.openOnlineSubtitles()
                    }
                }
                PanelActionRow(symbol: "doc.badge.plus", title: "Add Subtitle File\u{2026}") {
                    model.addSubtitleFile()
                }
            } else if !rows.isEmpty {
                PanelSeparator()
                PanelStepperRow(
                    label: "Delay",
                    value: SubtitleStyle.delayText(model.audioDelay),
                    minus: { model.stepAudioDelay(by: -$0) },
                    plus: { model.stepAudioDelay(by: $0) }
                )
            }
        }
        .padding(PanelMetrics.padding)
        .frame(width: PanelMetrics.trackWidth)
        .continuousSurface(radius: PanelMetrics.cornerRadius)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isSubtitles ? "Subtitles" : "Audio")
    }

    private var trackCount: Int {
        isSubtitles ? model.tracks?.subtitles.count ?? 0 : model.tracks?.audio.count ?? 0
    }

    @ViewBuilder
    private var list: some View {
        if rows.count > PanelMetrics.scrollThreshold {
            ScrollViewReader { proxy in
                ScrollView {
                    rowStack
                }
                .frame(height: PanelMetrics.listHeight(rows: rows, windowHeight: windowHeight))
                .onAppear {
                    if let selected = rows.first(where: \.isSelected) {
                        proxy.scrollTo(selected.id, anchor: .center)
                    }
                }
            }
        } else {
            rowStack
        }
    }

    private var rowStack: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                TrackRowView(row: row, isHighlighted: model.panelHighlight == index) {
                    model.choose(row)
                }
                .id(row.id)
            }
        }
    }
}

struct PanelHeader: View {
    let title: String
    var count: String?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.9))
            Spacer(minLength: 8)
            if let count {
                Text(count)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(ChromeStyle.secondaryText(colorScheme))
            }
        }
        .padding(.top, 8)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }
}

struct PanelSeparator: View {
    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.1))
            .frame(height: 1)
            .padding(.horizontal, 10)
            .padding(.vertical, PanelMetrics.separatorMargin)
    }
}

/// One track row: check column, label, optional second line and a right-aligned format tag.
struct TrackRowView: View {
    let row: TrackRow
    let isHighlighted: Bool
    let action: () -> Void

    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                ZStack {
                    if row.isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.primary.opacity(0.85))
                    }
                }
                .frame(width: PanelMetrics.checkColumn)
                .padding(.trailing, PanelMetrics.checkGap)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(0.9))
                        .lineLimit(1)
                    if let detail = row.detail {
                        Text(detail)
                            .font(.system(size: 11.5))
                            .foregroundStyle(ChromeStyle.secondaryText(colorScheme))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                if let tag = row.tag {
                    FormatTag(text: tag)
                }
            }
            .padding(.leading, PanelMetrics.rowLeading)
            .padding(.trailing, PanelMetrics.rowTrailing)
            .padding(.vertical, PanelMetrics.rowVertical)
            .frame(maxWidth: .infinity, minHeight: row.height, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: PanelMetrics.rowRadius, style: .continuous)
                    .fill(Color.primary.opacity(0.1))
                    .opacity((hovering || isHighlighted) && row.isEnabled ? 1 : 0)
            )
            .contentShape(RoundedRectangle(cornerRadius: PanelMetrics.rowRadius, style: .continuous))
            .opacity(row.isEnabled ? 1 : 0.55)
        }
        .buttonStyle(.plain)
        .disabled(!row.isEnabled)
        .onHover { hovering = $0 }
        .help(row.isEnabled ? "" : (row.detail ?? "Not supported"))
        .accessibilityLabel(row.title)
        .accessibilityValue(row.isSelected ? "Selected" : "")
        .accessibilityAddTraits(row.isSelected ? .isSelected : [])
    }
}

/// A format tag: 10.5 pt semibold, +3% tracking, a 0.5 pt ring at 24%, radius 5.
struct FormatTag: View {
    let text: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .tracking(0.3)
            .foregroundStyle(ChromeStyle.tagText(colorScheme))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.24), lineWidth: 0.5)
            )
    }
}

/// A label, a value and a minus and plus stepper (60 x 26, two 30 pt cells). Alt-click steps by
/// 0.5 s for delays.
struct PanelStepperRow: View {
    let label: String
    let value: String
    var altScale: Double = 5
    /// Space before the label. Track panels leave room for the check column; the speed panel has none.
    var labelIndent: CGFloat = PanelMetrics.checkColumn + PanelMetrics.checkGap
    /// Called with the step multiplier: 1, or `altScale` with Option held.
    let minus: (Double) -> Void
    let plus: (Double) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 0) {
            Text(label)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.9))
                .padding(.leading, labelIndent)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 13, weight: .medium).monospacedDigit())
                .foregroundStyle(Color.primary.opacity(0.85))
                .padding(.trailing, 8)
            PanelStepper(
                decrement: { minus(NSEvent.modifierFlags.contains(.option) ? altScale : 1) },
                increment: { plus(NSEvent.modifierFlags.contains(.option) ? altScale : 1) }
            )
        }
        .padding(.leading, PanelMetrics.rowLeading)
        .padding(.trailing, PanelMetrics.rowTrailing)
        .frame(minHeight: 34)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }
}

struct PanelStepper: View {
    let decrement: () -> Void
    let increment: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            StepperCell(symbol: "minus", label: "Decrease", action: decrement)
            Rectangle().fill(Color.primary.opacity(PanelMetrics.stepperDivider)).frame(width: 0.5, height: 26)
            StepperCell(symbol: "plus", label: "Increase", action: increment)
        }
        .frame(width: 60, height: 26)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(PanelMetrics.stepperFill)))
    }
}

private struct StepperCell: View {
    let symbol: String
    let label: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(PanelMetrics.stepperGlyph))
                .frame(width: 29.75, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressFillStyle(hovering: hovering))
        .onHover { hovering = $0 }
        .accessibilityLabel(label)
    }
}

/// A full-width row with an icon, like Add Subtitle File.
struct PanelActionRow: View {
    let symbol: String
    let title: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                Image(systemName: symbol)
                    .font(.system(size: PanelMetrics.actionIconSize, weight: .regular))
                    .foregroundStyle(Color.primary.opacity(PanelMetrics.actionIconOpacity))
                    .frame(width: PanelMetrics.checkColumn)
                    .padding(.trailing, PanelMetrics.checkGap)
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.9))
                Spacer(minLength: 0)
            }
            .padding(.leading, PanelMetrics.rowLeading)
            .padding(.trailing, PanelMetrics.rowTrailing)
            .frame(maxWidth: .infinity, minHeight: PanelMetrics.rowHeight, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: PanelMetrics.rowRadius, style: .continuous)
                    .fill(Color.primary.opacity(0.1))
                    .opacity(hovering ? 1 : 0)
            )
            .contentShape(RoundedRectangle(cornerRadius: PanelMetrics.rowRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
    }
}

/// Inline online subtitle finder inside the Subtitles popover: pre-filled query, language filter
/// pills, and one-click download saved right next to the video.
struct OnlineSubtitlePanelView: View {
    @Bindable var model: PlayerModel
    let windowHeight: CGFloat
    @FocusState private var queryFocused: Bool
    @State private var backHover = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.reelShot) private var reelShot

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            searchField
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
            if model.onlineSubtitleLanguages.count > 1 {
                languageBar
                    .padding(.bottom, 4)
            }
            PanelSeparator()
            content
            if let downloadError = model.onlineSubtitleDownloadError {
                PanelSeparator()
                Text(downloadError)
                    .font(.system(size: 11.5))
                    .foregroundStyle(ChromeStyle.secondaryText(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            }
        }
        .padding(PanelMetrics.padding)
        .frame(width: PanelMetrics.trackWidth)
        .continuousSurface(radius: PanelMetrics.cornerRadius)
        .onAppear {
            if !reelShot { queryFocused = true }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Find Subtitles Online")
    }

    private var header: some View {
        HStack(spacing: 4) {
            Button {
                model.closeOnlineSubtitles()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.85))
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(backHover ? 0.1 : 0))
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { backHover = $0 }
            .help("Back to Subtitles")
            .accessibilityLabel("Back to Subtitles")

            Text("Find Subtitles")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.9))

            Spacer(minLength: 8)

            if let countLabel {
                Text(countLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(ChromeStyle.secondaryText(colorScheme))
            }
        }
        .padding(.top, 6)
        .padding(.leading, 6)
        .padding(.trailing, 10)
        .padding(.bottom, 6)
    }

    private var countLabel: String? {
        guard case .results = model.onlineSubtitleState else { return nil }
        let count = model.filteredOnlineSubtitles.count
        guard count > 0 else { return nil }
        return count >= OnlineSubtitles.maxDisplayedResults ? "First \(count)" : "\(count) found"
    }

    private var searchField: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(ChromeStyle.secondaryText(colorScheme))
                if reelShot {
                    Text(model.onlineSubtitleQuery.isEmpty ? "Movie or episode title" : model.onlineSubtitleQuery)
                        .font(.system(size: 12.5))
                        .foregroundStyle(model.onlineSubtitleQuery.isEmpty ? ChromeStyle.secondaryText(colorScheme) : Color.primary.opacity(0.9))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TextField("Movie or episode title", text: $model.onlineSubtitleQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .focused($queryFocused)
                        .onSubmit { model.searchOnlineSubtitles() }
                        .onExitCommand { model.closeOnlineSubtitles() }
                }
                if !model.onlineSubtitleQuery.isEmpty {
                    Button {
                        model.onlineSubtitleQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(ChromeStyle.secondaryText(colorScheme))
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.primary.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
            )
            Text("Sends title, file size and hash to OpenSubtitles and SubtitleCat.")
                .font(.system(size: 10.5))
                .foregroundStyle(ChromeStyle.secondaryText(colorScheme).opacity(0.85))
                .lineLimit(1)
                .padding(.horizontal, 2)
        }
    }

    @ViewBuilder
    private var languageBar: some View {
        let pills = HStack(spacing: 4) {
            LanguageFilterPill(
                title: "All",
                isSelected: model.onlineSubtitleLanguage == nil
            ) {
                model.setOnlineSubtitleLanguage(nil)
            }
            ForEach(model.onlineSubtitleLanguages, id: \.code) { lang in
                LanguageFilterPill(
                    title: lang.name,
                    isSelected: model.onlineSubtitleLanguage == lang.code
                ) {
                    model.setOnlineSubtitleLanguage(lang.code)
                }
            }
        }
        .padding(.horizontal, 8)
        if reelShot {
            pills.frame(maxWidth: .infinity, alignment: .leading).clipped()
        } else {
            ScrollView(.horizontal, showsIndicators: false) { pills }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.onlineSubtitleState {
        case .idle, .searching:
            HStack(spacing: 8) {
                if reelShot {
                    Image(systemName: "progress.indicator")
                        .font(.system(size: 12))
                        .foregroundStyle(ChromeStyle.secondaryText(colorScheme))
                } else {
                    ProgressView().controlSize(.small)
                }
                Text("Searching OpenSubtitles and SubtitleCat\u{2026}")
                    .font(.system(size: 12))
                    .foregroundStyle(ChromeStyle.secondaryText(colorScheme))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(ChromeStyle.secondaryText(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.top, 6)
                PanelActionRow(symbol: "arrow.clockwise", title: "Try Again") {
                    model.searchOnlineSubtitles()
                }
            }
        case .results:
            let items = model.filteredOnlineSubtitles
            if items.isEmpty {
                let isBlankQuery = model.onlineSubtitleQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                VStack(alignment: .leading, spacing: 3) {
                    Text(isBlankQuery ? "Type a title to search." : "No subtitles found.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(ChromeStyle.secondaryText(colorScheme))
                    if !isBlankQuery {
                        Text("Try a shorter title, then press Return.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(ChromeStyle.secondaryText(colorScheme).opacity(0.82))
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
            } else {
                let rows = VStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { item in
                        OnlineSubtitleRowView(
                            item: item,
                            isDownloading: model.downloadingSubtitleID == item.id,
                            isDisabled: model.downloadingSubtitleID != nil && model.downloadingSubtitleID != item.id
                        ) {
                            model.downloadOnlineSubtitle(item)
                        }
                    }
                }
                if items.count > 6 && !reelShot {
                    let rowEstimate: CGFloat = 46
                    let budget = max(160, windowHeight * 0.45)
                    let height = min(CGFloat(items.count) * rowEstimate, budget)
                    ScrollView { rows }
                        .frame(height: height)
                } else {
                    rows
                }
            }
        }
    }
}

private struct LanguageFilterPill: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Color.primary.opacity(0.92) : ChromeStyle.secondaryText(colorScheme))
                .lineLimit(1)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(isSelected ? 0.16 : 0.06))
                )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct OnlineSubtitleRowView: View {
    let item: OnlineSubtitleResult
    let isDownloading: Bool
    let isDisabled: Bool
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.reelShot) private var reelShot

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1.5) {
                    HStack(spacing: 5) {
                        Text(item.title)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Color.primary.opacity(0.9))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if item.isExactMatch {
                            Text("Matches this file")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Color.primary.opacity(0.82))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(Color.primary.opacity(0.12))
                                )
                                .fixedSize()
                        }
                    }
                    Text("\(item.languageName) \u{00B7} \(item.provider.displayName)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(ChromeStyle.secondaryText(colorScheme))
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                if isDownloading {
                    if reelShot {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 12))
                            .foregroundStyle(ChromeStyle.secondaryText(colorScheme))
                    } else {
                        ProgressView().controlSize(.small)
                    }
                } else {
                    FormatTag(text: item.formatTag)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: PanelMetrics.rowRadius, style: .continuous)
                    .fill(Color.primary.opacity(0.1))
                    .opacity(hovering && !isDisabled ? 1 : 0)
            )
            .contentShape(RoundedRectangle(cornerRadius: PanelMetrics.rowRadius, style: .continuous))
            .opacity(isDisabled ? 0.5 : 1)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovering = $0 }
        .help(item.title)
        .accessibilityLabel(
            "\(item.title), \(item.languageName), \(item.formatTag), \(item.provider.displayName)"
                + (item.isExactMatch ? ", matches this file" : "")
        )
    }
}
