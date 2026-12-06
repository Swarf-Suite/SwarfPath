import Foundation

/// "Auto Plan": the Full Processing template with bits chosen for the part from the tool library instead of the ones
/// nearest 6 mm, smaller bits added only where the bigger ones leave real material (rest passes), and the result
/// ordered for the fewest bit changes. Each bit becomes its own G-code file, which SwarfGRBL runs as a group with a
/// bit-change stop between files.
public struct AutoPlan: Sendable {
    /// The operations in run order.
    public var operations: [Operation]
    /// Why each operation's bit was chosen, by operation id.
    public var reasons: [UUID: String]
    /// What the plan couldn't do with the bits in the library.
    public var notes: [String]
    /// Passes with bits the user left out of planning that would clear what the plan's bits can't reach. Not in
    /// `operations`: each goes in only if the user includes it.
    public var optional: [OptionalPass] = []

    /// A rest pass the plan doesn't include by itself, run straight after `after`: with a bit that wasn't offered to the
    /// plan, or with one that is set too short for the depth (`colletWarning`). Including the second kind acknowledges
    /// its warning: its operation has `acceptsColletClearance` set.
    public struct OptionalPass: Sendable, Identifiable {
        public var operation: Operation
        public var after: UUID
        public var reason: String
        /// Set when the bit's length out of the collet, as the library has it, is too short for the depth.
        public var colletWarning: String? = nil
        public var id: UUID { operation.id }
    }

    /// `operations` with the chosen optional passes added, each after the pass it follows.
    public func operations(including chosen: Set<UUID>) -> [Operation] {
        var ops = operations
        for o in optional where chosen.contains(o.id) {
            if let i = ops.firstIndex(where: { $0.id == o.after }) { ops.insert(o.operation, at: i + 1) } else { ops.append(o.operation) }
        }
        return ops
    }

    /// The bits in the order they're fitted.
    public var bits: [Tool] {
        var seen = Set<UUID>()
        return operations.filter(\.enabled).map(\.tool).filter { seen.insert($0.id).inserted }
    }
    public var toolChanges: Int { JobTemplates.toolChanges(operations) }
}

extension CAMContext {
    /// Largest bit used for clearing and finishing: bigger ones in a library are usually surfacing bits.
    public static let autoPlanMaxDiameter = 12.8
    /// Whether `t` is clearly smaller than `ref`, so a rest pass with it is worth a bit change.
    static func clearlySmaller(_ t: Tool, than ref: Tool) -> Bool {
        t.diameter < ref.diameter - 0.5 || t.diameter <= ref.diameter * 0.75
    }

    /// The lowest and highest part surface inside `area`, nil when the box holds none of the part.
    public func heightRange(in area: Region) -> (min: Float, max: Float)? {
        let g = heights
        var lo = Float.greatestFiniteMagnitude, hi = -Float.greatestFiniteMagnitude
        let x0 = Swift.max(0, Int(((area.min.x - g.origin.x) / g.res).rounded(.up)))
        let x1 = Swift.min(g.width - 1, Int(((area.max.x - g.origin.x) / g.res).rounded(.down)))
        let y0 = Swift.max(0, Int(((area.min.y - g.origin.y) / g.res).rounded(.up)))
        let y1 = Swift.min(g.height - 1, Int(((area.max.y - g.origin.y) / g.res).rounded(.down)))
        guard x0 <= x1, y0 <= y1 else { return nil }
        for y in y0...y1 {
            for x in x0...x1 {
                let h = g[x, y]
                guard h > Grid2D.none / 2, h < Grid2D.forbidThreshold else { continue }
                lo = Swift.min(lo, h); hi = Swift.max(hi, h)
            }
        }
        return lo <= hi ? (lo, hi) : nil
    }

