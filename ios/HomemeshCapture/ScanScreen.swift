import RoomPlan
import SwiftUI

/// Scan one or more rooms, name each right after it is scanned, then save them into the house with the names.
/// One scan view and AR session serve all rooms of one scan (they share a frame); after a save or a discard
/// the scan view is replaced by a fresh one, so the next scan starts a new session and never a paused one.
struct ScanScreen: View {
    let houseId: String
    let initialLevel: String
    let replacing: RoomItem?   // set when this re-scans a room: it replaces that room's geometry
    let onUploaded: () -> Void
    var staircase: StairPair? = nil   // set when this scan is of a staircase between those floors, not of a room
    var resume = false                // opened to continue the house's unsaved scan (ScanDrafts), whatever it was made for
    @EnvironmentObject var model: AppModel
    @State private var controller = ScanController()
    @State private var generation = 0
    @State private var sessionFull = false           // RoomPlan said the scan session is full: a new one is offered, not started on its own
    @State private var level = ""
    @State private var levelReason = ""
    @State private var levelTouched = false          // the owner chose a floor: suggestions stop changing it
    @State private var earlierRooms: [RoomItem] = []
    @State private var baro: BaroReading?            // at the start of the running session's first room
    @State private var earlierBaro: [BaroReading?] = []
    @State private var rooms: [CapturedRoom] = []          // the rooms of the running session (one frame)
    @State private var earlier: [[CapturedRoom]] = []      // sessions that ended: each is its own frame and its own scan
    @State private var names: [String: String] = [:]   // by the room's identifier
    @State private var phase = ScanController.Phase.idle
    @State private var busy = false
    @State private var status: SuiMessage?
    @State private var hint = ""
    @State private var cameraProblem = ""
    @State private var liveStairRise: Double?        // a staircase RoomPlan sees right now
    @State private var stairTo = ""                   // where the staircase found in this scan leads ("" = not a staircase)
    @State private var stairTouched = false
    @State private var doorLabels: [String: String] = [:]   // by door id (the scan's own identifiers)
    @State private var labellingDoors = false
    @State private var storyPicks: [Int: String] = [:]   // a floor the owner chose for a story of this scan
    @State private var draftFiles: [String: String] = [:]  // room identifier -> its file in the house's draft
    @State private var draftCreated: Date?                 // set while this screen's rooms are kept as the house's draft
    @State private var draftFailed = false
    @State private var waitingDraft: ScanDraft?            // another unsaved scan of this house, made for a different purpose
    @State private var confirmingDiscard = false
    @FocusState private var focused: String?
    @Environment(\.dismiss) private var dismiss

    private var levels: [LevelRef] { model.summary(houseId)?.levels ?? [] }

