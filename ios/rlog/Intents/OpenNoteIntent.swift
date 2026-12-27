import AppIntents
import GRDB

/// A note, as Shortcuts sees it: picked by name when the shortcut is made, found again by id.
nonisolated struct NoteEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Note")
    static let defaultQuery = NoteQuery()

    let id: String
    let name: String
    let day: String?

    init(_ note: Capture) {
        id = note.id
        name = note.noteName
        day = note.dailyDate
    }

    var displayRepresentation: DisplayRepresentation {
        day == nil ? DisplayRepresentation(title: "\(name)") : DisplayRepresentation(title: "\(name)", subtitle: "Daily note")
    }
}

nonisolated struct NoteQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [NoteEntity] {
        try await AppDatabase.shared.writer.read { db in
            try Capture.filter(keys: identifiers).filter(Column("kind") == "note" && Capture.Columns.deletion == nil)
                .fetchAll(db).map(NoteEntity.init)
        }
    }

    func entities(matching string: String) async throws -> [NoteEntity] {
        try await AppDatabase.shared.writer.read { db in
            try AppDatabase.notes(db, query: string).prefix(50).map(NoteEntity.init)
        }
    }

    /// The most recently edited notes, offered before anything is typed.
    func suggestedEntities() async throws -> [NoteEntity] {
        try await entities(matching: "")
    }
}

/// Opens one note. In Shortcuts: add "Open Note", pick the note, then Add to Home Screen.
struct OpenNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Note"
    static let description = IntentDescription("Open a note in rlog.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(title: "Note") var note: NoteEntity

    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$note)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        AppModel.shared.openNote = NoteTarget(id: note.id, day: note.day)
        return .result()
    }
}

/// Opens the daily note of whatever day it is when the shortcut runs.
struct OpenTodayNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Today's Note"
    static let description = IntentDescription("Open today's daily note in rlog.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @MainActor
    func perform() async throws -> some IntentResult {
        AppModel.shared.openNote = .today()
        return .result()
    }
}
