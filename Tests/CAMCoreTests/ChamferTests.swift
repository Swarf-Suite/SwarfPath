import Foundation
import Testing
@testable import CAMCore

/// Pickguard-style edges: a flat cutout, then a V-bit chamfer that fades out into square sections and keeps clear of
/// whatever holds the part.
@Suite struct ChamferTests {
    static let flat = ToolLibrary.starter.tools.first { $0.kind == .flat && $0.diameter == 3 }!

    static func cutout(tabs: Bool = false, onion: Double? = nil) -> CAMCore.Operation {
        var c = CAMCore.Operation(kind: .cutout, tool: flat, material: .named("pvc"))
        c.edges = .all
        c.tabs.enabled = tabs
        c.tabs.height = 1.0
        if let onion { c.onionSkin = OnionSkin(enabled: true, thickness: onion) }
        return c
    }

    static func chamfer(depth: Double, spans: [EdgeSpan] = []) -> CAMCore.Operation {
        let v = VOutlineTests.vBit(90)
        var o = CAMCore.Operation(kind: .vOutline, tool: v, material: .named("pvc"))
        o.edges = .all
        o.vOutlineSettings.mode = .chamfer
        o.vOutlineSettings.chamferWidth = depth * v.vHalfTan
        o.vOutlineSettings.squareSections = spans
        return o
    }

    static func simulate(_ ctx: CAMContext, _ ops: [CAMCore.Operation]) throws -> (StockSimulator, [Toolpath]) {
        let tps = try ops.map { try ctx.generate($0) }
        var sim = StockSimulator(stockSize: ctx.placed.stockSize, resolution: 0.05)
        sim.run(tps)
        return (sim, tps)
    }