    var body: some View {
        ZStack {
            ScanView(controller: controller).id(generation).ignoresSafeArea()   // the camera fills the screen, edge to edge
            VStack(spacing: 10) {   // everything else floats on glass and respects the safe areas
                floatingBar
                if !cameraProblem.isEmpty {
                    VStack(spacing: 8) {
                        Text(cameraProblem).font(.footnote).multilineTextAlignment(.center)
                        Button("Retry") { cameraProblem = ""; replaceController() }.buttonStyle(.borderedProminent)
                    }
                    .padding(12).glass()
                } else if let r = liveStairRise, phase == .running {
                    Text("Staircase found: rises \(String(format: "%.1f", r)) m").font(.subheadline.weight(.semibold)).padding(10).glass()
                } else if !hint.isEmpty {
                    Text(hint).font(.footnote).multilineTextAlignment(.center).padding(10).glass()
                }
                Spacer(minLength: 0)
                controls
            }
            .padding(.horizontal, 12)
        }
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $labellingDoors) {
            NavigationStack {
                ScrollView {
                    DoorLabelsView(doors: ScanDoors.doors(allRooms), walls: ScanDoors.walls(allRooms),
                                   roomNames: allRooms.map { names[$0.identifier.uuidString]?.trimmed ?? "" },
                                   choices: DoorLabelChoices.names(house: earlierRooms.filter { $0.replaced_by == nil }.map(\.name), session: allRooms.map { names[$0.identifier.uuidString] ?? "" },
                                                                   excluding: []),
                                   labels: $doorLabels).padding()
                }
                .navigationTitle("Where do the doors lead?")
                .toolbar { Button("Done") { labellingDoors = false } }
            }
            .presentationDetents([.large])
        }
        .onAppear {
            BaroSampler.shared.start()
            suggestFloor()   // at once from what is known here; refined when the earlier rooms arrive
            bind()
            openDraft()
        }
        .task {
            earlierRooms = (try? await model.client().rooms(house: houseId)) ?? []
            suggestFloor()
        }
        .onDisappear { controller.shutdown(); controller.detach() }   // the rooms stay in the house's draft: nothing is lost by leaving
        .onChange(of: names) { keepDraft() }
        .onChange(of: doorLabels) { keepDraft() }
        .onChange(of: storyPicks) { keepDraft() }
        .onChange(of: level) { keepDraft() }
        .onChange(of: stairTo) { keepDraft() }
        .confirmationDialog("Discard the rooms you scanned?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Discard \(allRooms.count) room\(allRooms.count == 1 ? "" : "s")", role: .destructive) { resetScan(); status = nil }
        } message: { Text("They are not saved anywhere else.") }
        .alert("A scan of this house is not saved", isPresented: Binding(get: { waitingDraft != nil }, set: { if !$0 { waitingDraft = nil } }),
               presenting: waitingDraft) { _ in
            Button("Discard it", role: .destructive) { ScanDrafts.shared.discard(house: houseId); waitingDraft = nil }
            Button("Go back to it", role: .cancel) { waitingDraft = nil; dismiss() }
        } message: { d in
            Text("\(d.roomCount) room\(d.roomCount == 1 ? "" : "s") scanned \(d.updated.formatted(date: .abbreviated, time: .shortened))"
                 + (d.stairFrom != nil ? " (a staircase scan)" : d.replacing != nil ? " (a re-scan of a room)" : "")
                 + " were not saved. Continue it from the house screen (Unsaved scan), or discard it to start this scan.")
        }
        .suiHaptics(status)
    }

    /// Start or finish a room, the rooms' names, the floor, messages and Discard, in one glass panel over the camera.
    private var controls: some View {
        VStack(spacing: 10) {
            if !allRooms.isEmpty || status != nil {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let status { SuiBanner(message: status) { self.status = nil } }
                        ForEach(staircase == nil ? Array(allRooms.indices) : [], id: \.self) { i in
                            let id = allRooms[i].identifier.uuidString
                            TextField("Name room \(i + 1) (required)", text: Binding(get: { names[id] ?? "" }, set: { names[id] = $0 }))
                                .focused($focused, equals: id)
                                .submitLabel(.done)
                                .textFieldStyle(.roundedBorder)
                        }
                        if !allRooms.isEmpty {
                            Text(ScanFindings.summary(allRooms) + (rises.isEmpty ? "" : " Staircase found: rises \(String(format: "%.1f", rises[0])) m.")).font(.footnote)
                            if staircase == nil && !ScanDoors.doors(allRooms).isEmpty {
                                Button { labellingDoors = true } label: {
                                    Label(doorLabels.isEmpty ? "Doors: where do they lead? (optional)" : "Doors: \(doorLabels.count) labelled", systemImage: "door.left.hand.open")
                                }.font(.footnote)
                            }
                            if staircase == nil {
                                Text("Floor").font(.footnote.weight(.semibold))
                                floorPicker
                                if !levelReason.isEmpty { Text("Suggested: \(levelReason).").font(.footnote).foregroundStyle(.secondary) }
                                if stories.count > 1 {
                                    Text("These rooms are on different stories. Floor of each:").font(.footnote.weight(.semibold))
                                    ForEach(stories, id: \.self) { st in
                                        Picker("Story \(st + 1)", selection: Binding(get: { storyFloor(st) }, set: { storyPicks[st] = $0 })) {
                                            ForEach(levels.reversed()) { Text($0.name).tag($0.id) }
                                        }.pickerStyle(.menu)
                                    }
                                }
                                if !rises.isEmpty {
                                    StairFloorPickers(levels: levels, from: level, to: Binding(get: { effectiveStairTo }, set: { stairTo = $0; stairTouched = true }))
                                }
                            }
                        }
                        if !allRooms.isEmpty {
                            Button("Discard scan", role: .destructive) { confirmingDiscard = true }.disabled(phase != .idle || busy).font(.footnote)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 280)
                .scrollBounceBehavior(.basedOnSize)
                .padding(14)   // the fields sit on a plain surface: glass is for the controls floating over the camera
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))
            }
            if allRooms.isEmpty && phase == .idle {
                Text(staircase == nil ? "Tip: go slowly at corners and keep the line where the wall meets the ceiling in view."
                     : "Tip: walk the flight slowly, bottom to top, with the walls beside it in view. RoomPlan shows stairs as one block, not as steps; a banner tells you when it has found them.")
                    .font(.footnote).multilineTextAlignment(.center).padding(10).glass()
            }
            if !RoomCaptureSession.isSupported { SuiNote(.danger, "This device has no LiDAR scanner.").padding(10).glass() }
            if sessionFull {
                VStack(spacing: 8) {
                    Text("The scan session was full. What you scanned is kept. A new session starts from nothing; its rooms join the others by the doors you label.")
                        .font(.footnote).multilineTextAlignment(.center)
                    Text("If scanning fails again at once, close homemesh completely (swipe it away in the app switcher) and open it again.")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("Start a new session") { sessionFull = false; status = nil; newSession() }.buttonStyle(.borderedProminent)
                }
                .padding(12).glass()
            }
            Button { toggle() } label: {
                Text(phase == .running ? (staircase == nil ? "Done with this room" : "Done with the staircase") : phase == .stopping ? "Processing…" : (staircase == nil ? "Start scanning a room" : "Start scanning the staircase"))
                    .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(!RoomCaptureSession.isSupported || phase == .stopping || busy || sessionFull)
        }
        .padding(.bottom, 6)
    }

    /// Back on the left, Save on the right (once a room exists), floating over the camera.
    private var floatingBar: some View {
        HStack {
            Button { dismiss() } label: { Image(systemName: "chevron.backward").font(.headline).frame(width: 44, height: 44) }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Back")
            Spacer()
            if !allRooms.isEmpty {
                Button { Task { await saveScan() } } label: { Text("Save").font(.headline).padding(.horizontal, 12).frame(height: 44) }
                    .buttonStyle(.glassProminent)
                    .disabled(busy || phase != .idle || !allNamed)
                    .accessibilityHint("Saves the scan to \(model.summary(houseId)?.name ?? houseId) on this phone")
            }
        }
        .padding(.top, 4)
    }

    /// The floor to start the picker on, from the floor asked for, the rooms scanned at the same height, or the last used.
    private func suggestFloor() {
        if let staircase { level = staircase.from; levelReason = ""; return }
        guard !levelTouched else { return }
        let others = earlierRooms.compactMap { r in r.level.flatMap { l in r.baro.map { (room: r.name, level: l, baro: $0) } } }
        let asked = replacing?.level ?? (initialLevel.isEmpty ? nil : initialLevel)
        let why = replacing != nil ? "the floor of the room you are re-scanning" : "the floor you started from"
        let s = FloorSuggestion.suggest(levels: levels, current: baro, others: others, preferred: asked, preferredReason: why,
                                        lastUsed: FloorSuggestion.lastUsed(house: houseId))
        level = s?.level ?? levels.first?.id ?? ""
        levelReason = s?.reason ?? ""
    }

    @ViewBuilder private var floorPicker: some View {
        let choice = Binding(get: { level }, set: { level = $0; levelTouched = true; levelReason = "" })
        if levels.count <= 4 {
            Picker("Floor", selection: choice) { ForEach(levels.reversed()) { Text($0.name).tag($0.id) } }.pickerStyle(.segmented)
        } else {
            Picker("Floor", selection: choice) { ForEach(levels.reversed()) { Text($0.name).tag($0.id) } }.pickerStyle(.menu)
        }
    }

    private var allRooms: [CapturedRoom] { earlier.flatMap { $0 } + rooms }

    private var stories: [Int] { StoryFloors.stories(allRooms) }

    /// The floor for one story: the owner's pick, else the default stacking from the chosen floor.
    private func storyFloor(_ story: Int) -> String {
        storyPicks[story] ?? StoryFloors.defaults(stories: stories, base: level, levels: levels)[story] ?? level
    }

    private var rises: [Double] { ScanFindings.stairRises(allRooms) }

    /// The floor the staircase leads to: what the owner picked, else the floor whose height fits the rise.
    private var effectiveStairTo: String {
        stairTouched ? stairTo : (StairGuess.otherFloor(levels: levels, from: level, rise: rises.first) ?? "")
    }

    private var allNamed: Bool { staircase != nil || allRooms.allSatisfy { !(names[$0.identifier.uuidString] ?? "").trimmed.isEmpty } }

    /// The scan's own name is the names of its rooms; there is one name field per room and no other.
    private func scanTitle(_ group: [CapturedRoom]) -> String {
        if staircase != nil { return "Staircase" }
        let joined = group.compactMap { names[$0.identifier.uuidString]?.trimmed }.filter { !$0.isEmpty }.joined(separator: ", ")
        return joined.isEmpty ? Naming.defaultScanName() : String(joined.prefix(80))
    }

    private func bind() {
        controller.onProcessed = { room in
            rooms.append(room)
            suggestFloor()
            status = .success("Room added: name it below.")
            if rooms.count == 1, let old = replacing, names[room.identifier.uuidString] == nil { names[room.identifier.uuidString] = old.name }
            focused = room.identifier.uuidString
            keepDraft(adding: [room])
        }
        controller.onError = { msg in status = .danger("Scan failed: \(msg)") }
        controller.onSessionLost = { message, salvaged in
            if let salvaged {
                rooms.append(salvaged)
                status = .warning(message + " The room scanned so far was kept: name it below.")
                focused = salvaged.identifier.uuidString
                keepDraft(adding: [salvaged])
            } else {
                status = .warning(message)
            }
            if controller.lostForSize {   // say so and wait: starting again on its own would hit the same wall if the phone is still holding the old scene
                Diagnostics.event("session-full", ["rooms_kept": rooms.count, "sessions_before": earlier.count, "alive": ScanController.alive.withLock { $0 }])
                if !rooms.isEmpty { earlier.append(rooms); earlierBaro.append(baro); rooms = []; baro = nil }
                sessionFull = true
            } else {
                newSession()
            }
        }
        controller.onPhase = { phase = $0 }
        controller.onHint = { hint = $0 }
        controller.onCameraProblem = { cameraProblem = $0 }
        controller.onStairsFound = { liveStairRise = $0 }
        phase = controller.phase
    }

    /// A fresh scan view and session for the next scan.
    private func resetScan() {
        sessionFull = false
        rooms = []
        earlier = []
        earlierBaro = []
        baro = nil
        levelTouched = false
        stairTouched = false
        stairTo = ""
        storyPicks = [:]
        doorLabels = [:]
        names = [:]
        ScanDrafts.shared.discard(house: houseId)   // saved or discarded: the draft has done its job
        draftFiles = [:]
        draftCreated = nil
        draftFailed = false
        replaceController()
    }

    /// Writes what is scanned so far to the house's draft (ScanDrafts), so it survives a crash, the app being closed in the background,
    /// or Back. `added` are rooms just finished: their geometry is written once; names, floors and labels are rewritten as they change.
    private func keepDraft(adding added: [CapturedRoom] = []) {
        guard !allRooms.isEmpty else { return }
        var data: [String: Data] = [:]
        var unwritten = 0
        for r in added {
            let id = r.identifier.uuidString
            let file = draftFiles[id] ?? ScanDrafts.file(for: id)
            guard let encoded = try? JSONEncoder().encode(r) else { unwritten += 1; continue }
            data[file] = encoded
            draftFiles[id] = file
        }
        let groups = earlier + (rooms.isEmpty ? [] : [rooms])
        let baros = earlierBaro + (rooms.isEmpty ? [] : [baro])
        var sessions: [ScanDraft.Session] = []
        for (gi, g) in groups.enumerated() {
            let kept = g.compactMap { r in draftFiles[r.identifier.uuidString].map { ScanDraft.Room(file: $0, identifier: r.identifier.uuidString) } }
            if !kept.isEmpty { sessions.append(ScanDraft.Session(rooms: kept, baro: gi < baros.count ? baros[gi] : nil)) }
        }
        let now = Date()
        let created = draftCreated ?? now
        draftCreated = created
        let draft = ScanDraft(house: houseId, created: created, updated: now, replacing: replacing?.key, stairFrom: staircase?.from, stairTo: staircase?.to,
                              level: level, names: names, doorLabels: doorLabels, storyPicks: storyPicks, stairChoice: stairTouched ? stairTo : nil, sessions: sessions)
        do {
            try ScanDrafts.shared.save(draft, newRooms: data)
            if unwritten > 0 { throw ScanDrafts.Failure(message: "a room could not be encoded") }
            draftFailed = false
        } catch {
            Diagnostics.event("draft", ["ok": false, "unwritten": unwritten])
            if !draftFailed { status = .warning("Not every room could be kept on the phone in case the app closes: save the scan soon.") }
            draftFailed = true
        }
    }

    /// The house's unsaved scan, if any: continued here when this screen is the one it was made in (or was opened to continue it), else
    /// the owner chooses between going back to it and discarding it. One draft per house, so a new scan never overwrites an old one.
    private func openDraft() {
        guard allRooms.isEmpty, draftCreated == nil, let d = ScanDrafts.shared.load(house: houseId) else { return }
        if resume || d.matches(replacing: replacing?.key, stairFrom: staircase?.from, stairTo: staircase?.to) { restore(d) } else { waitingDraft = d }
    }

    /// Puts a draft's rooms back on the screen. Each of its sessions stays its own scan (its own frame); the camera starts a new session,
    /// so rooms scanned now are a further scan, placed by their doors as usual.
    private func restore(_ d: ScanDraft) {
        var groups: [[CapturedRoom]] = [], baros: [BaroReading?] = [], files: [String: String] = [:]
        var restoredNames = d.names
        var unread = 0
        let dec = JSONDecoder()
        for s in d.sessions {
            var g: [CapturedRoom] = []
            for r in s.rooms {
                guard let data = try? ScanDrafts.shared.roomData(house: houseId, r), let room = try? dec.decode(CapturedRoom.self, from: data) else { unread += 1; continue }
                let id = room.identifier.uuidString
                if id != r.identifier, let n = d.names[r.identifier] { restoredNames[id] = n }
                files[id] = r.file
                g.append(room)
            }
            if !g.isEmpty { groups.append(g); baros.append(s.baro) }
        }
        let n = groups.reduce(0) { $0 + $1.count }
        let when = d.updated.formatted(date: .abbreviated, time: .shortened)
        Diagnostics.event("draft-restored", ["rooms": n, "unread": unread])
        if n == 0 {
            ScanDrafts.shared.discard(house: houseId)
            status = .warning("A scan from \(when) was not saved, and none of its rooms could be read.")
            return
        }
        earlier = groups
        earlierBaro = baros
        rooms = []
        baro = nil
        names = restoredNames
        doorLabels = d.doorLabels
        storyPicks = d.storyPicks
        if !d.level.isEmpty { level = d.level; levelTouched = true; levelReason = "" }
        if let c = d.stairChoice { stairTo = c; stairTouched = true }
        draftFiles = files
        draftCreated = d.created
        let counted = "\(n) room\(n == 1 ? "" : "s")"
        status = unread == 0
            ? .info("Back: the \(counted) you scanned \(when) and had not saved. Save them, or Discard. Rooms you scan now are a further scan, placed by their doors.")
            : .warning("Back: \(counted) you scanned \(when) and had not saved; \(unread) could not be read. Save them, or Discard.")
        keepDraft()   // rewritten without rooms that could not be read
    }

    private func replaceController() {
        controller.shutdown()
        controller.detach()
        controller = ScanController()
        Diagnostics.event("new-session", ["generation": generation + 1, "alive": ScanController.alive.withLock { $0 }])
        generation += 1
        hint = ""
        cameraProblem = ""
        liveStairRise = nil
        bind()
    }

    /// The running session is over (it hit RoomPlan's limits, failed, or is simply long): what it scanned is kept as
    /// its own scan, and the next room gets a brand-new session, camera view and world frame.
    private func newSession() {
        if !rooms.isEmpty { earlier.append(rooms); earlierBaro.append(baro); rooms = []; baro = nil }
        replaceController()
    }

    private func toggle() {
        if phase == .running { controller.stop(); return }
        if controller.wantsFreshSession {   // before RoomPlan's scene size limit, not after it
            Diagnostics.event("renewal", ["rooms": controller.roomsDone, "seconds": Int(controller.scanSeconds)])
            newSession()
            status = .info("To stay under RoomPlan's size limit this room starts a new session: a new frame, placed by the usual placement step. Tap start again.")
            return
        }
        if baro == nil { baro = BaroSampler.shared.reading }
        controller.start()
    }

    /// The scan goes straight into the house on this phone. If that fails the rooms stay on the screen and in the draft, so nothing is lost.
    private func saveScan() async {
        busy = true
        defer { busy = false }
        do {
            status = .busy("Preparing…")
            let groups = earlier + (rooms.isEmpty ? [] : [rooms])
            let baros = earlierBaro + (rooms.isEmpty ? [] : [baro])
            struct Built {
                let json: Data
                let usdz: URL
                let name: String
                let stair: (from: String, to: String)?
                let roomNames: [String]
            }
            var built: [Built] = []
            FloorSuggestion.remember(level, house: houseId)
            for (gi, g) in groups.enumerated() {   // one scan per session: each session has its own frame
                let (json, usdz) = try await ScanPayload.build(rooms: g, names: names.mapValues { $0.trimmed }, baro: gi < baros.count ? baros[gi] : nil,
                                                                storyLevels: Dictionary(uniqueKeysWithValues: StoryFloors.stories(g).map { ($0, storyFloor($0)) }),
                                                                doorLabels: doorLabels.filter { l in ScanDoors.doors(g).contains { $0.id == l.key } })
                var stair: (from: String, to: String)?
                if let staircase { stair = (staircase.from, staircase.to) }
                else if !ScanFindings.stairRises(g).isEmpty, !effectiveStairTo.isEmpty, !built.contains(where: { $0.stair != nil }) { stair = (level, effectiveStairTo) }
                built.append(Built(json: json, usdz: usdz, name: scanTitle(g), stair: stair, roomNames: g.map { names[$0.identifier.uuidString]?.trimmed ?? "" }))
            }
            let first = replacing.flatMap { $0.description.isEmpty ? nil : $0.description }
            status = .busy("Saving on this phone…")
            var last = ""
            for (n, b) in built.enumerated() {
                let id = try await model.uploader(house: houseId).upload(json: b.json, usdz: b.usdz, name: b.name, level: level, replaces: n == 0 ? (replacing?.key ?? "") : "",
                                                                         purpose: staircase == nil ? "" : "stairs", stairFrom: b.stair?.from ?? "", stairTo: b.stair?.to ?? "")
                last = id
                if n == 0, let first {   // the description carries over to the new scan's room
                    _ = try? await model.client().nameRooms(house: houseId, blob: id, names: b.roomNames, descriptions: b.roomNames.indices.map { $0 == 0 ? first : "" })
                }
            }
            resetScan()
            status = .success(built.count > 1
                ? "Saved \(built.count) scans (they are separate frames). Place each on the plan next."
                : "Saved (scan \(last.prefix(8))). Place the rooms on the plan next.")
            Diagnostics.event("save", ["ok": true, "scans": built.count])
            onUploaded()
        } catch {
            Diagnostics.event("save", ["ok": false, "error": (error as NSError).domain + " " + String((error as NSError).code)])
            status = .danger("Not saved: \(error.localizedDescription). The rooms are still here; try Save again.")
        }
    }
}

