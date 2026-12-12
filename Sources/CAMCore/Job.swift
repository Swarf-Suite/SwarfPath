import Foundation

public enum OperationKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case facing, pocket, roughing, parallelFinish, waterlineFinish, vcarve, drill, cutout, dowelHoles, slot, vOutline
    public var id: String { rawValue }

    /// Strategies that may machine the back after a flip. The part is already cut out from side A, and the back is
    /// never faced or engraved.
    public var allowedOnSideB: Bool {
        switch self {
        case .pocket, .roughing, .parallelFinish, .waterlineFinish, .drill, .slot: return true
        case .facing, .vcarve, .cutout, .dowelHoles, .vOutline: return false
        }
    }

    /// Profiles that follow the part's outline down through the stock: cutouts and V-bit outlines.
    public var cutsProfile: Bool { self == .cutout || self == .vOutline }

    /// Strategies that can do rest machining (cut only what a larger tool left).
    public var supportsRest: Bool {
        switch self {
        case .pocket, .roughing, .parallelFinish, .waterlineFinish: return true
        case .facing, .vcarve, .drill, .cutout, .dowelHoles, .slot, .vOutline: return false
        }
    }

    public var displayName: String {
        switch self {
        case .facing: return "Facing"
        case .pocket: return "Pocket / Cavity"
        case .roughing: return "3D Roughing"
        case .parallelFinish: return "3D Finish – Parallel"
        case .waterlineFinish: return "3D Finish – Waterline"
        case .vcarve: return "V-Carve"
        case .drill: return "Drill (Peck)"
        case .cutout: return "Cutout (Profile)"
        case .dowelHoles: return "Dowel Holes (Flip)"
        case .slot: return "Slot"
        case .vOutline: return "V-Bit Outline"
        }
    }

    public var symbol: String {
        switch self {
        case .facing: return "square.3.layers.3d.top.filled"
        case .pocket: return "square.dashed.inset.filled"
        case .roughing: return "mountain.2"
        case .parallelFinish: return "line.3.horizontal"
        case .waterlineFinish: return "water.waves"
        case .vcarve: return "textformat"
        case .drill: return "smallcircle.filled.circle"
        case .cutout: return "scissors"
        case .dowelHoles: return "pin"
        case .slot: return "rectangle.split.3x1"
        case .vOutline: return "triangle"
        }
    }
}

public enum CutDirection: String, Codable, Sendable, CaseIterable { case climb, conventional }

public enum BoundaryMode: String, Codable, Sendable, CaseIterable {
    case stock, silhouette, insideSilhouette
    public var displayName: String {
        switch self {
        case .stock: return "Whole stock"
        case .silhouette: return "Model silhouette + margin"
        case .insideSilhouette: return "Inside model only"
        }
    }
}

/// Which outlines a cutout or V-bit outline cuts.
public enum CutEdges: String, Codable, Sendable, CaseIterable, Identifiable {
    /// The outside of the part and its internal holes.
    case all
    /// Only the outside of the part.
    case outline
    /// Only internal holes (pickup routes, say), leaving the outside for another operation.
    case holes
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .all: return "Outline and holes"
        case .outline: return "Outline only"
        case .holes: return "Holes only"
        }
    }
}

/// What a V-bit outline does with the edge.
public enum VOutlineMode: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Cuts right through with the bit's point on the outline: the bottom face is exact and the edge is bevelled up to
    /// the top (a pickguard's edge).
    case bevel
    /// One pass along the top edge of a part already cut out, leaving a chamfer of a set width.
    case chamfer
    public var id: String { rawValue }
    public var displayName: String { self == .bevel ? "Bevel through" : "Chamfer top edge" }
}

/// V-bit outline settings (`OperationKind.vOutline`). Roughing, finishing allowance and tabs come from the cutout settings.
public struct OnionSkin: Codable, Sendable, Equatable {
    public var enabled = false
    public var thickness = 0.2
    public init(enabled: Bool = false, thickness: Double = 0.2) { self.enabled = enabled; self.thickness = thickness }
}

