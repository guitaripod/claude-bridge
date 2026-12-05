import Foundation
import Testing

@testable import tailscode_server

/// What a person decides about a conversation lives on the machine that holds it, so every client
/// reads one answer. The promise under test: the later decision wins whatever order they arrive in,
/// and the bridge's own clock — never a client's — decides what is unread.
@Suite struct MarksTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func at(_ offset: TimeInterval) -> Date { now.addingTimeInterval(offset) }

    private func summary(_ id: String = "s", updatedAt: Date? = nil) -> SessionSummary {
        SessionSummary(
            id: id, title: "Chat", model: "sonnet", effort: "medium",
            createdAt: at(-1000), updatedAt: updatedAt ?? at(-100))
    }

    private func marked(_ change: MarkChange, updatedAt: Date? = nil) -> SessionMarks {
        var marks = SessionMarks()
        marks.apply(change, updatedAt: updatedAt, now: now)
        return marks
    }

    @Test func aLaterDecisionWinsAndAnEqualOneApplies() {
        var marks = marked(MarkChange(pinned: true, at: at(-60)))
        marks.apply(MarkChange(pinned: false, at: at(-30)), updatedAt: nil, now: now)
        #expect(marks.pinned == MarkDecision(on: false, at: at(-30)))
        marks.apply(MarkChange(pinned: true, at: at(-30)), updatedAt: nil, now: now)
        #expect(marks.pinned == MarkDecision(on: true, at: at(-30)))
    }

    @Test func aStaleDecisionDeliveredLateIsIgnored() {
        var marks = marked(MarkChange(archived: true, at: at(-10)))
        marks.apply(MarkChange(archived: false, at: at(-500)), updatedAt: nil, now: now)
        #expect(marks.archived == MarkDecision(on: true, at: at(-10)))
    }

    @Test func eachMarkIsDecidedOnItsOwn() {
        var marks = marked(MarkChange(saved: true, pinned: true, at: at(-10)))
        marks.apply(MarkChange(saved: false, pinned: false, archived: true, at: at(-50)), updatedAt: nil, now: now)
        #expect(marks.saved?.on == true)
        #expect(marks.pinned?.on == true)
        #expect(marks.archived == MarkDecision(on: true, at: at(-50)))
    }

    @Test func aSkewedClientClockCannotWinForever() {
        var marks = marked(MarkChange(pinned: true, at: at(7200)))
        #expect(marks.pinned?.at == at(300))
        marks.apply(MarkChange(pinned: false, at: at(301)), updatedAt: nil, now: now)
        #expect(marks.pinned?.on == false)
    }

    @Test func aDecisionWithNoTimeIsMadeNow() {
        let marks = marked(MarkChange(saved: true))
        #expect(marks.saved == MarkDecision(on: true, at: now))
    }

    @Test func decisionTimesKeepWholeSecondsSoTheySurviveARestart() {
        let marks = marked(MarkChange(saved: true, at: at(-10.75)))
        #expect(marks.saved?.at == at(-11))
    }

    @Test func seenIsStampedWithTheBridgesClock() {
        let marks = marked(MarkChange(read: .seen, at: at(-9000)), updatedAt: at(-100))
        #expect(marks.readAt == now)
        #expect(marks.readDecided == at(-9000))
    }

    @Test func unreadSitsTwoSecondsBeforeTheChatLastMoved() {
        let updated = at(-100)
        let marks = marked(MarkChange(read: .unread), updatedAt: updated)
        #expect(marks.readAt == at(-102))
        let moved = marks.readAt.map { updated > $0.addingTimeInterval(1) }
        #expect(moved == true)
    }

    @Test func unreadOfAChatTheBridgeCannotDateFallsBackToNow() {
        #expect(marked(MarkChange(read: .unread)).readAt == at(-2))
    }

    @Test func seenOnAChatAlreadyReadPastItsLastMovementChangesNothingVisible() {
        var marks = marked(MarkChange(read: .seen, at: at(-50)), updatedAt: at(-100))
        let before = marks.readAt
        marks.apply(MarkChange(read: .seen, at: at(-20)), updatedAt: at(-100), now: at(60))
        #expect(marks.readAt == before)
        #expect(marks.readDecided == at(-20))
    }

    @Test func aLateUnreadOlderThanTheLastLookLoses() {
        var marks = marked(MarkChange(read: .seen, at: at(-10)), updatedAt: at(-100))
        marks.apply(MarkChange(read: .unread, at: at(-40)), updatedAt: at(-100), now: now)
        #expect(marks.readAt == now)
    }

    @Test func aChatThatMovedAfterTheLookIsUnreadAgainUntilSeen() {
        var marks = marked(MarkChange(read: .seen), updatedAt: at(-100))
        marks.apply(MarkChange(read: .seen, at: at(20)), updatedAt: at(10), now: at(20))
        #expect(marks.readAt == at(20))
    }

    @Test func aMarkThatChangesNothingLeavesNoEntryBehind() {
        var ledger = MarksLedger()
        let changed = ledger.apply(MarkChange(), to: "s", updatedAt: nil, now: now)
        #expect(!changed)
        #expect(ledger.entries.isEmpty)
    }

    @Test func aRepeatedMarkIsNotAChange() {
        var ledger = MarksLedger()
        let first = ledger.apply(MarkChange(saved: true, at: at(-5)), to: "s", updatedAt: nil, now: now)
        let again = ledger.apply(MarkChange(saved: true, at: at(-5)), to: "s", updatedAt: nil, now: now)
        #expect(first)
        #expect(!again)
    }

    @Test func stampingAlwaysSaysPinnedAndArchivedAndOnlySometimesWhen() {
        var ledger = MarksLedger()
        let bare = ledger.stamping(summary())
        #expect(bare.saved == false)
        #expect(bare.pinned == false)
        #expect(bare.archived == false)
        #expect(bare.pinnedAt == nil)
        #expect(bare.readAt == nil)
        ledger.apply(MarkChange(pinned: true, at: at(-30)), to: "s", updatedAt: nil, now: now)
        ledger.apply(MarkChange(read: .seen), to: "s", updatedAt: nil, now: now)
        let pinned = ledger.stamping(summary())
        #expect(pinned.pinned == true)
        #expect(pinned.pinnedAt == at(-30))
        #expect(pinned.readAt == now)
        ledger.apply(MarkChange(pinned: false, at: at(-10)), to: "s", updatedAt: nil, now: now)
        #expect(ledger.stamping(summary()).pinnedAt == nil)
    }

    @Test func aMarkChangeIsAChangeToTheSummaryTheObserverDiffs() {
        var ledger = MarksLedger()
        let before = ledger.stamping(summary())
        ledger.apply(MarkChange(archived: true), to: "s", updatedAt: nil, now: now)
        #expect(ledger.stamping(summary()) != before)
        let settled = ledger.stamping(summary())
        ledger.apply(MarkChange(archived: true, at: at(-1)), to: "s", updatedAt: nil, now: now)
        #expect(ledger.stamping(summary()) == settled)
    }

    private func keys(_ summary: SessionSummary) throws -> Set<String> {
        let data = try JSONCoding.encoder.encode(summary)
        return Set(try #require(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys)
    }

    @Test func theWireShapeCarriesPinnedAndArchivedEvenWhenFalse() throws {
        var ledger = MarksLedger()
        let plain = try keys(ledger.stamping(summary()))
        #expect(plain.isSuperset(of: ["saved", "pinned", "archived"]))
        #expect(!plain.contains("pinnedAt"))
        #expect(!plain.contains("readAt"))
        ledger.apply(MarkChange(pinned: true, read: .seen), to: "s", updatedAt: nil, now: now)
        let marked = try keys(ledger.stamping(summary()))
        #expect(marked.isSuperset(of: ["saved", "pinned", "pinnedAt", "archived", "readAt"]))
    }

    @Test func aBridgeThatNeverStampedSaysNothingOfMarks() throws {
        let bare = try keys(summary())
        #expect(bare.isDisjoint(with: ["saved", "pinned", "pinnedAt", "archived", "readAt"]))
    }

    private func patch(_ json: String) throws -> SessionPatch {
        try JSONCoding.decoder.decode(SessionPatch.self, from: Data(json.utf8))
    }

    @Test func aPatchNamingNoMarkAndNoTitleIsEmpty() throws {
        #expect(try patch("{}").isEmpty)
        #expect(try patch(#"{"at":"2026-10-10T10:00:00Z"}"#).isEmpty)
        #expect(try patch(#"{"title":"   "}"#).isEmpty)
    }

    @Test func aPatchNamingAnyOneThingIsNotEmpty() throws {
        for body in [
            #"{"title":"New"}"#, #"{"saved":false}"#, #"{"pinned":true}"#,
            #"{"archived":false}"#, #"{"read":"seen"}"#, #"{"read":"unread"}"#,
        ] {
            #expect(try !patch(body).isEmpty, "\(body)")
        }
    }

    @Test func aPatchCarriesTheDecisionTimeAndRefusesAnUnknownReadWord() throws {
        let decoded = try patch(#"{"pinned":true,"read":"seen","at":"2026-10-10T10:00:00Z"}"#)
        #expect(decoded.marks.pinned == true)
        #expect(decoded.marks.read == .seen)
        #expect(decoded.marks.at == Date(timeIntervalSince1970: 1_791_626_400))
        #expect(throws: (any Error).self) { try patch(#"{"read":"maybe"}"#) }
    }

    @Test func aPatchCarriesTheForeignConversationsLastChange() throws {
        let decoded = try patch(#"{"read":"unread","updatedAt":"2026-10-10T10:00:00Z"}"#)
        #expect(decoded.updatedAt == Date(timeIntervalSince1970: 1_791_626_400))
        #expect(try patch(#"{"updatedAt":"2026-10-10T10:00:00Z"}"#).isEmpty)
    }

    @Test func aForeignConversationIsReadAndSetAsideAgainstItsOwnLastChange() {
        var ledger = MarksLedger()
        ledger.apply(MarkChange(read: .seen, at: at(-20)), to: "ses_x", updatedAt: at(-50), now: now)
        #expect(ledger.readMarks(of: ["ses_x"], now: now).marks == ["ses_x": now])
        ledger.apply(MarkChange(read: .unread, at: at(-10)), to: "ses_x", updatedAt: at(-50), now: now)
        let unread = ledger.readMarks(of: ["ses_x"], now: now).marks["ses_x"]
        #expect(unread == at(-52))
    }

    @Test func aLookupAnswersOnlyWhatIsHeldAndKeepsItFromThePrune() {
        var ledger = MarksLedger()
        ledger.apply(MarkChange(read: .seen), to: "ses_x", updatedAt: nil, now: now)
        ledger.apply(MarkChange(pinned: true), to: "ses_p", updatedAt: nil, now: now)
        let later = now.addingTimeInterval(MarksLedger.pruneAfter - 3600)
        let (found, moved) = ledger.readMarks(of: ["ses_x", "ses_p", "ses_never"], now: later)
        #expect(found == ["ses_x": now])
        #expect(moved)
        let pruneDay = now.addingTimeInterval(MarksLedger.pruneAfter + 3600)
        let dropped = ledger.prune(listed: [], now: pruneDay)
        #expect(dropped)
        #expect(ledger.readMarks(of: ["ses_x"], now: pruneDay).marks == ["ses_x": now])
        #expect(ledger.readMarks(of: ["ses_p"], now: pruneDay).marks.isEmpty)
        #expect(ledger.entries["ses_p"] == nil)
    }

    @Test func aLookupAnswerSaysOnlyTheReadMarkOfEachId() throws {
        let answer = MarksLookupAnswer(marks: ["ses_x": .init(readAt: now)])
        let json = try JSONSerialization.jsonObject(with: JSONCoding.encoder.encode(answer))
        let marks = (json as? [String: Any])?["marks"] as? [String: [String: Any]]
        #expect(marks?["ses_x"]?.keys.sorted() == ["readAt"])
    }

    private func scratch() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("marks-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func theLedgerSurvivesARestartExactly() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        var ledger = MarksLedger()
        ledger.apply(
            MarkChange(saved: true, pinned: true, archived: false, read: .unread, at: at(-5)),
            to: "a", updatedAt: at(-100), now: now)
        ledger.apply(MarkChange(saved: false, at: at(-9)), to: "b", updatedAt: nil, now: now)
        ledger.write(to: root.appendingPathComponent("marks.json"))
        let reloaded = MarksLedger.load(
            from: root.appendingPathComponent("marks.json"),
            legacySaved: root.appendingPathComponent("saved.json"), now: now)
        #expect(reloaded == ledger)
    }

    @Test func theFileHasTheDocumentedShape() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        var ledger = MarksLedger()
        ledger.apply(MarkChange(pinned: true, read: .seen, at: at(-5)), to: "a", updatedAt: nil, now: now)
        let url = root.appendingPathComponent("marks.json")
        ledger.write(to: url)
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [String: Any]])
        let entry = try #require(object["a"])
        let pinned = try #require(entry["pinned"] as? [String: Any])
        #expect(pinned["on"] as? Bool == true)
        #expect(pinned["at"] is String)
        #expect(entry["readAt"] is String)
        #expect(entry["readDecided"] is String)
        #expect(entry["saved"] == nil)
    }

    @Test func aBookmarkFromBeforeMarksIsDatedByItsFileSoALaterUnsaveWins() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("saved.json")
        try JSONEncoder().encode(["old", "newer"]).write(to: legacy)
        let written = Date(timeIntervalSince1970: 1_790_000_000)
        try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: legacy.path)
        var existing = MarksLedger()
        existing.apply(MarkChange(saved: false, at: at(-100)), to: "newer", updatedAt: nil, now: now)
        existing.write(to: root.appendingPathComponent("marks.json"))

        var ledger = MarksLedger.load(
            from: root.appendingPathComponent("marks.json"), legacySaved: legacy, now: now)
        #expect(ledger.entries["old"]?.saved == MarkDecision(on: true, at: written))
        #expect(ledger.entries["newer"]?.saved == MarkDecision(on: false, at: at(-100)))
        #expect(ledger.savedIDs == ["old"])

        ledger.apply(MarkChange(saved: false, at: written.addingTimeInterval(1)), to: "old", updatedAt: nil, now: now)
        #expect(ledger.savedIDs.isEmpty)
        ledger.apply(MarkChange(saved: true, at: written.addingTimeInterval(-1)), to: "old", updatedAt: nil, now: now)
        #expect(ledger.savedIDs.isEmpty)
    }

    @Test func aLedgerWithNoFilesIsEmpty() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = MarksLedger.load(
            from: root.appendingPathComponent("marks.json"),
            legacySaved: root.appendingPathComponent("saved.json"), now: now)
        #expect(ledger.entries.isEmpty)
    }

    @Test func marksOfTwoKeepersGoToTheLaterDecisionEachOnItsOwn() {
        var mine = SessionMarks()
        mine.pinned = MarkDecision(on: false, at: at(-30))
        mine.saved = MarkDecision(on: true, at: at(-90))
        mine.readAt = at(-50)
        mine.readDecided = at(-50)
        mine.listedAt = at(-10)
        var theirs = SessionMarks()
        theirs.pinned = MarkDecision(on: true, at: at(-60))
        theirs.saved = MarkDecision(on: false, at: at(-20))
        theirs.archived = MarkDecision(on: true, at: at(-70))
        theirs.readAt = at(-40)
        theirs.readDecided = at(-40)
        theirs.listedAt = at(-500)
        let merged = mine.merging(theirs)
        #expect(merged.pinned == MarkDecision(on: false, at: at(-30)))
        #expect(merged.saved == MarkDecision(on: false, at: at(-20)))
        #expect(merged.archived == MarkDecision(on: true, at: at(-70)))
        #expect(merged.readAt == at(-40))
        #expect(merged.readDecided == at(-40))
        #expect(merged.listedAt == at(-10))
        #expect(theirs.merging(mine).pinned == merged.pinned)
        #expect(theirs.merging(mine).readAt == merged.readAt)
    }

    @Test func anOlderLookFromAnotherKeeperDoesNotUndoALaterOne() {
        var mine = SessionMarks()
        mine.readAt = at(-10)
        mine.readDecided = at(-10)
        var theirs = SessionMarks()
        theirs.readAt = at(-300)
        theirs.readDecided = at(-300)
        #expect(mine.merging(theirs).readAt == at(-10))
        #expect(SessionMarks().merging(theirs).readAt == at(-300))
    }

    @Test func foldingAnotherKeepersMarksInTwiceChangesNothingTheSecondTime() {
        var ledger = MarksLedger()
        ledger.apply(MarkChange(pinned: true, at: at(-30)), to: "mine", updatedAt: nil, now: now)
        var theirs = SessionMarks()
        theirs.saved = MarkDecision(on: true, at: at(-60))
        theirs.listedAt = at(-9000)
        let changed = ledger.merge(["mine": theirs, "new": theirs], now: now)
        #expect(changed)
        #expect(ledger.entries["mine"]?.pinned?.on == true)
        #expect(ledger.entries["mine"]?.saved?.on == true)
        #expect(ledger.entries["new"]?.saved?.on == true)
        #expect(ledger.entries["new"]?.listedAt == now)
        let held = ledger
        let changedAgain = ledger.merge(["mine": theirs, "new": theirs], now: at(600))
        #expect(!changedAgain)
        #expect(ledger == held)
    }

    @Test func pruneForgetsOnlyWhatNothingHasListedForAMonth() {
        var ledger = MarksLedger()
        for id in ["gone", "listed", "recent"] {
            ledger.apply(MarkChange(pinned: true), to: id, updatedAt: nil, now: now)
        }
        let later = now.addingTimeInterval(MarksLedger.pruneAfter + 3600)
        ledger.noteListed(["recent"], now: later.addingTimeInterval(-3600))
        let dropped = ledger.prune(listed: ["listed"], now: later)
        #expect(dropped)
        #expect(Set(ledger.entries.keys) == ["listed", "recent"])
        let droppedAgain = ledger.prune(listed: ["listed"], now: later)
        #expect(!droppedAgain)
    }

    @Test func aSightingIsOnlyWrittenDownWhenItIsADayStale() {
        var ledger = MarksLedger()
        ledger.apply(MarkChange(saved: true), to: "s", updatedAt: nil, now: now)
        let soon = ledger.noteListed(["s", "unmarked"], now: now.addingTimeInterval(3600))
        let stale = ledger.noteListed(["s"], now: now.addingTimeInterval(MarksLedger.listedGrain + 1))
        #expect(!soon)
        #expect(stale)
    }

    private func makeStore(_ root: URL) -> SessionStore {
        SessionStore(
            runner: ClaudeRunner(claudePath: "/usr/bin/true", workdir: root.path, permissionMode: "default"),
            defaults: MachineDefaults(modelOverride: "sonnet", effortOverride: "medium", home: root.path),
            storeURL: root.appendingPathComponent("sessions.json"), projectsDir: root.path)
    }

    private func bookmarks(_ root: URL) -> [String] {
        let data = try? Data(contentsOf: root.appendingPathComponent("saved.json"))
        return data.flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
    }

    @Test func theStoreMarksAnyIdAndStillWritesTheBookmarkFileADowngradeReads() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root)
        #expect(await store.applyMarks("discovered", MarkChange(saved: true, pinned: true), updatedAt: nil))
        #expect(bookmarks(root) == ["discovered"])
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("marks.json").path))
        #expect(await store.applyMarks("discovered", MarkChange(pinned: false), updatedAt: nil))
        #expect(bookmarks(root) == ["discovered"])
        let reopened = makeStore(root)
        let stamped = await reopened.stampingMarks([summary("discovered")])
        #expect(stamped.first?.saved == true)
        #expect(stamped.first?.pinned == false)
    }

    @Test func deletingAConversationTakesItsMarksAndBookmarkWithIt() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root)
        let created = await store.create(CreateRequest(title: "Chat", model: nil, effort: nil))
        await store.applyMarks(created.id, MarkChange(saved: true, archived: true), updatedAt: nil)
        await store.applyMarks("other", MarkChange(pinned: true), updatedAt: nil)
        await store.delete(created.id)
        let reopened = makeStore(root)
        let stamped = await reopened.stampingMarks([summary(created.id), summary("other")])
        #expect(stamped[0].saved == false)
        #expect(stamped[0].archived == false)
        #expect(stamped[1].pinned == true)
        #expect(bookmarks(root).isEmpty)
    }

    @Test func theStoreOnlyPrunesWhatHasGoneUnlisted() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root)
        await store.applyMarks("kept", MarkChange(pinned: true), updatedAt: nil)
        await store.applyMarks("gone", MarkChange(pinned: true), updatedAt: nil)
        let later = Date().addingTimeInterval(MarksLedger.pruneAfter + 3600)
        await store.pruneMarks(listed: ["kept"], now: later)
        let stamped = await store.stampingMarks([summary("kept"), summary("gone")], now: later)
        #expect(stamped[0].pinned == true)
        #expect(stamped[1].pinned == false)
    }
}
