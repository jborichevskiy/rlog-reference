import SwiftUI
import ImageIO
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
typealias MDFont = NSFont
typealias MDColor = NSColor
#else
import UIKit
typealias MDFont = UIFont
typealias MDColor = UIColor
#endif

/// How a note looks while it's written: Markdown is styled in place, and its marks
/// (`**`, `#`, link addresses) show only in the paragraph being edited. Both editors keep
/// the plain Markdown as their text and lay these attributes over it.
enum MarkdownStyle {
    /// A photo embedded on a line of its own: `![caption|400|left](attachment:<id> "no location")`.
    struct Photo: Equatable {
        let id: String
        /// The line, without its line break.
        let line: NSRange
        /// Empty for the default "Photo".
        let caption: String
        /// False when the embed is marked "no location".
        let keepsLocation: Bool
        /// How wide to show it, from `|400` after the caption. Nil for as wide as the text.
        var width: CGFloat? = nil
        /// A picture with a width sits in the middle of the column unless `|left` follows it.
        var centered = false
    }

    /// The text column is this wide at most, however wide the window: about 70 characters.
    /// It grows with the text size, so a larger size is a larger page, not fewer words a line.
    static func column(_ size: CGFloat) -> CGFloat { size * 38 }

    static func indent(_ size: CGFloat) -> CGFloat { size * 1.6 }

    /// How far in a line's leading whitespace puts it: a tab is a level, spaces their own width.
    private static func lead(_ line: String, size: CGFloat) -> (width: CGFloat, level: Int) {
        let space = line.prefix(while: { $0 == " " || $0 == "\t" })
        let tabs = space.filter { $0 == "\t" }.count, spaces = space.count - tabs
        let one = (" " as NSString).size(withAttributes: [.font: font(size)]).width
        return (CGFloat(tabs) * indent(size) + CGFloat(spaces) * one, tabs + spaces / 2)
    }

    static func font(_ size: CGFloat, bold: Bool = false) -> MDFont {
        .systemFont(ofSize: size, weight: bold ? .semibold : .regular)
    }

    static func mono(_ size: CGFloat) -> MDFont {
        MDFont(name: "JetBrainsMono-Regular", size: size * 0.9) ?? MDFont(name: "JetBrains Mono", size: size * 0.9)
            ?? .monospacedSystemFont(ofSize: size * 0.9, weight: .regular)
    }

