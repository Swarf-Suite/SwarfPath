import AppKit
import CAMCore
import Combine
import Foundation
import SwiftUI
import simd

enum SidebarItem: Hashable {
    case model, stock, machine
    case region(UUID)
    case operation(UUID)
}

enum InteractionMode: String, CaseIterable, Identifiable {
    case orbit, faceUp, faceDown, drawKeepOut, drawArea, placeTab, pickEdges, markSquare, placeDowel
    /// Drawing a box in the top view.
    var drawsBox: Bool { self == .drawKeepOut || self == .drawArea }
    var id: String { rawValue }
    var label: String {
        switch self {
        case .orbit: return "Navigate"
        case .faceUp: return "Pick Top Face"
        case .faceDown: return "Pick Bottom Face"
        case .drawKeepOut: return "Draw Keep-out"
        case .drawArea: return "Draw Machining Area"
        case .placeTab: return "Place Tabs"
        case .pickEdges: return "Pick Edges to Cut"
        case .markSquare: return "Mark Square Sections (no bevel)"
        case .placeDowel: return "Place Dowel Holes"
        }
    }
    var symbol: String {
        switch self {
        case .orbit: return "rotate.3d"
        case .faceUp: return "arrow.up.square"
        case .faceDown: return "arrow.down.square"
        case .drawKeepOut: return "rectangle.dashed.badge.record"
        case .drawArea: return "rectangle.dashed"
        case .placeTab: return "pin"
        case .pickEdges: return "hand.point.up.left"
        case .markSquare: return "square"
        case .placeDowel: return "circle.circle"
        }
    }
}

struct AreaRequest: Identifiable, Equatable { let id: UUID }

enum OpStatus: Equatable {
    case pending, running(Double), done, failed(String)
}

@MainActor
final class ProjectModel: ObservableObject {
    let document: SwarfDocument
    weak var undoManager: UndoManager?

    @Published var selection: SidebarItem? = .model
    @Published var mode: InteractionMode = .orbit { didSet { if mode != .markSquare { squareStart = nil } } }
    /// Marking a square section: where the first click was, waiting for the second.
    @Published var squareStart: V2? = nil
    @Published private(set) var placed: PlacedModel?
    @Published private(set) var meshVersion = 0
    /// Toolpaths as exported: side-B moves are in the machine's coordinates after the flip.
    @Published private(set) var toolpaths: [Toolpath] = [] {
        didSet {
            // For drawing and simulating, side B is shown from below the side-A view of the part.
            let s = placed?.stockSize ?? .zero
            displayToolpaths = toolpaths.map { $0.side == .b ? $0.rolledAboutX(stockSize: s) : $0 }
        }
    }
    /// `toolpaths` in side-A coordinates, for the 3D view and the simulation.
    @Published private(set) var displayToolpaths: [Toolpath] = []
    @Published private(set) var toolpathVersion = 0
    @Published private(set) var status: [UUID: OpStatus] = [:]
    @Published private(set) var generating = false
    @Published var autoGenerate = true
    @Published var highlightTriangles: [Int] = []
    @Published var showModel = true
    @Published var showStock = true
    @Published var showToolpaths = true
    @Published var showRapids = true
    @Published var showUndercuts = false
    @Published var viewRequest: ViewPreset? = nil
    @Published var errorMessage: String? = nil
    /// A short-lived banner over the 3D view, for things the app changed on the user's behalf.
    @Published var notice: Notice? = nil
    private var noticeTask: Task<Void, Never>?

    struct Notice: Identifiable {
        let id = UUID()
        var text: String
        var actionTitle: String? = nil
        var action: (() -> Void)? = nil
    }
    @Published var showExport = false
    @Published var showImporter = false
    @Published var showInspector = true
    @Published var diagnostics: Mesh.Diagnostics? = nil

    // Simulation
    @Published var simMode = false
    @Published private(set) var simStock: Grid2D?
    /// Underside of the simulated stock once side B has cut (side-A coordinates).
    @Published private(set) var simBottom: Grid2D?
    @Published private(set) var simVersion = 0
    @Published private(set) var simAnalysis: StockSimulator.Analysis?
    @Published var simPosition: Double = 1  // 0...1
    @Published var simPlaying = false
    @Published private(set) var simToolPosition: (V3, Tool)?
    private var simRunner: SimRunner?
    private var playTimer: Timer?

    private var context: CAMContext?
    private var contextKey = ""
    /// Side-B context: depends on the side-A context and on the side-A cutouts (slot and tabs to protect).
    private var contextB: CAMContext?
    private var contextBKey = ""
    private var cache: [UUID: (key: String, tp: Toolpath)] = [:]
    private var task: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []
    private var lastPlacementKey = ""
    private var generationToken = 0

    var job: Job { document.job }

    // Model source (the STL the model came from, watched for changes)
    /// A newer version of the source STL waiting for Update / Keep.
    @Published var sourceChange: SourceChange?
    /// The source STL isn't where it was (deleted or moved away). The current model is kept.
    @Published private(set) var sourceMissing = false
    let sourceWatcher = ModelSourceWatcher()
    /// The next explicit check that finds nothing new says so (Reload Model from Source), rather than staying quiet
    /// (opening the STL again from Finder or FreeCAD).
    private var announceUpToDate = false
    /// This project's window, to bring it forward when its source STL is opened again.
    weak var window: NSWindow?
    private static let openProjects = NSHashTable<ProjectModel>.weakObjects()