    /// The plan for this model and stock from the bits in `library`. With `area` (a `Region.isArea` id), the plan is for
    /// the features inside that box only (`JobTemplates.areaProcessing`): every operation is limited to it, and bits
    /// are chosen for the depth there. An area set to side B only is planned on side B.
    /// `extras` are bits the user left out of planning: where the plan's smallest bit leaves real material in a
    /// pocket, the best of them is offered as an optional pass (`AutoPlan.optional`) rather than used.
    public func autoPlan(library: ToolLibrary, material: Material, area areaID: UUID? = nil, extras: [Tool] = []) -> AutoPlan {
        let area = areaID.flatMap { id in job.regions.first { $0.id == id && $0.isArea } }
        if let area, area.appliesTo == .b, side == .a, job.activeFlip != nil {
            return sideB.autoPlan(library: library, material: material, area: area.id, extras: extras)
        }
        let tools = library.tools.isEmpty ? ToolLibrary.starter.tools : library.tools
        var notes: [String] = []
        var reasons: [UUID: String] = [:]

        // How deep the bits must reach: clearing to the lowest point of the part's top (in the area, for an area's plan),
        // the cutout through the stock.
        var lowest = Float.greatestFiniteMagnitude
        if let area {
            if let r = heightRange(in: area) { lowest = r.min }
        } else {
            for h in heights.data where h > Grid2D.none / 2 && h < Grid2D.forbidThreshold { lowest = min(lowest, h) }
        }
        let clearDepth = lowest == .greatestFiniteMagnitude ? 0 : max(0, stockTop - Double(lowest))
        let cutDepth = stockTop + Operation(kind: .cutout, tool: tools[0]).throughDepth

        func reaches(_ t: Tool, _ kind: OperationKind, _ depth: Double) -> Bool {
            depthWarning(Operation(kind: kind, tool: t), depth: depth) == nil
        }
        // Would reach if the user accepts the collet warning (the bit may stick out further than the library says).
        func reachesPastCollet(_ t: Tool, _ kind: OperationKind, _ depth: Double) -> Bool {
            var o = Operation(kind: kind, tool: t)
            o.acceptsColletClearance = true
            return depthWarning(o, depth: depth) == nil
        }
        func colletReason(_ t: Tool, _ depth: Double) -> String {
            String(format: "The tool library has it %g mm out of the collet; cutting %.1f mm deep needs %.1f mm (%g mm between the collet and the stock). Tick it if the bit really sticks out that far: you accept the collet warning for this pass.",
                   t.stickout, depth, depth + Self.colletClearance, Self.colletClearance)
        }
        func label(_ t: Tool) -> String { String(format: "T%d %@ (Ø%g mm)", t.number, t.name, t.diameter) }
        let usable = tools.filter { $0.diameter <= Self.autoPlanMaxDiameter }

        // Clearing and facing: the biggest flat end mill that reaches the bottom of the part's top.
        let flats = usable.filter { $0.kind == .flat }.sorted { $0.diameter > $1.diameter }
        let fallback = JobTemplates.Bits(library.tools.isEmpty ? .starter : library)
        let flat = flats.first { reaches($0, .pocket, clearDepth) } ?? flats.first ?? fallback.flat
        if !reaches(flat, .pocket, clearDepth) {
            notes.append(String(format: "No flat end mill in the library reaches %.1f mm deep: %@ is used, and its operations warn about the depth.", clearDepth, label(flat)))
        }
        // Finishing: the biggest ball nose that reaches (bigger balls leave smaller scallops at the same stepover).
        let balls = usable.filter { $0.kind == .ball }.sorted { $0.diameter > $1.diameter }
        let ball = balls.first { reaches($0, .parallelFinish, clearDepth) } ?? balls.first ?? flat
        // Cutout: a flat that reaches through the stock, nearest 6 mm (a wider slot wastes stock, a thinner bit flexes).
        let cutters = flats.filter { reaches($0, .cutout, cutDepth) }
        let cutout = cutters.min { abs($0.diameter - 6) < abs($1.diameter - 6) } ?? flat
        if cutters.isEmpty && area == nil {
            notes.append(String(format: "No flat end mill in the library reaches through the stock (%.1f mm): the cutout uses %@ and warns about the depth.", cutDepth, label(cutout)))
        }
        let hog = usable.filter { $0.kind == .roughing && reaches($0, .pocket, clearDepth) }.max { $0.diameter < $1.diameter }

        let bits = JobTemplates.Bits(flat: flat, ball: ball, hog: hog, cutout: cutout)
        var ops = area.map { JobTemplates.areaProcessing(self, area: $0, library: library, material: material, bits: bits) }
            ?? JobTemplates.fullProcessing(self, library: library, material: material, bits: bits)
        if let area, ops.isEmpty {
            notes.append(heightRange(in: area) == nil
                         ? "\(area.name) doesn't cover any of the part: move or redraw the box over the feature."
                         : "\(area.name) is flat at the top of the stock, with no holes or slots a bit in the library fits: nothing to machine there.")
        }
        for op in ops {
            reasons[op.id] = switch op.kind {
            case .facing: "The biggest flat end mill, for the fewest passes."
            case .dowelHoles: "Dowel holes use the flat nearest 6 mm."
            case .drill: String(format: "Makes the holes their own size (Ø%g mm)%@.", op.tool.diameter, op.tool.kind == .drill ? "" : "; the library has no drill that size")
            case .cutout where op.tool.id == hog?.id: "The hogging bit takes the bulk of the slot."
            case .cutout: String(format: "Reaches through the stock (%.1f mm) and is nearest 6 mm.", cutDepth)
            case .slot: String(format: "Cuts slots its own width (Ø%g mm) that the bigger bits can't enter, down the middle in one pass per level.", op.tool.diameter)
            case .parallelFinish where op.tool.kind.cutsFlat: "The clearing bit: its passes run along the curve, so its flat bottom leaves a smoother finish than a ball, with no bit change."
            case .parallelFinish, .waterlineFinish: String(format: "The biggest ball nose that reaches %.1f mm deep: the smoothest finish for the time.", clearDepth)
            case _ where op.tool.id == hog?.id: "The hogging bit does the bulk of the clearing."
            case _ where op.restFromOp != nil: "Takes the skin the hogging bit leaves, and what it couldn't reach."
            default: String(format: "The biggest flat end mill that reaches %.1f mm deep, for the fastest clearing.", clearDepth)
            }
        }

        // Smaller flats where the clearing leaves material in corners and slots: up to two rest passes per clearing.
        var optional: [AutoPlan.OptionalPass] = []
        var tooShort = Set<UUID>()
        for root in ops where (root.kind == .pocket || root.kind == .roughing) && root.restFrom == nil {
            let series = ops.filter { $0.id == root.id || $0.restFromOp == root.id }
            var ref = series.map(\.tool).min { $0.diameter < $1.diameter }!
            var after = series.last!.id
            // A flat can never reach the bottom of a round curve: on a 3D carve, one rest pass for the bulk, and the
            // finish's smaller ball takes the curves.
            for _ in 0..<(root.kind == .pocket ? 2 : 1) {
                var cleared = root
                cleared.tool = ref
                let smaller = flats.filter { Self.clearlySmaller($0, than: ref) }
                var found: (Tool, Double)?
                var short: (Tool, Double)?
                for t in smaller {
                    guard let p = restPotential(after: cleared, with: t), p.area >= 5, p.maxThickness >= 0.5 else { continue }
                    // A bit that would help but is set too short in the library: try the next, and offer it if none reaches.
                    guard reaches(t, root.kind, clearDepth) else {
                        tooShort.insert(t.id)
                        if short == nil, reachesPastCollet(t, root.kind, clearDepth) { short = (t, p.area) }
                        continue
                    }
                    found = (t, p.area)
                    break
                }
                guard let (t, area) = found else {
                    if let (t, area) = short {
                        var rest = root
                        rest.id = UUID()
                        rest.name = root.kind == .roughing ? "Rough (rest, Ø\(String(format: "%g", t.diameter)))" : "Pockets (rest, Ø\(String(format: "%g", t.diameter)))"
                        rest.tool = t
                        rest.cutting = material.apply(t.defaults, tool: t)
                        rest.restFrom = ref
                        rest.restFromOp = root.id
                        rest.restExtraStock = nil
                        rest.acceptsColletClearance = true
                        optional.append(AutoPlan.OptionalPass(operation: rest, after: after, reason: String(
                            format: "%@ clears about %.0f mm² in corners and slots the Ø%g mm bit can't reach.", label(t), area, ref.diameter),
                            colletWarning: colletReason(t, clearDepth)))
                    }
                    break
                }
                var rest = root
                rest.id = UUID()
                rest.name = root.kind == .roughing ? "Rough (rest, Ø\(String(format: "%g", t.diameter)))" : "Pockets (rest, Ø\(String(format: "%g", t.diameter)))"
                rest.tool = t
                rest.cutting = material.apply(t.defaults, tool: t)
                rest.restFrom = ref
                rest.restFromOp = root.id
                rest.restExtraStock = nil
                if let i = ops.firstIndex(where: { $0.id == after }) { ops.insert(rest, at: i + 1) }
                reasons[rest.id] = String(format: "The Ø%g mm bit leaves about %.0f mm² in corners and slots it can't reach; this one can.", ref.diameter, area)
                ref = t
                after = rest.id
            }
            // Still a lot left for bits the plan won't use (pockets: flat floors, so a leftover is a real slot).
            guard root.kind == .pocket else { continue }
            var cleared = root
            cleared.tool = ref
            // A smaller bit the user didn't offer: the one that clears nearly as much as the best of them, preferring
            // the biggest (sturdier and faster), offered as an optional pass.
            let candidates = extras.filter { $0.kind == .flat && Self.clearlySmaller($0, than: ref) && reachesPastCollet($0, root.kind, clearDepth) }
                .sorted { $0.diameter > $1.diameter }
            let gains = candidates.compactMap { t in restPotential(after: cleared, with: t).flatMap { $0.area >= 5 && $0.maxThickness >= 0.3 ? (t, $0.area) : nil } }
            if let best = gains.map(\.1).max(), let (t, gain) = gains.first(where: { $0.1 >= 0.8 * best }) {
                var rest = root
                rest.id = UUID()
                rest.name = "Pockets (rest, Ø\(String(format: "%g", t.diameter)))"
                rest.tool = t
                rest.cutting = material.apply(t.defaults, tool: t)
                rest.restFrom = ref
                rest.restFromOp = root.id
                rest.restExtraStock = nil
                let short = !reaches(t, root.kind, clearDepth)
                rest.acceptsColletClearance = short
                optional.append(AutoPlan.OptionalPass(operation: rest, after: after, reason: String(
                    format: "%@ (not ticked) clears about %.0f mm² more that the Ø%g mm bit can't reach, such as the insides of letters and tight corners. Small bits are slow and fragile.",
                    label(t), gain, ref.diameter), colletWarning: short ? colletReason(t, clearDepth) : nil))
                continue
            }
            let tiny = Tool(name: "reference", kind: .flat, diameter: 1, fluteLength: ref.fluteLength, stickout: ref.stickout, defaults: ref.defaults)
            if let p = restPotential(after: cleared, with: tiny), p.area >= 20, p.maxThickness >= 1 {
                notes.append(String(format: "%@: about %.0f mm² is narrower than the smallest bit used (Ø%g mm). Add a smaller bit by hand if it matters.", root.name, p.area, ref.diameter))
            }
        }

        // A smaller ball nose where the finish can't follow tight concave curves.
        if let i = ops.firstIndex(where: { $0.kind == .parallelFinish && $0.restFrom == nil && $0.tool.kind == .ball }), let short = finishShortfall(ops[i]),
           short.maxThickness >= 0.15, short.area >= 10 {
            let fin = ops[i]
            let smaller = balls.filter { $0.diameter < fin.tool.diameter - 0.5 && reachesPastCollet($0, .parallelFinish, clearDepth) }
            var pick: Tool?
            for t in smaller {
                pick = t
                var trial = fin
                trial.tool = t
                if let s = finishShortfall(trial), s.maxThickness >= 0.15, s.area >= 10 { continue }
                break
            }
            if let t = pick {
                var rest = fin
                rest.id = UUID()
                rest.name = "Finish (tight curves, Ø\(String(format: "%g", t.diameter)))"
                rest.tool = t
                rest.cutting = material.apply(t.defaults, tool: t)
                rest.restFrom = fin.tool
                rest.restFromOp = fin.id
                rest.restExtraStock = nil
                let why = String(format: "The Ø%g mm ball leaves up to %.2f mm in concave curves (about %.0f mm²); this one follows them.", fin.tool.diameter, short.maxThickness, short.area)
                if reaches(t, .parallelFinish, clearDepth) {
                    ops.insert(rest, at: i + 1)
                    reasons[rest.id] = why
                } else {
                    // Only the collet check stands in the way: the user decides.
                    rest.acceptsColletClearance = true
                    optional.append(AutoPlan.OptionalPass(operation: rest, after: fin.id, reason: label(t) + ": " + why, colletWarning: colletReason(t, clearDepth)))
                }
            } else {
                notes.append(String(format: "The finish leaves up to %.2f mm in concave curves, and the library has no smaller ball nose to follow it.", short.maxThickness))
            }
        }

        for t in flats where tooShort.contains(t.id) && !ops.contains(where: { $0.tool.id == t.id })
            && !optional.contains(where: { $0.operation.tool.id == t.id }) {
            notes.append(String(format: "%@ would clear what the bigger bits leave, but it's set to only %g mm out of the collet: cutting %.1f mm deep needs at least %.1f mm (%g mm between the collet and the stock). If it can stick out further, change its length out of the collet in the tool library and plan again.",
                                label(t), t.stickout, clearDepth, clearDepth + Self.colletClearance, Self.colletClearance))
        }
        if let area {
            ops = JobTemplates.named(ops, for: area)
            for i in optional.indices { optional[i].operation = JobTemplates.named([optional[i].operation], for: area)[0] }
        }
        var plan = AutoPlan(operations: JobTemplates.orderedForFewestToolChanges(ops), reasons: reasons, notes: notes)
        plan.optional = optional
        return plan
    }
}
