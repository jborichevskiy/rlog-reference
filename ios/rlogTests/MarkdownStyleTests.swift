import UIKit
import GRDB
import ImageIO
import UniformTypeIdentifiers
import Testing
@testable import rlog

/// The note editor: Markdown styled in place, ⌘B and ⌘I, and photos put straight into a note.
@MainActor
struct MarkdownStyleTests {
    private let id = "aaaaaaaa-0000-4000-8000-000000000001"

    private func styled(_ text: String, active: NSRange? = nil, photo: CGFloat = 200) -> (NSTextStorage, [MarkdownStyle.Photo]) {
        let storage = NSTextStorage(string: text)
        let photos = MarkdownStyle.apply(to: storage, size: 16, active: active) { _ in photo }
        return (storage, photos)
    }

    private func font(_ storage: NSTextStorage, at text: String) -> UIFont {
        storage.attribute(.font, at: (storage.string as NSString).range(of: text).location, effectiveRange: nil) as! UIFont
    }

    @Test func marksHideOutsideTheParagraphBeingEdited() {
        let text = "# Title\n**bold** and *slanted* and `code`\n[site](https://example.com) [[Other note]]"
        let (plain, _) = styled(text)
        #expect(plain.string == text) // only attributes change
        #expect(font(plain, at: "# ").pointSize < 1)
        #expect(font(plain, at: "Title").pointSize > 24)
        #expect(font(plain, at: "**").pointSize < 1)
        #expect(font(plain, at: "bold").fontDescriptor.symbolicTraits.contains(.traitBold))
        #expect(!font(plain, at: "and").fontDescriptor.symbolicTraits.contains(.traitBold))
        let slanted = (text as NSString).range(of: "slanted").location
        #expect(plain.attribute(.obliqueness, at: slanted, effectiveRange: nil) != nil)
        #expect(font(plain, at: "code").fontName.lowercased().contains("mono"))
        #expect(font(plain, at: "](https").pointSize < 1)
        #expect(font(plain, at: "site").pointSize == 16)
        #expect(font(plain, at: "[[").pointSize < 1)

        // In the paragraph with the cursor, the marks are there to edit.
        let second = (text as NSString).paragraphRange(for: (text as NSString).range(of: "bold"))
        let (editing, _) = styled(text, active: second)
        #expect(font(editing, at: "**").pointSize == 16)
        #expect(font(editing, at: "# ").pointSize < 1)
    }

    @Test func aPhotoLineLeavesRoomForItsPicture() throws {
        let text = "Before\n![Looking east](attachment:\(id.uppercased()) \"no location\")\n![Photo](attachment:\(id))\n```\n![Photo](attachment:\(id))\n```"
        let (storage, photos) = styled(text)
        #expect(photos.map(\.caption) == ["Looking east", ""])
        #expect(photos.map(\.keepsLocation) == [false, true])
        #expect(photos.map(\.id) == [id, id])
        let style = try #require(storage.attribute(.paragraphStyle, at: photos[0].line.location, effectiveRange: nil) as? NSParagraphStyle)
        #expect(style.paragraphSpacing == MarkdownStyle.paragraph(16).paragraphSpacing + 200)
        #expect(font(storage, at: "![Looking").pointSize < 1)
    }