    init(document: SwarfDocument) {
        self.document = document
        // The export file name and the model's source don't affect toolpaths, so changing them alone skips regeneration.
        document.$job
            .map { j -> Job in var k = j; k.exportName = nil; k.modelSource = nil; return k }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in self?.jobChanged() }
            }
            .store(in: &cancellables)
        document.$mesh
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.diagnostics = nil
                    self?.lastPlacementKey = ""
                    self?.contextKey = ""
                    // Toolpaths from the previous model must never be reused for the new one.
                    self?.cache = [:]
                    self?.jobChanged()
                }
            }
            .store(in: &cancellables)
        // Developer hooks for an opened project (not an import): -SwarfView and -SwarfSelectOp, for screenshots.
        if document.mesh != nil {
            let d = UserDefaults.standard
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self else { return }
                if let v = d.string(forKey: "SwarfView"), let preset = ViewPreset(rawValue: v) { self.viewRequest = preset }
                let n = d.integer(forKey: "SwarfSelectOp")
                let ops = self.document.job.operations
                if n >= 1, n <= ops.count { self.selection = .operation(ops[n - 1].id) }
            }
        }
        // Operations keep a copy of their tool. When the same tool is edited in the library, update the copy's
        // geometry (flute length, diameter, flute style…) but keep the operation's own feeds and speeds.
        ToolLibraryStore.shared.$library
            .sink { [weak self] lib in
                Task { @MainActor in self?.syncTools(from: lib) }
            }
            .store(in: &cancellables)
        jobChanged()
        Self.openProjects.add(self)
        sourceWatcher.onChange = { [weak self] change, explicit in self?.offer(change, explicit: explicit) }
        sourceWatcher.onMissing = { [weak self] gone in self?.sourceGone(gone) }
        sourceWatcher.onUpToDate = { [weak self] in
            guard let self, self.announceUpToDate else { return }
            self.announceUpToDate = false
            self.showNotice("The model is up to date with “\(self.job.modelSource?.fileName ?? "its STL")”.")
        }
        // Undo and redo put back an earlier source too, so follow whatever the job records.
        document.$job
            .map(\.modelSource)
            .removeDuplicates()
            .sink { [weak self] src in
                Task { @MainActor in self?.sourceWatcher.setSource(src) }
            }
            .store(in: &cancellables)
        // Developer hook: -SwarfAutoOrder YES presses "Fewer Bit Changes" once a project is open (automated screenshots).
        if UserDefaults.standard.bool(forKey: "SwarfAutoOrder") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.orderForFewestBitChanges() }
        }
    }

    private func syncTools(from lib: ToolLibrary) {
        let byID = Dictionary(lib.tools.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func synced(_ op: CAMCore.Operation) -> Tool? {
            guard var t = byID[op.tool.id] else { return nil }
            t.number = op.tool.number  // the T number can be overridden per operation
            return t == op.tool ? nil : t
        }
        // A rest pass's larger tool is a copy too: keep its geometry in step, or the pass would follow the old size.
        func syncedRef(_ op: CAMCore.Operation) -> Tool? {
            guard let r = op.restFrom, var t = byID[r.id] else { return nil }
            t.number = r.number
            return t == r ? nil : t
        }
        guard job.operations.contains(where: { synced($0) != nil || syncedRef($0) != nil }) else { return }
        updateJob("Update Tools from Library") { j in
            for i in j.operations.indices {
                if let t = synced(j.operations[i]) { j.operations[i].tool = t }
                if let t = syncedRef(j.operations[i]) { j.operations[i].restFrom = t }
            }
        }
    }

    /// Developer hooks used for automated screenshots: -SwarfAutoProcess YES, -SwarfAutoSimulate YES, -SwarfAutoExport YES,
    /// -SwarfAutoOps vcarve,cutout (add these operations instead of the full-processing template), -SwarfAutoRest YES (then a
    /// rest-clearing pass after the last pocket or roughing),
    /// -SwarfSelectOp N (1-based), -SwarfView top|iso|front|right, -SwarfKeepOut x0,y0,x1,y1 (adds and selects a keep-out box),
    /// -SwarfArea x0,y0,x1,y1 (draws a machining area and opens its sheet), -SwarfShowAutoPlanBits YES (opens the bit checklist),
    /// -SwarfMargin mm (stock XY margin), -SwarfFlip YES (two-sided job), -SwarfDowelPicks x,y;x,y (hand-placed dowel
    /// holes, stock space), -SwarfDowelHover x,y with -SwarfMode placeDowel (shows the placement preview there).
    private func runAutomationHooks() {
        let d = UserDefaults.standard
        if document.mesh != nil, let v = d.string(forKey: "SwarfView"), let preset = ViewPreset(rawValue: v) {
            // Twice: the first may land before the viewport exists when a slow import has kept the main thread busy.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.viewRequest = preset
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.viewRequest = preset }
            }
        }
        if document.mesh != nil, document.job.regions.isEmpty, let k = d.string(forKey: "SwarfKeepOut") {
            let n = k.split(separator: ",").compactMap { Double($0) }
            if n.count == 4 { addRegion(min: V2(n[0], n[1]), max: V2(n[2], n[3])) }
        }
        // -SwarfArea x0,y0,x1,y1: draws a machining area there, which opens its "Machine This Area" sheet.
        if document.mesh != nil, !document.job.regions.contains(where: \.isArea), let k = d.string(forKey: "SwarfArea") {
            let n = k.split(separator: ",").compactMap { Double($0) }
            if n.count == 4 { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.addArea(min: V2(n[0], n[1]), max: V2(n[2], n[3])) } }
        }
        // -SwarfShowAutoPlanBits YES: opens Auto Plan's bit checklist.
        if document.mesh != nil, d.bool(forKey: "SwarfShowAutoPlanBits") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.startAutoPlan() }
        }
        // -SwarfSelectStock YES (with -SwarfExactStock YES to switch to an exact size).
        if d.bool(forKey: "SwarfSelectStock") { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.selection = .stock } }
        if d.bool(forKey: "SwarfExactStock") { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.setStockAutoSize(false) } }
        guard d.bool(forKey: "SwarfAutoProcess"), document.mesh != nil, document.job.operations.isEmpty else { return }
        if d.object(forKey: "SwarfMargin") != nil { updateJob("Stock Margin") { $0.stock.marginXY = d.double(forKey: "SwarfMargin") } }
        if d.bool(forKey: "SwarfFlip") { setFlip(true) }
        if d.bool(forKey: "SwarfAutoSimulate") { pendingAutoSim = true }
        if d.bool(forKey: "SwarfAutoExport") { pendingAutoExport = true }
        if let list = d.string(forKey: "SwarfAutoOps") {
            for k in list.split(separator: ",").compactMap({ OperationKind(rawValue: String($0)) }) { addOperation(k) }
        } else {
            addFullProcessing()
        }
        if d.bool(forKey: "SwarfAutoRest") { addRestClearing() }
        if let s = d.string(forKey: "SwarfDowelPicks") {
            let picks = s.split(separator: ";").compactMap { item -> V2? in
                let v = item.split(separator: ",").compactMap { Double($0) }
                return v.count == 2 ? V2(v[0], v[1]) : nil
            }
            updateJob("Place Dowel Holes") { j in
                for k in j.operations.indices where j.operations[k].kind == .dowelHoles { j.operations[k].dowelSettings.picks = picks }
            }
        }
        if let m = d.string(forKey: "SwarfMode").flatMap(InteractionMode.init(rawValue:)) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.mode = m }
        }
        if let h = d.string(forKey: "SwarfDowelHover")?.split(separator: ",").compactMap({ Double($0) }), h.count == 2 {
            dowelHover = V2(h[0], h[1])
        }
        let ops = document.job.operations
        let n = d.integer(forKey: "SwarfSelectOp")
        if n >= 1, n <= ops.count { selection = .operation(ops[n - 1].id) }
    }

    private var pendingAutoSim = false
    private var pendingAutoExport = false

    // MARK: Editing with undo

    func updateJob(_ actionName: String = "Edit", _ body: (inout Job) -> Void) {
        let before = undoState
        var new = before.job
        body(&new)
        guard new != before.job else { return }
        document.job = new
        registerUndo(before, name: actionName)
    }

    private struct UndoState {
        let job: Job
        let stl: Data?
        let mesh: Mesh?
        let name: String
        let revision: Int
    }

    private var undoState: UndoState {
        UndoState(job: document.job, stl: document.stlData, mesh: document.mesh, name: document.modelName, revision: document.modelRevision)
    }

    /// The inverse has to be registered while the undo is still running. That is how the undo manager knows it is a
    /// redo; registered any later it becomes a new undo step and Redo stops working.
    private func registerUndo(_ old: UndoState, name: String) {
        guard let um = undoManager else { return }
        um.registerUndo(withTarget: document) { [weak self] doc in
            MainActor.assumeIsolated {
                let cur = self?.undoState
                doc.restore(job: old.job, stl: old.stl, mesh: old.mesh, name: old.name, revision: old.revision)
                if let cur { self?.registerUndo(cur, name: name) }
            }
        }
        um.setActionName(name)
    }

    func jobBinding<T>(_ kp: WritableKeyPath<Job, T>, name: String = "Edit") -> Binding<T> {
        Binding(get: { self.document.job[keyPath: kp] }, set: { v in self.updateJob(name) { $0[keyPath: kp] = v } })
    }

    func opBinding<T>(_ id: UUID, _ kp: WritableKeyPath<CAMCore.Operation, T>) -> Binding<T>? {
        guard document.job.operations.contains(where: { $0.id == id }) else { return nil }
        return Binding(
            get: { self.document.job.operations.first { $0.id == id }?[keyPath: kp] ?? CAMCore.Operation.placeholder[keyPath: kp] },
            set: { v in
                self.updateJob("Edit Operation") { j in
                    if let i = j.operations.firstIndex(where: { $0.id == id }) { j.operations[i][keyPath: kp] = v }
                }
            })
    }

    func regionBinding<T>(_ id: UUID, _ kp: WritableKeyPath<Region, T>) -> Binding<T> {
        Binding(
            get: { self.document.job.regions.first { $0.id == id }?[keyPath: kp] ?? Region.placeholder[keyPath: kp] },
            set: { v in
                self.updateJob("Edit Region") { j in
                    if let i = j.regions.firstIndex(where: { $0.id == id }) { j.regions[i][keyPath: kp] = v }
                }
            })
    }

    // MARK: Model & orientation

    func importSTL(url: URL) {
        do {
            let data = try Data(contentsOf: url)
            let stamp = FileStamp.of(url)
            let before = undoState
            try document.setModel(data: data, name: url.deletingPathExtension().lastPathComponent, resetOrientation: true)
            // Remember where it came from, so a re-export to the same file is noticed.
            document.job.modelSource = ModelSource(url: url, data: data, stamp: stamp)
            sourceChange = nil
            sourceMissing = false
            registerUndo(before, name: "Import Model")
            requestView(.iso)
            runAutomationHooks()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func presentImport() { showImporter = true }

    // MARK: Model source

    private func offer(_ change: SourceChange, explicit: Bool) {
        // Already asking about an older version: show the newest in the same prompt.
        if sourceChange != nil {
            sourceChange?.data = change.data
            sourceChange?.mesh = change.mesh
            sourceChange?.hash = change.hash
            sourceChange?.stamp = change.stamp
        } else {
            sourceChange = change
        }
        if explicit { bringToFront() }
    }

    private static let missingNoticeSuffix = "is no longer on disk. The model in this project is kept, and SwarfPath will notice if the file comes back."

    private func sourceGone(_ gone: Bool) {
        sourceMissing = gone
        if gone, let name = job.modelSource?.fileName {
            showNotice("“\(name)” " + Self.missingNoticeSuffix)
        } else if !gone, notice?.text.hasSuffix(Self.missingNoticeSuffix) == true {
            notice = nil
        }
    }

    /// "Update to New Model": the new mesh with the job kept as it is (orientation, stock, origin, regions, operations).
    func updateFromSource(_ change: SourceChange) {
        sourceChange = nil
        guard let src = job.modelSource else { return }
        let before = undoState
        let oldSize = placed?.modelBounds.size
        document.setModel(data: change.data, mesh: change.mesh, name: change.url.deletingPathExtension().lastPathComponent,
                          resetOrientation: false)
        document.job.modelSource = src.updated(sha256: change.hash, stamp: change.stamp)
        sourceMissing = false
        registerUndo(before, name: "Update Model")
        // A model that has grown past exact stock, or changed size a lot, may need the stock looked at.
        let p = PlacedModel(raw: change.mesh, orientation: job.orientation, stock: job.stock)
        let n = p.modelBounds.size
        if let o = oldSize, max(abs(n.x - o.x), abs(n.y - o.y), abs(n.z - o.z)) > 1 {
            let size = String(format: "%.1f × %.1f × %.1f mm", n.x, n.y, n.z)
            showNotice("Model updated from “\(src.fileName)”. It is now \(size)"
                       + (p.modelOutsideStock ? ", larger than the stock: check the stock size." : "."))
        } else {
            showNotice("Model updated from “\(src.fileName)”.")
        }
    }

    /// "Keep Current Model": this version isn't offered again (saved with the project) until the file changes again.
    func keepCurrentModel(_ change: SourceChange) {
        sourceChange = nil
        updateJob("Keep Current Model") { $0.modelSource?.dismissedSHA256 = change.hash }
    }

    /// Model > Reload Model from Source: look now, offering even a version kept before.
    func reloadFromSource() {
        guard let src = job.modelSource else { return }
        guard FileManager.default.fileExists(atPath: src.path) else {
            errorMessage = "“\(src.fileName)” can't be found at \(src.path). The model in this project is kept."
            return
        }
        announceUpToDate = true
        sourceWatcher.checkNow()
    }

    /// The open project whose model came from `url`, if any.
    static func project(forSourceSTL url: URL) -> ProjectModel? {
        openProjects.allObjects.first { $0.job.modelSource?.matches(url) == true && $0.window != nil }
    }

    /// The source STL was opened again (Finder, or `open` from the FreeCAD macro): come forward and look at once. A
    /// change prompts; an unchanged file just brings the window forward.
    func sourceOpenedAgain() {
        bringToFront()
        announceUpToDate = false
        sourceWatcher.checkNow()
    }

    private func bringToFront() {
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func loadSample() {
        let base = STL.box(V3(90, 70, 6))
        let dome = STL.dome(radius: 22, segments: 72, rings: 36, center: V2(32, 35)).translated(V3(0, 0, 6))
        let boss = STL.box(V3(18, 40, 6), at: V3(62, 15, 6))
        let mesh = STL.merge([base, dome, boss])
        do {
            try document.setModel(data: STL.binaryData(mesh), name: "Sample Relief", resetOrientation: true)
            updateJob("Sample") { $0.stock.extraTop = 2; $0.modelSource = nil }
            requestView(.iso)
        } catch { errorMessage = error.localizedDescription }
    }

    func rotate(axis: V3, degrees: Double) {
        updateJob("Rotate") { $0.orientation.rotate(axis: axis, degrees: degrees) }
    }

    func layFlat() {
        guard let mesh = document.mesh else { return }
        updateJob("Lay Flat") { j in
            j.orientation.rotation = Placement.layFlatRotation(mesh.scaled(j.orientation.scale))
        }
    }

    func resetOrientation() {
        updateJob("Reset Orientation") { $0.orientation.rotation = .identity }
    }

    func pickFace(triangle: Int, up: Bool) {
        guard let placed, placed.mesh.triangles.indices.contains(triangle) else { return }
        let n = placed.mesh.triangles[triangle].normal
        let nv = V3(Double(n.x), Double(n.y), Double(n.z))
        updateJob(up ? "Face Up" : "Face Down") { j in
            if up { j.orientation.faceUp(normal: nv) } else { j.orientation.faceDown(normal: nv) }
        }
        highlightTriangles = []
        mode = .orbit
    }

    // MARK: Operations

    /// Add an operation. With `tool`, that tool and only one operation (no hogging pair); with `area`, the operation
    /// machines only inside that area.
    func addOperation(_ kind: OperationKind, tool chosen: Tool? = nil, area: UUID? = nil) {
        let lib = ToolLibraryStore.shared.library
        // The library can be empty (every tool deleted): fall back to the built-in starter tools.
        func pick(_ k: ToolKind) -> Tool {
            lib.closest(kind: k, diameter: 6) ?? lib.tools.first ?? ToolLibrary.starter.closest(kind: k, diameter: 6)
                ?? ToolLibrary.starter.tools[0]
        }
        var tool: Tool
        let hog = chosen == nil ? lib.closest(kind: .roughing, diameter: 6) : nil
        switch kind {
        case .parallelFinish, .waterlineFinish: tool = pick(.ball)
        case .vcarve, .vOutline: tool = pick(.vBit)
        case .roughing: tool = hog ?? pick(.flat)
        default: tool = pick(.flat)
        }
        if let chosen { tool = chosen }
        let material = CAMCore.Material.named(job.stock.materialID)
        // A pocket with a hogging bit in the library: hogging first, then the flat bit finishes (two files).
        var ops = kind == .pocket && hog != nil ? JobTemplates.pockets(flat: tool, hog: hog, material: material)
            : kind == .cutout && hog != nil ? JobTemplates.cutouts(flat: tool, hog: hog, material: material)
            : [CAMCore.Operation(kind: kind, tool: tool, material: material)]
        var op = ops[0]
        // A V-bit outline bevels the outer edge; holes (pickup routes) are better with a straight bit.
        if kind == .vOutline, let c = context, c.cutoutLoops(op).contains(where: { $0.signedArea > 0 }) { op.edges = .outline }
        if let area, let r = job.regions.first(where: { $0.id == area }) {
            op.areaID = area
            op.name = "\(kind.displayName) · \(r.name)"
        }
        ops[0] = op
        // Dowel holes are always drilled first, while the stock is still where side A will be machined.
        updateJob("Add Operation") { j in if kind == .dowelHoles { j.operations.insert(op, at: 0) } else { j.operations += ops } }
        selection = .operation(op.id)
        announceScaling(tool)
    }

    /// Pickguard set-up for a V-bit outline: it cuts only the outer edge, and a cutout with a straight bit, run just before
    /// it, cuts the holes. In PVC and other plastics that melt, the smallest single-flute flat bit if the library has one.
    func cutHolesWithStraightBit(_ id: UUID) {
        guard let i = job.operations.firstIndex(where: { $0.id == id }), let tool = straightBit() else { return }
        let material = CAMCore.Material.named(job.stock.materialID)
        var holes = CAMCore.Operation(kind: .cutout, tool: tool, material: material)
        holes.edges = .holes
        holes.name = "Holes (straight)"
        holes.areaID = job.operations[i].areaID
        updateJob("Cut Holes with a Straight Bit") { j in
            j.operations[i].edges = .outline
            if let k = j.operations.firstIndex(where: { $0.kind == .cutout && $0.edges == .holes && $0.enabled }), k < i { return }
            j.operations.insert(holes, at: i)
        }
        announceScaling(tool)
    }

    /// The flat bit for a straight edge: in PVC and other plastics that melt, the smallest single-flute one if the
    /// library has one, otherwise the flat bit nearest 6 mm.
    func straightBit() -> CAMCore.Tool? {
        let lib = ToolLibraryStore.shared.library
        let plastic = lib.tools.filter { $0.kind == .flat && $0.flutes == 1 }.min(by: { $0.diameter < $1.diameter })
        return (CAMCore.Material.named(job.stock.materialID).meltsWhenRubbing ? plastic : nil)
            ?? lib.closest(kind: .flat, diameter: 6) ?? ToolLibrary.starter.closest(kind: .flat, diameter: 6)
    }

    /// Bevel through with square sections: a straight-bit cutout, run just before the V-bit, cuts the same edges through
    /// (square where marked), holding the part with the V-bit operation's tabs or onion skin. The V-bit then bevels its wall.
    func addStraightCutout(before id: UUID) {
        guard let i = job.operations.firstIndex(where: { $0.id == id }), let tool = straightBit() else { return }
        let v = job.operations[i]
        var cut = CAMCore.Operation(kind: .cutout, tool: tool, material: CAMCore.Material.named(job.stock.materialID))
        cut.name = "Outline (straight)"
        cut.edges = v.edges
        cut.edgePicks = v.edgePicks
        cut.areaID = v.areaID
        cut.side = v.side
        cut.tabs = v.tabs
        cut.onionSkin = v.onionSkin
        cut.direction = v.direction
        updateJob("Add Straight-Bit Cutout") { j in j.operations.insert(cut, at: i) }
        announceScaling(tool)
    }

    // MARK: Auto Plan

    /// A worked-out plan waiting for the user to accept it: the operations in run order (with the areas' own
    /// operations kept), and the estimated run time.
    struct AutoPlanProposal: Identifiable {
        let id = UUID()
        var plan: AutoPlan
        var operations: [CAMCore.Operation]
        var seconds: Double
        var replacing: Int
        var areaOps: Int
        /// An area's own plan: `plan.operations` replace that area's operations, and the rest of the job is kept.
        var areaID: UUID? = nil
        var areaName: String? = nil
        /// The job's operations the plan keeps: the areas' own, or for an area's plan everything outside it.
        var kept: [CAMCore.Operation] = []

        /// The job's operations with the plan and the chosen optional passes.
        func operations(including chosen: Set<UUID>) -> [CAMCore.Operation] {
            guard !chosen.isEmpty else { return operations }
            let planned = plan.operations(including: chosen)
            return areaID != nil ? kept + planned : JobTemplates.orderedForFewestToolChanges(planned + kept)
        }
    }
    @Published var autoPlanProposal: AutoPlanProposal?
    @Published private(set) var autoPlanning = false
    /// The area being planned, while `autoPlanning` is for one area.
    @Published private(set) var autoPlanningArea: UUID?

    /// Auto Plan waiting for the user to tick the bits it may use (`AutoPlanBitsSheet`).
    struct AutoPlanBitsRequest: Identifiable {
        let id = UUID()
        var area: UUID?
    }
    @Published var autoPlanBitsRequest: AutoPlanBitsRequest?

    /// Asks which of the library's bits Auto Plan may use, then plans with those. With an empty library (the starter
    /// bits stand in) it plans straight away.
    func startAutoPlan(area: UUID? = nil) {
        guard document.mesh != nil, !autoPlanning else { return }
        if ToolLibraryStore.shared.library.tools.isEmpty { return runAutoPlan(area: area, bits: nil) }
        autoPlanBitsRequest = AutoPlanBitsRequest(area: area)
    }

    /// The bits left out of Auto Plan last time, so the same choice comes up next time. Bits added to the library
    /// since are ticked.
    static let autoPlanSkippedBitsKey = "SwarfAutoPlanSkippedBits"
    static var autoPlanSkippedBits: Set<UUID> {
        get { Set((UserDefaults.standard.stringArray(forKey: autoPlanSkippedBitsKey) ?? []).compactMap(UUID.init(uuidString:))) }
        set { UserDefaults.standard.set(newValue.map(\.uuidString).sorted(), forKey: autoPlanSkippedBitsKey) }
    }

    /// Works out a plan in the background from the library's bits in `bits` (all of them when nil), with each toolpath
    /// generated for the time estimate, then shows it in `AutoPlanSheet` before changing anything. Every bit offered
    /// costs simulation time (rest passes and finishing try the candidates one by one), so fewer bits plan faster.
    func runAutoPlan(area: UUID? = nil, bits: Set<UUID>?) {
        guard let mesh = document.mesh, !autoPlanning else { return }
        var lib = ToolLibraryStore.shared.library
        // Bits left unticked may still be suggested as optional passes where the ticked ones can't reach.
        var extras: [Tool] = []
        if let bits {
            let chosen = lib.tools.filter { bits.contains($0.id) }
            if !chosen.isEmpty {
                extras = lib.tools.filter { !bits.contains($0.id) }
                lib.tools = chosen
            }
        }
        let job = self.job, machine = self.machine
        let material = CAMCore.Material.named(job.stock.materialID)
        let region = area.flatMap { id in job.regions.first { $0.id == id } }
        autoPlanning = true
        autoPlanningArea = region?.id
        autoPlanStatus = AutoPlanStatus(started: Date(), step: "Working out which bits to use…",
                                        smallestBit: lib.tools.filter { $0.kind == .flat }.map(\.diameter).min())
        let report: @MainActor @Sendable (String) -> Void = { [weak self] step in self?.autoPlanStatus?.step = step }
        let worker = Task.detached(priority: .userInitiated) { () -> AutoPlanProposal? in
            let plan = CAMContext(raw: mesh, job: job).autoPlan(library: lib, material: material, area: region?.id, extras: extras)
            if Task.isCancelled { return nil }
            var j = job
            let areaOps = job.operations.filter { $0.areaID != nil }
            if let region {
                j.operations = job.operations.filter { $0.areaID != region.id } + plan.operations
            } else {
                j.operations = JobTemplates.orderedForFewestToolChanges(plan.operations + areaOps)
            }
            // The run-time estimate generates each new toolpath; with small bits this is the slow part.
            let ctx = CAMContext(raw: mesh, job: j)
            let toTime = (region != nil ? plan.operations : j.operations).filter(\.enabled)
            var secs = 0.0
            for (i, op) in toTime.enumerated() {
                await report("Generating toolpaths for the time estimate: \(i + 1) of \(toTime.count), \(op.name) (T\(op.tool.number) Ø\(String(format: "%g", op.tool.diameter)) mm)…")
                if Task.isCancelled { return nil }
                if let tp = try? ctx.generate(op) { secs += tp.stats(rapidRate: machine.rapidRate, acceleration: machine.acceleration).seconds }
            }
            if Task.isCancelled { return nil }
            if let region {
                return AutoPlanProposal(plan: plan, operations: j.operations, seconds: secs,
                                        replacing: job.operations.filter { $0.areaID == region.id }.count, areaOps: 0,
                                        areaID: region.id, areaName: region.name,
                                        kept: job.operations.filter { $0.areaID != region.id })
            }
            return AutoPlanProposal(plan: plan, operations: j.operations, seconds: secs,
                                    replacing: job.operations.count - areaOps.count, areaOps: areaOps.count, kept: areaOps)
        }
        autoPlanTask = worker
        Task { [weak self] in
            let proposal = await worker.value
            guard let self, self.autoPlanTask == worker else { return }
            self.autoPlanTask = nil
            self.autoPlanning = false
            self.autoPlanningArea = nil
            self.autoPlanStatus = nil
            if let proposal { self.autoPlanProposal = proposal }
        }
    }

    /// What Auto Plan is doing while it works, for the progress panel over the viewport.
    struct AutoPlanStatus {
        var started: Date
        var step: String
        /// The smallest flat bit offered: small bits make the plan and its toolpaths slow, so the panel says so.
        var smallestBit: Double?
    }
    @Published private(set) var autoPlanStatus: AutoPlanStatus?
    private var autoPlanTask: Task<AutoPlanProposal?, Never>?

    /// Stops Auto Plan; nothing in the job has changed yet.
    func cancelAutoPlan() {
        autoPlanTask?.cancel()
        autoPlanTask = nil
        autoPlanning = false
        autoPlanningArea = nil
        autoPlanStatus = nil
        showNotice("Auto Plan cancelled. Nothing was changed.")
    }

    /// Replaces the job's operations (except the areas' own) with the plan. Undoable.
    func applyAutoPlan(_ p: AutoPlanProposal, including chosen: Set<UUID> = []) {
        var p = p
        p.operations = p.operations(including: chosen)
        p.plan.operations = p.plan.operations(including: chosen)
        updateJob("Auto Plan") { j in
            j.operations = p.operations
            if p.areaID != nil, j.activeFlip != nil { Self.sortByStage(&j.operations) }
        }
        if let f = (p.areaID != nil ? p.plan.operations : p.operations).first { selection = .operation(f.id) }
        showNotice("\(p.plan.bits.count) bit\(p.plan.bits.count == 1 ? "" : "s"), \(JobTemplates.toolChanges(p.operations)) bit change\(JobTemplates.toolChanges(p.operations) == 1 ? "" : "s"). Each bit gets its own G-code file. Undo with ⌘Z.")
    }

    /// The Full Processing template for the whole part, or with `area` for the features inside that area only.
    func addFullProcessing(area: UUID? = nil) {
        guard let mesh = document.mesh else { return }
        let job = self.job
        let lib = ToolLibraryStore.shared.library
        var ctx = CAMContext(raw: mesh, job: job)
        var ops: [CAMCore.Operation]
        if let area {
            // A side-B-only area is drawn on the side-A view; the side-B context holds it mirrored onto the back.
            if job.activeFlip != nil, job.regions.first(where: { $0.id == area })?.appliesTo == .b { ctx = ctx.sideB }
            guard let r = ctx.job.regions.first(where: { $0.id == area }) else { return }
            ops = JobTemplates.named(JobTemplates.areaProcessing(ctx, area: r, library: lib, material: .named(job.stock.materialID)), for: r)
            if ops.isEmpty {
                showNotice(ctx.heightRange(in: r) == nil
                           ? "\(r.name) doesn't cover any of the part. Move or redraw the box over the feature."
                           : "\(r.name) is flat at the top of the stock, with no holes or slots a bit in the library fits: nothing to machine there.")
                return
            }
        } else {
            ops = JobTemplates.fullProcessing(ctx, library: lib, material: .named(job.stock.materialID))
        }
        if job.operations.contains(where: { $0.kind == .dowelHoles }) { ops.removeAll { $0.kind == .dowelHoles } }
        updateJob(area == nil ? "Full Processing" : "Full Processing in Area") { j in
            j.operations.append(contentsOf: ops)
            if j.activeFlip != nil { Self.sortByStage(&j.operations) }
        }
        if let f = ops.first { selection = .operation(f.id) }
        let m = Material.named(job.stock.materialID)
        if let adj = m.adjustmentSummary, !ops.isEmpty {
            showNotice("Feeds and speeds for these \(ops.count) operations were adjusted for \(m.name): \(adj) of the tool library's MDF values.")
        }
    }

    // MARK: Rest machining

    /// The clearing operation a new rest pass follows: the selected pocket or 3D roughing if there is one, otherwise the
    /// last enabled one.
    var restSourceOperation: CAMCore.Operation? {
        func clears(_ o: CAMCore.Operation) -> Bool { (o.kind == .pocket || o.kind == .roughing) && o.restFrom == nil }
        if let s = selectedOperation, clears(s) { return s }
        return job.operations.last { $0.enabled && clears($0) }
    }

    /// The tool for a rest pass after `ref`: the largest flat end mill in the library clearly smaller than it.
    func restTool(after ref: Tool) -> Tool? {
        let lib = ToolLibraryStore.shared.library.tools
        return (lib.isEmpty ? ToolLibrary.starter.tools : lib)
            .filter { $0.kind == .flat && $0.diameter < ref.diameter - 0.5 }
            .max { $0.diameter < $1.diameter }
    }

    /// Adds a rest-clearing pass right after a pocket or 3D roughing operation (`after`, or `restSourceOperation`): the
    /// same area, depth, side and stock to leave, with a smaller bit that cuts only what the larger one couldn't reach.
    func addRestClearing(after id: UUID? = nil) {
        guard let src = id.flatMap({ i in job.operations.first { $0.id == i } }) ?? restSourceOperation else {
            showNotice("Add a pocket or 3D roughing operation first. Rest clearing cuts what its tool couldn't reach.")
            return
        }
        guard let tool = restTool(after: src.tool) else {
            showNotice("The tool library has no flat end mill smaller than \(src.tool.name). Add one under Edit Tool Library.")
            return
        }
        var op = src
        op.id = UUID()
        op.name = "Rest Clearing"
        op.enabled = true
        op.tool = tool
        op.restFrom = src.tool
        op.restFromOp = src.id
        op.restExtraStock = nil
        op.cutting = CAMCore.Material.named(job.stock.materialID).apply(tool.defaults)
        updateJob("Add Rest Clearing") { j in
            let i = j.operations.firstIndex { $0.id == src.id }.map { $0 + 1 } ?? j.operations.count
            j.operations.insert(op, at: i)
        }
        selection = .operation(op.id)
        restSuggestion = nil
        announceScaling(tool)
    }

    /// Tools a rest pass for `op` can follow: other operations' tools and library tools larger than its own, nearest
    /// earlier operation first.
    func restReferenceChoices(for op: CAMCore.Operation) -> [Tool] {
        let mine = job.operations.firstIndex { $0.id == op.id } ?? job.operations.count
        let earlier = job.operations.prefix(mine).reversed().filter { $0.kind.supportsRest || $0.kind == .facing }.map(\.tool)
        let later = job.operations.suffix(from: min(mine + 1, job.operations.count)).map(\.tool)
        var seen = Set<UUID>()
        return (earlier + later + ToolLibraryStore.shared.library.tools).filter { t in
            [.flat, .roughing, .ball, .bullNose].contains(t.kind) && seen.insert(t.id).inserted
                // A hogging bit leaves a skin, so the same size is worth following too.
                && (t.diameter > op.tool.diameter + 1e-6 || (t.kind == .roughing && t.diameter >= op.tool.diameter - 1e-6))
        }
    }

    /// Shown in the simulation bar when a clearing operation leaves material a smaller bit could take out.
    @Published private(set) var restSuggestion: (text: String, opID: UUID)? = nil
    private var restSuggestionTask: Task<Void, Never>?

    /// Looks for the clearing operation with the most material a smaller library bit could still remove.
    func updateRestSuggestion() {
        restSuggestionTask?.cancel()
        restSuggestion = nil
        guard let ctx = context else { return }
        // Operations already followed by a rest pass from their tool, on their side, need no suggestion.
        func followed(_ o: CAMCore.Operation) -> Bool {
            job.operations.contains { $0.restFromOp == o.id || ($0.restFromOp == nil && $0.restFrom?.id == o.tool.id && $0.machiningSide == o.machiningSide) }
        }
        let candidates: [(CAMCore.Operation, Tool)] = job.operations.compactMap { o in
            guard o.enabled, o.kind == .pocket || o.kind == .roughing, o.restFrom == nil, !followed(o),
                  let t = restTool(after: o.tool) else { return nil }
            return (o, t)
        }
        guard !candidates.isEmpty else { return }
        restSuggestionTask = Task { [weak self] in
            let found = await Task.detached(priority: .utility) { () -> (String, UUID)? in
                var best: (Double, String, UUID)? = nil
                for (o, t) in candidates {
                    if Task.isCancelled { return nil }
                    guard let p = ctx.restPotential(after: o, with: t), p.area >= 5, p.maxThickness >= 0.5 else { continue }
                    if p.area > (best?.0 ?? 0) {
                        best = (p.area, String(format: "%@ leaves about %.0f mm² in corners and slots its Ø%g mm bit can't reach. A Ø%g mm rest pass could clear it.",
                                               o.name, p.area, o.tool.diameter, t.diameter), o.id)
                    }
                }
                return best.map { ($0.1, $0.2) }
            }.value
            guard let self, !Task.isCancelled else { return }
            self.restSuggestion = found.map { (text: $0.0, opID: $0.1) }
            self.dumpState()
        }
    }

    func duplicateOperation(_ id: UUID) {
        updateJob("Duplicate Operation") { j in
            guard let i = j.operations.firstIndex(where: { $0.id == id }) else { return }
            var c = j.operations[i]
            c.id = UUID()
            c.name += " copy"
            j.operations.insert(c, at: i + 1)
        }
    }

    func deleteOperation(_ id: UUID) {
        updateJob("Delete Operation") { $0.operations.removeAll { $0.id == id } }
        if selection == .operation(id) { selection = nil }
    }

    /// Removes every operation (regions and the rest of the job stay). Undoable.
    func deleteAllOperations() {
        guard !job.operations.isEmpty else { return }
        let n = job.operations.count
        updateJob("Delete All Operations") { $0.operations.removeAll() }
        if case .operation = selection { selection = nil }
        showNotice("Deleted \(n) operation\(n == 1 ? "" : "s"). Undo with ⌘Z.")
    }

    func moveOperations(from: IndexSet, to: Int) {
        updateJob("Reorder Operations") { $0.operations.move(fromOffsets: from, toOffset: to) }
    }

    /// Reorders operations within one step of a two-sided job (the sidebar shows each step as its own list).
    func moveOperations(in stage: FlipStage, from: IndexSet, to: Int) {
        updateJob("Reorder Operations") { j in
            var group = j.operations.filter { $0.flipStage == stage }
            group.move(fromOffsets: from, toOffset: to)
            let rest = j.operations.filter { $0.flipStage != stage }
            j.operations = rest + group
            Self.sortByStage(&j.operations)
        }
    }

    /// Dowel holes, then side A, then side B, keeping the order within each.
    /// Bit changes now, and with the operations in the order that needs the fewest.
    var bitChanges: (now: Int, best: Int) {
        (JobTemplates.toolChanges(job.operations),
         JobTemplates.toolChanges(JobTemplates.orderedForFewestToolChanges(job.operations)))
    }

    /// Reorders the operations for the fewest bit changes (see `JobTemplates.orderedForFewestToolChanges`). Undoable.
    func orderForFewestBitChanges() {
        let before = JobTemplates.toolChanges(job.operations)
        let ordered = JobTemplates.orderedForFewestToolChanges(job.operations)
        let after = JobTemplates.toolChanges(ordered)
        guard ordered.map(\.id) != job.operations.map(\.id) else {
            showNotice("The operations are already in the order with the fewest bit changes it can find (\(before)).")
            return
        }
        updateJob("Order for Fewest Bit Changes") { $0.operations = ordered }
        showNotice(after < before
                   ? "Reordered: \(before) bit change\(before == 1 ? "" : "s") down to \(after). Each bit still gets its own G-code file. Undo with ⌘Z."
                   : "Reordered to group the operations by bit (\(after) bit change\(after == 1 ? "" : "s")). Undo with ⌘Z.")
    }

    static func sortByStage(_ ops: inout [CAMCore.Operation]) {
        ops = FlipStage.allCases.flatMap { s in ops.filter { $0.flipStage == s } }
    }

    /// Turns two-sided machining on or off. Turning it on adds the dowel-hole step if there isn't one.
    func setFlip(_ on: Bool) {
        let lib = ToolLibraryStore.shared.library
        let tool = lib.closest(kind: .flat, diameter: 6) ?? ToolLibrary.starter.tools[0]
        let material = CAMCore.Material.named(job.stock.materialID)
        updateJob(on ? "Machine Both Sides" : "Machine One Side") { j in
            j.flipSettings.enabled = on
            if on && !j.operations.contains(where: { $0.kind == .dowelHoles }) {
                var d = CAMCore.Operation(kind: .dowelHoles, tool: tool, material: material)
                d.name = "Dowel holes"
                j.operations.insert(d, at: 0)
            }
            if on { Self.sortByStage(&j.operations) }
        }
        if on, let ctx = context, ctx.job.stock == job.stock {
            if let d = job.operations.first(where: { $0.kind == .dowelHoles }), (try? ctx.dowelPositions(d)) == nil {
                showNotice("The stock has no room for automatic dowel holes. Place them by hand (select Dowel holes, then click in the waste), or increase the XY margin.")
            }
        }
    }

    /// Changes which face an operation machines, keeping the list in step order.
    func setSide(_ side: MachiningSide, for id: UUID) {
        updateJob("Change Side") { j in
            guard let i = j.operations.firstIndex(where: { $0.id == id }) else { return }
            j.operations[i].machiningSide = side
            Self.sortByStage(&j.operations)
        }
    }

    func showNotice(_ text: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        notice = Notice(text: text, actionTitle: actionTitle, action: action)
        noticeTask?.cancel()
        // A notice with a button stays until dismissed; a plain one fades after a while.
        guard action == nil else { return }
        noticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(12))
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    /// Tells the user when an operation's feeds differ from the tool library because of the stock material.
    func announceScaling(_ tool: Tool) {
        let m = Material.named(job.stock.materialID)
        guard m.adjustmentSummary != nil else { return }
        let a = tool.defaults, b = m.apply(a)
        func n(_ v: Double) -> String { String(format: "%g", v) }
        var parts: [String] = []
        if a.rpm != b.rpm { parts.append("spindle \(n(a.rpm)) → \(n(b.rpm)) RPM") }
        if a.feed != b.feed { parts.append("feed \(n(a.feed)) → \(n(b.feed)) mm/min") }
        if a.plunge != b.plunge { parts.append("plunge \(n(a.plunge)) → \(n(b.plunge)) mm/min") }
        if a.stepdown != b.stepdown { parts.append("stepdown \(n(a.stepdown)) → \(n(b.stepdown)) mm") }
        guard !parts.isEmpty else { return }
        showNotice("Feeds and speeds for T\(tool.number) were adjusted for \(m.name): " + parts.joined(separator: ", ")
                   + ". The tool library's values are for MDF.")
    }

    /// Changes the stock material. Existing operations keep their feeds, so offer to rescale them.
    func setMaterial(_ id: String) {
        guard id != job.stock.materialID else { return }
        updateJob("Material") { $0.stock.materialID = id }
        guard !job.operations.isEmpty else { return }
        let m = Material.named(id)
        showNotice("Stock material is now \(m.name). Existing operations keep their current feeds and speeds.",
                   actionTitle: "Rescale All for \(m.name)") { [weak self] in self?.rescaleAllOperations() }
    }

    func rescaleAllOperations() {
        updateJob("Rescale Feeds") { j in
            let m = Material.named(j.stock.materialID)
            for i in j.operations.indices { Self.resetCutting(&j.operations[i], tool: j.operations[i].tool, material: m) }
        }
        let m = Material.named(job.stock.materialID)
        showNotice("Feeds and speeds for all \(job.operations.count) operations were reset from the tool library"
                   + (m.adjustmentSummary.map { " and adjusted for \(m.name): \($0)." } ?? "."))
    }

    private static func resetCutting(_ op: inout CAMCore.Operation, tool: Tool, material: CAMCore.Material) {
        let stepover = op.cutting.stepoverPercent
        op.cutting = material.apply(tool.defaults, tool: tool)
        if op.kind != .facing { op.cutting.stepoverPercent = op.kind == .parallelFinish ? stepover : tool.defaults.stepoverPercent }
    }

    func setTool(_ tool: Tool, for id: UUID, resetCutting: Bool) {
        if resetCutting { announceScaling(tool) }
        updateJob("Change Tool") { j in
            guard let i = j.operations.firstIndex(where: { $0.id == id }) else { return }
            let was = j.operations[i].tool.kind
            j.operations[i].tool = tool
            if resetCutting { Self.resetCutting(&j.operations[i], tool: tool, material: .named(j.stock.materialID)) }
            // A hogging bit leaves skins for the finishing bit; switching back to another bit drops them.
            let k = j.operations[i].kind
            if tool.kind == .roughing && was != .roughing {
                j.operations[i].applyHogSkins()
            } else if was == .roughing && tool.kind != .roughing && (k == .pocket || k == .cutout) {
                j.operations[i].stockToLeaveXY = 0
                j.operations[i].stockToLeaveZ = 0
            }
        }
    }

    /// A pocket or cutout cut with a hogging bit that no later operation finishes.
    func needsFinishingPass(_ op: CAMCore.Operation) -> Bool {
        op.tool.kind == .roughing && (op.kind == .pocket || op.kind == .cutout)
            && !job.operations.contains { $0.restFromOp == op.id }
    }

    /// The flat bit a hogging operation's finishing pass uses: the library's flat closest to the hogging bit's size.
    func finishingTool(after op: CAMCore.Operation) -> Tool? {
        let lib = ToolLibraryStore.shared.library
        return lib.closest(kind: .flat, diameter: op.tool.diameter) ?? ToolLibrary.starter.closest(kind: .flat, diameter: op.tool.diameter)
    }

    /// Adds the finishing pass after a hogging pocket or cutout: same area, a flat bit, following it exactly.
    func addFinishingPass(after id: UUID) {
        guard let src = job.operations.first(where: { $0.id == id }), let flat = finishingTool(after: src) else { return }
        let fin = JobTemplates.finishing(after: src, with: flat, material: .named(job.stock.materialID))
        updateJob("Add Finishing Pass") { j in
            let i = j.operations.firstIndex { $0.id == src.id }.map { $0 + 1 } ?? j.operations.count
            j.operations.insert(fin, at: i)
        }
        selection = .operation(fin.id)
        announceScaling(flat)
    }

    /// Earlier operations a rest pass (or, for a cutout, a finishing cutout) can follow: same side, enabled, nearest
    /// first.
    func restOperationChoices(for op: CAMCore.Operation) -> [CAMCore.Operation] {
        let mine = job.operations.firstIndex { $0.id == op.id } ?? job.operations.count
        return job.operations.prefix(mine).reversed().filter { o in
            o.enabled && o.machiningSide == op.machiningSide
                && (op.kind == .cutout ? o.kind == .cutout : o.kind.supportsRest)
        }
    }

    // MARK: Regions

    /// The area whose "New Operation in This Area" sheet is showing.
    @Published var areaOperationRequest: AreaRequest? = nil

    /// A box for operations of its own: drawn, then the sheet asks for the operation and the bit.
    func addArea(min a: V2, max b: V2) {
        let n = job.regions.filter(\.isArea).count + 1
        var r = Region(name: "Area \(n)", kind: .machineOnly, min: a, max: b)
        r.area = true
        updateJob("Add Area") { $0.regions.append(r) }
        selection = .region(r.id)
        mode = .orbit
        areaOperationRequest = AreaRequest(id: r.id)
    }

    func operations(inArea id: UUID) -> [CAMCore.Operation] { job.operations.filter { $0.areaID == id } }

    func addRegion(min a: V2, max b: V2) {
        let r = Region(name: "Keep-out \(job.regions.count + 1)", min: a, max: b)
        updateJob("Add Keep-out") { $0.regions.append(r) }
        selection = .region(r.id)
    }

    func moveRegion(_ id: UUID, by d: V2, actionName: String = "Move Region") {
        updateJob(actionName) { j in
            guard let i = j.regions.firstIndex(where: { $0.id == id }) else { return }
            j.regions[i].min += d
            j.regions[i].max += d
        }
    }

    var selectedRegionID: UUID? {
        if case .region(let id) = selection { return id }
        return nil
    }

    func deleteRegion(_ id: UUID) {
        updateJob("Delete Region") { $0.regions.removeAll { $0.id == id } }
        if selection == .region(id) { selection = nil }
    }

    func addTab(at p: V2) {
        guard case .operation(let id) = selection else { return }
        updateJob("Place Tab") { j in
            guard let i = j.operations.firstIndex(where: { $0.id == id }), j.operations[i].kind.cutsProfile else { return }
            j.operations[i].tabs.manualPositions.append(p)
            j.operations[i].tabs.enabled = true
        }
    }

    /// A click on the part's edge in "Pick Edges to Cut": adds the loop nearest the click to the selected cutout's
    /// picks, or removes it if it is already picked.
    func toggleEdgePick(at p: V2) {
        guard case .operation(let id) = selection, let op = job.operations.first(where: { $0.id == id }), op.kind.cutsProfile,
              let c = context else { return }
        var all = op
        all.edgePicks = nil
        all.edges = .all
        let loops = c.cutoutLoops(all)
        guard let k = CAMContext.nearestLoop(loops, to: p) else {
            showNotice("Click on or next to an edge of the part to pick it.")
            return
        }
        var picks = op.edgePicks ?? []
        let before = picks.count
        picks.removeAll { CAMContext.nearestLoop(loops, to: $0) == k }
        if picks.count == before { picks.append(p) }
        updateJob("Pick Edge") { j in
            guard let i = j.operations.firstIndex(where: { $0.id == id }) else { return }
            j.operations[i].edgePicks = picks.isEmpty ? nil : picks
        }
    }

    /// A click in "Mark Square Sections" on the selected chamfer: the first click starts a section and the second ends
    /// it (the shorter way round the edge). A click inside an existing section removes it.
    func clickSquare(at p: V2) {
        guard case .operation(let id) = selection, let op = job.operations.first(where: { $0.id == id }),
              op.kind == .vOutline, let c = context else { return }
        let loops = c.cutoutLoops(op)
        guard let k = CAMContext.nearestLoop(loops, to: p) else {
            showNotice("Click on or next to an edge of the part.")
            return
        }
        let path = loops[k]
        func param(_ q: V2) -> (Double, Double) {
            // Arc length along the loop, and the loop's length.
            var best = (0.0, Double.infinity), run = 0.0
            let pts = path.points
            for i in pts.indices {
                let a = pts[i], b = pts[(i + 1) % pts.count]
                let d = b - a, len = simd_length(d)
                let t = len > 1e-12 ? min(1, max(0, simd_dot(q - a, d) / (len * len))) : 0
                let dist = simd_distance(a + d * t, q)
                if dist < best.1 { best = (run + t * len, dist) }
                run += len
            }
            return (best.0, run)
        }
        if let start = squareStart {
            squareStart = nil
            guard simd_distance(start, p) > 0.5 else { return }
            updateJob("Mark Square Section") { j in
                guard let i = j.operations.firstIndex(where: { $0.id == id }) else { return }
                j.operations[i].vOutline = j.operations[i].vOutlineSettings
                j.operations[i].vOutline!.squareSections.append(EdgeSpan(a: start, b: p))
            }
            return
        }
        // Inside an existing section on this loop: remove it.
        let (u, P) = param(p)
        var spans = op.vOutlineSettings.squareSections
        if let hit = spans.firstIndex(where: { sp in
            guard CAMContext.nearestLoop(loops, to: sp.a) == k else { return false }
            let a = param(sp.a).0, b = param(sp.b).0
            var d = (b - a).truncatingRemainder(dividingBy: P); if d < 0 { d += P }
            let (s0, len) = d <= P / 2 ? (a, d) : (b, P - d)
            var x = (u - s0).truncatingRemainder(dividingBy: P); if x < 0 { x += P }
            return x <= len
        }) {
            spans.remove(at: hit)
            updateJob("Remove Square Section") { j in
                guard let i = j.operations.firstIndex(where: { $0.id == id }) else { return }
                j.operations[i].vOutline = j.operations[i].vOutlineSettings
                j.operations[i].vOutline!.squareSections = spans
            }
            return
        }
        squareStart = p
    }

    /// Pickguard Setup: drill the round holes, cut every edge out with a flat bit, then chamfer them with a V-bit.
    func addPickguardSetup(countersink: Bool) {
        guard let c = context else { return }
        let ops = JobTemplates.pickguard(c, library: ToolLibraryStore.shared.library,
                                         material: CAMCore.Material.named(job.stock.materialID), countersink: countersink)
        guard !ops.isEmpty else { return }
        updateJob("Pickguard Setup") { $0.operations += ops }
        selection = .operation(ops.last!.id)
        for t in Set(ops.map(\.tool.id)) { if let tool = ops.first(where: { $0.tool.id == t })?.tool { announceScaling(tool) } }
    }

    // MARK: Dowel holes

    /// Where the mouse is while placing dowel holes (stock space), for the green/red preview.
    @Published var dowelHover: V2? = nil

    var dowelOperation: CAMCore.Operation? {
        if let op = selectedOperation, op.kind == .dowelHoles { return op }
        return job.operations.first { $0.kind == .dowelHoles }
    }

    /// The hole at `p` and its mirror, each with the reason it can't be drilled (nil = fine).
    func dowelPreview(at p: V2) -> [(V2, String?)] {
        guard let ctx = context, let op = dowelOperation, job.activeFlip != nil else { return [] }
        return ctx.dowelHoles(picks: [p]).map { ($0, ctx.dowelProblem(at: $0, op: op, cutouts: job.operations)) }
    }

    /// Holes to mark in the 3D view: the placed ones (red if unusable), or the automatic ones.
    func dowelMarkers() -> [(V2, Bool)] {
        guard let ctx = context, let op = dowelOperation, job.activeFlip != nil, op.enabled else { return [] }
        let picks = op.dowelSettings.picks
        if !picks.isEmpty {
            return ctx.dowelHoles(picks: picks).map { ($0, ctx.dowelProblem(at: $0, op: op, cutouts: job.operations) == nil) }
        }
        return ((try? ctx.dowelPositions(op)) ?? []).map { ($0, true) }
    }

    /// A click while placing dowel holes: on an existing hole it removes that pair, elsewhere it adds a pair if
    /// both holes clear the part and the stock edges.
    func clickDowel(at p: V2) {
        guard let ctx = context, let op = dowelOperation else { return }
        let picks = op.dowelSettings.picks
        if let i = picks.firstIndex(where: { q in ctx.dowelHoles(picks: [q]).contains { simd_distance($0, p) < max(4, op.tool.diameter) } }) {
            updateJob("Remove Dowel Holes") { j in
                if let k = j.operations.firstIndex(where: { $0.id == op.id }) { j.operations[k].dowelSettings.picks.remove(at: i) }
            }
            return
        }
        let bad = dowelPreview(at: p).compactMap { h, why in why.map { String(format: "X%.0f Y%.0f is %@", h.x, h.y, $0) } }
        if !bad.isEmpty {
            showNotice("Can't put a dowel hole there: " + bad.joined(separator: "; ") + ".")
            return
        }
        updateJob("Place Dowel Holes") { j in
            if let k = j.operations.firstIndex(where: { $0.id == op.id }) { j.operations[k].dowelSettings.picks.append(p) }
        }
    }

    func clearDowelPicks() {
        guard let op = dowelOperation else { return }
        updateJob("Automatic Dowel Holes") { j in
            if let k = j.operations.firstIndex(where: { $0.id == op.id }) { j.operations[k].dowelSettings.picks = [] }
        }
    }

    /// One profile operation's edges for the viewport: what it does to each, whether it's a V-bit, and whether it's
    /// the selected operation (drawn wider).
    struct EdgeLayer { var marks: [CAMContext.EdgeMark]; var vBit: Bool; var selected: Bool }

    /// With a Cutout or V-Bit Outline selected: every enabled profile operation on side A, so the whole plan for the
    /// part's edges shows at once (side B isn't shown).
    func edgeLayers() -> [EdgeLayer] {
        guard let sel = selectedOperation, sel.kind.cutsProfile, sel.machiningSide == .a, let c = context else { return [] }
        return job.operations.filter { $0.kind.cutsProfile && $0.machiningSide == .a && ($0.enabled || $0.id == sel.id) }.map {
            EdgeLayer(marks: c.edgeMarks($0), vBit: $0.kind == .vOutline, selected: $0.id == sel.id)
        }
    }

    var selectedOperation: CAMCore.Operation? {
        if case .operation(let id) = selection { return job.operations.first { $0.id == id } }
        return nil
    }

    // MARK: Generation pipeline

    func jobChanged() {
        updatePlacement()
        if autoGenerate { scheduleGeneration(delay: 0.35) } else { markStale() }
    }

    private func markStale() {
        for op in job.operations where cache[op.id]?.key != opKey(op) { status[op.id] = .pending }
    }

    private func updatePlacement() {
        guard let mesh = document.mesh else {
            placed = nil
            meshVersion += 1
            return
        }
        let j = job
        let key = "\(j.orientation.rotation.m)|\(j.orientation.scale)|\(String(describing: j.stock))"
        if key == lastPlacementKey { return }
        lastPlacementKey = key
        placed = PlacedModel(raw: mesh, orientation: j.orientation, stock: j.stock)
        if diagnostics == nil { diagnostics = mesh.diagnostics() }
        meshVersion += 1
        stopSimulation()
    }

    private func makeContextKey(_ j: Job) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        let maxTool = j.operations.map { $0.tool.radius + max(0, $0.boundaryMargin) + $0.stockToLeaveXY }.max() ?? 5
        let parts: [Data] = [(try? enc.encode(j.orientation)) ?? Data(), (try? enc.encode(j.stock)) ?? Data(),
                             (try? enc.encode(j.origin)) ?? Data(), (try? enc.encode(j.regions)) ?? Data(), (try? enc.encode(j.activeTestCut)) ?? Data(), (try? enc.encode(j.activeFlip)) ?? Data(), Data("\(j.quality)|\(j.safeHeight)|\(Int(ceil(max(8, maxTool + 4) / 4)))".utf8),
                             // The model itself: replacing it (or undoing a replacement) changes the revision, so every
                             // operation's cache key changes and nothing computed for the old shape survives.
                             Data("model\(document.modelRevision)".utf8)]
        return parts.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "#")
    }

    private func opKey(_ op: CAMCore.Operation) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        var o = op
        o.name = ""
        var own = String(decoding: (try? enc.encode(o)) ?? Data(), as: UTF8.self) + contextKey
        // Trench passes beyond the stock run at the machine's top feed.
        if op.kind == .cutout { own += "#m" + job.machineID }
        // A rest pass that follows an earlier operation depends on that operation's settings and position too.
        if let id = op.restFromOp {
            let i = job.operations.firstIndex { $0.id == id }
            var r = i.map { job.operations[$0] }
            r?.name = ""
            own += "#ref\(i ?? -1)|" + String(decoding: (try? enc.encode(r)) ?? Data(), as: UTF8.self)
                + "|\(job.operations.firstIndex { $0.id == op.id } ?? -1)"
        }
        // Roughing stays high enough for the 3D finishes after it (`CAMContext.roughingCleanup`), so it, and a
        // rest pass following it, depend on those finishes and their order.
        if op.kind == .roughing || op.restFromOp != nil {
            for (i, f) in job.operations.enumerated() where f.kind == .parallelFinish || f.kind == .waterlineFinish {
                var g = f
                g.name = ""
                own += "#fin\(i)|" + String(decoding: (try? enc.encode(g)) ?? Data(), as: UTF8.self)
            }
        }
        // Cutting only what's left, or running over holes a drill makes, depends on every operation and the order.
        if op.cutsLeftoverOnly || op.ignoresDrilledHoles {
            let all = job.operations.map { o -> CAMCore.Operation in var c = o; c.name = ""; return c }
            own += "#all|" + String(decoding: (try? enc.encode(all)) ?? Data(), as: UTF8.self)
        }
        return op.machiningSide == .b && op.kind != .dowelHoles ? own + "#B" + Self.cutoutsKey(job) : own
    }

    /// Side-A cutouts, which decide what side B must leave (the frame and tabs).
    static func cutoutsKey(_ j: Job) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        // Only what decides the slot and the tabs: feeds and names don't matter to side B.
        return j.operations.filter { $0.enabled && $0.kind == .cutout && $0.machiningSide == .a }.map { c in
            [(try? enc.encode(c.tool)) ?? Data(), (try? enc.encode(c.tabs)) ?? Data(), (try? enc.encode(c.cutoutFinish)) ?? Data(),
             (try? enc.encode(c.cutoutTrench)) ?? Data(),
             (try? enc.encode(c.edgePicks)) ?? Data(), (try? enc.encode(c.onion)) ?? Data(),
             Data("\(c.stockToLeaveXY)|\(c.partShrink)|\(c.edges)|\(c.direction)".utf8)].map { String(decoding: $0, as: UTF8.self) }.joined(separator: "|")
        }.joined(separator: "#")
    }

    /// Switches between a stock sized from the model plus margins and an exact size. Switching to exact starts from the
    /// stock size in use now, so nothing moves until a dimension is changed.
    func setStockAutoSize(_ auto: Bool) {
        guard auto != job.stock.autoSize else { return }
        let current = placed?.stockSize
        updateJob(auto ? "Size Stock from Model" : "Exact Stock Size") { j in
            j.stock.autoSize = auto
            if !auto, let s = current { j.stock.size = V3((s.x * 10 - 1e-6).rounded(.up) / 10, (s.y * 10 - 1e-6).rounded(.up) / 10, (s.z * 100 - 1e-6).rounded(.up) / 100) }
        }
    }

    /// Recalculates every toolpath from scratch: discards cached toolpaths and the prepared model geometry.
    func generateNow() {
        cache = [:]
        context = nil
        contextKey = ""
        contextB = nil
        contextBKey = ""
        for op in job.operations where op.enabled { status[op.id] = .pending }
        scheduleGeneration(delay: 0)
    }

    func scheduleGeneration(delay: Double) {
        task?.cancel()
        task = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            if Task.isCancelled { return }
            await self?.runGeneration()
        }
    }

    private func runGeneration() async {
        guard let mesh = document.mesh else {
            toolpaths = []; toolpathVersion += 1
            return
        }
        let j = job
        let key = makeContextKey(j)
        // A cancelled run can finish after its replacement has started; only the newest run may clear the flag.
        generationToken += 1
        let token = generationToken
        generating = true
        defer { if token == generationToken { generating = false } }
        if context == nil || key != contextKey {
            let ctx = await Self.makeContext(mesh: mesh, job: j)
            if Task.isCancelled { return }
            context = ctx
            contextKey = key
            contextB = nil
        }
        guard let ctx = context else { return }
        if j.activeFlip != nil, j.operations.contains(where: { $0.enabled && $0.machiningSide == .b && $0.kind != .dowelHoles }) {
            let bKey = key + "#" + Self.cutoutsKey(j)
            if contextB == nil || bKey != contextBKey {
                let cuts = j.operations
                contextB = await Task.detached(priority: .userInitiated) { ctx.makeSideB(cutouts: cuts) }.value
                if Task.isCancelled { return }
                contextBKey = bKey
            }
        }
        // The context outlives edits to the operation list; operations that read the others need the current one.
        ctx.updateOperations(j.operations)
        contextB?.updateOperations(j.operations)
        var out: [Toolpath] = []
        var newStatus = status
        for op in j.operations {
            guard op.enabled else { newStatus[op.id] = nil; continue }
            let k = opKey(op)
            if let c = cache[op.id], c.key == k {
                var tp = c.tp
                tp.name = op.name
                out.append(tp)
                newStatus[op.id] = .done
                continue
            }
            status[op.id] = .running(0)
            let id = op.id
            do {
                let useB = op.machiningSide == .b && op.kind != .dowelHoles && j.activeFlip != nil
                let tp = try await Self.generate(ctx: useB ? (contextB ?? ctx) : ctx, op: op) { [weak self] p in
                    Task { @MainActor [weak self] in
                        if case .running = self?.status[id] { self?.status[id] = .running(p) }
                    }
                }
                if Task.isCancelled { return }
                cache[op.id] = (k, tp)
                out.append(tp)
                newStatus[op.id] = .done
                status[op.id] = .done
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                newStatus[op.id] = .failed(error.localizedDescription)
                status[op.id] = .failed(error.localizedDescription)
                cache[op.id] = nil
            }
        }
        // Remove stale cache entries
        let ids = Set(j.operations.map(\.id))
        cache = cache.filter { ids.contains($0.key) }
        status = newStatus.filter { ids.contains($0.key) }
        if j.activeFlip != nil { out = FlipStage.allCases.flatMap { s in out.filter { $0.flipStage == s } } }
        toolpaths = out
        toolpathVersion += 1
        if simMode || pendingAutoSim { pendingAutoSim = false; startSimulation() }
        if pendingAutoExport { pendingAutoExport = false; showExport = true }
        dumpState()
    }

    /// Developer hook for checks without a screen: -SwarfDumpState <file> writes the operations, their toolpaths and
    /// warnings, the simulation result and any rest-machining suggestion each time they change.
    func dumpState() {
        guard let path = UserDefaults.standard.string(forKey: "SwarfDumpState") else { return }
        var lines: [String] = []
        for op in job.operations {
            let tp = toolpaths.first { $0.id == op.id }
            lines.append("op \(op.name) | \(op.kind.rawValue) | tool \(op.tool.name) | rest \(op.restFrom?.name ?? "-") | moves \(tp?.moves.count ?? -1)")
            for n in tp?.notes ?? [] { lines.append("  note \(n)") }
            for w in tp?.warnings ?? [] { lines.append("  warning \(w)") }
        }
        if let a = simAnalysis { lines.append("sim gouges \(a.gougeCells) leftover \(a.leftoverCells)") }
        if let r = restSuggestion { lines.append("suggestion \(r.text)") }
        try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }

    nonisolated static func makeContext(mesh: Mesh, job: Job) async -> CAMContext {
        await Task.detached(priority: .userInitiated) { CAMContext(raw: mesh, job: job) }.value
    }

    nonisolated static func generate(ctx: CAMContext, op: CAMCore.Operation, progress: @escaping @Sendable (Double) -> Void) async throws -> Toolpath {
        try ctx.generate(op, progress: progress)
    }

    /// Reasons the current toolpaths do not match the job. Shown before export so a failed, stale or
    /// unfinished operation is never silently missing from the G-code.
    var exportIssues: [String] {
        var out: [String] = []
        if generating { out.append("Toolpaths are still being calculated. Wait for them to finish, then export.") }
        let contextStale = makeContextKey(job) != contextKey
        for op in job.operations where op.enabled {
            switch status[op.id] {
            case .failed(let why):
                out.append("\(op.name) failed and is not in the G-code: \(why)")
            case .done where !contextStale && cache[op.id]?.key == opKey(op):
                break
            default:
                if !generating { out.append("\(op.name) has changed since it was calculated. Click Recalculate All (⌘G) before exporting.") }
            }
        }
        if let t = job.activeTestCut {
            out.append("Test cut mode is on: \(t.summary). The files are marked TEST and will not finish the part.")
        }
        if job.operations.contains(where: { !$0.enabled }) && !job.operations.isEmpty {
            let off = job.operations.filter { !$0.enabled }.map(\.name).joined(separator: ", ")
            out.append("Switched off and not exported: \(off).")
        }
        return out
    }

    // MARK: Stats

    var machine: MachineProfile { MachineProfile.find(job.machineID) }

    func stats(for id: UUID) -> Toolpath.Stats? {
        guard let tp = toolpaths.first(where: { $0.id == id }) else { return nil }
        return tp.stats(rapidRate: machine.rapidRate, acceleration: machine.acceleration)
    }

    var totalSeconds: Double {
        toolpaths.reduce(0) { $0 + $1.stats(rapidRate: machine.rapidRate, acceleration: machine.acceleration).seconds }
    }

    func postProcessor(profile: MachineProfile? = nil) -> PostProcessor? {
        guard let placed else { return nil }
        var post = PostProcessor(profile: profile ?? machine, origin: placed.originPoint(job.origin),
                                 safeZ: placed.stockTop + job.safeHeight, jobName: document.modelName, stockSize: placed.stockSize,
                                 testCut: job.activeTestCut)
        if let n = job.exportName, !n.trimmingCharacters(in: .whitespaces).isEmpty { post.fileName = n }
        return post
    }

    // MARK: View

    func requestView(_ v: ViewPreset) { viewRequest = v }

    // MARK: Simulation

    var totalSimSegments: Int { simRunner?.segmentCount ?? 0 }

    func toggleSimulation() {
        if simMode { stopSimulation() } else { simMode = true; startSimulation() }
    }

    func startSimulation() {
        guard let placed, !toolpaths.isEmpty else { return }
        simMode = true
        let runner = SimRunner(toolpaths: displayToolpaths, placed: placed)
        simRunner = runner
        simAnalysis = nil
        simPosition = 1
        seekSimulation(to: 1, analyze: true)
    }

    func stopSimulation() {
        restSuggestionTask?.cancel()
        restSuggestion = nil
        simPlaying = false
        playTimer?.invalidate()
        simMode = false
        simRunner = nil
        simStock = nil
        simBottom = nil
        simAnalysis = nil
        simToolPosition = nil
        simVersion += 1
    }

    func seekSimulation(to fraction: Double, analyze: Bool = false) {
        guard let runner = simRunner else { return }
        let target = Int((Double(runner.segmentCount) * max(0, min(1, fraction))).rounded())
        runner.seek(to: target, analyze: analyze || target >= runner.segmentCount) { [weak self] stock, bottom, analysis, toolPos in
            guard let self, self.simRunner === runner else { return }
            self.simStock = stock
            self.simBottom = bottom
            if let a = analysis { self.simAnalysis = a; self.updateRestSuggestion(); self.dumpState() }
            self.simToolPosition = toolPos
            self.simVersion += 1
        }
    }

    var simSegmentLimit: Int? {
        guard simMode, let r = simRunner else { return nil }
        return Int((Double(r.segmentCount) * simPosition).rounded())
    }

    func togglePlay() {
        simPlaying.toggle()
        playTimer?.invalidate()
        guard simPlaying else { return }
        if simPosition >= 1 { simPosition = 0 }
        playTimer = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let step = 1.0 / max(60, Double(self.totalSimSegments) / 200) / 3
                self.simPosition = min(1, self.simPosition + max(step, 1.0 / 1800))
                self.seekSimulation(to: self.simPosition)
                if self.simPosition >= 1 { self.simPlaying = false; self.playTimer?.invalidate() }
            }
        }
    }
}