public struct VOutlineSettings: Codable, Sendable, Equatable, Hashable {
    public var mode: VOutlineMode = .bevel
    /// Chamfer mode: width of the chamfer on the top face (mm). Its depth follows from the bit's angle.
    public var chamferWidth = 1.0
    /// Where the onion skin was kept before it became `Operation.onion`, shared with Cutout. Read only by
    /// `Operation.onionSkin` for projects saved in between.
    public var onionSkin = false
    public var onionSkinThickness = 0.2
    /// Countersink round through-holes up to `countersinkMaxHole` across, with the same bit.
    public var countersink = false
    public var countersinkMaxHole = 5.0
    /// Head diameter of the screw: the countersink's diameter at the top surface (mm).
    public var headDiameter = 6.0
    /// Included angle of the countersink: 82° for imperial screws, 90° for metric.
    public var countersinkAngle = 82.0
    /// How far the bit's point may go below the stock bottom when countersinking (mm).
    public var maxIntoSpoilboard = 1.0
    public static let countersinkAngles: [Double] = [82, 90]
    /// Stretches of edge left square (no chamfer or bevel), and how long the bevel takes to fade out into each. With
    /// Bevel through, they make the operation bevel the wall a straight-bit cutout left (`Operation.bevelsCutEdge`).
    public var square: [EdgeSpan]? = nil
    public var blend: Double? = nil
    public var squareSections: [EdgeSpan] {
        get { square ?? [] }
        set { square = newValue.isEmpty ? nil : newValue }
    }
    public var blendLength: Double {
        get { blend ?? 10 }
        set { blend = newValue }
    }
    public init() {}
}

/// A stretch of a part's edge between two clicked points (stock space): the shorter way round the loop nearest `a`.
public struct EdgeSpan: Codable, Sendable, Equatable, Hashable {
    public var a: V2
    public var b: V2
    public init(a: V2, b: V2) { self.a = a; self.b = b }
}

public enum TabShape: String, Codable, Sendable, CaseIterable { case rectangular, triangular }

/// Cutout roughing + finishing: roughing passes stay `allowance` mm off the part, then a finishing pass
/// takes the last skin at a larger depth of cut.
public struct CutoutFinish: Codable, Sendable, Equatable, Hashable {
    public var enabled = true
    /// Radial stock left by the roughing passes (mm).
    public var allowance = 0.5
    /// Finishing depth of cut (mm). nil = 4× the roughing stepdown.
    public var stepdown: Double? = nil
    public init() {}
}

/// Cutout trench: each roughing level first cuts further out from the part, then at the part, so the slot is wider than
/// the cutter and chips have room to clear. The finishing pass is unchanged.
public struct CutoutTrench: Codable, Sendable, Equatable, Hashable {
    public var enabled = false
    /// Slot width as a multiple of the tool diameter.
    public var widthFactor = 1.5
    public static let widthRange: ClosedRange<Double> = 1.1...3
    /// Feed of the pass next to the part as a multiple of the operation's feed. It only cuts part of the cutter's
    /// width, so it can go faster than the full-width outer pass. nil = `defaultInnerFeed`.
    public var innerFeed: Double? = nil
    public static let defaultInnerFeed = 1.25
    public static let innerFeedRange: ClosedRange<Double> = 1...2
    /// The second-pass feed multiple, clamped to `innerFeedRange`.
    public var innerFeedFactor: Double {
        get {
            let f = innerFeed ?? Self.defaultInnerFeed
            return f.isFinite ? min(Self.innerFeedRange.upperBound, max(Self.innerFeedRange.lowerBound, f)) : 1
        }
        set { innerFeed = newValue }
    }
    public init() {}
}

