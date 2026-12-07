import Foundation

/// A scan that is not saved yet, kept on disk from the moment its first room is finished until it is saved or discarded, so a crash,
/// a RoomPlan hang, the phone closing the app in the background, or Back never loses the rooms (review #100, Q3).
/// One draft per house: the scan screen of a house either continues it or asks what to do with it first.
struct ScanDraft: Codable, Hashable, Sendable {
    /// One finished room: its `CapturedRoom` encoded in `file`, and the identifier it had when scanned (names and door labels are keyed by it).
    struct Room: Codable, Hashable, Sendable {
        var file: String
        var identifier: String
    }

    /// The rooms of one scan session: they share a frame, and are saved as one scan.
    struct Session: Codable, Hashable, Sendable {
        var rooms: [Room]
        var baro: BaroReading?
    }

    var house: String
    var created: Date
    var updated: Date
    var replacing: String?            // the key of the room this scan re-scans
    var stairFrom: String?            // set for a scan of a staircase between these floors
    var stairTo: String?
    var level: String
    var names: [String: String] = [:]           // by room identifier
    var doorLabels: [String: String] = [:]      // by door id
    var storyPicks: [Int: String] = [:]         // a floor the owner chose for a story
    var stairChoice: String?                    // where the staircase found in the scan leads, when the owner chose it
    var sessions: [Session]

    var roomCount: Int { sessions.reduce(0) { $0 + $1.rooms.count } }

    /// Whether a scan screen opened for this re-scan (or staircase, or neither) is the one this draft was made in.
    func matches(replacing key: String?, stairFrom from: String?, stairTo to: String?) -> Bool {
        replacing == key && stairFrom == from && stairTo == to
    }
}

/// The drafts on this phone: `<root>/<house>/draft.json` and one `<room>.room.json` per finished room, under Application Support
/// (not Documents, which the Files app shows).
struct ScanDrafts: Sendable {
    let root: URL

    static let shared: ScanDrafts = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("scan-drafts", isDirectory: true)
        return ScanDrafts(root: base)
    }()

    struct Failure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The file name a room is kept under (room identifiers are UUIDs).
    static func file(for identifier: String) -> String {
        let safe = identifier.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return (safe.isEmpty ? UUID().uuidString : safe) + ".room.json"
    }

    private func folder(_ house: String) throws -> URL {
        guard !house.isEmpty, !house.contains("/"), house != ".", house != ".." else { throw Failure(message: "bad house id") }
        return root.appendingPathComponent(house, isDirectory: true)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// The house's draft, if there is one that can be read.
    func load(house: String) -> ScanDraft? {
        guard let dir = try? folder(house), let data = try? Data(contentsOf: dir.appendingPathComponent("draft.json")) else { return nil }
        return try? Self.decoder.decode(ScanDraft.self, from: data)
    }

    /// The encoded room kept for `room` of a draft.
    func roomData(house: String, _ room: ScanDraft.Room) throws -> Data {
        try Data(contentsOf: try folder(house).appendingPathComponent(room.file))
    }

    /// Writes the draft: the new rooms' files first, then `draft.json` (each write atomic), then removes room files the draft no longer
    /// names. Refuses a draft that names a room file that is neither given nor already on disk, so `draft.json` never points at nothing.
    func save(_ draft: ScanDraft, newRooms: [String: Data] = [:]) throws {
        let dir = try folder(draft.house)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for (file, data) in newRooms {
            guard file == (file as NSString).lastPathComponent, file.hasSuffix(".room.json") else { throw Failure(message: "bad room file name") }
            try data.write(to: dir.appendingPathComponent(file), options: .atomic)
        }
        let named = Set(draft.sessions.flatMap { $0.rooms.map(\.file) })
        for f in named where !fm.fileExists(atPath: dir.appendingPathComponent(f).path) {
            throw Failure(message: "a room of the scan was not written")
        }
        try Self.encoder.encode(draft).write(to: dir.appendingPathComponent("draft.json"), options: .atomic)
        let present = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        for f in present where f.hasSuffix(".room.json") && !named.contains(f) {
            try? fm.removeItem(at: dir.appendingPathComponent(f))
        }
    }

    /// Removes the house's draft and its rooms.
    func discard(house: String) {
        guard let dir = try? folder(house) else { return }
        try? FileManager.default.removeItem(at: dir)
    }
}
