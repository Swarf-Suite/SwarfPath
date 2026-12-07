import Foundation
import simd

/// Tightening the moves between cuts.
///
/// The strategies link one cut to the next the safe, simple way: retract to safe Z, rapid across, rapid down to just
/// above where the next cut starts, then feed down. On a detailed part that is hundreds of climbs to safe Z and as
/// many slow feeds through air. Here each link is replayed against the stock as it stands at that moment (the stock
/// before the operation, with the operation's own cuts so far taken out) and redone as:
/// - up only to `linkClearance` above the highest material the cutter (or its shank) passes over, never above the
///   link's original height;
/// - across;
/// - down at rapid to `approachClearance` above the material under the cutter where the next cut starts, never below
///   where the original link ended its rapids unless the next move is a straight plunge, and never past that plunge.
/// A link whose path crosses a keep-out, or passes over the stock's uncut top surface, stays as it was (at safe Z).
/// Only links between two cuts change: the operation still
/// starts from and ends at safe Z.
extension CAMContext {
    /// Height kept above the highest material along a link.
    static let linkClearance = 1.0
    /// Height above the material under the cutter that a rapid descent stops at before feeding.
    static let approachClearance = 0.5
    /// Material within this of the stock top counts as the uncut top surface, which links cross at safe height.
    static let uncutTolerance = 0.05

    func tightenedLinks(_ tp: Toolpath, op: Operation) -> Toolpath {
        guard op.kind != .drill, op.kind != .dowelHoles, tp.moves.count > 2 else { return tp }
        let clearance = min(job.safeHeight, Self.linkClearance)
        let approach = min(clearance, Self.approachClearance)
        // The stock before this operation: simulated for passes that cut what earlier ones left (they need it anyway),
        // otherwise uncut stock. Either is never lower than the real stock, once a cell or two of blur is allowed for.
        var g: Grid2D
        if op.cutsLeftoverOnly || op.restFrom != nil, let prior = priorStock(op) {
            g = prior
            for i in g.data.indices where g.data[i] <= Grid2D.none / 2 { g.data[i] = Float(stockTop) }
        } else {
            g = Grid2D(like: heights, data: [Float](repeating: Float(stockTop), count: heights.data.count))
        }
        let tool = tp.tool
        var sim = StockSimulator(stockSize: placed.stockSize, resolution: g.res)
        let prof = sim.profile(tool)
        // How far from the cutter's centre material can be in the way: the cutter or a wider shank, plus the blur.
        let reach = max(tool.radius, tool.hasWideShank ? tool.shankDiameter / 2 : 0) + 2 * g.res
        let keepOuts = regions(for: op).filter { $0.kind == .keepOut }

        /// Highest material within `reach` of the segment a–b (XY).
        func highest(_ a: V2, _ b: V2) -> Double {
            let len = simd_distance(a, b)
            let n = max(1, Int(ceil(len / g.res)))
            let r = Int(ceil(reach / g.res))
            var top = -Double.infinity
            for s in 0...n {
                let p = a + (b - a) * (Double(s) / Double(n))
                let c = g.cellCoord(p)
                let cx = Int(c.x.rounded()), cy = Int(c.y.rounded())
                for y in max(0, cy - r)...min(g.height - 1, cy + r) {
                    for x in max(0, cx - r)...min(g.width - 1, cx + r) {
                        let q = g.world(x, y)
                        guard simd_distance_squared(q, p) <= reach * reach else { continue }
                        top = max(top, Double(g.data[y * g.width + x]))
                    }
                }
            }
            return top
        }
        func crossesKeepOut(_ a: V2, _ b: V2) -> Bool {
            keepOuts.contains { r in
                let lo = r.min - V2(repeating: reach), hi = r.max + V2(repeating: reach)
                return Self.segmentHitsRect(a, b, min: lo, max: hi) || r.contains(a, inflate: reach) || r.contains(b, inflate: reach)
            }
        }

        var out: [Move] = []
        out.reserveCapacity(tp.moves.count)
        var pos = tp.start
        var cutSoFar = false
        var i = 0
        let moves = tp.moves
        while i < moves.count {
            let m = moves[i]
            guard m.kind == .rapid else {
                // A cut: take it out of the stock.
                if m.isArc, let c = m.center {
                    var q = pos
                    for p in Toolpath.arcPoints(from: pos, to: m.to, center: c, cw: m.kind == .arcCW, maxSegment: max(0.2, g.res)) {
                        StockSimulator.stamp(&g, from: q, to: p, radius: tool.radius, prof: prof); q = p
                    }
                } else {
                    StockSimulator.stamp(&g, from: pos, to: m.to, radius: tool.radius, prof: prof)
                }
                out.append(m); pos = m.to; cutSoFar = true; i += 1
                continue
            }
            // A run of rapids from `pos` to `end`.
            var j = i
            var peak = pos.z
            while j < moves.count && moves[j].kind == .rapid { peak = max(peak, moves[j].to.z); j += 1 }
            let end = moves[j - 1].to
            let run = Array(moves[i..<j])
            i = j
            // Leave the start and the final retract alone, and links whose original path we can't improve safely.
            guard cutSoFar, j < moves.count, !crossesKeepOut(pos.xy, end.xy) else {
                out.append(contentsOf: run); pos = end; continue
            }
            // A straight link must clear everything under it; where that would need more height than the link had
            // (it may have gone round something), keep it as it was.
            // A link over the stock's uncut top surface keeps its full safe height: the real top can sit higher than
            // where Z was probed (a bowed board, an uneven spoilboard), and a 1 mm link drags a groove through it.
            let top = highest(pos.xy, end.xy)
            guard top < stockTop - Self.uncutTolerance else { out.append(contentsOf: run); pos = end; continue }
            let needed = top + clearance
            guard needed <= peak + 1e-9 else { out.append(contentsOf: run); pos = end; continue }
            let travelZ = max(pos.z, end.z, needed)
            // Where the next move is a plunge straight down, the rapid can go on down to just above the material.
            let next = moves[j]
            var downZ = end.z
            if next.kind == .plunge || (next.kind == .feed && simd_distance(next.to.xy, end.xy) < 1e-9 && next.to.z < end.z) {
                let floor = max(next.to.z, highest(end.xy, end.xy) + approach)
                downZ = min(end.z, floor)
            }
            downZ = min(downZ, travelZ)
            var p = pos
            func rapid(_ q: V3) { if simd_distance(q, p) > 1e-6 { out.append(Move(.rapid, q)); p = q } }
            rapid(V3(pos.x, pos.y, travelZ))
            rapid(V3(end.x, end.y, travelZ))
            rapid(V3(end.x, end.y, downZ))
            pos = p
        }
        var t = tp
        t.moves = out
        return t
    }
}