public struct TabSettings: Codable, Sendable, Equatable, Hashable {
    public var enabled = true
    public var countPerLoop = 4
    public var width = 8.0
    public var height = 3.0
    public var shape: TabShape = .triangular
    /// Optional explicit tab centres in stock XY; the nearest point on each loop is used.
    public var manualPositions: [V2] = []
    /// Loops shorter than this get no tabs (e.g. small hole slugs).
    public var minLoopLength = 40.0
    public init() {}
}

public struct Operation: Codable, Sendable, Identifiable, Equatable {
    public var id = UUID()
    public var name: String
    public var kind: OperationKind
    public var enabled = true
    public var tool: Tool
    public var cutting: CuttingData
    public var stockToLeaveXY = 0.0
    public var stockToLeaveZ = 0.0
    public var direction: CutDirection = .climb
    public var boundary: BoundaryMode = .silhouette
    public var boundaryMargin = 3.0
    /// Explicit lowest Z (stock space). nil = automatic.
    public var floorZ: Double? = nil
    /// Deepest this operation may cut, in mm below the stock top. nil = no limit. Applies to every strategy;
    /// material below it is left. Optional so projects saved before it existed still open.
    public var maxDepth: Double? = nil
    /// When the model touches the stock bottom, automatic floors stop this far above it.
    public var bottomSkin = 1.0
    // Facing
    public var facingDepth = 1.0
    // Finishing
    public var rasterAngle = 0.0
    /// Parallel finish: work out the raster angle from the surface (passes along the direction it curves most), and use
    /// `rasterAngle` only where the surface gives no best direction. nil = off, so projects saved before it existed keep
    /// the angle they were made with; new parallel finishes turn it on.
    public var autoRaster: Bool? = nil
    public var rasterIsAuto: Bool {
        get { autoRaster ?? false }
        set { autoRaster = newValue }
    }
    /// For combined steep/shallow strategies (degrees). 0 = machine everything.
    public var slopeLimit = 0.0
    public var zigzag = true
    // Cutout
    public var throughDepth = 0.3
    public var cutHoles = true
    /// Which outlines a cutout or V-bit outline cuts. nil = from `cutHoles`, as older projects had it.
    public var cutEdges: CutEdges? = nil
    public var edges: CutEdges {
        get { cutEdges ?? (cutHoles ? .all : .outline) }
        set { cutEdges = newValue; cutHoles = newValue != .outline }
    }
    /// V-bit outline settings (optional so older projects still open).
    public var vOutline: VOutlineSettings? = nil
    public var vOutlineSettings: VOutlineSettings {
        get { vOutline ?? VOutlineSettings() }
        set { vOutline = newValue }
    }
    /// A V-Bit Outline that bevels an edge a straight-bit cutout has already cut, instead of cutting the part out itself:
    /// Chamfer top edge, or Bevel through with square sections (the cutout cuts the square stretches, and the bevel runs
    /// down that wall to the bottom and fades out into them).
    public var bevelsCutEdge: Bool {
        kind == .vOutline && (vOutlineSettings.mode == .chamfer || !vOutlineSettings.squareSections.isEmpty)
    }
    public var tabs = TabSettings()
    /// Cutout / V-Bit Outline: stop `thickness` above the stock bottom instead of using tabs. The thin skin holds the part
    /// (tabs leave marks on a visible edge); snap it free and trim. nil: off, or what an older V-Bit Outline had.
    public var onion: OnionSkin? = nil
    /// Cutout / V-Bit Outline: points clicked on the part's edges (stock space). When there are any, only the loops
    /// nearest them are cut, in place of `edges`. nil or empty: every loop `edges` allows.
    public var edgePicks: [V2]? = nil
    public var onionSkin: OnionSkin {
        get { onion ?? OnionSkin(enabled: vOutline?.onionSkin ?? false, thickness: vOutline?.onionSkinThickness ?? 0.2) }
        set { onion = newValue }
    }
    /// Cutout: makes the part smaller than the model by this much on every side (mm), for an inlay or cover that has to fit
    /// a pocket cut from the same model. The finished wall is the exact inward offset of the outline (holes grow by the
    /// same amount), so straight edges stay straight and curves keep their shape. nil: 0, as older projects had it.
    public var shrink: Double? = nil
    /// The cutout's shrink, 0 for every other operation or an unusable value.
    public var partShrink: Double {
        get { kind == .cutout ? (shrink.map { $0.isFinite ? max(0, $0) : 0 } ?? 0) : 0 }
        set { shrink = newValue > 0 ? newValue : nil }
    }
    /// How far a profile's finished wall sits outside the model outline (mm): the XY stock to leave, less the shrink.
    /// Negative for a shrunk cutout, whose wall is inside the outline.
    public var profileLeaveXY: Double { stockToLeaveXY - partShrink }
    public var cutoutFinish: CutoutFinish? = nil
    public var cutoutFinishSettings: CutoutFinish {
        get { cutoutFinish ?? CutoutFinish() }
        set { cutoutFinish = newValue }
    }
    /// Wider roughing slot for cutouts (optional so older projects still open).
    public var cutoutTrench: CutoutTrench? = nil
    public var cutoutTrenchSettings: CutoutTrench {
        get { cutoutTrench ?? CutoutTrench() }
        set { cutoutTrench = newValue }
    }
    /// How much wider than the cutter the trench makes the roughing slot (mm); 0 when it is off.
    public var trenchExtra: Double {
        let t = cutoutTrenchSettings
        guard kind == .cutout, t.enabled, t.widthFactor.isFinite else { return 0 }  // not V-bit outlines
        let f = min(CutoutTrench.widthRange.upperBound, max(1, t.widthFactor))
        return (f - 1) * tool.diameter
    }
    /// Width of the slot a cutout leaves around the part, measured from the finished wall (mm).
    public var cutoutSlotWidth: Double {
        let fin = cutoutFinishSettings
        return tool.diameter + max(0, stockToLeaveXY) + (fin.enabled ? max(0, fin.allowance) : 0) + trenchExtra
    }
    /// Finishing depth of cut for cutouts: explicit, or 4× the roughing stepdown.
    public var finishStepdown: Double {
        get { max(0.05, cutoutFinishSettings.stepdown ?? cutting.stepdown * 4) }
        set { cutoutFinishSettings.stepdown = newValue }
    }
    // V-carve (optional so projects saved before V-carving existed still decode)
    public var vcarve: VCarveSettings? = nil
    public var vcarveSettings: VCarveSettings {
        get { vcarve ?? VCarveSettings() }
        set { vcarve = newValue }
    }
    // Drilling (optional for older projects)
    public var drilling: DrillSettings? = nil
    public var drillSettings: DrillSettings {
        get { drilling ?? DrillSettings() }
        set { drilling = newValue }
    }
    // Slots (optional for older projects)
    public var slotting: SlotSettings? = nil
    public var slotSettings: SlotSettings {
        get { slotting ?? SlotSettings() }
        set { slotting = newValue }
    }
    /// nil = every enabled region applies. Areas (`Region.isArea`) never come in this way: see `areaID`.
    public var regionIDs: [UUID]? = nil
    /// The area this operation is limited to: it machines only inside that box, with its own tool and feeds (a truss-rod
    /// slot in a neck, say). nil = no area, as older projects had it.
    public var areaID: UUID? = nil
    // Dowel holes (two-sided jobs)
    public var dowel: DowelSettings? = nil
    public var dowelSettings: DowelSettings {
        get { dowel ?? DowelSettings() }
        set { dowel = newValue }
    }
    /// Rest machining: the larger tool an earlier operation used. When set, this operation cuts only the material that
    /// tool could not reach (tight corners, narrow slots, concave curves), using this operation's own area and depth
    /// settings. Pockets, 3D roughing and both 3D finishes support it. nil = cut everything (older projects).
    public var restFrom: Tool? = nil
    /// Rest machining from an earlier operation (same side): this operation cuts only what that one left, taking its
    /// tool, area, depth and stock to leave exactly as set there. Takes precedence over `restFrom`, which then holds a copy
    /// of that operation's tool for display. A cutout referencing an earlier cutout cuts only below where that one
    /// stopped, plus its wall passes. nil = not set (older projects).
    public var restFromOp: UUID? = nil
    /// Rest machining: stock (mm, on walls and floors) the larger tool's pass left on purpose, as a hogging bit does
    /// so that the finishing bit sets the final size even if Z is re-zeroed slightly differently after the bit swap.
    /// This operation then also takes that skin. nil = 0.
    public var restExtraStock: Double? = nil
    public var restLeftStock: Double {
        get { let v = restExtraStock ?? 0; return v.isFinite ? max(0, v) : 0 }
        set { restExtraStock = newValue > 0 ? newValue : nil }
    }
    /// The user has seen that this operation cuts deeper than the bit's length out of the collet allows (less 2 mm
    /// clearance) and accepts it, usually because the bit really sticks out further than the tool library says. The
    /// collet warning becomes a note. Flute-length warnings still apply. nil = not acknowledged (older projects).
    public var colletAcknowledged: Bool? = nil
    public var acceptsColletClearance: Bool {
        get { colletAcknowledged ?? false }
        set { colletAcknowledged = newValue ? true : nil }
    }
    /// Only cut what the operations before it (same side) left: they are simulated, and tool positions whose cutter
    /// would touch none of the stock they leave are skipped. A drill starts its pecks at the surface they leave. An
    /// explicit reference (`restFromOp`, `restFrom`) takes precedence. nil = off (older projects).
    public var restFromEarlier: Bool? = nil
    public var cutsLeftoverOnly: Bool {
        get { restFromEarlier ?? false }
        set { restFromEarlier = newValue ? true : nil }
    }
    /// Machine straight over round holes that a drilling operation in the job cuts, as if they were solid at their rim,
    /// instead of clearing around them. nil = off (older projects).
    public var leaveHolesToDrill: Bool? = nil
    /// "Inside model only" that still runs past the part's open outline (see `CAMContext.edgeExtension`), so faces are
    /// cut right to their edge instead of stopping a cutter radius short. Optional: older projects decode without it.
    public var pastOpenEdges: Bool? = nil
    public var runsPastOpenEdges: Bool {
        get { pastOpenEdges ?? false }
        set { pastOpenEdges = newValue ? true : nil }
    }
    public var ignoresDrilledHoles: Bool {
        get { leaveHolesToDrill ?? false }
        set { leaveHolesToDrill = newValue ? true : nil }
    }
    /// Which face this operation machines in a two-sided job. nil = side A. Optional so older projects still open.
    public var side: MachiningSide? = nil
    public var machiningSide: MachiningSide {
        get { side ?? .a }
        set { side = newValue == .a ? nil : newValue }
    }

