import XCTest
@testable import HomemeshCapture

/// The unsaved-scan store (ScanDrafts): what the scan screen writes after every finished room, and reads back after a crash or Back.
final class ScanDraftTests: XCTestCase {
    private func store() -> ScanDrafts {
        ScanDrafts(root: FileManager.default.temporaryDirectory.appendingPathComponent("homemesh-drafts-\(UUID().uuidString)", isDirectory: true))
    }

    private func draft(house: String = "h1", sessions: [[String]], names: [String: String] = [:]) -> ScanDraft {
        ScanDraft(house: house, created: Date(timeIntervalSince1970: 1_800_000_000), updated: Date(timeIntervalSince1970: 1_800_000_060),
                  replacing: nil, stairFrom: nil, stairTo: nil, level: "L0", names: names, doorLabels: ["d1": "Hall"], storyPicks: [1: "L1"],
                  stairChoice: nil,
                  sessions: sessions.map { ids in ScanDraft.Session(rooms: ids.map { ScanDraft.Room(file: ScanDrafts.file(for: $0), identifier: $0) },
                                                                    baro: BaroReading(session: "s", rel_m: 0.5, kpa: 101.2, at: 1_800_000_000)) })
    }

    func testADraftAndItsRoomsReadBackAsWritten() throws {
        let s = store()
        let d = draft(sessions: [["A"], ["B", "C"]], names: ["A": "Kitchen", "B": "Hall", "C": "Study"])
        try s.save(d, newRooms: [ScanDrafts.file(for: "A"): Data("a".utf8), ScanDrafts.file(for: "B"): Data("b".utf8), ScanDrafts.file(for: "C"): Data("c".utf8)])
        let back = try XCTUnwrap(s.load(house: "h1"))
        XCTAssertEqual(back, d)
        XCTAssertEqual(back.roomCount, 3)
        XCTAssertEqual(try s.roomData(house: "h1", back.sessions[1].rooms[1]), Data("c".utf8))
    }

    func testRoomsAreWrittenOnceAndNamesAreRewrittenWithoutThem() throws {
        let s = store()
        try s.save(draft(sessions: [["A"]]), newRooms: [ScanDrafts.file(for: "A"): Data("a".utf8)])
        try s.save(draft(sessions: [["A"]], names: ["A": "Pantry"]))   // a name typed later: no room data passed again
        XCTAssertEqual(s.load(house: "h1")?.names["A"], "Pantry")
        XCTAssertEqual(try s.roomData(house: "h1", ScanDraft.Room(file: ScanDrafts.file(for: "A"), identifier: "A")), Data("a".utf8))
    }

    func testADraftNamingARoomThatWasNeverWrittenIsRefusedAndTheOldOneStays() throws {
        let s = store()
        let first = draft(sessions: [["A"]])
        try s.save(first, newRooms: [ScanDrafts.file(for: "A"): Data("a".utf8)])
        XCTAssertThrowsError(try s.save(draft(sessions: [["A", "B"]])))
        XCTAssertEqual(s.load(house: "h1"), first)
    }

    func testRoomFilesTheDraftNoLongerNamesAreRemoved() throws {
        let s = store()
        try s.save(draft(sessions: [["A", "B"]]), newRooms: [ScanDrafts.file(for: "A"): Data("a".utf8), ScanDrafts.file(for: "B"): Data("b".utf8)])
        try s.save(draft(sessions: [["A"]]))
        let files = try FileManager.default.contentsOfDirectory(atPath: s.root.appendingPathComponent("h1").path).sorted()
        XCTAssertEqual(files, [ScanDrafts.file(for: "A"), "draft.json"].sorted())
    }

    func testDiscardRemovesOnlyThatHousesDraft() throws {
        let s = store()
        try s.save(draft(house: "h1", sessions: [["A"]]), newRooms: [ScanDrafts.file(for: "A"): Data("a".utf8)])
        try s.save(draft(house: "h2", sessions: [["B"]]), newRooms: [ScanDrafts.file(for: "B"): Data("b".utf8)])
        s.discard(house: "h1")
        XCTAssertNil(s.load(house: "h1"))
        XCTAssertNotNil(s.load(house: "h2"))
    }

    func testFileNamesAndHouseIdsCannotLeaveTheDraftsFolder() throws {
        let s = store()
        XCTAssertEqual(ScanDrafts.file(for: "../../x"), "x.room.json")
        XCTAssertThrowsError(try s.save(draft(house: "..", sessions: [["A"]]), newRooms: [ScanDrafts.file(for: "A"): Data("a".utf8)]))
        XCTAssertThrowsError(try s.save(draft(sessions: [["A"]]), newRooms: ["../evil.room.json": Data("a".utf8)]))
        XCTAssertNil(s.load(house: "../h1"))
    }

    func testADraftMatchesOnlyTheScreenItWasMadeIn() {
        var d = draft(sessions: [["A"]])
        XCTAssertTrue(d.matches(replacing: nil, stairFrom: nil, stairTo: nil))
        XCTAssertFalse(d.matches(replacing: "room-key", stairFrom: nil, stairTo: nil))
        d.stairFrom = "L0"; d.stairTo = "L1"
        XCTAssertTrue(d.matches(replacing: nil, stairFrom: "L0", stairTo: "L1"))
        XCTAssertFalse(d.matches(replacing: nil, stairFrom: nil, stairTo: nil))
    }
}
