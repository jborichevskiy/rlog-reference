import Foundation
import GRDB
import Testing
@testable import rlog

/// The agent's answers: `[[id]]` markers becoming chips, and the event stream becoming a turn.
@MainActor
struct AgentTests {
    // MARK: Markers

    @Test func pullsMarkersOutOfBullets() {
        let lines = AgentAnswer.parse("""
            - "Get another box" — star-drive screws [[74ffd020]]
            - drill bits [[74FFD020]] [[7d39e039]]

            maybe:
            - pumice stone [[f93f5904]]
            """)
        #expect(lines.map(\.kind) == [.bullet, .bullet, .heading, .bullet])
        #expect(lines[0].text == "\"Get another box\" — star-drive screws")
        #expect(lines[0].refs == ["74ffd020"])
        #expect(lines[1].refs == ["74ffd020", "7d39e039"]) // lowercased
        #expect(lines[1].text == "drill bits")
        #expect(lines[3].unsure && !lines[0].unsure)
    }

    @Test func fullIdsShortenToThePrefix() {
        let lines = AgentAnswer.parse("- screws [[74ffd020-5999-4cfb-baab-fa9fd5bf0f2d]]")
        #expect(lines[0].refs == ["74ffd020"])
    }

    @Test func dropsMarkersThatArentIds() {
        let lines = AgentAnswer.parse("- screws [[see above]] [[74ff]] and [[]] bolts [[zzzzzzzz]]")
        #expect(lines[0].text == "screws and bolts")
        #expect(lines[0].refs.isEmpty)
    }

    @Test func hidesAMarkerStillStreaming() {
        #expect(AgentAnswer.parse("- screws [[74", streaming: true)[0].text == "screws")
        #expect(AgentAnswer.parse("- screws [", streaming: true)[0].text == "screws")
        #expect(AgentAnswer.parse("- screws [[74ffd020]]\n- bits [[7d", streaming: true).map(\.refs) == [["74ffd020"], []])
        // Once it's done, a broken marker is just text.
        #expect(AgentAnswer.parse("- screws [[74")[0].text == "screws [[74")
    }

    @Test func plainAnswersStillWork() {
        let lines = AgentAnswer.parse("Nothing in your logs matches that.")
        #expect(lines == [.init(kind: .text, text: "Nothing in your logs matches that.", refs: [], unsure: false)])
    }

    @Test func findsCapturesByPrefix() throws {
        let db = try AppDatabase(path: ":memory:")
        let id = newID()
        let c = Capture(id: id, createdAt: Date(), updatedAt: Date(), text: "drill", status: .done)
        try db.writer.write { try c.insert($0) }
        let found = try db.writer.read { try AppDatabase.captures($0, idPrefixes: [String(id.prefix(8)), "00000000"]) }
        #expect(found.map(\.id) == [id])
    }

    // MARK: Events

    private func event(_ json: String) throws -> AgentEvent {
        try JSONDecoder().decode(AgentEvent.self, from: Data(json.utf8))
    }

    @Test func eventsBuildATurn() throws {
        var turn = AgentTurn(question: "what tools?")
        var blocks: [String] = []
        let stream = [
            #"{"type":"message_start","message":{"role":"user","content":"what tools?"}}"#,
            #"{"type":"message_start","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Let me"}]}}"#,
            #"{"type":"tool_execution_start","toolCallId":"a","toolName":"rlog_search","args":{"query":"drill*"}}"#,
        ]
        for json in stream { turn.apply(try event(json), blocks: &blocks) }
        #expect(turn.stepsLabel == "SEARCHING “DRILL*”…")
        #expect(turn.answer.isEmpty)

        let rest = [
            #"{"type":"tool_execution_end","toolCallId":"a","toolName":"rlog_search"}"#,
            #"{"type":"message_start","message":{"role":"assistant","content":[{"type":"thinking","thinking":"I have"}]}}"#,
            #"{"type":"message_update","changes":[{"type":"text_start","contentIndex":1,"block":{"type":"text","text":"- screws [[74"}}]}"#,
        ]
        for json in rest { turn.apply(try event(json), blocks: &blocks) }
        #expect(turn.answer == "- screws [[74")
        #expect(AgentAnswer.parse(turn.answer, streaming: true)[0].text == "screws")

        let end = [
            #"{"type":"message_update","changes":[{"type":"text_delta","contentIndex":1,"delta":"ffd020]]\n- bits"}]}"#,
            #"{"type":"message_end","entry":{"model":[{"role":"assistant","content":[{"type":"thinking","thinking":"x"},{"type":"text","text":"- screws [[74ffd020]]\n- bits"}]}]}}"#,
            #"{"type":"settled","submissionId":566,"status":"done"}"#,
        ]
        for json in end { turn.apply(try event(json), blocks: &blocks) }
        #expect(turn.answer == "- screws [[74ffd020]]\n- bits")
        #expect(turn.state == .done)
        #expect(turn.stepsLabel == "1 STEP")
        #expect(turn.steps.first?.text == "searched “drill*”")
    }

    @Test func settledWithoutDoneIsAFailure() throws {
        var turn = AgentTurn(question: "q")
        var blocks: [String] = []
        turn.apply(try event(#"{"type":"settled","status":"error","reason":"model timeout"}"#), blocks: &blocks)
        #expect(turn.state == .failed("model timeout"))
    }

    // MARK: Past conversations

    @Test func turnsFromTheServerKeepStepsAndState() throws {
        let json = #"""
            [{"question":"what do I need to order?","asked_at":"2026-10-29T05:34:36.436Z","answer":"- toilet paper [[eb69a166]]",
              "state":"done","steps":[{"id":"c1","tool":"rlog_search","detail":"order OR buy"},{"id":"c2","tool":"rlog_read","detail":null}]},
             {"question":"and archived?","asked_at":null,"answer":"","state":"working","steps":[{"id":"c3","tool":"sql","detail":null}]},
             {"question":"x","asked_at":null,"answer":"","state":"stopped","steps":[]}]
            """#
        let turns = try JSONDecoder().decode([AgentTurn.Record].self, from: Data(json.utf8)).map(AgentTurn.init)
        #expect(turns.map(\.state) == [.done, .working, .stopped])
        #expect(turns[0].stepsLabel == "2 STEPS")
        #expect(turns[0].steps.first?.text == "searched “order OR buy”")
        // A turn still running shows its open step, as a live one would.
        #expect(turns[1].stepsLabel == "QUERYING…")
    }

    @Test func convoDateParsesWithMilliseconds() throws {
        let c = try JSONDecoder().decode(AgentConvo.self, from: Data(#"{"id":"708","title":"t","created_at":"x","mode":"search","updated_at":"2026-10-29T05:34:36.436Z"}"#.utf8))
        let updated = try #require(c.updated)
        #expect(abs(updated.timeIntervalSince1970 - 1_793_252_076.436) < 0.001)
    }
}