    /// Stock a hogging (roughing) bit leaves on walls for the finishing bit (mm): its corn-cob flutes leave a rough wall.
    public static let hogSkin = 0.3
    /// Stock a hogging bit leaves above pocket floors and the stock bottom (mm): Z is rarely re-zeroed exactly the same
    /// after the bit swap, and the finishing bit sets the final depth.
    public static let hogFloorSkin = 3.0

    /// Sets what a hogging bit leaves for the finishing bit (pockets: wall and floor skins; cutouts: wall skin, and it
    /// stops above the stock bottom). Other tools and kinds are left as they are.
    public mutating func applyHogSkins() {
        guard tool.kind == .roughing else { return }
        switch kind {
        case .pocket, .cutout:
            stockToLeaveXY = Self.hogSkin; stockToLeaveZ = Self.hogFloorSkin
        case .roughing:
            stockToLeaveXY = max(stockToLeaveXY, Self.hogSkin); stockToLeaveZ = max(stockToLeaveZ, Self.hogSkin)
        default: break
        }
    }

    public init(kind: OperationKind, tool: Tool, material: Material = .named("mdf")) {
        self.kind = kind
        self.name = kind.displayName
        self.tool = tool
        self.cutting = material.apply(tool.defaults, tool: tool)
        switch kind {
        case .facing:
            cutting.stepoverPercent = 70
            boundary = .stock
        case .roughing:
            stockToLeaveXY = 0.5; stockToLeaveZ = 0.3
            boundary = .silhouette; boundaryMargin = tool.radius
        case .pocket:
            boundary = .insideSilhouette
            runsPastOpenEdges = true
        case .parallelFinish:
            cutting.stepoverPercent = tool.kind == .ball ? 10 : 25
            boundary = .silhouette; boundaryMargin = tool.radius
            autoRaster = true
        case .waterlineFinish:
            cutting.stepdown = min(cutting.stepdown, 0.5)
            boundary = .silhouette; boundaryMargin = tool.radius
        case .vcarve:
            cutting.stepoverPercent = 5
            boundary = .stock
            vcarve = VCarveSettings()
        case .drill:
            boundary = .stock
            drilling = DrillSettings()
            // Peck depth: about half the diameter clears chips well in wood with an end mill or drill.
            cutting.stepdown = max(0.5, min(cutting.stepdown, tool.diameter * 0.5))
        case .cutout:
            boundary = .stock
        case .vOutline:
            boundary = .stock
            vOutline = VOutlineSettings()
        case .dowelHoles:
            boundary = .stock
            drilling = DrillSettings()
            dowel = DowelSettings()
            cutting.stepdown = max(0.5, min(cutting.stepdown, tool.diameter * 0.5))
        case .slot:
            boundary = .stock
            slotting = SlotSettings()
            // The cutter is buried its full width: half its diameter per level.
            cutting.stepdown = max(0.5, min(cutting.stepdown, tool.diameter * 0.5))
        }
        // A hogging bit leaves skins for the finishing bit.
        applyHogSkins()
    }