    /// The chamfer fades into a square section on the front edge: full depth well away, none along the section, and in
    /// between it gets steadily shallower. The edge is cut with no gouges.
    @Test func chamferFadesIntoASquareSection() throws {
        var ctx = VOutlineTests.context([])
        let o = ctx.placed.modelBounds.min.xy
        let span = EdgeSpan(a: o + V2(15, -0.5), b: o + V2(25, -0.5))
        let cut = Self.cutout()
        var ch = Self.chamfer(depth: 1.5, spans: [span])
        ch.cutting.stepdown = 2  // one lap, so its moves trace the fade
        ctx = VOutlineTests.context([cut, ch])
        let (sim, tps) = try Self.simulate(ctx, [cut, ch])
        let top = ctx.stockTop, deep = top - 1.5
        let feeds = tps[1].moves.filter { $0.kind == .feed }
        // Along the section: never into the stock.
        for m in feeds where abs(m.to.y - o.y) < 1 && m.to.x > o.x + 15.2 && m.to.x < o.x + 24.8 { #expect(m.to.z >= top - 1e-6) }
        // On the back edge, far from it: full depth.
        #expect(feeds.contains { abs($0.to.z - deep) < 1e-6 && $0.to.y > o.y + 19 })
        // The fade (10 mm) gets shallower towards the section, without steps.
        // (The last lap: the chamfer is cut in more than one level.)
        var lowest: [Int: Move] = [:]
        // (Cutting moves only: inside the section the bit lifts clear of the stock.)
        for m in feeds where abs(m.to.y - o.y) < 1 && m.to.x > o.x + 5 && m.to.x < o.x + 15 && m.to.z <= top + 1e-6 {
            let k = Int((m.to.x * 1000).rounded())
            if lowest[k].map({ m.to.z < $0.to.z }) ?? true { lowest[k] = m }
        }
        let fade = lowest.values.sorted { $0.to.x < $1.to.x }
        #expect(fade.count >= 10)
        for (p, q) in zip(fade, fade.dropFirst()) {
            #expect(q.to.z >= p.to.z - 1e-6)
            // Smoothstep over 10 mm: never steeper than 1.5 × depth / length (0.225 mm per mm here).
            #expect((q.to.z - p.to.z) / max(1e-9, q.to.x - p.to.x) < 0.25, "a step in the fade at x \(q.to.x - o.x)")
        }
        // The top surface: chamfered away from the section, square (untouched) along it.
        let at = { (p: V2) in Double(sim.stock.sample(p)) }
        #expect(at(o + V2(20, 0.3)) > top - 0.01, "the square section is left square")
        #expect(at(o + V2(2, 0.3)) < top - 0.1 || at(o + V2(30, 0.3)) < top - 0.1, "the chamfer is cut")
        let masks = tps.compactMap(\.engraveMask)
        #expect(sim.analyze(model: ctx.placed, tolerance: 0.1, engraved: masks).gougeCells == 0)
    }

    /// A chamfer deeper than the cutout's tabs rises over them; with an onion skin it stays above the skin.
    @Test func chamferKeepsClearOfTabsAndSkin() throws {
        let cut = Self.cutout(tabs: true), ch = Self.chamfer(depth: 2.0)
        let ctx = VOutlineTests.context([cut, ch])
        let (sim, tps) = try Self.simulate(ctx, [cut, ch])
        let low = tps[1].moves.filter { $0.kind == .feed }.map(\.to.z).min()!
        #expect(abs(low - (ctx.stockTop - 2.0)) < 1e-6, "full depth away from the tabs")
        // Every tab survives at its full height.
        let anchors = ctx.tabAnchors(cut, finishLoops: ctx.cutoutLoops(cut))
        #expect(!anchors.isEmpty)
        for a in anchors {
            // Every point of the chamfer's path within reach of the tab stays above its top.
            var near = 0, low = 0
            var prev: V3? = nil
            for m in tps[1].moves {
                defer { prev = m.to }
                guard m.kind == .feed, let p = prev else { continue }
                let n = max(1, Int(p.xy.dist(m.to.xy) / 0.2))
                for k in 0...n {
                    let q = p + (m.to - p) * (Double(k) / Double(n))
                    guard q.xy.dist(a) < cut.tool.radius + 0.5 else { continue }
                    near += 1
                    if q.z < 1.1 - 1e-6 { low += 1 }
                }
            }
            #expect(near > 0 && low == 0, "the chamfer dips into a tab at \(a): \(low) of \(near)")
            #expect(Double(sim.stock.sample(a)) >= 1.0 - 0.02, "tab cut down at \(a)")
        }
        #expect(sim.analyze(model: ctx.placed, tolerance: 0.1, engraved: tps.compactMap(\.engraveMask)).gougeCells == 0)

        let skin = Self.cutout(onion: 0.3), ch2 = Self.chamfer(depth: 2.3)
        let c2 = VOutlineTests.context([skin, ch2])
        let low2 = try c2.generate(ch2).moves.filter { $0.kind == .feed }.map(\.to.z).min()!
        #expect(low2 >= 0.35 - 1e-6)
    }

    /// Fewer Bit Changes keeps a chamfer after the cutout whose edges it runs along, even when it was added first.
    @Test func chamferStaysAfterTheCutout() {
        let ch = Self.chamfer(depth: 1), cut = Self.cutout()
        var drill = CAMCore.Operation(kind: .drill, tool: Self.flat, material: .named("pvc"))
        drill.name = "Drill"
        for ops in [[ch, cut, drill], [cut, ch, drill], [drill, cut, ch]] {
            let out = JobTemplates.orderedForFewestToolChanges(ops)
            let ic = out.firstIndex { $0.id == cut.id }!, ih = out.firstIndex { $0.id == ch.id }!, id = out.firstIndex { $0.id == drill.id }!
            #expect(ic < ih && id < ic)
        }
    }

    /// Pickguard Setup: drill, flat cutout of every edge, then a 90° chamfer; it cuts cleanly with countersinks.
    @Test func pickguardSetup() throws {
        let ctx0 = VOutlineTests.context([])
        let ops = JobTemplates.pickguard(ctx0, library: ToolLibrary.starter, material: .named("pvc"), countersink: true)
        let kinds = ops.map(\.kind)
        #expect(kinds.last == .vOutline && kinds.dropLast().last == .cutout)
        let ch = ops.last!
        #expect(ch.vOutlineSettings.mode == .chamfer && ch.tool.vAngle == 90 && ch.vOutlineSettings.countersinkAngle == 90)
        #expect(ch.vOutlineSettings.countersink && ops.dropLast().last!.edges == .all)
        let ctx = VOutlineTests.context(ops)
        let (sim, tps) = try Self.simulate(ctx, ops)
        #expect(sim.analyze(model: ctx.placed, tolerance: 0.1, engraved: tps.compactMap(\.engraveMask)).gougeCells == 0)
        #expect(JobTemplates.orderedForFewestToolChanges(ops).map(\.id) == ops.map(\.id))
    }

    /// Projects saved before square sections still open, with none.
    @Test func oldChamfersStillOpen() throws {
        let op = Self.chamfer(depth: 1)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(op)) as! [String: Any]
        var v = json["vOutline"] as! [String: Any]
        v.removeValue(forKey: "square"); v.removeValue(forKey: "blend")
        json["vOutline"] = v
        let old = try JSONDecoder().decode(CAMCore.Operation.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.vOutlineSettings.squareSections.isEmpty && old.vOutlineSettings.blendLength == 10)
    }