    static func paragraph(_ size: CGFloat) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = size * 0.4
        style.paragraphSpacing = size * 0.35
        // One tab is one level of a nested list.
        style.tabStops = []
        style.defaultTabInterval = indent(size)
        return style
    }

    static func base(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
        [.font: font(size), .foregroundColor: MDColor(Theme.fg), .paragraphStyle: paragraph(size)]
    }

    private static func regex(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }
    private static let photoLine = regex(#"^\s*!\[([^\]]*)\]\(attachment:([0-9a-fA-F-]{36})(?:\s+"([^"]*)")?\)\s*$"#)
    private static let heading = regex(#"^(#{1,6})\s+"#)
    private static let quote = regex(#"^>\s?"#)
    private static let list = regex(#"^(\s*)([-*+]|\d+[.)])\s+(\[[ xX]\]\s+)?"#)
    private static let rule = regex(#"^(-{3,}|\*{3,})\s*$"#)
    private static let fence = regex(#"^\s*(`{3,}|~{3,})"#)
    private static let code = regex(#"`[^`\n]+`"#)
    /// (pattern, width of the mark on each side)
    private static let bold = regex(#"\*\*(?=\S)(.+?)(?<=\S)\*\*"#)
    private static let italic = regex(#"(?<![\*\w])\*(?=[^\s\*])([^\*\n]+?)(?<=[^\s\*])\*(?!\*)|(?<![\w_])_(?=\S)([^_\n]+?)(?<=\S)_(?![\w_])"#)
    private static let strike = regex(#"~~(?=\S)(.+?)(?<=\S)~~"#)
    private static let wiki = regex(#"\[\[([^\[\]\n]+)\]\]"#)
    private static let link = regex(#"(?<!!)\[([^\[\]\n]+)\]\(([^)\s]+)\)"#)
    static let noLocation = regex(#"^no[ -]?(location|gps)$"#)

    /// The name inside the `[[link]]` that covers the character at `index`, if one does.
    static func wikiLink(in text: String, at index: Int) -> String? {
        let source = text as NSString
        guard index >= 0, index < source.length else { return nil }
        let line = source.paragraphRange(for: NSRange(location: index, length: 0))
        for m in wiki.matches(in: text, range: line) where NSLocationInRange(index, m.range(at: 1)) {
            return source.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// A link still being typed: the range from its `[[` up to the cursor, when nothing has closed it.
    static func openWikiLink(in text: String, caret: Int) -> NSRange? {
        let source = text as NSString
        guard caret >= 2, caret <= source.length else { return nil }
        let line = source.paragraphRange(for: NSRange(location: caret, length: 0))
        let before = NSRange(location: line.location, length: caret - line.location)
        let start = source.range(of: "[[", options: .backwards, range: before)
        guard start.location != NSNotFound else { return nil }
        let typed = NSRange(location: NSMaxRange(start), length: caret - NSMaxRange(start))
        guard source.rangeOfCharacter(from: CharacterSet(charactersIn: "[]"), range: typed).location == NSNotFound else { return nil }
        return NSRange(location: start.location, length: caret - start.location)
    }

    /// A link to a note that isn't there (yet): still green, but fainter.
    static var unlinked: MDColor { MDColor(Theme.teal).withAlphaComponent(0.55) }

    /// Styles only the `[[links]]` in text that isn't Markdown (a capture's note or transcript),
    /// over `base`. The brackets hide except in `active`, the paragraph being edited.
    /// `linked` says whether a name has a note; nil takes every name as having one.
    static func applyLinks(to storage: NSTextStorage, base: [NSAttributedString.Key: Any], active: NSRange?,
                           linked: ((String) -> Bool)?) {
        let source = storage.string as NSString
        let all = NSRange(location: 0, length: source.length)
        storage.beginEditing()
        storage.setAttributes(base, range: all)
        for m in wiki.matches(in: storage.string, range: all) {
            let name = source.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
            storage.addAttribute(.foregroundColor, value: linked?(name) ?? true ? MDColor(Theme.teal) : unlinked, range: m.range(at: 1))
            #if os(macOS)
            storage.addAttribute(.cursor, value: NSCursor.pointingHand, range: m.range(at: 1))
            #endif
            let editing = active.map { NSLocationInRange(m.range.location, $0) || m.range.location == NSMaxRange($0) } ?? false
            for edge in [NSRange(location: m.range.location, length: 2), NSRange(location: NSMaxRange(m.range) - 2, length: 2)] {
                if editing {
                    storage.addAttribute(.foregroundColor, value: MDColor(Theme.muted).withAlphaComponent(0.55), range: edge)
                } else {
                    storage.addAttributes([.font: font(0.1), .foregroundColor: MDColor.clear], range: edge)
                }
            }
        }
        storage.endEditing()
    }

    /// Text for reading, with each `[[link]]` green and its brackets gone.
    static func linked(_ text: String) -> AttributedString {
        let source = text as NSString
        var out = AttributedString()
        var at = 0
        for m in wiki.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            out += AttributedString(source.substring(with: NSRange(location: at, length: m.range.location - at)))
            var name = AttributedString(source.substring(with: m.range(at: 1)))
            name.foregroundColor = Theme.teal
            out += name
            at = NSMaxRange(m.range)
        }
        out += AttributedString(source.substring(from: at))
        return out
    }

    /// Styles the whole text. `active` is the paragraph being edited (nil when the editor
    /// isn't in use): its marks stay visible. `photoHeight` is the room to leave under a
    /// photo's line for the picture. Returns the photos, in order.
    @discardableResult
    static func apply(to storage: NSTextStorage, size: CGFloat, active: NSRange?,
                      linked: ((String) -> Bool)? = nil, photoHeight: (Photo) -> CGFloat) -> [Photo] {
        let source = storage.string as NSString
        let all = NSRange(location: 0, length: source.length)
        let muted = MDColor(Theme.muted)
        let teal = MDColor(Theme.teal)
        var photos: [Photo] = []
        var inCode = false
        storage.beginEditing()
        storage.setAttributes(base(size), range: all)

        func hide(_ range: NSRange, shown: Bool) {
            if shown { storage.addAttribute(.foregroundColor, value: muted.withAlphaComponent(0.55), range: range) }
            else { storage.addAttributes([.font: font(0.1), .foregroundColor: MDColor.clear], range: range) }
        }
        func bolden(_ range: NSRange) {
            var at = range.location
            while at < NSMaxRange(range) {
                var part = NSRange()
                let value = storage.attribute(.font, at: at, longestEffectiveRange: &part, in: range)
                if let f = value as? MDFont, f.pointSize > 1, f.fontName != mono(size).fontName {
                    storage.addAttribute(.font, value: font(f.pointSize, bold: true), range: part)
                }
                at = max(NSMaxRange(part), at + 1)
            }
        }

        func paragraphStyle(_ range: NSRange, _ line: String) {
            let whole = NSRange(location: 0, length: range.length)
            let editing = active.map { range.location >= $0.location && range.location < max(NSMaxRange($0), $0.location + 1) } ?? false
            func at(_ r: NSRange) -> NSRange { NSRange(location: range.location + r.location, length: r.length) }
            func style(_ change: (NSMutableParagraphStyle) -> Void) {
                let p = paragraph(size)
                change(p)
                storage.addAttribute(.paragraphStyle, value: p, range: range)
            }

            if fence.firstMatch(in: line, range: whole) != nil {
                inCode.toggle()
                storage.addAttributes([.font: mono(size), .foregroundColor: muted], range: range)
                return
            }
            if inCode {
                storage.addAttribute(.font, value: mono(size), range: range)
                return
            }
            if let m = photoLine.firstMatch(in: line, range: whole) {
                let text = line as NSString
                let (said, wide, left) = NoteEmbed.sized(text.substring(with: m.range(at: 1)))
                let alt = said.trimmingCharacters(in: .whitespaces)
                let mark = m.range(at: 3).location == NSNotFound ? "" : text.substring(with: m.range(at: 3))
                let photo = Photo(id: text.substring(with: m.range(at: 2)).lowercased(), line: range,
                                  caption: alt == "Photo" ? "" : alt,
                                  keepsLocation: noLocation.firstMatch(in: mark.lowercased(), range: NSRange(location: 0, length: (mark as NSString).length)) == nil,
                                  width: wide.map { CGFloat($0) }, centered: wide != nil && !left)
                photos.append(photo)
                hide(range, shown: editing)
                style { $0.paragraphSpacing += photoHeight(photo) }
                return
            }
            if rule.firstMatch(in: line, range: whole) != nil {
                storage.addAttribute(.foregroundColor, value: muted, range: range)
                return
            }
            if let m = heading.firstMatch(in: line, range: whole) {
                let level = m.range(at: 1).length
                let scale: [CGFloat] = [1.7, 1.42, 1.22, 1.1, 1.0, 1.0]
                storage.addAttribute(.font, value: font(size * scale[level - 1], bold: true), range: range)
                hide(at(m.range), shown: editing)
                style { $0.paragraphSpacingBefore = size * 0.5 }
            } else if let m = quote.firstMatch(in: line, range: whole) {
                storage.addAttributes([.obliqueness: 0.16, .foregroundColor: MDColor(Theme.fg).withAlphaComponent(0.8)], range: range)
                hide(at(m.range), shown: editing)
                style {
                    $0.firstLineHeadIndent = editing ? 0 : size * 1.1
                    $0.headIndent = size * 1.1
                }
            } else if let m = list.firstMatch(in: line, range: whole) {
                let marker = (line as NSString).substring(with: m.range)
                storage.addAttribute(.foregroundColor, value: muted, range: at(m.range))
                let (width, level) = lead(line, size: size)
                // A plain list item's dash is drawn as a bullet, except while it's being edited.
                if !editing, m.range(at: 3).location == NSNotFound, m.range(at: 2).length == 1 {
                    storage.addAttributes([.mdBullet: level, .foregroundColor: MDColor(Theme.fg)], range: at(m.range(at: 2)))
                }
                let rest = marker.drop(while: { $0 == " " || $0 == "\t" })
                style { $0.headIndent = width + (String(rest) as NSString).size(withAttributes: [.font: font(size)]).width }
                let box = m.range(at: 3)
                if box.location != NSNotFound {
                    storage.addAttribute(.foregroundColor, value: teal, range: at(NSRange(location: box.location, length: 3)))
                    if marker.lowercased().contains("[x]") {
                        let rest = NSRange(location: NSMaxRange(m.range), length: range.length - NSMaxRange(m.range))
                        storage.addAttributes([.strikethroughStyle: 1, .foregroundColor: muted], range: at(rest))
                    }
                }
            } else if line.first == "\t" || line.hasPrefix("  ") {
                // Indented text under a list item wraps at its own indent.
                let width = lead(line, size: size).width
                style { $0.headIndent = width }
            }

            // Inline marks. Code first, so nothing inside it is read as anything else.
            let codes = code.matches(in: line, range: whole).map(\.range)
            for r in codes {
                storage.addAttribute(.font, value: mono(size), range: at(NSRange(location: r.location + 1, length: r.length - 2)))
                hide(at(NSRange(location: r.location, length: 1)), shown: editing)
                hide(at(NSRange(location: NSMaxRange(r) - 1, length: 1)), shown: editing)
            }
            func each(_ re: NSRegularExpression, _ body: (NSTextCheckingResult) -> Void) {
                for m in re.matches(in: line, range: whole) where !codes.contains(where: { NSIntersectionRange($0, m.range).length > 0 }) {
                    body(m)
                }
            }
            func edges(_ r: NSRange, _ width: Int) {
                hide(at(NSRange(location: r.location, length: width)), shown: editing)
                hide(at(NSRange(location: NSMaxRange(r) - width, length: width)), shown: editing)
            }
            each(bold) { m in
                bolden(at(m.range(at: 1)))
                edges(m.range, 2)
            }
            each(italic) { m in
                let inner = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 2)
                storage.addAttribute(.obliqueness, value: 0.16, range: at(inner))
                edges(m.range, 1)
            }
            each(strike) { m in
                storage.addAttribute(.strikethroughStyle, value: 1, range: at(m.range(at: 1)))
                edges(m.range, 2)
            }
            each(wiki) { m in
                let name = (line as NSString).substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
                storage.addAttribute(.foregroundColor, value: linked?(name) ?? true ? teal : unlinked, range: at(m.range(at: 1)))
                #if os(macOS)
                storage.addAttribute(.cursor, value: NSCursor.pointingHand, range: at(m.range(at: 1)))
                #endif
                edges(m.range, 2)
            }
            each(link) { m in
                storage.addAttribute(.foregroundColor, value: teal, range: at(m.range(at: 1)))
                hide(at(NSRange(location: m.range.location, length: 1)), shown: editing)
                let tail = NSMaxRange(m.range(at: 1))
                hide(at(NSRange(location: tail, length: NSMaxRange(m.range) - tail)), shown: editing)
            }
        }
        var start = 0
        while start < source.length {
            var end = 0, contentsEnd = 0
            source.getParagraphStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: start, length: 0))
            let range = NSRange(location: start, length: contentsEnd - start)
            if range.length > 0 {
                paragraphStyle(range, source.substring(with: range))
            } else if end > start, !inCode, active.map({ $0.location != start }) ?? true {
                // A blank line between paragraphs is a gap, not a whole empty line.
                storage.addAttribute(.font, value: font(size * 0.4), range: NSRange(location: start, length: end - start))
            }
            start = max(end, start + 1)
        }
        storage.endEditing()
        return photos
    }
}

/// ⌘B and ⌘I: put `**` or `*` around the selection, or take them off if they're there.
/// With nothing selected, an empty pair with the cursor inside (or, inside an empty pair,
/// its removal). Offsets are UTF-16, as both text systems count.
struct EmphasisEdit {
    let range: NSRange
    let replacement: String
    let selection: NSRange

    init(_ text: String, selection: NSRange, bold: Bool) {
        let source = text as NSString
        let width = bold ? 2 : 1
        let mark = String(repeating: "*", count: width)
        func stars(from index: Int, step: Int) -> Int {
            var n = 0, i = index
            while i >= 0 && i < source.length && source.character(at: i) == 42 { n += 1; i += step }
            return n
        }
        /// Whether `n` stars on a side include this emphasis: bold needs two, italic an odd count.
        func has(_ n: Int) -> Bool { bold ? n >= 2 : n % 2 == 1 }
        let outside = min(stars(from: selection.location - 1, step: -1), stars(from: NSMaxRange(selection), step: 1))
        let inside = selection.length >= 2 * width
            ? min(stars(from: selection.location, step: 1), stars(from: NSMaxRange(selection) - 1, step: -1)) : 0
        if has(outside) {
            // The marks sit just outside the selection (or around the cursor): remove them.
            range = NSRange(location: selection.location - width, length: selection.length + 2 * width)
            replacement = source.substring(with: selection)
            self.selection = NSRange(location: selection.location - width, length: selection.length)
        } else if selection.length > 0 && has(inside) {
            range = selection
            replacement = source.substring(with: NSRange(location: selection.location + width, length: selection.length - 2 * width))
            self.selection = NSRange(location: selection.location, length: selection.length - 2 * width)
        } else {
            range = selection
            replacement = mark + source.substring(with: selection) + mark
            self.selection = NSRange(location: selection.location + width, length: selection.length)
        }
    }
}

/// Photo embeds in a note's Markdown.
nonisolated enum NoteEmbed {
    static func markdown(id: String, width: Int? = nil) -> String {
        "![Photo\(width.map { "|\($0)" } ?? "")](attachment:\(id))"
    }

    /// The width a picture taller than it is wide gets when it's put in: a phone
    /// screenshot filling the column is far too large. Anything else has none.
    static let portraitWidth = 400
    /// The widths offered for a picture, in the menu on it.
    static let widths = [300, 400, 600]

    /// A caption as written, split from the width after it: "Roof|400" is ("Roof", 400),
    /// and "Roof|400|left" is that kept at the left instead of the middle.
    static func sized(_ alt: String) -> (caption: String, width: Int?, left: Bool) {
        guard let m = alt.wholeMatch(of: /(.*)\|\s*(\d{2,4})\s*(\|\s*left\s*)?/.ignoresCase()), let width = Int(m.output.2) else { return (alt, nil, false) }
        return (String(m.output.1), width, m.output.3 != nil)
    }

    /// The embed's line showing the picture `width` wide, or as wide as the text for nil.
    /// Where it sits stays as it was.
    static func line(_ line: String, width: Int?) -> String {
        guard let m = line.firstMatch(of: /!\[([^\]]*)\]/) else { return line }
        return self.line(line, width: width, centered: !sized(String(m.output.1)).left)
    }

    /// The embed's line with a width and, for one that has a width, where it sits.
    static func line(_ line: String, width: Int?, centered: Bool) -> String {
        guard let m = line.firstMatch(of: /!\[([^\]]*)\]/) else { return line }
        let caption = sized(String(m.output.1)).caption
        let size = width.map { "|\($0)" + (centered ? "" : "|left") } ?? ""
        return line.replacingCharacters(in: m.range, with: "![\(caption)\(size)]")
    }

    /// Ids of the attachments the text embeds, lowercased.
    static func ids(in text: String) -> Set<String> {
        Set(text.matches(of: /attachment:([0-9a-fA-F-]{36})/).map { $0.output.1.lowercased() })
    }

    /// The embed's line with "no location" added or taken off.
    static func line(_ line: String, keepsLocation: Bool) -> String {
        let bare = line.replacing(/\s+"[^"]*"\)/, with: ")")
        guard !keepsLocation, let close = bare.lastIndex(of: ")") else { return bare }
        return bare.replacingCharacters(in: close...close, with: " \"no location\")")
    }

    /// What to type for these embeds at `selection`: each on a line of its own, set off
    /// from text on either side by a blank line.
    static func insertion(_ ids: [String], in text: String, at selection: NSRange) -> String {
        insertion(ids.map { (id: $0, width: nil) }, in: text, at: selection)
    }

    static func insertion(_ embeds: [(id: String, width: Int?)], in text: String, at selection: NSRange) -> String {
        let source = text as NSString
        let before = source.substring(to: selection.location), after = source.substring(from: NSMaxRange(selection))
        let lead = before.isEmpty || before.hasSuffix("\n\n") ? "" : before.hasSuffix("\n") ? "\n" : "\n\n"
        let trail = after.hasPrefix("\n\n") ? "" : after.hasPrefix("\n") ? "\n" : "\n\n"
        return lead + embeds.map { markdown(id: $0.id, width: $0.width) }.joined(separator: "\n\n") + trail
    }
}

/// A picture or short video on its way into a note, as the file that gets stored. A JPEG,
/// PNG, HEIC or GIF is kept byte for byte, metadata and animation included, and so is an
/// MP4 or WebM video; any other picture (a TIFF screenshot from the clipboard, WebP)
/// becomes a JPEG. A video is a note's "photo" like the rest, told apart by its type.
nonisolated struct IncomingPhoto: Sendable {
    let data: Data
    let mime: String
    let ext: String
    /// The width its embed starts with: `NoteEmbed.portraitWidth` for one taller than it
    /// is wide, as it stands upright.
    let width: Int?

    init?(_ data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let type = (CGImageSourceGetType(source) as String?).flatMap(UTType.init) else {
            guard let video = Self.video(data) else { return nil }
            (self.data, mime, ext) = (data, video.mime, video.ext)
            // A frame can only be read from a file.
            let scratch = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).\(video.ext)")
            defer { try? FileManager.default.removeItem(at: scratch) }
            let frame = (try? data.write(to: scratch)).flatMap { ImageFile.videoFrame(at: scratch, maxEdge: 64) }
            width = frame.map { $0.height > $0.width } == true ? NoteEmbed.portraitWidth : nil
            return
        }
        let upright = ImageFile.thumbnail(from: source, maxEdge: 64)
        width = upright.map { $0.height > $0.width } == true ? NoteEmbed.portraitWidth : nil
        if type.conforms(to: .jpeg) { (self.data, mime, ext) = (data, "image/jpeg", "jpg") }
        else if type.conforms(to: .png) { (self.data, mime, ext) = (data, "image/png", "png") }
        else if type.conforms(to: .gif) { (self.data, mime, ext) = (data, "image/gif", "gif") }
        else if type.conforms(to: .heic) || type.conforms(to: .heif) { (self.data, mime, ext) = (data, "image/heic", "heic") }
        else if let jpeg = ImageFile.jpeg(from: data, maxEdge: 8192, quality: 0.9) { (self.data, mime, ext) = (jpeg, "image/jpeg", "jpg") }
        else { return nil }
    }

    /// What kind of video these bytes are, of the two browsers play everywhere: an MP4
    /// (not a QuickTime movie, which starts the same way) or a WebM.
    static func video(_ data: Data) -> (mime: String, ext: String)? {
        let head = [UInt8](data.prefix(64))
        guard head.count >= 12 else { return nil }
        let text = String(decoding: head, as: Unicode.ASCII.self)
        if Array(head[4..<8]) == Array("ftyp".utf8), Array(head[8..<12]) != Array("qt  ".utf8) { return ("video/mp4", "mp4") }
        if Array(head[0..<4]) == [0x1a, 0x45, 0xdf, 0xa3], text.contains("webm") { return ("video/webm", "webm") }
        return nil
    }

    init?(file url: URL) {
        guard let data = try? Data(contentsOf: url) else { return nil }
        self.init(data)
    }

    /// Whether a photo file says where it was taken.
    static func hasLocation(at url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return false }
        return properties[kCGImagePropertyGPSDictionary] != nil
    }
}

/// A note's pictures as the editors draw them, loaded once each from the files on disk.
final class NotePhotoCache {
    struct Entry {
        let image: CGImage
        let hasLocation: Bool
        var aspect: CGFloat { CGFloat(image.width) / CGFloat(max(image.height, 1)) }
    }

    /// Attachment id (lowercased) to its path under MediaStore.root.
    var paths: [String: String] = [:] {
        didSet { if paths != oldValue { load() } }
    }
    /// Called on the main actor when a picture has loaded.
    var onLoad: () -> Void = {}
    private(set) var entries: [String: Entry] = [:]
    private var loading: Set<String> = []
    private nonisolated(unsafe) var observer: NSObjectProtocol?

    init() {
        // A file from another device can arrive after the note is open.
        observer = NotificationCenter.default.addObserver(forName: MediaStore.fileArrived, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.load() }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    private func load() {
        for (id, path) in paths where entries[id] == nil && !loading.contains(id) {
            loading.insert(id)
            let url = MediaStore.url(for: path)
            Task {
                let entry = await Task.detached { () -> Entry? in
                    guard let image = ImageFile.thumbnail(at: url, maxEdge: 1600) else { return nil }
                    return Entry(image: image, hasLocation: IncomingPhoto.hasLocation(at: url))
                }.value
                loading.remove(id)
                if let entry {
                    entries[id] = entry
                    onLoad()
                }
            }
        }
    }

    /// What to say where a picture can't be drawn: a WebM video, which the system can't
    /// read a frame of. It still syncs and publishes as it is.
    func label(for id: String) -> String? {
        guard entries[id] == nil, let path = paths[id] else { return nil }
        return (path as NSString).pathExtension.lowercased() == "webm" ? "WebM video · no preview here" : nil
    }

    /// Size of the picture in a column `width` wide, and the whole height to leave for it
    /// (picture, caption, and space around).
    func layout(_ photo: MarkdownStyle.Photo, width: CGFloat, size: CGFloat) -> (picture: CGSize, height: CGFloat) {
        let aspect = entries[photo.id]?.aspect ?? (label(for: photo.id) == nil ? 1.5 : 16.0 / 9)
        let wide = min(width, photo.width ?? width)
        var picture = CGSize(width: wide, height: wide / aspect)
        let tallest = size * 26
        if picture.height > tallest { picture = CGSize(width: tallest * aspect, height: tallest) }
        return (picture, picture.height + (photo.caption.isEmpty ? 0 : size * 1.7) + size * 1.2)
    }
}

/// One picture in the editor, laid over the space its line leaves: the picture, its
/// caption, and for a photo that says where it was taken, a switch for whether the blog
/// gets that.
struct NotePhotoView: View {
    let image: CGImage?
    /// Shown in place of a picture that can't be drawn.
    var label: String? = nil
    let picture: CGSize
    let caption: String
    let size: CGFloat
    let hasLocation: Bool
    let keepsLocation: Bool
    let toggleLocation: () -> Void
    /// The width its embed says, and a way to change it; nil is as wide as the text.
    var width: CGFloat? = nil
    var setWidth: (Int?) -> Void = { _ in }
    /// Whether it sits in the middle of the column, which only one with a width can.
    var centered = false
    var setCentered: (Bool) -> Void = { _ in }
    let select: () -> Void

    var body: some View {
        VStack(alignment: centered ? .center : .leading, spacing: size * 0.35) {
            Group {
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else {
                    Theme.fg.opacity(0.08).overlay {
                        if let label {
                            Label(label, systemImage: "film").font(.system(size: size * 0.85)).foregroundStyle(Theme.muted)
                        }
                    }
                }
            }
            .frame(width: picture.width, height: picture.height)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .onTapGesture(perform: select)
            .contextMenu {
                Toggle("Full Width", isOn: Binding(get: { width == nil }, set: { _ in setWidth(nil) }))
                ForEach(NoteEmbed.widths, id: \.self) { w in
                    Toggle("\(w) Wide", isOn: Binding(get: { width == CGFloat(w) }, set: { _ in setWidth(w) }))
                }
                if width != nil {
                    Divider()
                    Toggle("Centered", isOn: Binding(get: { centered }, set: { setCentered($0) }))
                }
            }
            .overlay(alignment: .topTrailing) {
                if hasLocation {
                    Button(action: toggleLocation) {
                        Label(keepsLocation ? "Location kept" : "Location removed",
                              systemImage: keepsLocation ? "location.fill" : "location.slash")
                            .labelStyle(.iconOnly).font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(keepsLocation ? Theme.ink : Color.white)
                            .frame(width: 30, height: 30)
                            .background(keepsLocation ? Theme.ochre : Theme.ink.opacity(0.6), in: Circle())
                    }
                    .buttonStyle(.plain).padding(8)
                    .help(keepsLocation ? "Published with where it was taken. Click to remove that." : "Published without where it was taken. Click to keep it.")
                }
            }
            if !caption.isEmpty {
                Text(caption).font(.system(size: size * 0.85)).foregroundStyle(Theme.muted).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: centered ? .top : .topLeading)
    }
}

/// Lets the view around an editor put pictures in at its cursor (a file or photo picker).
final class EditorHandle {
    var insertPhotos: ([IncomingPhoto]) -> Void = { _ in }
}

nonisolated extension NSAttributedString.Key {
    /// On a list marker that is drawn as a bullet. The value is how deep the item is nested.
    static let mdBullet = NSAttributedString.Key("rlog.bullet")
}

/// Draws list markers as bullets without changing the text: the layout manager is given
/// the bullet's glyph in place of the dash's.
nonisolated final class BulletGlyphs: NSObject, NSLayoutManagerDelegate {
    func layoutManager(_ layoutManager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
                       properties: UnsafePointer<NSLayoutManager.GlyphProperty>, characterIndexes: UnsafePointer<Int>,
                       font: MDFont, forGlyphRange range: NSRange) -> Int {
        guard let storage = layoutManager.textStorage else { return 0 }
        var changed: [CGGlyph]?
        for i in 0..<range.length where characterIndexes[i] < storage.length
            && storage.attribute(.mdBullet, at: characterIndexes[i], effectiveRange: nil) != nil {
            // A different bullet at each depth, three deep, then round again.
            let level = storage.attribute(.mdBullet, at: characterIndexes[i], effectiveRange: nil) as? Int ?? 0
            var bullet: [UniChar] = [[0x2022, 0x25E6, 0x25AA][level % 3]], glyph: [CGGlyph] = [0]
            guard CTFontGetGlyphsForCharacters(font as CTFont, &bullet, &glyph, 1) else { continue }
            if changed == nil { changed = Array(UnsafeBufferPointer(start: glyphs, count: range.length)) }
            changed![i] = glyph[0]
        }
        guard let changed else { return 0 }
        layoutManager.setGlyphs(changed, properties: properties, characterIndexes: characterIndexes, font: font, forGlyphRange: range)
        return range.length
    }
}
