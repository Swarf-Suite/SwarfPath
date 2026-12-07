import Foundation
import Testing
@testable import CAMCore

/// V-Bit Outline (bevelled and chamfered edges, countersinks), the Cut setting, and PVC feeds.
@Suite struct VOutlineTests {
    /// A pickguard-like plate: `thickness` thick, one 20 mm square cell per hole, each with a round through-hole.
    static func plate(holeRadii: [Float] = [1.75, 7], thickness: Float = 2.3) -> Mesh {
        var tris: [Triangle] = []
        let N = 96, top = thickness
        func sq(_ a: Float) -> SIMD2<Float> {
            let d = SIMD2<Float>(cos(a), sin(a))
            return d * (10 / max(abs(d.x), abs(d.y)))
        }
        func v(_ p: SIMD2<Float>, _ z: Float) -> SIMD3<Float> { SIMD3(p.x, p.y, z) }
        for (k, r) in holeRadii.enumerated() {
            let c = SIMD2<Float>(Float(k) * 20 + 10, 10)
            for i in 0..<N {
                let a0 = Float(i) / Float(N) * 2 * .pi, a1 = Float(i + 1) / Float(N) * 2 * .pi
                let p0 = c + r * SIMD2(cos(a0), sin(a0)), p1 = c + r * SIMD2(cos(a1), sin(a1))
                let s0 = c + sq(a0), s1 = c + sq(a1)
                tris.append(Triangle(v(p0, top), v(s0, top), v(p1, top)))
                tris.append(Triangle(v(p1, top), v(s0, top), v(s1, top)))
                tris.append(Triangle(v(p0, top), v(p1, 0), v(p0, 0)))
                tris.append(Triangle(v(p0, top), v(p1, top), v(p1, 0)))
                tris.append(Triangle(v(p0, 0), v(p1, 0), v(s0, 0)))
                tris.append(Triangle(v(p1, 0), v(s1, 0), v(s0, 0)))
            }
        }
        return Mesh(triangles: tris)
    }

    static func vBit(_ angle: Double, flutes: Int = 2) -> Tool {
        var t = ToolLibrary.starter.closest(kind: .vBit, diameter: 6)!
        t.vAngle = angle
        t.flutes = flutes
        return t
    }

    static func context(_ ops: [CAMCore.Operation], mesh: Mesh = plate(), material: String = "pvc") -> CAMContext {
        var job = Job()
        job.stock.materialID = material
        job.operations = ops
        return CAMContext(raw: mesh, job: job)
    }

    /// Distance from the part outline, outside it (mm); 0 inside the part.
    static func outside(_ ctx: CAMContext, _ p: V2) -> Double { Double(ctx.silhouetteDistance.sample(p)) }