    @Test func boldAndItalicWrapAndUnwrap() {
        func run(_ text: String, _ selected: String?, bold: Bool, at cursor: Int? = nil) -> (String, String) {
            let range = selected.map { (text as NSString).range(of: $0) } ?? NSRange(location: cursor!, length: 0)
            let edit = EmphasisEdit(text, selection: range, bold: bold)
            let out = (text as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
            return (out, (out as NSString).substring(with: edit.selection))
        }
        #expect(run("a word here", "word", bold: true) == ("a **word** here", "word"))
        #expect(run("a **word** here", "word", bold: true) == ("a word here", "word"))
        #expect(run("a **word** here", "**word**", bold: true) == ("a word here", "word"))
        #expect(run("a word here", "word", bold: false) == ("a *word* here", "word"))
        #expect(run("a *word* here", "word", bold: false) == ("a word here", "word"))
        // Italic inside bold adds a star instead of taking one of bold's.
        #expect(run("a **word** here", "word", bold: false) == ("a ***word*** here", "word"))
        #expect(run("a ***word*** here", "word", bold: false) == ("a **word** here", "word"))
        // Nothing selected: an empty pair to type into, and the same key again takes it back.
        #expect(run("ab", nil, bold: true, at: 1) == ("a****b", ""))
        #expect(run("a****b", nil, bold: true, at: 3) == ("ab", ""))
    }

    @Test func listsNestAndContinue() throws {
        func apply(_ text: String, _ edit: ListEdit?) -> String? {
            edit.map { e in
                let out = (text as NSString).replacingCharacters(in: e.range, with: e.replacement) as NSString
                return out.substring(to: e.selection.location) + "|" + out.substring(from: e.selection.location)
            }
        }
        func end(_ text: String) -> NSRange { NSRange(location: (text as NSString).length, length: 0) }
        // Return: the next item, the same marker and depth.
        #expect(apply("- tea", .newline("- tea", selection: end("- tea"))) == "- tea\n- |")
        #expect(apply("\t- tea", .newline("\t- tea", selection: end("\t- tea"))) == "\t- tea\n\t- |")
        #expect(apply("9. tea", .newline("9. tea", selection: end("9. tea"))) == "9. tea\n10. |")
        #expect(apply("- [x] tea", .newline("- [x] tea", selection: end("- [x] tea"))) == "- [x] tea\n- [ ] |")
        // On an empty item it steps out a level, then leaves the list.
        #expect(apply("a\n\t- ", .newline("a\n\t- ", selection: end("a\n\t- "))) == "a\n- |")
        #expect(apply("a\n- ", .newline("a\n- ", selection: end("a\n- "))) == "a\n|")
        #expect(ListEdit.newline("plain", selection: end("plain")) == nil)
        // Tab and Shift-Tab move items in and out; other lines are left to the key.
        #expect(apply("- a\n- b", .indent("- a\n- b", selection: end("- a\n- b"), out: false)) == "- a\n\t- b|")
        #expect(apply("- a\n\t- b", .indent("- a\n\t- b", selection: end("- a\n\t- b"), out: true)) == "- a\n- b|")
        #expect(ListEdit.indent("plain", selection: end("plain"), out: false) == nil)

        // Drawn: a bullet at each depth, deeper ones further in, and indented text under an item wraps in line.
        let text = "- one\n\t- two\n\tunder two, no marker\n\t\t- three"
        let (storage, _) = styled(text)
        func level(_ word: String) -> Int? {
            storage.attribute(.mdBullet, at: (text as NSString).range(of: word).location - 2, effectiveRange: nil) as? Int
        }
        func headIndent(_ word: String) -> CGFloat {
            (storage.attribute(.paragraphStyle, at: (text as NSString).range(of: word).location, effectiveRange: nil) as! NSParagraphStyle).headIndent
        }
        #expect([level("one"), level("two"), level("three")] == [0, 1, 2])
        #expect(headIndent("one") < headIndent("two") && headIndent("two") < headIndent("three"))
        #expect(headIndent("under two") == MarkdownStyle.indent(16))
    }

    @Test func embedsInTheText() {
        let embed = NoteEmbed.markdown(id: id)
        #expect(NoteEmbed.ids(in: "x \(embed) y ![a](attachment:\(id.uppercased()))") == [id])
        let off = NoteEmbed.line("![Roof](attachment:\(id))", keepsLocation: false)
        #expect(off == "![Roof](attachment:\(id) \"no location\")")
        #expect(NoteEmbed.line(off, keepsLocation: true) == "![Roof](attachment:\(id))")
        #expect(NoteEmbed.insertion([id], in: "", at: NSRange(location: 0, length: 0)) == embed + "\n\n")
        // A width rides after the caption.
        #expect(NoteEmbed.markdown(id: id, width: 400) == "![Photo|400](attachment:\(id))")
        #expect(NoteEmbed.sized("Roof | 300").width == 300 && NoteEmbed.sized("Roof | 300").caption == "Roof ")
        #expect(NoteEmbed.sized("a|b").width == nil)
        #expect(NoteEmbed.line(off, width: 400) == "![Roof|400](attachment:\(id) \"no location\")")
        #expect(NoteEmbed.line("![Roof|400](attachment:\(id))", width: nil) == "![Roof](attachment:\(id))")
        #expect(NoteEmbed.line("![Roof|400](attachment:\(id))", width: 600) == "![Roof|600](attachment:\(id))")
        // One with a width is centred unless it says left, and a new width keeps that.
        #expect(NoteEmbed.sized("Roof|400|left").left && !NoteEmbed.sized("Roof|400").left)
        #expect(NoteEmbed.line("![Roof|400](attachment:\(id))", width: 400, centered: false) == "![Roof|400|left](attachment:\(id))")
        #expect(NoteEmbed.line("![Roof|400|left](attachment:\(id))", width: 600) == "![Roof|600|left](attachment:\(id))")
        #expect(NoteEmbed.line("![Roof|400|left](attachment:\(id))", width: 400, centered: true) == "![Roof|400](attachment:\(id))")
        #expect(NoteEmbed.insertion([id], in: "ab", at: NSRange(location: 1, length: 0)) == "\n\n" + embed + "\n\n")
        #expect(NoteEmbed.insertion([id], in: "a\n\n\n\nb", at: NSRange(location: 3, length: 0)) == embed)
    }

    private func picture(_ type: UTType, size: CGSize = CGSize(width: 40, height: 30)) -> Data {
        let image = UIGraphicsImageRenderer(size: size).image { _ in UIColor.red.setFill(); UIRectFill(CGRect(origin: .zero, size: size)) }
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image.cgImage!, [kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 40.0, kCGImagePropertyGPSLatitudeRef: "N"]] as CFDictionary)
        CGImageDestinationFinalize(dest)
        return data as Data
    }

    @Test func aPictureKeepsItsFileUnlessBrowsersCannotShowIt() throws {
        let jpeg = picture(.jpeg)
        let kept = try #require(IncomingPhoto(jpeg))
        #expect(kept.data == jpeg && kept.mime == "image/jpeg" && kept.ext == "jpg")
        #expect(IncomingPhoto(picture(.png))?.mime == "image/png")
        let gif = picture(.gif)
        let moving = try #require(IncomingPhoto(gif))
        #expect(moving.data == gif && moving.mime == "image/gif" && moving.ext == "gif")
        let tiff = try #require(IncomingPhoto(picture(.tiff)))
        #expect(tiff.mime == "image/jpeg" && tiff.data != jpeg)
        #expect(IncomingPhoto(Data("not a picture".utf8)) == nil)
        // One taller than it is wide starts at the portrait width; the rest have none.
        #expect(kept.width == nil)
        #expect(IncomingPhoto(picture(.png, size: CGSize(width: 30, height: 60)))?.width == NoteEmbed.portraitWidth)

        // A video is told by how its file starts, and kept as it is.
        let mp4 = Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8) + Data(count: 12) + Data("frames".utf8)
        let clip = try #require(IncomingPhoto(mp4))
        #expect(clip.data == mp4 && clip.mime == "video/mp4" && clip.ext == "mp4")
        #expect(IncomingPhoto(Data([0x1a, 0x45, 0xdf, 0xa3, 0x9f, 0x42, 0x82, 0x84]) + Data("webm".utf8) + Data(count: 8))?.mime == "video/webm")
        #expect(IncomingPhoto(Data([0, 0, 0, 0x14]) + Data("ftypqt  ".utf8) + Data(count: 8)) == nil)
        #expect(Attachment.wantsPreview("video/mp4") && !Attachment.wantsPreview("video/webm"))

        let url = FileManager.default.temporaryDirectory.appending(path: "\(newID()).jpg")
        try jpeg.write(to: url)
        #expect(IncomingPhoto.hasLocation(at: url))
    }

    @Test func aPhotoBelongsToItsNoteAndGoesWhenItsEmbedDoes() throws {
        let store = try AppDatabase(path: ":memory:")
        let target = NoteTarget(id: newID(), day: nil)
        let photo = try #require(IncomingPhoto(picture(.jpeg)))
        let text = "Roof\n\n\(NoteEmbed.markdown(id: id))\n"
        var note = try #require(try store.saveNote(target, previous: nil, title: "Post", text: text))
        try store.addNotePhoto(photo, id: id, to: note.id)

        var photos = try store.writer.read { try Attachment.filter(Attachment.Columns.captureId == note.id).fetchAll($0) }
        #expect(photos.map(\.id) == [id])
        #expect(photos[0].uploaded == false && photos[0].mime == "image/jpeg")
        #expect(try Data(contentsOf: MediaStore.url(for: photos[0].localPath)) == photo.data)
        // It's the note's, not a capture: nothing new in the feed.
        #expect(try store.writer.read { try AppDatabase.recentSummaries($0) }.isEmpty)

        // The embed is deleted. While the note is still to sync, the photo stays.
        note = try #require(try store.writer.read { try Capture.fetchOne($0, key: note.id) })
        note = try #require(try store.saveNote(target, previous: note, title: "Post", text: "Roof"))
        try store.pruneNotePhotos(note.id)
        #expect(try store.writer.read { try Attachment.fetchCount($0) } == 1)
        try store.writer.write { db in
            var synced = note
            synced.syncedUpdatedAt = synced.updatedAt
            try synced.update(db)
        }
        try store.pruneNotePhotos(note.id)
        photos = try store.writer.read { try Attachment.fetchAll($0) }
        #expect(photos.isEmpty)
        #expect(try store.writer.read { try String.fetchAll($0, sql: "SELECT id FROM attachment_deletes") } == [id])
    }

    @Test func picturesFarDownALongNoteSitUnderTheirLines() {
        let id = "aaaaaaaa-0000-4000-8000-000000000001"
        let words = String(repeating: "Some words that wrap across a few lines of the page. ", count: 6)
        let view = WritingView()
        view.frame = CGRect(x: 0, y: 0, width: 393, height: 800)
        view.text = (0..<12).map { _ in words + "\n" + NoteEmbed.markdown(id: id) + "\n" }.joined(separator: "\n")
        view.decorate()
        // Everything laid out, as it is once the note has been scrolled through.
        view.layoutManager.ensureLayout(for: view.textContainer)
        let text = view.text as NSString
        var lines: [CGRect] = []
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: [.byParagraphs]) { line, range, _, _ in
            guard line?.hasPrefix("![") == true else { return }
            lines.append(view.layoutManager.lineFragmentRect(forGlyphAt: view.layoutManager.glyphIndexForCharacter(at: NSMaxRange(range) - 1), effectiveRange: nil))
        }
        let pictures = view.subviews.filter { String(describing: type(of: $0)).contains("Hosting") }.map(\.frame).sorted { $0.minY < $1.minY }
        #expect(pictures.count == 12 && lines.count == 12)
        for (picture, line) in zip(pictures, lines) {
            #expect(picture.minY >= line.minY + view.textContainerInset.top && picture.maxY <= line.maxY + view.textContainerInset.top)
        }
    }

    @Test func pastingAPictureIntoANoteEmbedsIt() throws {
        var value = "Roof"
        var got: [(id: String, photo: IncomingPhoto)] = []
        let delegate = NoteTextEditor.Coordinator(text: .init(get: { value }, set: { value = $0 }))
        let view = WritingView()
        view.delegate = delegate
        view.onPhotos = { got += $0 }
        view.text = value
        view.selectedRange = NSRange(location: 4, length: 0)
        let board = UIPasteboard.withUniqueName()
        board.setData(picture(.jpeg), forPasteboardType: UTType.jpeg.identifier)
        view.pasteboard = board
        view.paste(nil)
        #expect(got.count == 1)
        #expect(value == "Roof\n\n" + NoteEmbed.markdown(id: got[0].id) + "\n\n")
        #expect(got[0].photo.data == picture(.jpeg))
    }
}
