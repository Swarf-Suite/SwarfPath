import Foundation
import Testing
@testable import CAMCore

/// Cutout "Shrink part": the finished part is the model's outline offset inward on every side (holes outward), for an
/// inlay that fits a pocket cut from the same model.
@Suite struct CutoutShrinkTests {
    let tool = ToolLibrary.starter.closest(kind: .flat, diameter: 6)!

    func op(shrink: Double) -> CAMCore.Operation {
        var op = CAMCore.Operation(kind: .cutout, tool: tool, material: .named("mdf"))
        op.cutting.stepdown = 3
        op.tabs.enabled = false
        op.partShrink = shrink
        return op
    }

    func context(_ op: CAMCore.Operation, mesh: Mesh) -> CAMContext {
        var job = Job()
        job.quality = .draft
        job.stock.marginXY = 15
        job.operations = [op]
        return CAMContext(raw: mesh, job: job)
    }

    /// 80 × 60 × 12 plate with a 30 × 20 hole in the middle.
    let frame = STL.merge([
        STL.box(V3(25, 60, 12)), STL.box(V3(25, 60, 12), at: V3(55, 0, 0)),
        STL.box(V3(30, 20, 12), at: V3(25, 0, 0)), STL.box(V3(30, 20, 12), at: V3(25, 40, 0)),
    ])

    /// A 180-sided cylinder (within 0.003 mm of a circle).
    func cylinder(radius r: Double, height h: Double, segments n: Int = 180) -> Mesh {
        var tris: [Triangle] = []
        func v(_ a: Double, _ z: Double) -> SIMD3<Float> { SIMD3(Float(r * cos(a)), Float(r * sin(a)), Float(z)) }
        let c0 = SIMD3<Float>(0, 0, 0), c1 = SIMD3<Float>(0, 0, Float(h))
        for i in 0..<n {
            let a = 2 * Double.pi * Double(i) / Double(n), b = 2 * Double.pi * Double(i + 1) / Double(n)
            tris.append(Triangle(v(a, 0), v(b, 0), v(b, h)))
            tris.append(Triangle(v(a, 0), v(b, h), v(a, h)))
            tris.append(Triangle(c1, v(a, h), v(b, h)))
            tris.append(Triangle(c0, v(b, 0), v(a, 0)))
        }
        return Mesh(triangles: tris)
    }

    func simulate(_ tps: [Toolpath], _ ctx: CAMContext, masks: [Grid2D]? = nil) -> (StockSimulator, StockSimulator.Analysis) {
        var sim = StockSimulator(stockSize: ctx.placed.stockSize, resolution: 0.1)
        sim.run(tps)
        return (sim, sim.analyze(model: ctx.placed, tolerance: 0.1, engraved: masks ?? tps.compactMap(\.engraveMask)))
    }

    /// XY points of the feed moves at the cutout's lowest level.
    func bottomPoints(_ tp: Toolpath) -> [V2] {
        let feeds = tp.moves.filter { $0.kind == .feed }
        guard let zMin = feeds.map(\.to.z).min() else { return [] }
        return feeds.filter { abs($0.to.z - zMin) < 1e-6 }.map(\.to.xy)
    }

    /// Distance from `p` (outside the material) to the nearest edge of an axis-aligned rectangle: from outside it, or
    /// from inside it when it is a hole.
    func rectDistance(_ p: V2, _ lo: V2, _ hi: V2) -> Double {
        let inside = p.x > lo.x && p.x < hi.x && p.y > lo.y && p.y < hi.y
        if inside { return min(p.x - lo.x, hi.x - p.x, p.y - lo.y, hi.y - p.y) }
        let dx = max(lo.x - p.x, 0, p.x - hi.x), dy = max(lo.y - p.y, 0, p.y - hi.y)
        return hypot(dx, dy)
    }

    /// Straight edges: the outline moves in and the hole grows by exactly the shrink, the outer corners stay sharp, and
    /// nothing goes deeper than the shrink.
    @Test func plateAndHoleShrinkExactly() throws {
        let s = 0.5
        let o = op(shrink: s)
        let ctx = context(o, mesh: frame)
        let tp = try ctx.generate(o)
        let b = ctx.placed.modelBounds
        let lo = b.min.xy, hi = b.max.xy
        let hLo = lo + V2(25, 20), hHi = lo + V2(55, 40)
        // The finishing lap's centre runs at the cutter radius less the shrink from the model's edges.
        let want = o.tool.radius - s
        var onWall = 0
        for p in bottomPoints(tp) {
            let inHole = p.x > hLo.x && p.x < hHi.x && p.y > hLo.y && p.y < hHi.y
            let d = inHole ? rectDistance(p, hLo, hHi) : rectDistance(p, lo, hi)
            #expect(d >= want - 0.01, "cutter centre \(d) mm from the edge at \(p), less than \(want)")
            if abs(d - want) < 0.01 { onWall += 1 }
        }
        #expect(onWall >= 8)

        let (sim, a) = simulate([tp], ctx)
        #expect(a.gougeCells == 0)
        let T = Float(ctx.stockTop) - 0.05
        let mid = (lo + hi) * 0.5
        // Outline: cut 0.3 mm inside it, standing 0.7 mm inside it.
        for (cut, keep) in [(V2(lo.x + 0.3, mid.y), V2(lo.x + 0.7, mid.y)), (V2(hi.x - 0.3, mid.y), V2(hi.x - 0.7, mid.y)),
                            (V2(mid.x - 20, lo.y + 0.3), V2(mid.x - 20, lo.y + 0.7)), (V2(mid.x - 20, hi.y - 0.3), V2(mid.x - 20, hi.y - 0.7))] {
            #expect(sim.stock.nearest(cut) <= 0.01, "not cut at \(cut)")
            #expect(sim.stock.nearest(keep) >= T, "cut too far at \(keep)")
        }
        // Hole: 0.5 mm bigger on every side.
        #expect(sim.stock.nearest(V2(hLo.x - 0.3, mid.y)) <= 0.01)
        #expect(sim.stock.nearest(V2(hLo.x - 0.7, mid.y)) >= T)
        #expect(sim.stock.nearest(V2(mid.x, hHi.y + 0.3)) <= 0.01)
        #expect(sim.stock.nearest(V2(mid.x, hHi.y + 0.7)) >= T)
        // Outer corner: still square at its new place.
        #expect(sim.stock.nearest(lo + V2(s + 0.2, s + 0.2)) >= T)
        #expect(sim.stock.nearest(lo + V2(s - 0.2, s + 2)) <= 0.01)

        // The mask only excuses the shrink: without it the band counts as gouges, and a cut deeper than the shrink
        // still does with it.
        #expect(simulate([tp], ctx, masks: []).1.gougeCells > 0)
        let deeper = op(shrink: 1.0)
        let tpDeep = try context(deeper, mesh: frame).generate(deeper)
        #expect(simulate([tpDeep], ctx, masks: [tp.engraveMask!]).1.gougeCells > 0)
    }