enum ViewPreset: String, CaseIterable, Identifiable {
    case iso, top, front, right, bottom
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

extension CAMCore.Operation {
    static let placeholder = CAMCore.Operation(kind: .roughing, tool: ToolLibrary.starter.tools[0])
}

extension Region {
    static let placeholder = Region(name: "", min: .zero, max: .zero)
}

/// Runs the stock simulation off the main thread, coalescing seek requests.
final class SimRunner: @unchecked Sendable {
    struct Segment { var a: V3; var b: V3; var tool: Tool; var cutting: Bool; var fromBelow: Bool }
    let segments: [Segment]
    let engraved: [Grid2D]
    let placed: PlacedModel
    private var sim: StockSimulator
    private var index = 0
    private let queue = DispatchQueue(label: "swarf.sim", qos: .userInitiated)
    private let lock = NSLock()
    typealias Completion = @MainActor (Grid2D, Grid2D?, StockSimulator.Analysis?, (V3, Tool)?) -> Void
    private var pending: (Int, Bool, Completion)?
    private var busy = false

    var segmentCount: Int { segments.count }

    init(toolpaths: [Toolpath], placed: PlacedModel) {
        var segs: [Segment] = []
        for tp in toolpaths {
            let pts = tp.tessellated(maxSegment: 1)
            for i in 1..<max(1, pts.count) {
                segs.append(Segment(a: pts[i - 1].0, b: pts[i].0, tool: tp.tool, cutting: pts[i].1 != .rapid, fromBelow: tp.side == .b))
            }
        }
        segments = segs
        engraved = toolpaths.compactMap(\.engraveMask)
        self.placed = placed
        sim = StockSimulator(stockSize: placed.stockSize, resolution: StockSimulator.defaultResolution(for: placed.stockSize))
    }

    func seek(to target: Int, analyze: Bool, completion: @escaping Completion) {
        lock.lock()
        pending = (target, analyze, completion)
        let start = !busy
        busy = true
        lock.unlock()
        if start { queue.async { self.drain() } }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let (target, analyze, completion) = pending else { busy = false; lock.unlock(); return }
            pending = nil
            lock.unlock()
            if target < index {
                sim = StockSimulator(stockSize: placed.stockSize, resolution: sim.stock.res)
                index = 0
            }
            while index < min(target, segments.count) {
                let s = segments[index]
                if s.cutting { sim.cut(from: s.a, to: s.b, tool: s.tool, fromBelow: s.fromBelow) }
                index += 1
            }
            let analysis = analyze ? sim.analyze(model: placed, tolerance: 0.1, engraved: engraved) : nil
            let stock = sim.stock
            let bottom = sim.bottom
            let toolPos: (V3, Tool)? = index > 0 && index <= segments.count ? (segments[index - 1].b, segments[index - 1].tool) : nil
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(stock, bottom, analysis, toolPos) } }
        }
    }
}
