import Foundation
import GRDB

/// Bringing an Obsidian vault's Markdown files in as notes. `scan` only reads and says what
/// would happen; `run` writes. A file named like a day ("2026-11-04.md") becomes that day's
/// daily note; any other becomes a note titled with its file name. Pictures embedded with
/// `![[name.png]]` come along as the note's own photos; pictures no note embeds stay behind.
/// Anything that would collide with a note already here is skipped, never merged or
/// overwritten, so running it again only brings in what's new.
nonisolated struct ObsidianImport: Sendable {
    struct Item: Identifiable, Sendable, Equatable {
        var id: String { path }
        /// Path inside the vault, for showing.
        var path: String
        var url: URL
        /// The file's name without ".md".
        var name: String
        /// "YYYY-MM-DD" when the name is a day.
        var day: String?
        var created: Date
        var modified: Date
        /// Embedded pictures found in the vault, by the name the text uses.
        var images: [String: URL] = [:]
        /// Embedded pictures that aren't in the vault; their embeds are left as written.
        var missing: [String] = []
        /// Why this file is left out; nil when it will be imported.
        var skip: String?

        var target: NoteTarget { day.map(NoteTarget.daily) ?? NoteTarget(id: newID(), day: nil) }
    }

    var folder: URL
    var items: [Item]

    var incoming: [Item] { items.filter { $0.skip == nil } }
    var skipped: [Item] { items.filter { $0.skip != nil } }
    var imageCount: Int { incoming.reduce(0) { $0 + $1.images.count } }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "gif", "webp", "tiff", "bmp"]

    /// The pictures a note embeds the Obsidian way: `![[name.png]]` or `![[name.png|300]]`.
    static func embeds(in text: String) -> [(range: Range<String.Index>, name: String)] {
        text.matches(of: /!\[\[([^\[\]|\n]+)(?:\|[^\[\]\n]*)?\]\]/).compactMap { match in
            let name = match.output.1.trimmingCharacters(in: .whitespaces)
            guard imageExtensions.contains((name as NSString).pathExtension.lowercased()) else { return nil }
            return (match.range, name)
        }
    }

    /// The note's text with each found picture's embed replaced by this app's, on a line of its own.
    static func rewrite(_ text: String, ids: [String: String]) -> String {
        var out = text
        for embed in embeds(in: text).reversed() {
            guard let id = ids[embed.name] else { continue }
            let lead = embed.range.lowerBound == text.startIndex || text[text.index(before: embed.range.lowerBound)].isNewline ? "" : "\n"
            let trail = embed.range.upperBound == text.endIndex || text[embed.range.upperBound].isNewline ? "" : "\n"
            out.replaceSubrange(embed.range, with: lead + NoteEmbed.markdown(id: id) + trail)
        }
        return out
    }

    /// A day's name, if that's what this is and the day exists.
    static func day(named name: String) -> String? {
        guard name.wholeMatch(of: /\d{4}-\d{2}-\d{2}/) != nil, noon(of: name) != nil else { return nil }
        return name
    }

    private static func noon(of day: String) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        let cal = Calendar.current
        guard let date = cal.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)),
              NoteTarget.localDay(date) == day else { return nil }
        return date
    }

    private static func millis(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
    }

    /// Reads the vault and decides, file by file, what an import would do. Writes nothing.
    static func scan(_ folder: URL, db: AppDatabase) throws -> ObsidianImport {
        let keys: [URLResourceKey] = [.isRegularFileKey, .creationDateKey, .contentModificationDateKey]
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys,
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            throw CocoaError(.fileReadNoPermission)
        }
        var notes: [URL] = []
        var pictures: [String: URL] = [:] // Obsidian finds an embed by file name, wherever it is
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let ext = url.pathExtension.lowercased()
            if ext == "md" { notes.append(url) }
            else if imageExtensions.contains(ext), pictures[url.lastPathComponent.lowercased()] == nil {
                pictures[url.lastPathComponent.lowercased()] = url
            }
        }
        notes.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

        let (takenIDs, takenTitles): (Set<String>, Set<String>) = try db.writer.read { db in
            (Set(try String.fetchAll(db, sql: "SELECT id FROM captures")),
             Set(try String.fetchAll(db, sql: "SELECT lower(title) FROM captures WHERE kind = 'note' AND deletion IS NULL AND title IS NOT NULL")))
        }
        var seen = takenTitles
        let root = folder.standardizedFileURL.path
        let items = notes.map { url -> Item in
            let values = try? url.resourceValues(forKeys: Set(keys))
            let modified = millis(values?.contentModificationDate ?? Date())
            var created = millis(min(values?.creationDate ?? modified, modified))
            let name = url.deletingPathExtension().lastPathComponent
            let day = day(named: name)
            // A daily note belongs to its day even when the file was made later (a copied vault).
            if let day, NoteTarget.localDay(created) != day, let noon = noon(of: day) { created = millis(noon) }
            var item = Item(path: String(url.standardizedFileURL.path.dropFirst(root.count + 1)), url: url, name: name,
                            day: day, created: created, modified: max(modified, created))
            guard let text = try? String(contentsOf: url, encoding: .utf8) else {
                item.skip = "Can’t be read as text"
                return item
            }
            for embed in embeds(in: text) {
                if let found = pictures[(embed.name as NSString).lastPathComponent.lowercased()] { item.images[embed.name] = found }
                else if !item.missing.contains(embed.name) { item.missing.append(embed.name) }
            }
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                item.skip = "Empty"
            } else if let day {
                if takenIDs.contains(NoteTarget.daily(day).id) { item.skip = "This day already has a daily note" }
            } else if !seen.insert(name.lowercased()).inserted {
                item.skip = "A note with this title is already here"
            }
            return item
        }
        return ObsidianImport(folder: folder, items: items)
    }

    /// Writes every file `scan` didn't skip as a note that syncs like any other. Each note
    /// keeps its file's dates. Returns how many went in; a file that fails stops the run,
    /// and what went in before it stays.
    @discardableResult
    func run(db: AppDatabase) throws -> Int {
        var count = 0
        for item in incoming {
            let text = try String(contentsOf: item.url, encoding: .utf8)
            let target = item.target
            var ids: [String: String] = [:]
            var attachments: [Attachment] = []
            for (name, url) in item.images.sorted(by: { $0.key < $1.key }) {
                guard let photo = IncomingPhoto(file: url) else { continue } // not a picture after all: the embed stays as written
                let id = newID()
                let path = MediaStore.relativePath(captureId: target.id, attachmentId: id, ext: photo.ext)
                try photo.data.write(to: try MediaStore.prepare(path), options: .atomic)
                var attachment = Attachment(id: id, captureId: target.id, kind: .photo, mime: photo.mime,
                                            bytes: photo.data.count, localPath: path, uploaded: false, createdAt: item.created)
                attachment.previewUploaded = !Attachment.wantsPreview(photo.mime)
                attachments.append(attachment)
                ids[name] = id
            }
            var note = Capture(id: target.id, createdAt: item.created, updatedAt: item.modified, status: .done,
                               kind: "note", dailyDate: item.day)
            note.title = item.day == nil ? item.name : nil
            note.text = Self.rewrite(text, ids: ids)
            let inserted = try db.writer.write { [note, attachments] db in
                // Checked again here: something may have arrived since the scan.
                guard try Capture.fetchOne(db, key: note.id) == nil else { return false }
                try note.insert(db)
                for attachment in attachments { try attachment.insert(db) }
                return true
            }
            if inserted {
                count += 1
            } else {
                for attachment in attachments { try? FileManager.default.removeItem(at: MediaStore.url(for: attachment.localPath)) }
            }
        }
        return count
    }
}
