import SwiftUI

// Pieces the iPhone and Mac apps both show.

struct SyncIndicator: View {
    enum State: Equatable {
        case draft, notSynced, pending(Int?), checking, sending, downloading, synced, error

        init(status: SyncEngine.Status) {
            switch status.phase {
            case .checking: self = .checking
            case .sending: self = .sending
            case .pulling, .downloading: self = .downloading
            case .idle:
                if status.lastError != nil { self = .error }
                else if status.pending > 0 { self = .pending(status.pending) }
                else if let left = status.media?.remaining, left > 0 { self = .pending(left) }
                else { self = status.lastSuccess == nil ? .notSynced : .synced }
            }
        }

        // A sync pass can be busy with other captures. Only show pending work
        // on this note until its own writing and photos have been received.
        static func note(_ note: Capture?, photos: [Attachment], status: SyncEngine.Status) -> Self {
            guard let note else { return .draft }
            guard note.needsSync || photos.contains(where: { !$0.uploaded || $0.needsPreview }) else {
                return .synced
            }
            if status.phase == .sending(captureID: note.id) { return .sending }
            if status.running { return .pending(nil) }
            return status.lastError == nil ? .pending(nil) : .error
        }

        var label: String {
            switch self {
            case .draft: "DRAFT"
            case .notSynced: "NOT SYNCED"
            case .pending(let count): count.map { "\($0) PENDING" } ?? "SAVED LOCALLY"
            case .checking: "CHECKING"
            case .downloading: "DOWNLOADING"
            case .sending: "SENDING"
            case .synced: "SYNCED"
            case .error: "SYNC ERROR"
            }
        }
    }

    private let state: State
    private let compact: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(status: SyncEngine.Status) {
        state = State(status: status)
        compact = false
    }

    init(mark state: State) {
        self.state = state
        compact = true
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            HStack(spacing: 6) {
                if compact {
                    mark.frame(width: 11, height: 10).help(state.label)
                } else {
                    mark.frame(width: 11, height: 10)
                    Text(state.label).label().lineLimit(1).minimumScaleFactor(0.8)
                        .foregroundStyle(state == .error ? Theme.fg : Theme.muted)
                }
            }
            .id(state.label)
            .transition(.opacity)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: state)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.label)
    }

    @ViewBuilder private var mark: some View {
        switch state {
        case .error:
            square(Theme.pink)
        case .checking, .sending, .downloading:
            TimelineView(.periodic(from: .now, by: 0.25)) { ctx in
                let lit = Int(ctx.date.timeIntervalSinceReferenceDate * 4) % 4
                HStack(spacing: 1) {
                    ForEach(0..<3) { i in
                        Rectangle().fill(Theme.fg).frame(width: 3, height: 8)
                            .opacity(reduceMotion || i < lit ? 1 : 0.2)
                    }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: lit)
            }
        case .pending:
            square(Theme.ochre)
        case .draft, .notSynced:
            RoundedRectangle(cornerRadius: 2).strokeBorder(Theme.fg, style: StrokeStyle(lineWidth: 1, dash: [2, 1]))
                .frame(width: 8, height: 8)
        case .synced:
            square(Theme.teal)
        }
    }

    private func square(_ color: Color) -> some View {
        RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
    }
}

// MARK: - Meter

/// The stylesheet's segmented bar, used as the live mic level.
struct SegmentedMeter: View {
    let level: Float
    var segments = 16
    var size: CGFloat = 14

    var body: some View {
        let lit = Int((Double(level) * Double(segments)).rounded())
        HStack(spacing: size < 12 ? 2 : 3) {
            ForEach(0..<segments, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(i < lit ? Theme.fg : Theme.fg.opacity(0.12))
                    .frame(width: size, height: size)
            }
        }
        .animation(.linear(duration: 0.05), value: lit)
        .accessibilityHidden(true)
    }
}

// MARK: - Fading tail

/// The end of something that keeps growing (a live transcript): bottom-anchored, older
/// lines fading out toward the top and then cut off. It takes the height it's offered and
/// never more. The content sits in an overlay, so its size can't push the views below it
/// off screen. Use this (not `.fixedSize` + `.frame(maxHeight: .infinity)`) for any
/// unbounded content sharing a screen with fixed controls.
struct FadingTail<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        Color.clear
            .overlay(alignment: .bottomLeading) {
                content
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .clipped()
            .mask {
                VStack(spacing: 0) {
                    Color.clear
                    LinearGradient(colors: [.clear, .black.opacity(0.35)], startPoint: .top, endPoint: .bottom)
                        .frame(maxHeight: 120)
                    LinearGradient(colors: [.black.opacity(0.35), .black], startPoint: .top, endPoint: .bottom)
                        .frame(maxHeight: 112)
                    Color.black.frame(maxHeight: 88)
                }
            }
    }
}

