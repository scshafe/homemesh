import HomemeshCore
import QuickLook
import SwiftUI

/// A house: its floors, each with its rooms; one obvious button to add a room scan.
struct HouseView: View {
    let houseId: String
    @EnvironmentObject var model: AppModel
    @State private var rooms: [RoomItem] = []
    @State private var captures: [CaptureMeta] = []
    @State private var newLevel = ""
    @State private var addingLevel = false
    @State private var scanLevel = ""
    @State private var scanning = false
    @State private var choosingStaircase = false
    @State private var staircase: StairPair?
    @State private var askStairs: CaptureMeta?
    @State private var note: SuiMessage?
    @State private var exported: URL?
    @State private var exportReport: HousePackage.Report?
    @State private var draft: ScanDraft?          // a scan of this house that was not saved (ScanDrafts)
    @State private var resumeDraft: ScanDraft?

    private var levels: [LevelRef] { model.summary(houseId)?.levels ?? [] }
    private var unplaced: Int { rooms.filter { $0.placed == nil }.count }
    private var meshChip: (SuiTone, String)? {
        if rooms.isEmpty { return nil }
        return unplaced == 0 ? (.success, "all rooms on the plan") : (.warning, "\(unplaced) not on the plan")
    }

    var body: some View {
        List {
            if let d = draft {
                Section {
                    Button { resumeDraft = d } label: {
                        SuiRow(symbol: "exclamationmark.arrow.circlepath", title: "Unsaved scan",
                               detail: "\(d.roomCount) room\(d.roomCount == 1 ? "" : "s") scanned \(d.updated.formatted(date: .abbreviated, time: .shortened)). Open it to name and save it, or discard it.",
                               chip: (.warning, "not saved"))
                    }
                    .foregroundStyle(.primary)
                }
            }
            Section {
                Button { scanLevel = ""; scanning = true } label: {
                    Label("Add room scan", systemImage: "camera.viewfinder").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .listRowBackground(Color.clear)
                Button { choosingStaircase = true } label: {
                    Label("Scan a staircase", systemImage: "figure.stairs").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .listRowBackground(Color.clear)
                .disabled(levels.count < 2)
            }
            Section {
                NavigationLink { PlanRunView(houseId: houseId) } label: {
                    SuiRow(symbol: "wifi.router", title: "Plan a mesh", detail: "Rank where to put the access points",
                           chip: meshChip,
                           prominent: true)
                }
                .listRowBackground(SuiColor.accent.opacity(0.12))
            }
            let stairScans = captures.filter(\.isStairsScan)
            let unasked = captures.filter { $0.needsStairFloors && !$0.isStairsScan }
            if !stairScans.isEmpty || !unasked.isEmpty {
                Section("Staircases") {
                    ForEach(unasked) { c in
                        Button { askStairs = c } label: {
                            VStack(alignment: .leading) {
                                Text("Staircase found in \(c.name)").foregroundStyle(.primary)
                                SuiNote(.info, "Rises \(String(format: "%.1f", c.stairs_found?.first?.rise ?? 0)) m. Tap to say which floors it joins.")
                            }
                        }
                    }
                    ForEach(stairScans) { c in
                        NavigationLink {
                            PlaceView(houseId: houseId, capture: c)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(c.name)
                                Text("\(levels.first { $0.id == c.stair?.from_level }?.name ?? "?") to \(levels.first { $0.id == c.stair?.to_level }?.name ?? "?"): place on the plan").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            ForEach(levels.reversed()) { lv in   // the top floor first
                Section {
                    let here = rooms.filter { $0.level == lv.id }
                    NavigationLink { DoorsChecklistView(houseId: houseId, level: lv.id, levelName: lv.name) } label: {
                        SuiRow(symbol: "door.left.hand.open", title: "Doors", detail: "Label them before placing")
                    }
                    NavigationLink { PlanScreen(houseId: houseId, level: lv.id) } label: {
                        SuiRow(symbol: "square.dashed", title: "Plan", detail: "Walls, materials, jacks and zones")
                    }
                    ForEach(here) { r in row(r) }
                    if here.isEmpty { SuiNote(.neutral, "No rooms on this floor yet.") }
                } header: {
                    HStack {
                        Text(lv.name)
                        Spacer()
                        Button("Add room scan here") { scanLevel = lv.id; scanning = true }.font(.footnote)
                    }
                }
            }
            let loose = rooms.filter { r in !levels.contains { $0.id == r.level } }
            if !loose.isEmpty {
                Section("No floor") { ForEach(loose) { r in row(r) } }
            }
            Section("House") {
                NavigationLink { FloorsView(houseId: houseId) } label: {
                    SuiRow(symbol: "square.stack.3d.up", title: "Floors", detail: "Order and ground level", chip: (.neutral, "\(levels.count)"))
                }
                Button { newLevel = ""; addingLevel = true } label: { SuiRow(symbol: "plus.square", title: "Add a floor") }.foregroundStyle(.primary)
                NavigationLink { House3DView(houseId: houseId) } label: { SuiRow(symbol: "cube.transparent", title: "3D view", detail: "Walk around what you have scanned") }
            }
            Section("Tune the plan") {
                NavigationLink { CatalogueView(houseId: houseId) } label: { SuiRow(symbol: "shippingbox", title: "Equipment", detail: "Mesh systems to plan with") }
                NavigationLink { CalibrateView(houseId: houseId) } label: { SuiRow(symbol: "waveform.path.ecg", title: "Calibrate", detail: "Fit the walls to your signal readings") }
                NavigationLink { AccuracyView(houseId: houseId) } label: { SuiRow(symbol: "ruler", title: "Accuracy", detail: "Scan against tape") }
            }
        }
        .suiMessage($note)
        .navigationTitle(model.summary(houseId)?.name ?? houseId)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Export to Files…", systemImage: "square.and.arrow.up") { Task { await exportToFiles() } }
                } label: { Label("More", systemImage: "ellipsis.circle") }
            }
        }
        .fileMover(isPresented: Binding(get: { exported != nil }, set: { if !$0 { exported = nil } }), file: exported) { result in
            if case .failure(let e) = result, (e as? CocoaError)?.code != .userCancelled { note = .danger("Could not save the file: \(e.localizedDescription)") }
            else if case .success = result, let r = exportReport { note = .success("Saved to Files: \(LocalLibrary.describe(r)). The file was read back and matches the house here.") }
        }
        .sheet(isPresented: $choosingStaircase) {
            ScanStaircaseSheet(levels: levels) { from, to in staircase = StairPair(from: from, to: to) }
        }
        .navigationDestination(item: $staircase) { pair in
            ScanScreen(houseId: houseId, initialLevel: pair.from, replacing: nil, onUploaded: { Task { await load() } }, staircase: pair)
        }
        .sheet(item: $askStairs) { c in
            StairFloorsSheet(houseId: houseId, capture: c, levels: levels) { Task { await load() } }.environmentObject(model)
        }
        .navigationDestination(item: $resumeDraft) { d in
            // the screen it was made in: the room it re-scans (if that room is still here) or its staircase
            ScanScreen(houseId: houseId, initialLevel: d.level, replacing: d.replacing.flatMap { k in rooms.first { $0.key == k } },
                       onUploaded: { Task { await load() } },
                       staircase: d.stairFrom.flatMap { f in d.stairTo.map { StairPair(from: f, to: $0) } }, resume: true)
        }
        .navigationDestination(isPresented: $scanning) {
            ScanScreen(houseId: houseId, initialLevel: scanLevel, replacing: nil, onUploaded: { Task { await load() } })
        }
        .sheet(isPresented: $addingLevel) {
            SuiNameSheet(title: "New floor", prompt: "Name (for example First floor)", confirm: "Add", noun: "floor",
                         isTaken: { n in levels.contains { $0.name.lowercased() == n.lowercased() } },
                         save: { await model.addLevel(house: houseId, name: $0) })
        }
        .task { await load() }
        .onAppear { draft = ScanDrafts.shared.load(house: houseId) }   // also on coming back from a scan left unsaved
        .refreshable { await model.refresh(); await load() }
    }

    /// Writes the house as one file, checks it by reading it back, and offers it to the Files app.
    private func exportToFiles() async {
        note = .busy("Writing the house to a file…")
        do {
            let out = try await LocalLibrary.export(house: houseId)
            exportReport = out.report
            if out.report.differences.isEmpty {
                note = nil
                exported = out.url
            } else {
                note = .warning("The file does not match the house: " + out.report.differences.joined(separator: "; "))
            }
        } catch {
            note = .danger("Could not export the house: \(error.localizedDescription)")
        }
    }

    private func row(_ r: RoomItem) -> some View {
        NavigationLink {
            RoomDetailView(houseId: houseId, room: r, siblings: rooms.filter { $0.capture == r.capture },
                           capture: captures.first { $0.blob == r.capture }, onChanged: { Task { await model.refresh(); await load() } })
        } label: {
            VStack(alignment: .leading) {
                Text(r.title).foregroundStyle(r.name.isEmpty ? .secondary : .primary)
                if !r.description.isEmpty { Text(r.description).font(.footnote).foregroundStyle(.secondary) }
                SuiChip(r.placed == nil ? .warning : .success, r.placed == nil ? "not on the plan yet" : "on the plan")
            }
        }
    }

    private func load() async {
        do {
            async let r = model.client().rooms(house: houseId)
            async let c = model.client().captures(house: houseId)
            let all = try await r
            rooms = all.filter { $0.replaced_by == nil }   // earlier scans of re-scanned rooms stay stored as history
            captures = try await c
            draft = ScanDrafts.shared.load(house: houseId)
            note = .info("")
        } catch {
            note = .danger("Could not load the rooms: \(error.localizedDescription)")
        }
    }
}

/// One room: its name and description, its floor, its 3D model and its place on the plan.
struct RoomDetailView: View {
    let houseId: String
    let room: RoomItem
    let siblings: [RoomItem]          // the rooms of the same scan, in scan order
    let capture: CaptureMeta?
    let onChanged: () -> Void
    @EnvironmentObject var model: AppModel
    @State private var name = ""
    @State private var about = ""
    @State private var level = ""
    @State private var status: SuiMessage?
    @State private var preview: URL?
    @State private var busy = false

    private var levels: [LevelRef] { model.summary(houseId)?.levels ?? [] }

    var body: some View {
        Form {
            Section("Room") {
                TextField("Name (required)", text: $name)
                Menu("Suggest a name") {
                    ForEach(Naming.suggestions, id: \.self) { s in Button(s) { name = s } }
                }
                TextField("Description (optional)", text: $about, axis: .vertical)
                Button("Save") { Task { await save() } }.disabled(name.trimmed.isEmpty || busy)
            }
            Section {
                Picker("Floor", selection: Binding(get: { level }, set: { level = $0; Task { await moveFloor() } })) {
                    ForEach(levels) { Text($0.name).tag($0.id) }
                }
                if siblings.count > 1 {
                    Text("This room was scanned together with \(siblings.count - 1) other room(s); changing the floor moves them all.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } header: { Text("Floor") }
            Section("Scan") {
                if room.usdz != nil {
                    Button("View the 3D model", systemImage: "cube") { Task { await show3D() } }.disabled(busy)
                } else {
                    Text("No 3D model was uploaded for this scan.").font(.footnote)
                }
                NavigationLink("Re-scan this room") {
                    ScanScreen(houseId: houseId, initialLevel: room.level ?? "", replacing: room, onUploaded: { onChanged() })
                }
                if let capture {
                    NavigationLink("Doors: where each leads") { DoorsScreen(houseId: houseId, capture: capture) }
                    NavigationLink("Place on the plan") { PlaceView(houseId: houseId, capture: capture) }
                    Text(room.placed == nil ? "Not on the plan yet." : "On the plan.").font(.footnote)
                }
            }
            RoomFurnitureSection(houseId: houseId, roomId: room.placed)
        }
        .suiMessage($status)
        .navigationTitle(room.title)
        .quickLookPreview($preview)
        .onAppear {
            name = room.name
            about = room.description
            level = room.level ?? levels.first?.id ?? ""
        }
    }

    private func save() async {
        busy = true
        defer { busy = false }
        var names = siblings.map(\.name), about_ = siblings.map(\.description)
        if let i = siblings.firstIndex(where: { $0.index == room.index }) {
            names[i] = name.trimmed
            about_[i] = about.trimmed
        }
        do {
            _ = try await model.client().nameRooms(house: houseId, blob: room.capture, names: names, descriptions: about_)
            status = .success(room.placed == nil ? "Saved." : "Saved. The plan picks the new name up the next time the scan is placed.")
            onChanged()
        } catch {
            status = .danger("Could not save: \(error.localizedDescription)")
        }
    }

    private func moveFloor() async {
        guard level != (room.level ?? ""), !level.isEmpty else { return }
        busy = true
        defer { busy = false }
        do {
            _ = try await model.client().moveScan(house: houseId, blob: room.capture, level: level)
            status = .success("Moved to the new floor.")
            onChanged()
        } catch {
            status = .danger("Could not change the floor: \(error.localizedDescription)")
        }
    }

    private func show3D() async {
        guard let blob = room.usdz else { return }
        busy = true
        defer { busy = false }
        do {
            status = .busy("Downloading the model…")
            preview = try await model.client().download(house: houseId, blob: blob, suffix: "usdz")
            status = nil
        } catch {
            status = .danger("Could not load the model: \(error.localizedDescription)")
        }
    }
}