    public var stepover: Double { max(0.01, tool.diameter * cutting.stepoverPercent / 100) }

    /// How deep below its tip the bit typically cuts in this operation (mm), for chip thinning on a ball or bull nose:
    /// the stepdown when cutting in levels, about the roughing skin when finishing a surface. nil = full depth.
    public var typicalAxialDepth: Double? {
        guard tool.kind == .ball || tool.kind == .bullNose else { return nil }
        switch kind {
        case .parallelFinish: return 0.5
        case .pocket, .roughing, .waterlineFinish, .facing: return cutting.stepdown
        default: return nil
        }
    }
}

public enum RegionSides: String, Codable, Sendable, CaseIterable {
    case both, a, b
    public var displayName: String {
        switch self {
        case .both: return "Both sides"
        case .a: return "Side A only"
        case .b: return "Side B only"
        }
    }
}

public struct Region: Codable, Sendable, Identifiable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case keepOut, machineOnly
        public var displayName: String { self == .keepOut ? "Keep-out" : "Machine only within" }
    }
    public var id = UUID()
    public var name: String
    public var kind: Kind = .keepOut
    public var enabled = true
    public var min: V2
    public var max: V2
    /// Keep-out only: the tool tip may not go below this Z (stock space) inside the region. nil = never enter.
    public var protectBelowZ: Double? = nil
    /// Two-sided jobs: which side's operations it applies to (clamps move after the flip). nil = both, as older
    /// projects had it.
    public var sides: RegionSides? = nil
    /// An area for operations of its own (`Operation.areaID`): only operations limited to it use it, and they machine
    /// only inside it (as `machineOnly`). Every other operation ignores it. nil = an ordinary region.
    public var area: Bool? = nil
    public var isArea: Bool { area ?? false }
    public var appliesTo: RegionSides {
        get { sides ?? .both }
        set { sides = newValue == .both ? nil : newValue }
    }
    public func applies(to side: MachiningSide) -> Bool {
        switch appliesTo {
        case .both: return true
        case .a: return side == .a
        case .b: return side == .b
        }
    }

    public init(name: String, kind: Kind = .keepOut, min: V2, max: V2) {
        self.name = name; self.kind = kind
        self.min = simd_min(min, max); self.max = simd_max(min, max)
    }

    public func contains(_ p: V2, inflate r: Double = 0) -> Bool {
        p.x >= min.x - r && p.x <= max.x + r && p.y >= min.y - r && p.y <= max.y + r
    }

    /// Euclidean distance from p to the rectangle (0 inside).
    public func distance(to p: V2) -> Double {
        let dx = Swift.max(min.x - p.x, 0, p.x - max.x)
        let dy = Swift.max(min.y - p.y, 0, p.y - max.y)
        return (dx * dx + dy * dy).squareRoot()
    }
}