    /// The viewport's edge marks agree with the cut: a holes-only cutout marks the outline as not cut, and a chamfer's
    /// square section shows as none at its middle, full chamfer far away, with a smooth fade between.
    @Test func edgeMarksMatchTheCut() throws {
        let base = VOutlineTests.context([])
        let o = base.placed.modelBounds.min.xy
        var holes = Self.cutout()
        holes.edges = .holes
        let span = EdgeSpan(a: o + V2(15, -0.5), b: o + V2(25, -0.5))
        let ch = Self.chamfer(depth: 1.5, spans: [span])
        let ctx = VOutlineTests.context([holes, ch])
        let hm = ctx.edgeMarks(holes)
        // The plate (outline, a 3.5 mm and a 14 mm hole): a holes-only cutout cuts the big hole and nothing else.
        let area = { (m: CAMContext.EdgeMark) in Loop(m.points).signedArea }
        #expect(hm.count == 3)
        #expect(hm.filter(\.cut).count == ctx.cutoutLoops(holes).count)
        #expect(hm.allSatisfy { area($0) > 0 || !$0.cut }, "the outline isn't cut")
        #expect(hm.contains { $0.cut && area($0) > 100 }, "the big hole is cut")
        let cm = ctx.edgeMarks(ch)
        #expect(cm.count == 3 && cm.allSatisfy(\.cut))
        guard let m = cm.first(where: { area($0) < 0 }) else { return }
        let a = m.amount ?? []
        #expect(a.count == m.points.count)
        func amount(near p: V2) -> Double { a[m.points.indices.min { m.points[$0].dist(p) < m.points[$1].dist(p) }!] }
        #expect(amount(near: o + V2(20, 0)) == 0)
        #expect(amount(near: o + V2(20, 20)) == 1)
        let f = amount(near: o + V2(10, 0))
        #expect(f > 0.2 && f < 0.8, "half way along the blend: \(f)")
    }