    /// Curves: the finished lap is a true circle at the smaller radius, as smooth as without the shrink.
    @Test func circleStaysRoundAndSmooth() throws {
        let r = 20.0, s = 0.4
        func run(_ shrink: Double) throws -> (CAMContext, Toolpath, [V2]) {
            let o = op(shrink: shrink)
            let ctx = context(o, mesh: cylinder(radius: r, height: 10))
            let tp = try ctx.generate(o)
            let c = (ctx.placed.modelBounds.min.xy + ctx.placed.modelBounds.max.xy) * 0.5
            let want = r - shrink + o.tool.radius
            let lap = bottomPoints(tp).filter { abs($0.dist(c) - want) < 0.05 }
            return (ctx, tp, lap)
        }
        let (ctx, tp, lap) = try run(s)
        let c = (ctx.placed.modelBounds.min.xy + ctx.placed.modelBounds.max.xy) * 0.5
        #expect(lap.count > 40)
        // Every point on the exact radius, bar the odd one the unshrunk lap has too (its lead off the wall).
        func offRadius(_ pts: [V2], _ c: V2, _ want: Double) -> Int { pts.filter { abs($0.dist(c) - want) > 0.01 }.count }
        let (ctx0, _, lap0) = try run(0)
        let c0 = (ctx0.placed.modelBounds.min.xy + ctx0.placed.modelBounds.max.xy) * 0.5
        #expect(offRadius(lap, c, r - s + tool.radius) <= max(1, offRadius(lap0, c0, r + tool.radius)))
        for p in bottomPoints(tp) { #expect(p.dist(c) >= r - s + tool.radius - 0.01) }

        func flips(_ pts: [V2]) -> Int {
            var n = 0, last = 0.0
            for i in 2..<pts.count {
                let u = pts[i - 1] - pts[i - 2], v = pts[i] - pts[i - 1]
                let cr = u.x * v.y - u.y * v.x
                guard abs(cr) > 1e-9 else { continue }
                if last != 0, (cr > 0) != (last > 0) { n += 1 }
                last = cr
            }
            return n
        }
        let plain = lap0
        #expect(flips(lap) <= max(2, flips(plain)), "shrunk lap wobbles: \(flips(lap)) turn flips vs \(flips(plain))")

        let (sim, a) = simulate([tp], ctx)
        #expect(a.gougeCells == 0)
        let T = Float(ctx.stockTop) - 0.05
        for k in 0..<12 {
            let ang = Double(k) * .pi / 6, d = V2(cos(ang), sin(ang))
            #expect(sim.stock.nearest(c + d * (r - s - 0.25)) >= T)
            #expect(sim.stock.nearest(c + d * (r - s + 0.25)) <= 0.01)
        }
    }

    @Test func shrinkNoBiggerThanTheCutterAllows() throws {
        let o = op(shrink: 3.0)
        #expect(throws: CAMError.self) { try context(o, mesh: STL.box(V3(40, 30, 10))).generate(o) }
        let ok = op(shrink: 2.9)
        #expect(throws: Never.self) { try context(ok, mesh: STL.box(V3(40, 30, 10))).generate(ok) }
    }

    @Test func offByDefaultAndOldProjectsStillOpen() throws {
        let o = CAMCore.Operation(kind: .cutout, tool: tool, material: .named("mdf"))
        #expect(o.partShrink == 0 && o.shrink == nil)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(o)) as! [String: Any]
        json.removeValue(forKey: "shrink")
        let back = try JSONDecoder().decode(CAMCore.Operation.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(back.partShrink == 0)
        // Only cutouts shrink.
        var pocket = CAMCore.Operation(kind: .pocket, tool: tool, material: .named("mdf"))
        pocket.shrink = 1
        #expect(pocket.partShrink == 0 && pocket.profileLeaveXY == pocket.stockToLeaveXY)
    }
}
