import SwiftUI

/// One question and what the agent did with it: the question, its steps collapsed into one
/// line (tap to open), then the answer as a list. Each line's chips are the captures it came
/// from; what a chip does is up to the screen (`chip`).
struct TurnView<Chip: View>: View {
    let turn: AgentTurn
    /// Capture id prefix → the capture, for the chips.
    let sources: [String: CaptureSummary]
    @ViewBuilder let chip: (CaptureSummary, _ muted: Bool) -> Chip
    @State private var stepsOpen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(turn.question)
                .font(Theme.font(22, .medium))
                .lineSpacing(4)
                .textSelection(.enabled)
            steps
            switch turn.state {
            case .failed(let message):
                Text(message).font(Theme.font(12)).lineSpacing(3).foregroundStyle(Theme.pink)
            case .stopped where turn.answer.isEmpty:
                Text("Stopped.").font(Theme.font(12)).foregroundStyle(Theme.muted)
            default:
                EmptyView()
            }
            if turn.state == .working && turn.answer.isEmpty { WorkingMark() }
            answer
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { stepsOpen.toggle() } label: {
                HStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(turn.state == .working ? Theme.ochre : Theme.teal)
                        .frame(width: 6, height: 6)
                    Text(turn.stepsLabel).label()
                    if !turn.steps.isEmpty { Text(stepsOpen ? "▾" : "▸").label() }
                }
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(turn.steps.isEmpty)
            .accessibilityValue(stepsOpen ? "expanded" : "collapsed")
            if stepsOpen {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(turn.steps.enumerated()), id: \.offset) { _, step in
                        Text(step.text).font(Theme.font(11)).lineSpacing(2)
                    }
                }
                .foregroundStyle(Theme.muted)
                .padding(.leading, 13)
            }
        }
        .padding(.top, -8)
    }

    @ViewBuilder private var answer: some View {
        let lines = AgentAnswer.parse(turn.answer, streaming: turn.state == .working)
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    lineView(line)
                }
            }
        }
    }

    private func lineView(_ line: AgentAnswer.Line) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            switch line.kind {
            case .heading:
                Text(line.text.uppercased()).label().padding(.top, 4)
            case .bullet:
                Text(Self.inline("— " + line.text)).font(Theme.font(14)).lineSpacing(4)
                    .foregroundStyle(line.unsure ? Theme.muted : Theme.fg)
            case .text:
                Text(Self.inline(line.text)).font(Theme.font(14)).lineSpacing(4)
                    .foregroundStyle(line.unsure ? Theme.muted : Theme.fg)
            }
            let found = line.refs.compactMap { sources[$0] }
            if !found.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(found) { s in chip(s, line.unsure) }
                }
            }
        }
        .textSelection(.enabled)
    }

    /// Bold, italics and code from the model's markdown; plain text if it doesn't parse.
    private static func inline(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }
}

/// What a source chip looks like: "OCT 22 · 9:14 PM · PHOTO" in an outline.
struct CaptureChipLabel: View {
    let summary: CaptureSummary
    var muted = false

    var body: some View {
        Text(Self.text(summary))
            .font(Theme.font(10)).tracking(0.8)
            .foregroundStyle(muted ? Theme.muted : Theme.fg)
            .padding(.horizontal, 7).padding(.vertical, 4)
            .overlay(RoundedRectangle(cornerRadius: 5)
                .strokeBorder(muted ? Theme.fg.opacity(0.4) : Theme.fg, lineWidth: 1))
    }

    /// TODAY and YESTERDAY as on History, else the date.
    static func text(_ s: CaptureSummary) -> String {
        if s.capture.kind == "note" {
            return "NOTE · " + String(s.capture.noteName.prefix(32))
        }
        let date = s.capture.createdAt
        let cal = Calendar.current
        let day = cal.isDateInToday(date) || cal.isDateInYesterday(date)
            ? date.dayLabel
            : date.formatted(.dateTime.month(.abbreviated).day()).uppercased()
        return [day, date.clock, s.photoCount > 0 ? "PHOTO" : nil].compactMap { $0 }.joined(separator: " · ")
    }
}

/// Four squares filling in turn: the agent is working and nothing's written yet.
struct WorkingMark: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.3)) { ctx in
            let lit = Int(ctx.date.timeIntervalSinceReferenceDate / 0.3) % 5
            HStack(spacing: 3) {
                ForEach(0..<4) { i in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(i < lit ? Theme.fg : Theme.fg.opacity(0.15))
                        .frame(width: 10, height: 10)
                }
            }
        }
        .accessibilityLabel("Working")
    }
}

/// Lays children out left to right, wrapping onto new rows.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: rows.map(\.width).max() ?? 0, height: rows.last.map { $0.y + $0.height } ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for i in row.items {
                let size = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
        }
    }

    private struct Row { var items: [Int] = []; var width: CGFloat = 0; var y: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows = [Row()]
        for i in subviews.indices {
            let size = subviews[i].sizeThatFits(.unspecified)
            if !rows[rows.count - 1].items.isEmpty, rows[rows.count - 1].width + spacing + size.width > width {
                let last = rows[rows.count - 1]
                rows.append(Row(y: last.y + last.height + spacing))
            }
            var row = rows[rows.count - 1]
            row.width += (row.items.isEmpty ? 0 : spacing) + size.width
            row.height = max(row.height, size.height)
            row.items.append(i)
            rows[rows.count - 1] = row
        }
        return rows
    }
}
