import SwiftUI

/// ⌘Return: each line the selection touches moves one step on its own, from plain text or
/// a bullet to an open task, to a done one, to plain text. Several lines at once skip the
/// blank ones. Only the markers are replaced. Both text systems use UTF-16 selection offsets.
struct TaskEdit {
    let range: NSRange
    let replacement: String
    let selection: NSRange

    /// One line's marker: where it is, how long, and what takes its place.
    private struct Step {
        let start: Int
        let length: Int
        let value: String
    }

    private static func step(_ source: NSString, line: NSRange) -> Step {
        let content = source.substring(with: line).drop(while: { $0 == " " || $0 == "\t" })
        let start = NSMaxRange(line) - content.utf16.count
        let prefix = content.prefix(6).lowercased()
        let bullet = ["- ", "* ", "+ "].contains(String(content.prefix(2)))
        let task = bullet && ["[ ]", "[x]"].contains(String(prefix.dropFirst(2).prefix(3)))
            && (content.count == 5 || content.dropFirst(5).first?.isWhitespace == true)
        let length = task ? (prefix.last == " " ? 6 : 5) : (bullet ? 2 : 0)
        let marker = bullet ? String(content.prefix(2)) : "- "
        let value = task ? (prefix.contains("x") ? "" : marker + "[x] ") : marker + "[ ] "
        return Step(start: start, length: length, value: value)
    }

    init(_ text: String, selection: NSRange) {
        let source = text as NSString
        let block = source.lineRange(for: selection)
        var lines: [NSRange] = []
        var at = block.location
        repeat {
            let line = source.lineRange(for: NSRange(location: at, length: 0))
            lines.append(line)
            at = NSMaxRange(line)
        } while at < NSMaxRange(block)
        if lines.count > 1 {
            lines.removeAll { source.substring(with: $0).allSatisfy(\.isWhitespace) }
        }
        let steps = lines.map { Self.step(source, line: $0) }
        guard let first = steps.first, let last = steps.last else {
            range = NSRange(location: selection.location, length: 0)
            replacement = ""
            self.selection = selection
            return
        }
        var value = ""
        for (index, step) in steps.enumerated() {
            let end = step.start + step.length
            let next = index + 1 < steps.count ? steps[index + 1].start : end
            value += step.value + source.substring(with: NSRange(location: end, length: next - end))
        }
        range = NSRange(location: first.start, length: last.start + last.length - first.start)
        replacement = value
        func adjust(_ offset: Int) -> Int {
            steps.reduce(offset) { moved, step in
                offset < step.start ? moved : moved + step.value.utf16.count - min(step.length, offset - step.start)
            }
        }
        // A selection that starts on a line's first character keeps the new marker inside it.
        let whole = selection.length > 0 && steps.contains { $0.start == selection.location }
        let anchor = whole ? selection.location : adjust(selection.location)
        self.selection = NSRange(location: anchor, length: adjust(NSMaxRange(selection)) - anchor)
    }
}

/// Return and Tab in a list. Return starts the next item with the same marker and depth
/// (the next number, an unticked box), or on an empty item ends the list. Tab and
/// Shift-Tab move the selected items a level in or out. Nil when the cursor isn't in a list,
/// so the key does what it usually does.
struct ListEdit {
    let range: NSRange
    let replacement: String
    let selection: NSRange

    private static let item = /^([ \t]*)([-*+]|(\d+)([.)]))([ \t]+)(\[[ xX]\][ \t]+)?/

    static func newline(_ text: String, selection: NSRange) -> ListEdit? {
        let source = text as NSString
        guard selection.length == 0 else { return nil }
        var start = 0, end = 0, contentsEnd = 0
        source.getParagraphStart(&start, end: &end, contentsEnd: &contentsEnd, for: selection)
        let line = source.substring(with: NSRange(location: start, length: contentsEnd - start))
        guard let m = line.firstMatch(of: item) else { return nil }
        let prefix = (String(m.output.0) as NSString).length
        guard selection.location - start >= prefix else { return nil }
        if (line as NSString).length == prefix {
            // An empty item: Return leaves the list (or steps out one level).
            let indent = String(m.output.1)
            let keep = indent.isEmpty ? "" : String(indent.dropLast()) + line.dropFirst(indent.count)
            return ListEdit(range: NSRange(location: start, length: contentsEnd - start), replacement: keep,
                            selection: NSRange(location: start + (keep as NSString).length, length: 0))
        }
        var marker = String(m.output.2)
        if let number = m.output.3.flatMap({ Int($0) }), let close = m.output.4 { marker = "\(number + 1)\(close)" }
        let next = "\n" + m.output.1 + marker + m.output.5 + (m.output.6 == nil ? "" : "[ ] ")
        return ListEdit(range: selection, replacement: next,
                        selection: NSRange(location: selection.location + (next as NSString).length, length: 0))
    }

    static func indent(_ text: String, selection: NSRange, out: Bool) -> ListEdit? {
        let source = text as NSString
        let lines = source.lineRange(for: selection)
        let block = source.substring(with: lines)
        var parts = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let trailing = block.hasSuffix("\n")
        if trailing { parts.removeLast() }
        guard parts.contains(where: { $0.firstMatch(of: item) != nil }) else { return nil }
        var first = 0, total = 0
        for (index, line) in parts.enumerated() where line.firstMatch(of: item) != nil {
            var delta = 1
            if out {
                if line.hasPrefix("\t") { parts[index].removeFirst(); delta = -1 }
                else {
                    let spaces = min(line.prefix(while: { $0 == " " }).count, 2)
                    parts[index].removeFirst(spaces)
                    delta = -spaces
                }
            } else { parts[index] = "\t" + line }
            if index == 0 { first = delta }
            total += delta
        }
        let start = max(lines.location, selection.location + first)
        let length = selection.length == 0 ? 0 : max(0, selection.length + total - first)
        return ListEdit(range: lines, replacement: parts.joined(separator: "\n") + (trailing ? "\n" : ""),
                        selection: NSRange(location: start, length: length))
    }
}
