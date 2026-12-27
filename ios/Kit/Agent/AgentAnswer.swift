import Foundation

/// The agent's answer, split into lines for display. It ends each bullet with the captures
/// it came from as `[[3f2a9c1e]]` (the first 8 characters of a capture id); those are pulled
/// out of the text and become chips. Anything that isn't an id is dropped, so a garbled
/// marker never shows. While streaming, a marker that hasn't closed yet is hidden.
nonisolated enum AgentAnswer {
    struct Line: Equatable, Sendable {
        enum Kind: Sendable { case bullet, heading, text }
        var kind: Kind
        var text: String
        /// Capture id prefixes, lowercased, in order, without repeats.
        var refs: [String]
        /// Under a heading like "maybe:": the less certain matches.
        var unsure: Bool
    }

    static let prefixLength = 8
    private static var marker: Regex<(Substring, Substring)> { /\[\[([^\[\]\n]*)\]\]/ }
    private static var id: Regex<Substring> { /[0-9a-fA-F-]{8,36}/ }

    static func parse(_ text: String, streaming: Bool = false) -> [Line] {
        var text = text
        if streaming {
            // Hide a marker still being written: an unclosed `[[`, or a lone `[` at the very end.
            if let open = text.range(of: "[[", options: .backwards),
               text[open.upperBound...].range(of: "]]") == nil {
                text = String(text[..<open.lowerBound])
            } else if text.hasSuffix("[") {
                text.removeLast()
            }
        }

        var lines: [Line] = []
        var unsure = false
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            var refs: [String] = []
            for m in raw.matches(of: marker) {
                let inner = m.output.1.trimmingCharacters(in: .whitespaces)
                guard inner.wholeMatch(of: id) != nil else { continue }
                let ref = String(inner.lowercased().prefix(prefixLength))
                if !refs.contains(ref) { refs.append(ref) }
            }
            let stripped = raw.replacing(marker, with: "")
                .replacing(/\ {2,}/, with: " ")
                .trimmingCharacters(in: .whitespaces)
            guard !stripped.isEmpty else { continue }

            if let body = bulletBody(stripped) {
                lines.append(Line(kind: .bullet, text: body, refs: refs, unsure: unsure))
            } else if stripped.hasSuffix(":") {
                unsure = true
                lines.append(Line(kind: .heading, text: stripped, refs: refs, unsure: true))
            } else {
                lines.append(Line(kind: .text, text: stripped, refs: refs, unsure: unsure))
            }
        }
        return lines
    }

    /// Every id prefix in the answer, for looking them up in one go.
    static func refs(in lines: [Line]) -> [String] {
        var seen = Set<String>()
        return lines.flatMap(\.refs).filter { seen.insert($0).inserted }
    }

    private static func bulletBody(_ line: String) -> String? {
        for mark in ["- ", "* ", "• ", "— ", "– "] where line.hasPrefix(mark) {
            return String(line.dropFirst(mark.count)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }
}