    /// Direction changes between consecutive cutting moves at depth `z`: a smooth curve turns one way all round.
    static func turnFlips(_ tp: Toolpath, z: Double) -> Int {
        var flips = 0, run: [V2] = [], last: Bool? = nil
        func flush() { run = []; last = nil }
        for m in tp.moves {
            guard m.kind == .feed, abs(m.to.z - z) < 1e-6 else { flush(); continue }
            if let q = run.last, q.dist(m.to.xy) < 1e-9 { continue }
            run.append(m.to.xy)
            guard run.count >= 3 else { continue }
            let a = run[run.count - 3], b = run[run.count - 2], c = run[run.count - 1]
            let cr = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x)
            guard abs(cr) > 1e-9 else { continue }
            if let l = last, l != (cr > 0) { flips += 1 }
            last = cr > 0
        }
        return flips
    }

    /// A chamfer's point runs on the outline itself, where the distance field's contour is a staircase of cells. It must
    /// still follow round edges smoothly (turning one way, not wobbling move to move), with no gouges.
    @Test func chamferFollowsCurvesSmoothly() throws {
        let mesh = Mesh(triangles: OperationTests.ring(inner: 10, outer: 30, z0: 0, z1: 2.3))
        let cut = Self.cutout()
        var ch = Self.chamfer(depth: 1.2)
        ch.cutting.stepdown = 2  // one lap
        let ctx = VOutlineTests.context([cut, ch], mesh: mesh)
        let (sim, tps) = try Self.simulate(ctx, [cut, ch])
        let deep = ctx.stockTop - 1.2
        let laps = tps[1].moves.filter { $0.kind == .feed && abs($0.to.z - deep) < 1e-6 }
        #expect(laps.count > 50)
        #expect(Self.turnFlips(tps[1], z: deep) <= 4, "\(Self.turnFlips(tps[1], z: deep)) wobbles in \(laps.count) moves")
        #expect(sim.analyze(model: ctx.placed, tolerance: 0.1, engraved: tps.compactMap(\.engraveMask)).gougeCells == 0)
    }

    /// In PVC a light pass rubs. The cutout's finishing lap runs faster (its chip is thinned by the narrow cut), a thin
    /// skin still warns, and a V-bit's spindle slows for its angled edge. MDF is left as it is. No gouges.
    @Test func plasticsKeepTheChipThick() throws {
        let mesh = Mesh(triangles: OperationTests.ring(inner: 10, outer: 30, z0: 0, z1: 2.3))
        for material in ["pvc", "mdf"] {
            let m = Material.named(material)
            var cut = CAMCore.Operation(kind: .cutout, tool: Self.flat, material: m)
            cut.edges = .all
            cut.tabs.enabled = false
            var ch = CAMCore.Operation(kind: .vOutline, tool: VOutlineTests.vBit(90), material: m)
            ch.edges = .all
            ch.vOutlineSettings.mode = .chamfer
            ch.vOutlineSettings.chamferWidth = 1
            for allowance in [0.3, 1.0] {
                cut.cutoutFinishSettings.allowance = allowance
                let ctx = VOutlineTests.context([cut, ch], mesh: mesh, material: material)
                let (sim, tps) = try Self.simulate(ctx, [cut, ch])
                let feeds = Set(tps[0].moves.filter { $0.kind == .feed }.map(\.feed))
                let thin = tps[0].warnings.contains { $0.hasPrefix("Risk of melting") }
                if m.meltsWhenRubbing {
                    #expect(feeds.contains { $0 > cut.cutting.feed + 1 }, "finishing lap speeds up")
                    let k = FeedsCalculator.chipThinning(engagementPercent: allowance / Self.flat.diameter * 100)
                    let fin = feeds.max()!
                    #expect(thin == (k > fin / cut.cutting.feed * 1.05), "warns only when the skin is still too thin (\(allowance) mm)")
                    // V-bit: the real chip (feed per tooth × sin 45°) is at least twice PVC's thinnest.
                    let chip = ch.cutting.feed / tps[1].rpm / Double(ch.tool.flutes) * sin(Double.pi / 4)
                    #expect(tps[1].rpm <= ch.cutting.rpm && (chip >= 2 * m.chipLoadRange.lowerBound * 0.97 || tps[1].rpm <= Material.meltMinRPM))
                } else {
                    #expect(feeds == [cut.cutting.feed] && !thin)
                    #expect(tps[1].rpm == ch.cutting.rpm)
                }
                #expect(sim.analyze(model: ctx.placed, tolerance: 0.1, engraved: tps.compactMap(\.engraveMask)).gougeCells == 0)
            }
        }
    }

    /// Bevel through with square sections: a straight-bit cutout cuts the edge through first, and the V-bit bevels its wall
    /// right down to the bottom (the full bevel) except along the square section, where the edge stays square. Without
    /// that cutout the operation explains what it needs. No gouges.
    @Test func bevelThroughWithSquareSections() throws {
        var ctx = VOutlineTests.context([])
        let o = ctx.placed.modelBounds.min.xy
        let span = EdgeSpan(a: o + V2(15, -0.5), b: o + V2(25, -0.5))
        var bevel = CAMCore.Operation(kind: .vOutline, tool: VOutlineTests.vBit(90), material: .named("pvc"))
        bevel.edges = .all
        bevel.vOutlineSettings.mode = .bevel
        bevel.vOutlineSettings.squareSections = [span]
        #expect(bevel.bevelsCutEdge)
        ctx = VOutlineTests.context([bevel])
        #expect(throws: CAMError.self) { try ctx.generate(bevel) }

        let cut = Self.cutout(onion: 0.2)
        ctx = VOutlineTests.context([cut, bevel])
        let (sim, tps) = try Self.simulate(ctx, [cut, bevel])
        let top = ctx.stockTop
        let feeds = tps[1].moves.filter { $0.kind == .feed }
        // Down the wall to just above the cutout's onion skin, never below it.
        let lowest = feeds.map(\.to.z).min()!
        #expect(lowest > 0.2 && lowest < 0.35, "bevel bottom \(lowest)")
        // Along the section: never into the stock. Away from it the bevel is full width at the top.
        for m in feeds where abs(m.to.y - o.y) < 1 && m.to.x > o.x + 15.2 && m.to.x < o.x + 24.8 { #expect(m.to.z >= top - 1e-6) }
        let at = { (p: V2) in Double(sim.stock.sample(p)) }
        #expect(at(o + V2(20, 0.3)) > top - 0.01, "the square section is left square")
        #expect(at(o + V2(40, 0.5)) < top - 0.3, "the bevel is cut")
        #expect(sim.analyze(model: ctx.placed, tolerance: 0.1, engraved: tps.compactMap(\.engraveMask)).gougeCells == 0)
        // Fewer Bit Changes keeps the bevel after the cutout it finishes.
        #expect(JobTemplates.orderedForFewestToolChanges([bevel, cut]).map(\.id) == [cut.id, bevel.id])
    }
}
