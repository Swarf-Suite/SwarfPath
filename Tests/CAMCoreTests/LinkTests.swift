import Foundation
import Testing
import simd
@testable import CAMCore

/// Links between cuts (`CAMContext.tightenedLinks`): low, but never through material.
@Suite struct LinkTests {
    let lib = ToolLibrary.starter

    /// A 60 × 40 plate 4 mm thick with five 6 mm bosses and lettering-like ribs standing 6 mm above it.
    static func part() -> Mesh {
        var parts = [STL.box(V3(60, 40, 4))]
        for i in 0..<5 { parts.append(STL.box(V3(4, 4, 6), at: V3(4 + Double(i) * 11, 6, 4))) }
        for i in 0..<4 { parts.append(STL.box(V3(1.2, 14, 6), at: V3(8 + Double(i) * 13, 20, 4))) }
        return STL.merge(parts)
    }

    @Test func linksStayLowButNeverCutThroughMaterial() throws {
        let big = CAMCore.Operation(kind: .pocket, tool: lib.closest(kind: .flat, diameter: 6)!)
        var small = CAMCore.Operation(kind: .pocket, tool: lib.closest(kind: .flat, diameter: 1)!)
        small.cutsLeftoverOnly = true
        var job = Job()
        job.quality = .normal
        job.operations = [big, small]
        let ctx = CAMContext(raw: Self.part(), job: job)
        let tps = try job.operations.map { try ctx.generate($0) }
        var sim = StockSimulator(stockSize: ctx.placed.stockSize, resolution: 0.1)
        var climbed = 0.0, links = 0
        for tp in tps {
            var p = tp.start
            var cutBefore = false
            for (i, m) in tp.moves.enumerated() {
                defer { p = m.to }
                if m.kind != .rapid { sim.cut(from: p, to: m.to, tool: tp.tool); cutBefore = true; continue }
                // Nothing under the cutter, anywhere along the rapid, stands above it.
                let n = max(1, Int(ceil(simd_distance(p.xy, m.to.xy) / 0.1)))
                for s in 0...n {
                    let q = p + (m.to - p) * (Double(s) / Double(n))
                    for a in stride(from: 0.0, to: 2 * .pi, by: .pi / 8) {
                        for r in [0, tp.tool.radius * 0.5, max(0, tp.tool.radius - 0.15)] {
                            let at = q.xy + V2(cos(a), sin(a)) * r
                            let size = ctx.placed.stockSize
                            guard at.x >= 0, at.y >= 0, at.x <= size.x, at.y <= size.y else { continue }
                            let top = Double(sim.stock.nearest(at))
                            #expect(top <= q.z + 0.05, "\(tp.name): rapid \(i) passes through material (\(top) above \(q.z))")
                        }
                    }
                }
                if m.to.z > p.z && cutBefore && i + 1 < tp.moves.count && tp.moves[i + 1].kind == .rapid { climbed += m.to.z - p.z; links += 1 }
            }
        }
        // Links that stay inside cut areas climb only over what's in the way; links over the uncut top (the bosses and
        // ribs reach it here) go to safe Z, so the average sits between the two.
        #expect(links > 0)
        #expect(climbed / Double(links) < 9, "average climb \(climbed / Double(links)) mm")
    }

    /// Moving between separate cuts across the uncut top of the stock (holes in a plate) goes at full safe height,
    /// never 1 mm above the surface: the real top can be higher than where Z was probed.
    @Test func linksOverTheUncutTopStayAtSafeHeight() throws {
        var job = Job()
        job.quality = .normal
        // Three separate pockets cut down from the top, far apart, so every link between them crosses uncut stock.
        var pockets = CAMCore.Operation(kind: .pocket, tool: lib.closest(kind: .flat, diameter: 4)!)
        job.operations = [pockets]
        let model = STL.merge([STL.box(V3(120, 60, 6)),
                               STL.box(V3(20, 60, 3), at: V3(0, 0, 6)), STL.box(V3(20, 60, 3), at: V3(50, 0, 6)),
                               STL.box(V3(20, 60, 3), at: V3(100, 0, 6))])
        let ctx = CAMContext(raw: model, job: job)
        let tp = try ctx.generate(job.operations[0])
        var sim = StockSimulator(stockSize: ctx.placed.stockSize, resolution: 0.25)
        var p = tp.start, checked = 0
        for m in tp.moves {
            defer { p = m.to }
            if m.kind != .rapid { sim.cut(from: p, to: m.to, tool: tp.tool); continue }
            guard simd_distance(p.xy, m.to.xy) > 1 else { continue }
            // A sideways rapid over any uncut top surface must be at safe Z.
            let n = Int(ceil(simd_distance(p.xy, m.to.xy) / 0.25))
            let overTop = (0...n).contains { s in
                let q = p.xy + (m.to.xy - p.xy) * (Double(s) / Double(n))
                return Double(sim.stock.nearest(q)) > ctx.placed.stockTop - 0.05
            }
            if overTop { checked += 1; #expect(m.to.z >= ctx.safeZ - 1e-6, "rapid at Z\(m.to.z) over the uncut top") }
        }
        #expect(checked > 0)
    }
}