/// Large light page title: "History", "Settings".
struct PageTitle: View {
    let text: String
    var body: some View {
        Text(text).font(Theme.font(40, .light)).tracking(-1.2).foregroundStyle(Theme.fg)
            .accessibilityAddTraits(.isHeader)
    }
}

struct HistoryRow: View {
    let summary: CaptureSummary
    let isToday: Bool
    var lineLimit = 2
    /// Pads short text to `lineLimit` lines so the card keeps one height.
    var reservesSpace = false
    /// Off where the card has to keep one height (the day map).
    var showsPhotos = true

    var body: some View {
        let c = summary.capture
        VStack(alignment: .leading, spacing: 6) {
            // Today reads as "12 MIN AGO"; older days sit under a date header, so the clock.
            Group {
                if isToday {
                    TimelineView(.everyMinute) { ctx in Text(relative(c.createdAt, now: ctx.date)) }
                } else {
                    Text(c.createdAt.clock)
                }
            }
            .font(Theme.font(11, .medium))
            .tracking(0.7)
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 10) {
                if c.isTrack {
                    Text(c.trackSummary)
                        .font(Theme.font(11, .bold)).tracking(1.1).monospacedDigit()
                        .foregroundStyle(c.isRecordingTrack ? Theme.pink : Theme.fg)
                }
                if !photos.isEmpty { photoStrip }
                if reservesSpace || (photos.isEmpty && !c.isTrack) || text(c) != nil || summary.audio != nil {
                    ZStack(alignment: .topLeading) {
                        if reservesSpace {
                            Text(Array(repeating: "X", count: lineLimit).joined(separator: "\n")).font(Theme.font(14)).lineSpacing(4).hidden()
                        }
                        content(for: c)
                    }
                }
                if hasFooter {
                    HStack(spacing: 14) {
                        if let audio = summary.audio {
                            HStack(spacing: 6) {
                                PixelIcon.waveform
                                Text(Duration.seconds(audio.durationS ?? 0).formatted(.time(pattern: .minuteSecond)))
                            }
                        }
                        if summary.photoCount > 0 && !showsPhotos {
                            HStack(spacing: 6) {
                                PixelIcon.photo
                                Text("\(summary.photoCount)")
                            }
                        }
                        if c.lat != nil {
                            PixelIcon.location.accessibilityHidden(false).accessibilityLabel("Has location")
                        }
                        Spacer()
                        badge
                    }
                    .font(Theme.font(12))
                    .monospacedDigit()
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
        }
        // Taps land on the row's own frame, whatever its contents draw outside it.
        .contentShape(Rectangle())
    }

    private var photos: [Attachment] {
        showsPhotos ? summary.attachments.filter { $0.kind == .photo } : []
    }

    /// Up to three photos side by side; one alone gets more height. The rest are a "+N".
    private var photoStrip: some View {
        let shown = Array(photos.prefix(3))
        let extra = photos.count - shown.count
        return HStack(spacing: 6) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { i, photo in
                PhotoThumb(path: photo.localPath)
                    .overlay {
                        if extra > 0 && i == shown.count - 1 {
                            ZStack {
                                Color.black.opacity(0.5)
                                Text("+\(extra)").font(Theme.font(15, .medium)).foregroundStyle(.white)
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
            }
        }
        .frame(height: shown.count == 1 ? 180 : 110)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(photos.count) photo\(photos.count == 1 ? "" : "s")")
    }

    /// Transcript, then note: one per line, so two lines can show a bit of both.
    private func text(_ c: Capture) -> String? {
        [c.transcript, c.text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n").nilIfEmpty
    }

    @ViewBuilder private func content(for c: Capture) -> some View {
        if let text = text(c) {
            Text(MarkdownStyle.linked(text)).font(Theme.font(14)).lineSpacing(4).lineLimit(lineLimit)
        } else if summary.audio != nil {
            Text("Transcribing…").font(Theme.font(13)).italic().foregroundStyle(Theme.muted)
        } else if summary.photoCount > 0 {
            if !showsPhotos {
                Text("\(summary.photoCount) photo\(summary.photoCount == 1 ? "" : "s")")
                    .font(Theme.font(13)).italic().foregroundStyle(Theme.muted)
            }
        } else if !c.isTrack {
            Text("Empty").font(Theme.font(13)).italic().foregroundStyle(Theme.muted)
        }
    }

    /// Synced is the normal state and says nothing; only what still needs attention shows.
    private var hasBadge: Bool {
        summary.capture.status != .done || summary.isLocalOnly || !summary.fullySynced
    }

    private var hasFooter: Bool {
        summary.audio != nil || (summary.photoCount > 0 && !showsPhotos) || summary.capture.lat != nil || hasBadge
    }

    @ViewBuilder private var badge: some View {
        if summary.capture.status != .done {
            tag("● REC", fill: Theme.pink)
        } else if summary.isLocalOnly {
            Text("LOCAL ONLY")
                .font(Theme.font(9, .bold))
                .tracking(1.1)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.fg.opacity(0.5), lineWidth: 1))
        } else if !summary.fullySynced {
            tag("↑ PENDING", fill: Theme.ochre)
        }
    }

    private func tag(_ text: String, fill: Color) -> some View {
        Text(text)
            .font(Theme.font(9, .bold))
            .tracking(1.1)
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(fill, in: RoundedRectangle(cornerRadius: 5))
    }

    private func relative(_ date: Date, now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        switch minutes {
        case ..<1: return "JUST NOW"
        case ..<60: return "\(minutes) MIN AGO"
        default: return "\(minutes / 60) HR AGO"
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// A past conversation: its first question, and when it was last asked something.
struct AskRow: View {
    let convo: AgentConvo

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(convo.title)
                .font(Theme.font(14))
                .lineSpacing(4)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let d = convo.updated {
                Text(Calendar.current.isDateInToday(d) ? d.clock : d.dayLabel)
                    .font(Theme.font(11, .medium)).tracking(0.7)
                    .foregroundStyle(Theme.muted)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
    }
}

struct SearchRow: View {
    let summary: CaptureSummary
    let query: String

    var body: some View {
        let c = summary.capture
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if c.kind == "note" {
                    Image(systemName: c.dailyDate == nil ? "book.closed" : "calendar")
                    let heading = c.dailyDate ?? c.title ?? ""
                    Text(SearchExcerpt.make(heading.isEmpty ? "Untitled" : heading, query: query)).lineLimit(1)
                } else {
                    Text(c.createdAt.dayLabel)
                }
                Spacer()
                if c.dailyDate == nil {
                    Text(c.kind == "note" ? c.updatedAt.dayLabel : c.createdAt.clock)
                        .foregroundStyle(Theme.muted).fontWeight(.regular)
                }
            }
            .font(Theme.font(11, .medium))
            .tracking(0.7)

            let excerpt = text(c)
            if !excerpt.isEmpty {
                Text(SearchExcerpt.make(excerpt, query: query))
                    .font(Theme.font(14))
                    .lineSpacing(4)
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func text(_ c: Capture) -> String {
        [c.transcript, c.text, c.captions].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

/// What a result shows: the text from a little before the first match, with every word
/// that starts with a query word highlighted (as the index matches: by word prefix,
/// ignoring case and accents).
nonisolated enum SearchExcerpt {
    static func make(_ text: String, query: String, lead: Int = 40) -> AttributedString {
        let words = terms(query)
        var text = text
        var prefix = ""
        if let first = matches(in: text, terms: words).first,
           text.distance(from: text.startIndex, to: first.lowerBound) > lead {
            var start = text.index(first.lowerBound, offsetBy: -lead)
            // Start on a word, not halfway through one.
            if let space = text[start..<first.lowerBound].firstIndex(where: \.isWhitespace) {
                start = text.index(after: space)
            }
            text = String(text[start...])
            prefix = "…"
        }

        var out = AttributedString(prefix)
        var cursor = text.startIndex
        for r in matches(in: text, terms: words) {
            out += AttributedString(String(text[cursor..<r.lowerBound]))
            var hit = AttributedString(String(text[r]))
            hit.backgroundColor = Theme.ochre
            hit.foregroundColor = Theme.ink
            out += hit
            cursor = r.upperBound
        }
        out += AttributedString(String(text[cursor...]))
        return out
    }

    /// Query words, split the way the index tokenizes (on anything not a letter or digit).
    static func terms(_ query: String) -> [String] {
        query.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// Where a word in `text` starts with one of `terms`, in order, overlaps merged.
    static func matches(in text: String, terms: [String]) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = []
        for term in terms {
            var from = text.startIndex
            while let r = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive],
                                     range: from..<text.endIndex) {
                let before = r.lowerBound == text.startIndex ? nil : text[text.index(before: r.lowerBound)]
                if before.map({ !$0.isLetter && !$0.isNumber }) ?? true { found.append(r) }
                from = r.upperBound
            }
        }
        var merged: [Range<String.Index>] = []
        for r in found.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, r.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        return merged
    }
}