/// The system's Liquid Glass, for text and notes floating over the camera (buttons use the system glass button styles).
struct GlassBackground: ViewModifier {
    let radius: CGFloat
    func body(content: Content) -> some View {
        content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius))
    }
}

extension View {
    func glass(_ radius: CGFloat = 20) -> some View { modifier(GlassBackground(radius: radius)) }
}

/// Building the upload (combining rooms, encoding, USDZ export) is heavy: it runs off the main actor so the UI
/// and the camera view never wait for it. Logged and signposted for Console (subsystem `homemesh.capture`).
enum ScanPayload {
    /// The capture JSON in the app's wrapper, each room carrying its name, and the exported USDZ.
    /// One room: that room. Several: combined by StructureBuilder so all share one coordinate frame.
    nonisolated static func build(rooms: [CapturedRoom], names: [String: String], baro: BaroReading? = nil, storyLevels: [Int: String] = [:], doorLabels: [String: String] = [:]) async throws -> (json: Data, usdz: URL) {
        try await Task.detached(priority: .userInitiated) {
            let log = ScanController.log, sp = ScanController.signposter
            let total = sp.beginInterval("build payload")
            defer { sp.endInterval("build payload", total) }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            let usdz = tmp.appendingPathComponent("scan.usdz")
            let enc = JSONEncoder()
            var roomObjects: [[String: Any]]
            if rooms.count == 1 {
                roomObjects = [try object(try enc.encode(rooms[0]))]
                log.notice("exporting USDZ (1 room)")
                try rooms[0].export(to: usdz)
            } else {
                log.notice("combining \(rooms.count) rooms")
                let structure = try await StructureBuilder(options: [.beautifyObjects]).capturedStructure(from: rooms)
                roomObjects = try object(try enc.encode(structure))["rooms"] as? [[String: Any]] ?? []
                log.notice("exporting USDZ (\(rooms.count) rooms)")
                try structure.export(to: usdz)
            }
            // names ride on the room identifiers; if the combined structure gave its rooms new identifiers,
            // fall back to the order the rooms were scanned in
            let known = Set(rooms.map { $0.identifier.uuidString })
            let ids = roomObjects.compactMap { $0["identifier"] as? String }
            let byOrder = ids.allSatisfy { !known.contains($0) } && roomObjects.count == rooms.count
            if byOrder { log.notice("room identifiers changed in the structure: naming by scan order") }
            for i in roomObjects.indices {
                let key = byOrder ? rooms[i].identifier.uuidString : (roomObjects[i]["identifier"] as? String ?? "")
                if let n = names[key], !n.isEmpty { roomObjects[i]["name"] = n }
            }
            var wrapper: [String: Any] = ["format": "homemesh-capture-1", "rooms": roomObjects]
            // rooms on different stories get their own floor (the server imports each on it)
            let floors: [String?] = roomObjects.map { storyLevels[($0["story"] as? Int) ?? 0] }
            if Set(floors.compactMap { $0 }).count > 1 { wrapper["room_levels"] = floors.map { $0 ?? "" } }
            if !doorLabels.isEmpty { wrapper["door_labels"] = doorLabels }
            if let baro {
                wrapper["baro"] = ["session": baro.session, "rel_m": baro.rel_m, "kpa": baro.kpa, "at": baro.at]
            }
            let json = try JSONSerialization.data(withJSONObject: wrapper)
            log.notice("payload ready: \(json.count) bytes")
            return (json, usdz)
        }.value
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Uploader.Failure(message: "Could not read the scan")
        }
        return o
    }
}