import simd

public enum ResolutionQuality: String, Codable, Sendable, CaseIterable {
    case draft, normal, fine
    public var divisions: Double {
        switch self { case .draft: return 700; case .normal: return 1400; case .fine: return 2600 }
    }
}

public struct Job: Codable, Sendable, Equatable {
    public var version = 1
    public var orientation = Orientation()
    public var stock = StockSetup()
    public var origin = WorkOrigin.swarfDefault
    public var machineID = MachineProfile.workbeeRRF.id
    public var safeHeight = 5.0
    public var quality: ResolutionQuality = .normal
    public var operations: [Operation] = []
    public var regions: [Region] = []
    /// Test-cut depth limits. Optional so projects saved before it existed still open.
    public var testCut: TestCut? = nil
    public var testCutSettings: TestCut {
        get { testCut ?? TestCut() }
        set { testCut = newValue }
    }
    /// The limits in force, or nil when test-cut mode is off.
    public var activeTestCut: TestCut? { testCut?.enabled == true ? testCut : nil }
    /// G-code file name chosen in the Export dialog (no extension). Nil uses the model name.
    public var exportName: String? = nil
    /// Two-sided machining. Optional so projects saved before it existed still open.
    public var flip: FlipSetup? = nil
    public var flipSettings: FlipSetup {
        get { flip ?? FlipSetup() }
        set { flip = newValue }
    }
    /// The flip setup in force, or nil for a one-sided job.
    public var activeFlip: FlipSetup? { flip?.enabled == true ? flip : nil }
    /// The STL the model was imported from, watched for changes. Optional so projects saved before it existed still
    /// open (they just aren't watched). It doesn't affect toolpaths, so it is left out of every cache key.
    public var modelSource: ModelSource? = nil

    public init() {}
}

/// Test-cut mode: try a job on thin scrap (9 mm MDF by default) with every depth capped below the stock top.
public struct TestCut: Codable, Sendable, Equatable, Hashable {
    public var enabled = false
    /// Cutouts stop this far below the stock top, leaving a skin that holds the part.
    public var cutoutDepth = 8.0
    /// Pockets, 3D roughing and finishing, and V-carving go no deeper than this.
    public var pocketDepth = 4.0
    /// Drilled and pecked holes go no deeper than this.
    public var drillDepth = 4.0
    public init() {}

    public func depth(for kind: OperationKind) -> Double? {
        switch kind {
        case .cutout, .vOutline: return cutoutDepth
        case .drill, .dowelHoles: return drillDepth
        case .pocket, .roughing, .parallelFinish, .waterlineFinish, .vcarve, .slot: return pocketDepth
        case .facing: return nil
        }
    }

    public var summary: String {
        String(format: "cutouts %g mm, pockets and carving %g mm, holes %g mm", cutoutDepth, pocketDepth, drillDepth)
    }
}