    /// Bevel through: the point runs on the outline at the stock bottom, so the bottom face is exact, and no cut reaches
    /// past the bevel (the cone at any height stays outside the plane from the bottom edge up at the bit's half angle).
    @Test(arguments: [20.0, 45.0, 90.0])
    func bevelPutsThePointOnTheBottomEdge(angle: Double) throws {
        var op = CAMCore.Operation(kind: .vOutline, tool: Self.vBit(angle), material: .named("pvc"))
        op.edges = .outline
        op.tabs.enabled = false
        let ctx = Self.context([op])
        let tp = try ctx.generate(op)
        let tanH = op.tool.vHalfTan, tipR = op.tool.tipDiameter / 2
        let bottom = ctx.cutoutBottom(op)
        #expect(bottom < 0)
        var atBottom = 0.0
        var prev = tp.moves.first?.to ?? .zero
        for m in tp.moves {
            defer { prev = m.to }
            guard m.kind == .feed && m.to.z < ctx.stockTop - 0.01 else { continue }
            let d = Self.outside(ctx, m.to.xy)
            // The cone's edge at the stock bottom is d − tipR + z·tanH outside the outline: never inside it.
            #expect(d - tipR + m.to.z * tanH > -0.08, "cuts \(-(d - tipR + m.to.z * tanH)) mm into the bevel at z \(m.to.z)")
            if abs(m.to.z - bottom) < 1e-6 && abs(prev.z - bottom) < 1e-6 && abs(d - ctx.profileOffset(op)) < 0.08
                && abs(Self.outside(ctx, prev.xy) - ctx.profileOffset(op)) < 0.08 { atBottom += m.to.xy.dist(prev.xy) }
            // Outline only: nothing inside the 14 mm hole.
            #expect(m.to.xy.dist(ctx.placed.modelBounds.min.xy + V2(30, 10)) > 7.0, "cut inside a hole")
        }
        // (The rest of the 120 mm outline is the ramp down to the bottom, which the lap then passes over again.)
        #expect(atBottom > 110, "the finishing pass runs the point along the bottom edge (\(atBottom) mm)")
        #expect(tp.notes.contains { $0.hasPrefix(String(format: "Bevel %.1f°", angle / 2)) })
        // In the simulated stock the bevel's top edge sits thickness × tan(half angle) in from the outline.
        var sim = StockSimulator(stockSize: ctx.placed.stockSize, resolution: 0.05)
        sim.run([tp])
        let off = ctx.placed.modelBounds.min.xy
        let front = off + V2(20, 0)  // middle of the front edge, at the outline
        let w = ctx.stockTop * tanH
        func height(_ p: V2) -> Double { Double(sim.stock.sample(p)) }
        #expect(abs(height(front + V2(0, w + 0.15)) - ctx.stockTop) < 0.05, "material is left inside the bevel's top edge")
        #expect(height(front + V2(0, max(0.05, w - 0.15))) < ctx.stockTop - 0.05, "the top edge is bevelled")
        #expect(height(front + V2(0, -0.05)) < 0.01, "cut through just outside the outline")
        let bb = ctx.placed.modelBounds
        // Cut through all the way round.
        for t in stride(from: 1.0, to: bb.max.x - bb.min.x - 1, by: 0.5) {
            #expect(height(V2(bb.min.x + t, bb.min.y - 0.03)) < 0.01 && height(V2(bb.min.x + t, bb.max.y + 0.03)) < 0.01, "not through at x \(t)")
        }
        for t in stride(from: 1.0, to: bb.max.y - bb.min.y - 1, by: 0.5) {
            #expect(height(V2(bb.min.x - 0.03, bb.min.y + t)) < 0.01 && height(V2(bb.max.x + 0.03, bb.min.y + t)) < 0.01, "not through at y \(t)")
        }
        // The bevel is intended: with the toolpath's mask the simulation finds no gouges, and only the bevel is masked.
        #expect(tp.engraveMask != nil)
        #expect(sim.analyze(model: ctx.placed, tolerance: 0.1, engraved: tp.engraveMask.map { [$0] } ?? []).gougeCells == 0)
        if let m = tp.engraveMask { #expect(m.nearest(bb.min.xy + V2(20, 10)) < 0.5, "the middle of the part isn't masked") }
        // Roughing and finishing kerfs overlap at the bottom, so no loose sliver is left between them.
        let off0 = ctx.profileOffset(op)
        for y in stride(from: 0.02, through: off0 + min(0.5, 0.9 * 2 * off0), by: 0.02) {
            #expect(height(front + V2(0, -y)) < 0.01, "uncut sliver \(y) mm outside the outline")
        }
    }

    /// Chamfer: one pass, no deeper than the chamfer, the point on the wall.
    @Test func chamferRunsTheTipAlongTheTopEdge() throws {
        var op = CAMCore.Operation(kind: .vOutline, tool: Self.vBit(90), material: .named("pvc"))
        op.vOutlineSettings.mode = .chamfer
        op.vOutlineSettings.chamferWidth = 0.8
        op.edges = .all
        let ctx = Self.context([op])
        let tp = try ctx.generate(op)
        let deepest = tp.moves.map(\.to.z).min()!
        #expect(abs(deepest - (ctx.stockTop - 0.8)) < 1e-6)
        for m in tp.moves where m.kind == .feed && m.to.z < ctx.stockTop - 0.01 {
            #expect(abs(Self.outside(ctx, m.to.xy) - ctx.profileOffset(op)) < 0.08 || abs(m.to.z - deepest) > 1e-6)
        }
        #expect(tp.notes.contains { $0.hasPrefix("Chamfer 0.80 mm wide") })
        #expect(!tp.warnings.contains { $0.contains("below the stock") })
    }

    /// Holes only cuts the holes and leaves the outer edge; outline only the reverse.
    @Test func cutSettingPicksOutlineOrHoles() throws {
        let flat = ToolLibrary.starter.tools.first { $0.kind == .flat && $0.diameter == 3 }!
        var op = CAMCore.Operation(kind: .cutout, tool: flat, material: .named("pvc"))
        let ctx = Self.context([op])
        op.edges = .holes
        let holes = ctx.cutoutLoops(op)
        #expect(!holes.isEmpty && holes.allSatisfy { $0.signedArea > 0 })
        op.edges = .outline
        #expect(ctx.cutoutLoops(op).allSatisfy { $0.signedArea < 0 })
        op.edges = .all
        #expect(ctx.cutoutLoops(op).count == holes.count + 1)
        op.edges = .holes
        var job = ctx.job; job.operations = [op]
        let ctx2 = CAMContext(raw: Self.plate(), job: job)
        let tp = try ctx2.generate(op)
        var sim = StockSimulator(stockSize: ctx2.placed.stockSize, resolution: 0.1)
        sim.run([tp])
        #expect(sim.analyze(model: ctx2.placed, tolerance: 0.1).gougeCells == 0)
        // Nothing near the outer edge: every cut is well inside the plate.
        let bb = ctx2.placed.modelBounds
        #expect(tp.moves.filter { $0.kind == .feed && $0.to.z < ctx2.stockTop - 0.01 }.allSatisfy {
            $0.to.x > bb.min.x + 2 && $0.to.x < bb.max.x - 2 && $0.to.y > bb.min.y + 2 && $0.to.y < bb.max.y - 2 })
    }

    /// A cutout limited to an area cuts only the loops inside it (the hole drawn around), not the part's outline.
    @Test func cutoutInAnAreaCutsOnlyTheLoopsInside() throws {
        let flat = ToolLibrary.starter.tools.first { $0.kind == .flat && $0.diameter == 3 }!
        let probe = Self.context([])
        let c = probe.placed.modelBounds.min.xy + V2(30, 10)  // the 14 mm hole
        var area = Region(name: "Pickup", kind: .machineOnly, min: c - V2(8.5, 8.5), max: c + V2(8.5, 8.5))
        area.area = true
        var op = CAMCore.Operation(kind: .cutout, tool: flat, material: .named("pvc"))
        op.areaID = area.id
        var job = probe.job; job.regions = [area]; job.operations = [op]
        let ctx = CAMContext(raw: Self.plate(), job: job)
        let loops = ctx.cutoutLoops(op)
        #expect(loops.count == 1 && loops[0].signedArea > 0)
        let tp = try ctx.generate(op)
        #expect(tp.moves.filter { $0.kind != .rapid && $0.to.z < ctx.stockTop - 0.01 }.allSatisfy { area.contains(V2($0.to.x, $0.to.y)) })
        var sim = StockSimulator(stockSize: ctx.placed.stockSize, resolution: 0.1)
        sim.run([tp])
        #expect(sim.analyze(model: ctx.placed, tolerance: 0.1).gougeCells == 0)
        // An area that only crosses part of the outline has no whole loop to cut, and says so.
        var edgeArea = area; edgeArea.min = c + V2(5, -15); edgeArea.max = c + V2(15, 15)
        job.regions = [edgeArea]
        #expect(throws: CAMError.self) { try CAMContext(raw: Self.plate(), job: job).generate(op) }
    }

    /// Onion skin works on a plain cutout too: it stops the skin's thickness above the bottom all round, with no tabs,
    /// and an older V-Bit Outline's own onion-skin setting still reads.
    @Test func onionSkinOnACutout() throws {
        let flat = ToolLibrary.starter.tools.first { $0.kind == .flat && $0.diameter == 3 }!
        var op = CAMCore.Operation(kind: .cutout, tool: flat, material: .named("pvc"))
        op.onionSkin = OnionSkin(enabled: true, thickness: 0.3)
        op.tabs.enabled = true
        let ctx = Self.context([op])
        let tp = try ctx.generate(op)
        let low = tp.moves.filter { $0.kind != .rapid }.map(\.to.z).min() ?? 0
        #expect(abs(low - 0.3) < 1e-6)
        var sim = StockSimulator(stockSize: ctx.placed.stockSize, resolution: 0.1)
        sim.run([tp])
        #expect(sim.analyze(model: ctx.placed, tolerance: 0.1).gougeCells == 0)
        // Old V-Bit Outline settings: onion skin lived in `vOutline`.
        var v = CAMCore.Operation(kind: .vOutline, tool: Self.vBit(90), material: .named("pvc"))
        v.vOutline = VOutlineSettings(); v.vOutline!.onionSkin = true; v.vOutline!.onionSkinThickness = 0.25
        #expect(v.onionSkin == OnionSkin(enabled: true, thickness: 0.25))
    }

    /// Clicking edges picks the loops to cut: a click near the big hole cuts just that hole, and a second pick near the
    /// outline adds it.
    @Test func pickedEdgesChooseTheLoops() throws {
        let flat = ToolLibrary.starter.tools.first { $0.kind == .flat && $0.diameter == 3 }!
        var op = CAMCore.Operation(kind: .cutout, tool: flat, material: .named("pvc"))
        let ctx = Self.context([op])
        let o = ctx.placed.modelBounds.min.xy
        op.edgePicks = [o + V2(30 + 7.2, 10)]  // on the 14 mm hole's edge
        let one = ctx.cutoutLoops(op)
        #expect(one.count == 1 && one[0].signedArea > 0 && one[0].bounds.max.x < o.x + 38)
        op.edgePicks!.append(o + V2(20, -0.5))  // the front edge
        #expect(ctx.cutoutLoops(op).count == 2)
        op.edgePicks = [o + V2(20, 40)]  // nowhere near an edge
        #expect(ctx.cutoutLoops(op).isEmpty)
        op.edgePicks = [o + V2(30 + 7.2, 10)]
        var job = ctx.job; job.operations = [op]
        let c2 = CAMContext(raw: Self.plate(), job: job)
        let tp = try c2.generate(op)
        var sim = StockSimulator(stockSize: c2.placed.stockSize, resolution: 0.1)
        sim.run([tp])
        #expect(sim.analyze(model: c2.placed, tolerance: 0.1).gougeCells == 0)
    }

    /// Countersinks: a matching bit plunges once; a narrower one traces the cone. Either way the head is the right
    /// size at the top surface, the point may go into the spoilboard (no deeper than allowed), and nothing below-stock
    /// is reported for it.
    @Test(arguments: [(90.0, 90.0), (45.0, 82.0), (60.0, 90.0)])
    func countersinksScrewHoles(bit: Double, countersink: Double) throws {
        var op = CAMCore.Operation(kind: .vOutline, tool: Self.vBit(bit), material: .named("pvc"))
        op.edges = .outline
        op.tabs.enabled = false
        op.vOutlineSettings.countersink = true
        op.vOutlineSettings.countersinkAngle = countersink
        op.vOutlineSettings.headDiameter = 7.0
        op.vOutlineSettings.maxIntoSpoilboard = 1.0
        let ctx = Self.context([op])
        #expect(ctx.countersinkHoles(op).count == 1)  // the 3.5 mm hole; the 14 mm one is too big
        let tp = try ctx.generate(op)
        #expect(tp.notes.contains { $0.hasPrefix("Countersinks 1 screw hole") })
        let centre = ctx.countersinkHoles(op)[0].center
        let sinkMoves = tp.moves.filter { $0.kind == .feed && $0.to.xy.dist(centre) < 5 }
        let deepest = sinkMoves.map(\.to.z).min()!
        #expect(deepest >= -1.0 - 1e-6)
        if bit == countersink {
            // Apex for a 7 mm head: 3.5 / tan 45° = 3.5 below the top, clamped... 2.3 − 3.5 = −1.2 is past −1, so traced.
            #expect(abs(deepest - -1.0) < 1e-6)
        }
        var sim = StockSimulator(stockSize: ctx.placed.stockSize, resolution: 0.05)
        sim.run([tp])
        func height(_ p: V2) -> Double { Double(sim.stock.sample(p)) }
        let tanC = tan(countersink / 2 * .pi / 180)
        // Just inside the head's rim the top is cut; just outside it isn't.
        for a in stride(from: 0.0, to: 2 * .pi, by: .pi / 4) {
            let dir = V2(cos(a), sin(a))
            #expect(height(centre + dir * 3.3) < ctx.stockTop - 0.05, "head too small at \(a)")
            #expect(abs(height(centre + dir * 3.75) - ctx.stockTop) < 0.05, "head too big at \(a)")
            // On the cone, 0.5 mm in from the rim: depth 0.5 / tan(half angle), within the scallops' tolerance.
            let want = ctx.stockTop - 0.5 / tanC
            #expect(abs(height(centre + dir * 3.0) - want) < 0.12, "cone off by \(height(centre + dir * 3.0) - want) at \(a)")
        }
        #expect(!tp.warnings.contains { $0.contains("below the stock bottom") })
    }

    /// A bit wider than the countersink can't make it.
    @Test func countersinkRejectsAWiderBit() {
        var op = CAMCore.Operation(kind: .vOutline, tool: Self.vBit(120), material: .named("pvc"))
        op.vOutlineSettings.countersink = true
        op.vOutlineSettings.countersinkAngle = 82
        let ctx = Self.context([op])
        #expect(throws: (any Error).self) { try ctx.generate(op) }
    }

    /// A V-bit in a plain cutout runs a radius outside the part: it says so.
    @Test func vBitInACutoutWarns() throws {
        let op = CAMCore.Operation(kind: .cutout, tool: Self.vBit(45), material: .named("pvc"))
        let tp = try Self.context([op]).generate(op)
        #expect(tp.warnings.contains { $0.contains("V-Bit Outline") })
    }

    /// PVC aims for thick chips and warns about melting instead of rubbing; a thin finishing skin warns too.
    @Test func pvcFeedsAvoidMelting() throws {
        let pvc = Material.named("pvc")
        #expect(pvc.id == "pvc" && pvc.meltsWhenRubbing)
        #expect(!Material.named("mdf").meltsWhenRubbing)
        let t = ToolLibrary.starter.tools.first { $0.kind == .flat && $0.flutes == 1 }!
        let r = FeedsCalculator.calculate(.init(tool: t, material: pvc, machine: .workbeeRRF))
        let range = r.range
        #expect(r.targetChipLoad >= range.lowerBound + 0.79 * (range.upperBound - range.lowerBound))
        let cd = CuttingData(rpm: 24000, feed: 300, plunge: 100, stepdown: 1, stepoverPercent: 40)
        let advice = FeedsAndSpeeds.check(tool: t, data: cd, material: pvc)
        #expect(advice.warnings.contains { $0.contains("risk of melting") })
        // New operations in PVC slow the spindle until the chip is thick enough: no low-chip warning, for flats and V-bits.
        for tool in ToolLibrary.starter.tools where [.flat, .vBit].contains(tool.kind) {
            let c = CAMCore.Operation(kind: .cutout, tool: tool, material: pvc).cutting
            #expect(FeedsAndSpeeds.check(tool: tool, data: c, material: pvc).warnings.allSatisfy { !$0.contains("Chip load") },
                    "\(tool.name): \(c.rpm) rpm \(c.feed) mm/min")
            #expect(c.rpm >= Material.meltMinRPM && c.feed <= Material.meltMaxFeed)
        }
        var op = CAMCore.Operation(kind: .cutout, tool: t, material: pvc)
        op.cutoutFinishSettings.allowance = 0.1
        let tp = try Self.context([op]).generate(op)
        #expect(tp.warnings.contains { $0.hasPrefix("Risk of melting: a 0.10 mm finishing skin") })
    }

    /// Projects saved before the Cut setting read "Also cut internal holes"; before V-bit outlines, no settings.
    @Test func oldProjectsStillOpen() throws {
        var op = CAMCore.Operation(kind: .cutout, tool: ToolLibrary.starter.tools[0])
        for (holes, want) in [(true, CutEdges.all), (false, .outline)] {
            op.cutHoles = holes
            var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(op)) as! [String: Any]
            json.removeValue(forKey: "cutEdges")
            json.removeValue(forKey: "vOutline")
            let old = try JSONDecoder().decode(CAMCore.Operation.self, from: JSONSerialization.data(withJSONObject: json))
            #expect(old.edges == want)
            #expect(!old.vOutlineSettings.countersink && old.vOutlineSettings.mode == .bevel)
        }
        op.edges = .holes
        let back = try JSONDecoder().decode(CAMCore.Operation.self, from: JSONEncoder().encode(op))
        #expect(back.edges == .holes && back.cutHoles)
    }
}
