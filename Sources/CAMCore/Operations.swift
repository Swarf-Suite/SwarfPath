import Foundation
import simd

/// Arc-length parameterised closed polygon.
struct ClosedPath {
    let pts: [V2]
    let cum: [Double]
    var perimeter: Double { cum.last! }

    init(_ loop: Loop) {
        pts = loop.points
        var c = [0.0]
        for i in 0..<pts.count { c.append(c[i] + pts[i].dist(pts[(i + 1) % pts.count])) }
        cum = c
    }

    func point(at s: Double) -> V2 {
        let P = perimeter
        var u = s.truncatingRemainder(dividingBy: P)
        if u < 0 { u += P }
        var lo = 0, hi = pts.count
        while lo < hi - 1 {
            let m = (lo + hi) / 2
            if cum[m] <= u { lo = m } else { hi = m }
        }
        let seg = cum[lo + 1] - cum[lo]
        let t = seg > 1e-12 ? (u - cum[lo]) / seg : 0
        return pts[lo] + (pts[(lo + 1) % pts.count] - pts[lo]) * t
    }

    /// Nearest arc-length parameter to point p.
    func param(nearest p: V2) -> Double {
        var best = Double.infinity, bs = 0.0
        for i in 0..<pts.count {
            let a = pts[i], b = pts[(i + 1) % pts.count]
            let ab = b - a
            let l2 = simd_length_squared(ab)
            let t = l2 > 0 ? max(0, min(1, simd_dot(p - a, ab) / l2)) : 0
            let d = simd_distance_squared(a + ab * t, p)
            if d < best { best = d; bs = cum[i] + t * (cum[i + 1] - cum[i]) }
        }
        return bs
    }

    /// Samples (unwrapped parameter, point) from s0 to s1 including every vertex and the given break parameters.
    func samples(from s0: Double, to s1: Double, breaks: [Double] = []) -> [(Double, V2)] {
        guard s1 > s0 else { return [(s0, point(at: s0))] }
        let P = perimeter
        var params: [Double] = [s0, s1]
        let k0 = Int(floor(s0 / P)), k1 = Int(floor(s1 / P))
        for k in k0...k1 {
            let base = Double(k) * P
            for c in cum.dropLast() where base + c > s0 && base + c < s1 { params.append(base + c) }
            for b in breaks where base + b > s0 && base + b < s1 { params.append(base + b) }
        }
        params.sort()
        var out: [(Double, V2)] = []
        for s in params where out.last.map({ s - $0.0 > 1e-7 }) ?? true { out.append((s, point(at: s))) }
        return out
    }

    /// Turning (curvature proxy) in a window around s.
    func turning(at s: Double, window: Double) -> Double {
        let a = point(at: s - window), b = point(at: s), c = point(at: s + window)
        let u = b - a, v = c - b
        let lu = simd_length(u), lv = simd_length(v)
        if lu < 1e-9 || lv < 1e-9 { return 0 }
        return 1 - simd_dot(u, v) / (lu * lv)
    }
}

extension CAMContext {
    // MARK: Facing

    func facing(_ op: Operation, progress: ProgressHandler?) throws -> Toolpath {
        var b = builder(op)
        let s = placed.stockSize
        let R = op.tool.radius
        let so = op.stepover
        let depth = min(op.facingDepth, depthFloor(op).map { stockTop - $0 } ?? .infinity)
        let target = stockTop - depth
        let passes = max(1, Int(ceil(depth / max(0.05, op.cutting.stepdown))))
        var ys: [Double] = []
        var y = 0.0
        while y < s.y { ys.append(y); y += so }
        ys.append(s.y)
        let xa = -R - 2, xb = s.x + R + 2
        for p in 1...passes {
            try Task.checkCancellation()
            let z = stockTop - Double(p) * (stockTop - target) / Double(passes)
            var first = true
            for (i, yy) in ys.enumerated() {
                let forward = !op.zigzag || i % 2 == 0
                let from = V3(forward ? xa : xb, yy, z), to = V3(forward ? xb : xa, yy, z)
                let pieces = avoidRegions([from, to], op: op, step: 1)
                for (j, piece) in pieces.enumerated() {
                    guard let f = piece.first else { continue }
                    if first || j > 0 || !op.zigzag || simd_distance(b.pos, f) > so * 1.5 + 1e-6 {
                        b.travel(to: f, approachZ: z + 1)
                    } else {
                        b.cut(f)
                    }
                    b.polyline(Array(piece.dropFirst()))
                    first = false
                }
            }
            progress?(Double(p) / Double(passes))
        }
        b.retract()
        return makeToolpath(op, b)
    }

    /// Split a polyline where it enters keep-out regions (inflated by the tool radius).
    func avoidRegions(_ pts: [V3], op: Operation, step: Double) -> [[V3]] {
        let rs = regions(for: op)
        if rs.isEmpty { return [pts] }
        var out: [[V3]] = [], cur: [V3] = []
        let R = op.tool.radius
        func ok(_ p: V3) -> Bool { !isForbiddenXY(p.xy, z: p.z, op: op, inflate: R) }
        for i in 0..<pts.count {
            if i == 0 {
                if ok(pts[0]) { cur.append(pts[0]) }
                continue
            }
            let a = pts[i - 1], c = pts[i]
            let n = max(1, Int(ceil(simd_distance(a, c) / step)))
            for k in 1...n {
                let p = a + (c - a) * (Double(k) / Double(n))
                if ok(p) {
                    if k == n || cur.isEmpty { cur.append(p) }
                } else if !cur.isEmpty {
                    // close the run at the last good sample
                    let back = a + (c - a) * (Double(k - 1) / Double(n))
                    if simd_distance(back, cur.last!) > 1e-6 { cur.append(back) }
                    out.append(cur); cur = []
                }
            }
        }
        if cur.count > 1 { out.append(cur) }
        return out.filter { $0.count > 1 }
    }

    // MARK: Area clearing (3D roughing & 2.5D pockets)

    func clearing(_ op: Operation, progress: ProgressHandler?) throws -> Toolpath {
        let T0 = toolField(op)
        var b = builder(op)
        let floor = floorZ(op) + op.stockToLeaveZ
        let sd = max(0.05, op.cutting.stepdown)
        // Pockets and 3D roughing put the wall pass on the exact model wall (see below), for any cutter shape. That pass
        // can sit up to two cells further out than the grid says, so keep the next pass close enough to leave no ridge.
        let exactWalls = (op.kind == .pocket || op.kind == .roughing) && op.tool.kind != .drill
        let so = min(op.stepover, op.tool.diameter * 0.95 - (exactWalls ? 2 * T0.res : 0))
        let wallOffset = op.tool.radius + op.stockToLeaveXY
        // Rest machining: only positions whose cutter touches material a larger tool left (see `RestField`).
        let rest = restField(op)
        // Where roughing is held up for the finishes after it, the exact wall would be too low.
        let cleanupFloor = op.kind == .roughing ? roughingCleanup(op)?.floor : nil
        var footprints: [Double: ToolFootprint] = [:]
        func wallAllowed(_ p: V2, _ z: Double) -> Bool {
            if isForbiddenXY(p, z: z, op: op, inflate: op.tool.radius) { return false }
            let s = placed.stockSize, R = op.tool.radius
            switch op.boundary {
            case .stock: return p.x >= -R && p.y >= -R && p.x <= s.x + R && p.y <= s.y + R
            case .silhouette: return Double(silhouetteDistance.sample(p)) <= op.boundaryMargin + wallOffset
            case .insideSilhouette:
                if op.runsPastOpenEdges && pastOpenEdge(p, op: op) { return true }
                return insideOrEnclosed(p, band: enclosedHoleBand(op))
            }
        }
        var levels: [Double] = []
        var z = stockTop - sd
        while z > floor + 1e-6 { levels.append(z); z -= sd }
        levels.append(floor)
        for f in flatLevels {
            let fz = f + op.stockToLeaveZ
            if fz > floor + 1e-3 && fz < stockTop - 1e-3 { levels.append(fz) }
        }
        levels.sort(by: >)
        levels = levels.reduce(into: [Double]()) { acc, v in if acc.last.map({ $0 - v > 0.02 }) ?? true { acc.append(v) } }

        let W = T0.width, H = T0.height
        let ramp = max(0.5, op.cutting.rampAngle) * .pi / 180
        var prevZ = stockTop
        let simplifyTol = min(0.01, T0.res * 0.1)
        let negT0 = T0.map { -$0 }

        /// Cuts one connected area's loops at level `z`, innermost first, staying down between loops where the link
        /// stays inside the area (`inside`). The first loop is entered by a ramp from `topZ`, after a retract, or, when
        /// `enter` approves the straight move at the current height, directly.
        func emit(_ comp: [(Int, Loop)], z: Double, topZ: Double, inside: (V2) -> Bool, enter: ((V2) -> Bool)?) {
            var loops = comp
            loops.sort { $0.0 > $1.0 }
            var firstInComp = true
            while !loops.isEmpty {
                let topK = loops[0].0
                let candidates = loops.indices.filter { loops[$0].0 == topK }
                let here = b.pos.xy
                let pick = candidates.min { i, j in
                    let li = loops[i].1, lj = loops[j].1
                    let di = li.points.map { simd_distance_squared($0, here) }.min()!
                    let dj = lj.points.map { simd_distance_squared($0, here) }.min()!
                    return di < dj
                }!
                var loop = loops.remove(at: pick).1
                if op.direction == .conventional { loop = loop.reversed() }
                loop = loop.starting(near: here)
                let start = V3(loop.points[0], z)
                let linkLen = simd_distance(here, loop.points[0])
                var linked = false
                if !firstInComp && abs(b.pos.z - z) < 1e-6 && linkLen < max(so * 2.5, op.tool.diameter) {
                    // Stay down if the straight link stays inside the allowed region.
                    let n = max(2, Int(ceil(linkLen / T0.res)))
                    let end = loop.points[0]
                    linked = (0...n).allSatisfy { i in inside(here + (end - here) * (Double(i) / Double(n))) }
                }
                let path = ClosedPath(loop)
                if linked {
                    b.cut(start)
                    for (_, p) in path.samples(from: 0, to: path.perimeter).dropFirst() { b.cut(V3(p, z)) }
                } else {
                    var top = topZ
                    if firstInComp, let enter, b.pos.z >= z - 1e-6, b.pos.z < safeZ - 1e-6, enter(loop.points[0]) {
                        b.cut(V3(loop.points[0], b.pos.z))
                        top = b.pos.z
                    } else {
                        b.travel(to: V3(loop.points[0], topZ), approachZ: topZ + 1)
                    }
                    let dz = top - z
                    let rampLen = dz / tan(ramp)
                    if path.perimeter < op.tool.diameter * 0.5 || dz < 1e-6 {
                        b.cut(start)
                        for (_, p) in path.samples(from: 0, to: path.perimeter).dropFirst() { b.cut(V3(p, z)) }
                    } else {
                        for (s, p) in path.samples(from: 0, to: rampLen).dropFirst() {
                            b.cut(V3(p, top - dz * min(1, s / rampLen)))
                        }
                        for (_, p) in path.samples(from: rampLen, to: rampLen + path.perimeter).dropFirst() { b.cut(V3(p, z)) }
                    }
                }
                firstInComp = false
            }
        }

        /// Rest machining keeps each level's areas and cuts them afterwards, one corner or slot at a time from the top
        /// down (see `emitDepthFirst`), instead of every area at every level.
        struct Area { var z: Double; var topZ: Double; var loops: [(Int, Loop)]; var cells: [Int32]; var lo: V2; var hi: V2 }
        var areas: [Area] = []

        for (li, z) in levels.enumerated() {
            try Task.checkCancellation()
            let zf = Float(z) + 1e-4
            // For rest machining, positions with no leftover material above this level are out of bounds.
            var T = T0
            if let rest {
                let mt = rest.materialTop.data
                for i in T.data.indices where T.data[i] <= zf && !(mt[i] > zf + 0.02) { T.data[i] = Grid2D.forbid }
            }
            var anyAllowed = false
            for v in T.data where v <= zf { anyAllowed = true; break }
            if !anyAllowed {
                // Without rest machining nothing lower can be reachable either; with it, the leftover may start lower.
                if rest == nil { break }
                prevZ = z
                continue
            }
            let negT = rest == nil ? negT0 : T.map { -$0 }
            let dist = DistanceTransform.distance(width: W, height: H, res: T.res) { T.data[$0] > zf }
            let D = Grid2D(like: T, data: dist)
            let maxD = Double(dist.lazy.filter { $0 < 1e19 }.max() ?? 0)
            // Component labels (4-connected) of the allowed region.
            var label = [Int32](repeating: -1, count: W * H)
            var nextLabel: Int32 = 0
            var stack: [Int] = []
            for i in 0..<(W * H) where label[i] < 0 && T.data[i] <= zf {
                label[i] = nextLabel; stack.append(i)
                while let c = stack.popLast() {
                    let x = c % W, y = c / W
                    for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] where nx >= 0 && ny >= 0 && nx < W && ny < H {
                        let n = ny * W + nx
                        if label[n] < 0 && T.data[n] <= zf { label[n] = nextLabel; stack.append(n) }
                    }
                }
                nextLabel += 1
            }
            // Rest machining: chords that straighten a pass along the edge of the leftover must not swing towards a wall.
            let safe: ((V2) -> Bool)? = rest == nil ? nil : { p in T0.sample(p) <= zf && T0.nearest(p) <= zf }
            // Offsets: k=0 from the exact tool field, k>=1 from the distance field.
            var loopsByK: [(Int, Loop)] = []
            // The grid puts the wall pass up to a cell or so short of the wall, and by an amount that changes with depth
            // (the contour is interpolated across the wall's full height). The exact limit: the cutter's clearance from
            // the material standing above this level (`ToolFootprint`; for a flat end mill, `wallOffset` from it).
            let fp: ToolFootprint? = exactWalls ? {
                if let f = footprints[z] { return f }
                let f = ToolFootprint(mesh: placed.mesh, tool: op.tool, tipZ: z, leaveXY: op.stockToLeaveXY, leaveZ: op.stockToLeaveZ)
                footprints[z] = f
                return f
            }() : nil
            for l in Contours.isolines(negT, levels: [-zf])[0] {
                let wall = fp?.refine(l, extra: 0, maxShift: 2 * T.res) { p in
                    wallAllowed(p, z) && !(cleanupFloor.map { $0.sample(p) > zf } ?? false)
                } ?? l
                loopsByK.append((0, straightenGridRuns(wall, exactAt: 0, footprint: fp, field: T, isWall: true, safe: safe)))
            }
            var offs: [Float] = []
            var k = 1
            while Double(k) * so < maxD { offs.append(Float(Double(k) * so)); k += 1 }
            if !offs.isEmpty {
                for (ki, ls) in Contours.isolines(D, levels: offs).enumerated() {
                    for l in ls {
                        // The distance field wobbles like the wall contour does, so the inner loops would come out as
                        // thousands of tiny direction changes that make the machine brake and accelerate constantly
                        // (the same problem the cutout had). Where the nearest constraint is the model wall, the loop is
                        // an exact offset of it: put it there. Points limited by something else (a boundary, a keep-out)
                        // are too far from that offset and keep their grid position.
                        let exact = fp?.refine(l, extra: Double(offs[ki]), maxShift: 2 * T.res) { wallAllowed($0, z) && T.sample($0) <= zf } ?? l
                        loopsByK.append((ki + 1, straightenGridRuns(exact, exactAt: Double(offs[ki]), footprint: fp, field: T, isWall: false, safe: safe)))
                    }
                }
            }
            var comps: [Int32: [(Int, Loop)]] = [:]
            for (k, l0) in loopsByK {
                guard abs(l0.signedArea) > T.res * T.res * 2, l0.perimeter > T.res * 4 else { continue }
                let l = Polyline.simplify(loop: l0, tolerance: simplifyTol)
                guard l.points.count >= 3 else { continue }
                var lab: Int32 = -1
                for i in stride(from: 0, to: l.points.count, by: max(1, l.points.count / 8)) {
                    let p = l.points[i], q = l.points[(i + 1) % l.points.count]
                    let dir = q - p
                    let len = simd_length(dir)
                    if len < 1e-9 { continue }
                    let inward = dir.perp / len  // left side
                    let c = T.cellCoord(p + inward * T.res * 0.75)
                    let x = Int(c.x.rounded()), y = Int(c.y.rounded())
                    if x >= 0, y >= 0, x < W, y < H, label[y * W + x] >= 0 { lab = label[y * W + x]; break }
                }
                comps[lab, default: []].append((k, l))
            }
            let topZ = min(prevZ, stockTop)
            if rest != nil {
                var cells: [Int32: [Int32]] = [:]
                for i in 0..<(W * H) where label[i] >= 0 && comps[label[i]] != nil { cells[label[i], default: []].append(Int32(i)) }
                for (lab, loops) in comps.sorted(by: { $0.key < $1.key }) {
                    var lo = V2(repeating: .infinity), hi = V2(repeating: -.infinity)
                    for (_, l) in loops { for p in l.points { lo = simd_min(lo, p); hi = simd_max(hi, p) } }
                    areas.append(Area(z: z, topZ: topZ, loops: loops, cells: cells[lab] ?? [], lo: lo, hi: hi))
                }
            } else {
                var remaining = comps
                while !remaining.isEmpty {
                    // nearest component
                    let pos = b.pos.xy
                    let key = remaining.keys.min { a, c in
                        let da = remaining[a]!.map { simd_distance_squared($0.1.points[0], pos) }.min()!
                        let dc = remaining[c]!.map { simd_distance_squared($0.1.points[0], pos) }.min()!
                        return da != dc ? da < dc : a < c  // ties by label, so the output doesn't depend on hashing
                    }!
                    emit(remaining.removeValue(forKey: key)!, z: z, topZ: topZ, inside: { p in
                        if D.nearest(p) > 0 && T.sample(p) <= zf { return true }
                        // Near an exact wall pass the grid is too cautious; ask the model itself.
                        guard let fp else { return false }
                        let clear = fp.margin(p, extra: 0) >= -1e-6
                        return clear && wallAllowed(p, z)
                    }, enter: nil)
                }
            }
            prevZ = z
            progress?(Double(li + 1) / Double(levels.count) * (rest == nil ? 1 : 0.8))
        }
        if let rest { try emitDepthFirst(areas, rest: rest) }
        // Slots the cutter only just fits, which the grid can't see (see `narrowSlotPasses`).
        if exactWalls {
            let slots = try narrowSlotPasses(op, levels: levels, field: T0, rest: rest, footprint: { z in
                if let f = footprints[z] { return f }
                let f = ToolFootprint(mesh: placed.mesh, tool: op.tool, tipZ: z, leaveXY: op.stockToLeaveXY, leaveZ: op.stockToLeaveZ)
                footprints[z] = f
                return f
            }, allowed: wallAllowed)
            emitSlotPasses(slots, levels: levels, into: &b, op: op)
        }
        b.retract()
        var tp = makeToolpath(op, b)
        if tp.moves.count < 3 { tp.warnings.append(rest == nil ? "Nothing to clear with this tool and boundary." : "Nothing left for this tool to clear.") }
        return tp

        /// Cuts rest-machining areas one corner or slot at a time, top to bottom. An area may only be cut once every area
        /// above it that its cutter or shank could reach has been cut, so nothing is ever buried. Between areas the
        /// tool stays down where the straight move at the current height crosses only cleared space or air, and the
        /// time saved beats a retract.
        func emitDepthFirst(_ areas: [Area], rest: RestField) throws {
            let n = areas.count
            guard n > 0 else { return }
            let pad = max(op.tool.radius, op.tool.hasWideShank ? op.tool.shankDiameter / 2 : 0) + op.stockToLeaveXY + T0.res
            var blockers = [Int](repeating: 0, count: n)
            var dependents = [[Int]](repeating: [], count: n)
            for a in 0..<n {
                for c in 0..<n where areas[c].z < areas[a].z - 1e-6 {
                    let A = areas[a], C = areas[c]
                    if A.lo.x - pad <= C.hi.x + pad && C.lo.x - pad <= A.hi.x + pad && A.lo.y - pad <= C.hi.y + pad && C.lo.y - pad <= A.hi.y + pad {
                        blockers[c] += 1
                        dependents[a].append(c)
                    }
                }
            }
            // A few points of each area to measure distance to.
            let probes: [[V2]] = areas.map { a in
                a.loops.flatMap { l in stride(from: 0, to: l.1.points.count, by: max(1, l.1.points.count / 16)).map { l.1.points[$0] } }
            }
            var ready = Set((0..<n).filter { blockers[$0] == 0 })
            var last: Int? = nil
            var done = 0
            let mt = rest.materialTop
            let rapid = 5000.0
            while !ready.isEmpty {
                try Task.checkCancellation()
                let here = b.pos.xy
                let pick = ready.min { i, j in
                    let di = probes[i].map { simd_distance_squared($0, here) }.min() ?? .infinity
                    let dj = probes[j].map { simd_distance_squared($0, here) }.min() ?? .infinity
                    return di != dj ? di < dj : areas[i].z != areas[j].z ? areas[i].z > areas[j].z : i < j
                }!
                ready.remove(pick)
                let a = areas[pick]
                let zf = Float(a.z) + 1e-4
                let prevCells = last.map { areas[$0].cells } ?? []
                let enter: (V2) -> Bool = { target in
                    let from = b.pos
                    let d = simd_distance(from.xy, target)
                    // Feeding across at depth must beat retracting, crossing at rapid and coming back down.
                    let retractTime = (2 * max(0, self.safeZ - from.z) + d) / rapid
                    guard d / max(1, op.cutting.feed) < retractTime else { return false }
                    let zc = Float(from.z) + 1e-4
                    let steps = max(2, Int(ceil(d / (T0.res * 0.5))))
                    for s in 0...steps {
                        let p = from.xy + (target - from.xy) * (Double(s) / Double(steps))
                        // Both ends are on passes, often right on a wall where the grid can't tell: trust them.
                        if min(simd_distance(p, from.xy), simd_distance(p, target)) < 1.5 * T0.res { continue }
                        if !(T0.sample(p) <= zc) { return false }
                        if mt.nearest(p) <= zc + 0.02 { continue }  // nothing left above this height here
                        let c = T0.cellCoord(p)
                        let x = Int(c.x.rounded()), y = Int(c.y.rounded())
                        guard x >= 0, y >= 0, x < W, y < H else { return false }
                        let idx = Int32(y * W + x)
                        // Inside the area just cut, which is now clear down to its level.
                        var lo = 0, hi = prevCells.count
                        while lo < hi { let m = (lo + hi) / 2; if prevCells[m] < idx { lo = m + 1 } else { hi = m } }
                        if !(lo < prevCells.count && prevCells[lo] == idx) { return false }
                    }
                    return true
                }
                let fp = footprints[a.z]
                emit(a.loops, z: a.z, topZ: a.topZ, inside: { p in
                    if T0.sample(p) <= zf { return true }
                    // Near an exact wall pass the grid is too cautious; ask the model itself.
                    guard let fp else { return false }
                    let clear = fp.margin(p, extra: 0) >= -1e-6
                    return clear && wallAllowed(p, a.z)
                }, enter: last == nil ? nil : enter)
                last = pick
                for c in dependents[pick] {
                    blockers[c] -= 1
                    if blockers[c] == 0 { ready.insert(c) }
                }
                done += 1
                if done % 20 == 0 { progress?(0.8 + 0.2 * Double(done) / Double(n)) }
            }
        }
    }

    /// Straightens the stretches of a clearing pass that still follow the grid.
    ///
    /// Where a pass is limited by something with no exact geometry (a hole in the silhouette, a keep-out, the side-B
    /// frame), its contour is traced from a yes/no mask and comes out as a staircase of cells: every few tenths of a
    /// millimetre the direction flips, and the machine brakes and accelerates at each one. Inner passes have the same
    /// wobble from the distance field they are traced from. Those stretches are averaged over a few neighbours (moving
    /// each point less than half a cell) and replaced by the longest chords that stay close to both the averaged and the
    /// original points (within 0.75 cells of the originals).
    ///
    /// On the wall pass (`isWall`) only points next to a forbidden cell are straightened; the rest are on model walls
    /// and stay put. A chord there can reach up to 0.75 cells past the grid's contour, into a margin that is always
    /// spare: keep-outs are already inflated by a cell, and the silhouette, stock and side-B frame limits are waste or
    /// have their own margin. Points already on the exact offset (`exactAt` mm beyond the cutter clearance `footprint` gives) are always kept.
    ///
    /// `safe`, when given, must approve every point a straightened pass passes through (rest machining, where the edge
    /// of the allowed area is the edge of the leftover, not a margin).
    func straightenGridRuns(_ loop: Loop, exactAt level: Double, footprint fp: ToolFootprint?, field T: Grid2D, isWall: Bool,
                            safe: ((V2) -> Bool)? = nil) -> Loop {
        let src = loop.points
        let n = src.count
        guard n >= 5 else { return loop }
        let tol = T.res * 0.5
        func exact(_ p: V2) -> Bool { fp?.isExact(p, extra: level) ?? false }
        func nearForbidden(_ p: V2) -> Bool {
            let c = T.cellCoord(p)
            let x0 = Int(c.x.rounded()), y0 = Int(c.y.rounded())
            for y in (y0 - 1)...(y0 + 1) {
                for x in (x0 - 1)...(x0 + 1) where x < 0 || y < 0 || x >= T.width || y >= T.height || T[x, y] >= Grid2D.forbidThreshold {
                    return true
                }
            }
            return false
        }
        let free: [Bool] = src.map { p in !exact(p) && (!isWall || nearForbidden(p)) }
        if !free.contains(true) { return loop }
        // Start at a kept point when there is one, so a run never wraps past the start.
        let s0 = free.firstIndex(of: false) ?? 0
        let p = Array(src[s0...] + src[..<s0]), movable = Array(free[s0...] + free[..<s0])
        // Chord ends on raw staircase corners would still zigzag, so first average each movable point with its neighbours.
        var q = p
        for i in 0..<n where movable[i] {
            var sum = V2.zero
            for k in -3...3 { sum += p[(i + k + n) % n] }
            var d = sum / 7 - p[i]
            let l = simd_length(d)
            if l > 0.8 * tol { d *= 0.8 * tol / l }
            if let safe, !safe(p[i] + d) { continue }
            q[i] = p[i] + d
        }
        func chordOK(_ i: Int, _ j: Int) -> Bool {
            let a = q[i], b = q[j % n]
            let ab = b - a, len = simd_length(ab)
            guard len > 1e-9 else { return false }
            func off(_ v: V2) -> Double { let d = v - a; return abs(ab.x * d.y - ab.y * d.x) / len }
            for k in (i + 1)..<j {
                if off(q[k]) > 0.7 * tol || off(p[k]) > 1.5 * tol { return false }
                let t = simd_dot(q[k] - a, ab) / (len * len)
                if t < -1e-6 || t > 1 + 1e-6 { return false }
            }
            if let safe {
                let steps = max(1, Int(ceil(len / (T.res * 0.5))))
                for s in 0...steps where !safe(a + ab * (Double(s) / Double(steps))) { return false }
            }
            return true
        }
        var out: [V2] = [q[0]]
        var i = 0
        while i < n {
            var j = i + 1
            // Extend the chord over movable points only; stop at a kept point.
            while j < n, movable[j], j - i < 400, chordOK(i, j + 1) { j += 1 }
            if j < n { out.append(q[j]) }
            i = j
        }
        return out.count >= 3 ? Loop(out) : loop
    }

    // MARK: Parallel (raster) finishing

    func slopeAngle(_ T: Grid2D, _ p: V2) -> Double {
        let h = T.res
        let gx = Double(T.sample(p + V2(h, 0)) - T.sample(p - V2(h, 0))) / (2 * h)
        let gy = Double(T.sample(p + V2(0, h)) - T.sample(p - V2(0, h))) / (2 * h)
        let g = (gx * gx + gy * gy).squareRoot()
        if !g.isFinite || g > 1e6 { return 90 }
        return atan(g) * 180 / .pi
    }

    func parallel(_ op: Operation, progress: ProgressHandler?) throws -> Toolpath {
        let T = toolField(op)
        var b = builder(op)
        let floor = floorZ(op) + op.stockToLeaveZ
        let so = op.stepover
        let th = rasterChoice(op).angle * .pi / 180
        let u = V2(cos(th), sin(th)), v = V2(-sin(th), cos(th))
        // valid bbox
        var lo = V2(repeating: .infinity), hi = V2(repeating: -.infinity)
        for y in 0..<T.height {
            for x in 0..<T.width where T[x, y] < Grid2D.forbidThreshold {
                let p = T.world(x, y)
                lo = simd_min(lo, p); hi = simd_max(hi, p)
            }
        }
        guard lo.x <= hi.x else { throw CAMError.nothingToCut("No reachable area for parallel finishing.") }
        let corners = [lo, V2(hi.x, lo.y), hi, V2(lo.x, hi.y)]
        let umin = corners.map { simd_dot($0, u) }.min()!, umax = corners.map { simd_dot($0, u) }.max()!
        let vmin = corners.map { simd_dot($0, v) }.min()!, vmax = corners.map { simd_dot($0, v) }.max()!
        let step = max(0.05, T.res * 0.75)
        let nLines = Int(ceil((vmax - vmin) / so)) + 1
        let slopeLimit = op.slopeLimit
        let rest = restField(op)
        var lines: [[[V3]]] = []
        for k in 0..<nLines {
            try Task.checkCancellation()
            let vk = vmin + Double(k) * so
            var segs: [[V3]] = [], cur: [V3] = []
            var t = umin
            while t <= umax + 1e-9 {
                let p = u * t + v * vk
                let tz = T.sampleMax(p)
                var ok = tz < Grid2D.forbidThreshold
                if ok && slopeLimit > 0 && slopeAngle(T, p) > slopeLimit + 5 { ok = false }
                if ok && !regions(for: op).isEmpty && isForbiddenXY(p, z: Double(tz), op: op, inflate: 0) { ok = false }
                if ok, let rest, !rest.touches(p) { ok = false }
                if ok {
                    cur.append(V3(p, max(Double(tz), floor)))
                } else if !cur.isEmpty {
                    segs.append(cur); cur = []
                }
                t += step
            }
            if !cur.isEmpty { segs.append(cur) }
            let simplified = segs.filter { $0.count >= 2 }.map { Polyline.simplify($0, tolerance: 0.005) }
            lines.append(op.zigzag && k % 2 == 1 ? simplified.reversed().map { $0.reversed() } : simplified)
            if k % 20 == 0 { progress?(Double(k) / Double(nLines)) }
        }
        var first = true
        for segs in lines {
            for seg in segs {
                guard let s0 = seg.first else { continue }
                var linked = false
                if !first {
                    let a = b.pos, d = simd_distance(a.xy, s0.xy)
                    if d < so * 3 {
                        let n = max(2, Int(ceil(d / step)))
                        var link: [V3] = []
                        linked = true
                        for i in 1..<n {
                            let p = a.xy + (s0.xy - a.xy) * (Double(i) / Double(n))
                            let tz = T.sampleMax(p)
                            if tz >= Grid2D.forbidThreshold { linked = false; break }
                            link.append(V3(p, max(Double(tz), floor)))
                        }
                        if linked { b.polyline(link) }
                    }
                }
                if !linked { b.travel(to: s0, approachZ: s0.z + 2 + op.stockToLeaveZ) } else { b.cut(s0) }
                b.polyline(Array(seg.dropFirst()))
                first = false
            }
        }
        b.retract()
        return makeToolpath(op, b)
    }

    // MARK: Waterline finishing

    func waterline(_ op: Operation, progress: ProgressHandler?) throws -> Toolpath {
        let T = toolField(op)
        var b = builder(op)
        let floor = floorZ(op) + op.stockToLeaveZ
        let sd = max(0.05, op.cutting.stepdown)
        var top = floor
        for v in T.data where v < Grid2D.forbidThreshold { top = max(top, Double(v)) }
        top = min(top, stockTop)
        var levels: [Double] = []
        var z = top - sd
        while z > floor + 1e-6 { levels.append(z); z -= sd }
        levels.append(floor + 0.001)
        let negT = T.map { -$0 }
        let all = Contours.isolines(negT, levels: levels.map { -Float($0) })
        let slopeLimit = op.slopeLimit
        let rest = restField(op)
        for (li, loops) in all.enumerated() {
            try Task.checkCancellation()
            let z = levels[li]
            var runs: [[V3]] = []
            // The grid contour wobbles by up to a cell (more on a conservative field); put it on the exact contact line,
            // where the cutter just touches the material above this level.
            let fp = ToolFootprint(mesh: placed.mesh, tool: op.tool, tipZ: z, leaveXY: op.stockToLeaveXY, leaveZ: op.stockToLeaveZ)
            for l0 in loops {
                let l = Polyline.simplify(loop: l0, tolerance: 0.005)
                var lp = l.points
                if op.direction == .conventional { lp.reverse() }
                guard lp.count >= 2 else { continue }
                let good = lp.map { p -> Bool in
                    if T.sample(p) >= Grid2D.forbidThreshold { return false }
                    if slopeLimit > 0 && slopeAngle(T, p) < slopeLimit { return false }
                    if !regions(for: op).isEmpty && isForbiddenXY(p, z: z, op: op, inflate: 0) { return false }
                    if let rest, !rest.touches(p) { return false }
                    return true
                }
                if good.allSatisfy({ $0 }) {
                    runs.append((lp + [lp[0]]).map { V3($0, z) })
                    continue
                }
                guard let firstBad = good.firstIndex(of: false) else { continue }
                var cur: [V3] = []
                for j in 1...lp.count {
                    let i = (firstBad + j) % lp.count
                    if good[i] { cur.append(V3(lp[i], z)) } else if !cur.isEmpty { runs.append(cur); cur = [] }
                }
                if !cur.isEmpty { runs.append(cur) }
            }
            runs = runs.filter { Polyline.length($0) > 1 }.map { run in
                // Points the grid filter kept, moved onto the exact contact line. Simplifying merged straight grid runs
                // into long segments, so put points back at cell spacing first; each is then moved on its own.
                var pts: [V2] = [run[0].xy]
                for k in 1..<run.count {
                    let a = run[k - 1].xy, c = run[k].xy
                    let n = max(1, Int((simd_distance(a, c) / T.res).rounded(.up)))
                    for j in 1...n { pts.append(a + (c - a) * (Double(j) / Double(n))) }
                }
                let ex = pts.map { p in
                    fp.refinePoint(p, extra: 0, maxShift: 2 * T.res) { q in
                        T.sample(q) < Grid2D.forbidThreshold
                            && (regions(for: op).isEmpty || !isForbiddenXY(q, z: z, op: op, inflate: op.tool.radius))
                    }
                }
                let moved = zip(pts, ex).map { $0 != $1 }
                guard moved.contains(true) else { return run }
                let closed = run.count > 2 && run[0] == run[run.count - 1]
                var kept = ToolFootprint.dropFoldBacks(closed ? Array(ex.dropLast()) : ex,
                                                       moved: closed ? Array(moved.dropLast()) : moved, closed: closed)
                if closed, let f = kept.first { kept.append(f) }
                return Polyline.simplify(kept.map { V3($0, z) }, tolerance: 0.005)
            }
            while !runs.isEmpty {
                let here = b.pos
                let i = runs.indices.min { simd_distance_squared(runs[$0][0], here) < simd_distance_squared(runs[$1][0], here) }!
                let r = runs.remove(at: i)
                if simd_distance(here, r[0]) < 1e-3 { b.cut(r[0]) } else { b.travel(to: r[0], approachZ: z + 2) }
                b.polyline(Array(r.dropFirst()))
            }
            progress?(Double(li + 1) / Double(all.count))
        }
        b.retract()
        return makeToolpath(op, b)
    }

    // MARK: Cutout with tabs

    /// Cutout outlines offset by the tool radius + XY stock to leave + `extra` (roughing allowance).
    /// How far a profile's finished pass keeps the tool's centre off the part outline (mm), before stock to leave.
    /// A cutout: the cutter's radius. A V-bit outline puts the point on the outline instead: when bevelling through,
    /// at the stock bottom (the path moves out by what the point goes below it, so the bottom edge stays exact); when
    /// chamfering, at the chamfer's depth. A flat tip's edge counts as the point.
    public func profileOffset(_ op: Operation) -> Double {
        guard op.kind == .vOutline else { return op.tool.radius }
        let tipR = max(0, op.tool.tipDiameter / 2)
        let v = op.vOutlineSettings
        guard v.mode == .bevel else { return max(Self.minProfileOffset, tipR) }
        return max(Self.minProfileOffset, tipR + (0 - cutoutBottom(op)) * op.tool.vHalfTan)
    }

    /// Smallest offset a profile's loop can sit at: the distance field's zero level is the outline itself, where its
    /// contours degenerate.
    static let minProfileOffset = 0.02

    /// Round through-holes a V-bit outline countersinks: none unless it is turned on, else those no wider than
    /// `countersinkMaxHole`.
    public func countersinkHoles(_ op: Operation) -> [Hole] {
        guard op.kind == .vOutline, op.vOutlineSettings.countersink else { return [] }
        let maxD = op.vOutlineSettings.countersinkMaxHole
        let area = profileArea(op)
        return detectHoles().filter { h in
            h.floorZ == nil && h.diameter <= maxD + 1e-6 && (area?.contains(h.center) ?? true)
        }
    }

    /// The area a profile operation is limited to. A cutout follows whole loops, so it cuts only the loops that lie
    /// inside the area (a hole drawn around, or the outline when the area covers the part), not every loop of the part.
    func profileArea(_ op: Operation) -> Region? {
        guard op.areaID != nil else { return nil }
        return regions(for: op).first { $0.id == op.areaID }
    }

    public func cutoutLoops(_ op: Operation, extra: Double = 0) -> [Loop] {
        let picks = op.edgePicks ?? []
        var all = op
        all.edgePicks = nil
        if !picks.isEmpty { all.edges = .all }
        let loops = profileLoops(all, extra: extra)
        guard !picks.isEmpty else { return loops }
        let chosen = Set(picks.compactMap { Self.nearestLoop(loops, to: $0) })
        return loops.indices.filter { chosen.contains($0) }.map { loops[$0] }
    }

    /// Square sections on a loop, as [start, end] arc lengths (end > start, possibly past the perimeter): each span that
    /// starts within `minD` (its distance to the nearest loop) of this one, the shorter way round.
    static func squareLifts(_ path: ClosedPath, spans: [(span: EdgeSpan, minD: Double)]) -> [(Double, Double)] {
        let P = path.perimeter
        var lifts: [(Double, Double)] = []
        for (sp, minD) in spans {
            let sa = path.param(nearest: sp.a)
            let da = path.point(at: sa).dist(sp.a)
            guard da <= minD + 1e-6, da <= 10 else { continue }
            let sb = path.param(nearest: sp.b)
            var d = (sb - sa).truncatingRemainder(dividingBy: P)
            if d < 0 { d += P }
            guard d > 1e-6 else { continue }
            lifts.append(d <= P / 2 ? (sa, sa + d) : (sb, sb + P - d))
        }
        return lifts
    }

    /// How much of the chamfer is cut at arc length `u`: 0 in a square section, rising (smoothstep) to 1 over `blend`
    /// either side of it, nil (full chamfer) away from every section.
    static func chamferAmount(at u0: Double, lifts: [(Double, Double)], perimeter P: Double, blend L: Double) -> Double? {
        func mod(_ x: Double) -> Double { let r = x.truncatingRemainder(dividingBy: P); return r < 0 ? r + P : r }
        let u = mod(u0)
        var f: Double? = nil
        for (a, e) in lifts {
            if mod(u - a) <= e - a + 1e-9 { return 0 }
            let d = min(mod(a - u), mod(u - e))
            if d < L { let w = d / L; f = min(f ?? 1, w * w * (3 - 2 * w)) }
        }
        return f
    }

    /// One edge of the part as the viewport shows it for a profile operation: its outline, whether the operation cuts
    /// it, and for a chamfer how much is chamfered along it (`amount[i]` at `points[i]`: 1 full, 0 square).
    public struct EdgeMark: Sendable {
        public var points: [V2]
        public var cut: Bool
        public var amount: [Double]?
    }

    /// Every edge a profile operation could cut, marked with what it does there.
    public func edgeMarks(_ op: Operation) -> [EdgeMark] {
        guard op.kind.cutsProfile else { return [] }
        var all = op
        all.edgePicks = nil
        all.edges = .all
        all.vOutline?.countersink = false
        let off = profileOffset(op) + op.profileLeaveXY
        let shown = profileLoops(all, extra: Self.minProfileOffset - off)
        let cut = cutoutLoops(op)
        let cutIdx = Set(cut.compactMap { l in l.points.first.flatMap { Self.nearestLoop(shown, to: $0, within: off + 1) } })
        let v = op.kind == .vOutline ? op.vOutlineSettings : nil
        let chamfer = op.bevelsCutEdge
        let spans: [(span: EdgeSpan, minD: Double)] = chamfer ? (v?.squareSections ?? []).compactMap { sp in
            let d = shown.map { l -> Double in let p = ClosedPath(l); return p.point(at: p.param(nearest: sp.a)).dist(sp.a) }.min()
            return d.map { (sp, $0) }
        } : []
        return shown.enumerated().map { k, l in
            let isCut = cutIdx.contains(k)
            guard isCut, chamfer else { return EdgeMark(points: l.points, cut: isCut, amount: nil) }
            let path = ClosedPath(l)
            let lifts = Self.squareLifts(path, spans: spans)
            let L = min(max(0.5, v?.blendLength ?? 10), path.perimeter / 4)
            // Resample finely so the fade shows smoothly.
            let n = max(l.points.count, Int(path.perimeter / 0.5))
            let pts = (0..<n).map { path.point(at: path.perimeter * Double($0) / Double(n)) }
            let amt = (0..<n).map { Self.chamferAmount(at: path.perimeter * Double($0) / Double(n), lifts: lifts, perimeter: path.perimeter, blend: L) ?? 1 }
            return EdgeMark(points: pts, cut: true, amount: amt)
        }
    }

    /// The loop passing nearest `p`, if one is within 10 mm (a click on the part's edge picks the loop cut along it).
    public static func nearestLoop(_ loops: [Loop], to p: V2, within: Double = 10) -> Int? {
        var best: (Int, Double)?
        for (k, l) in loops.enumerated() {
            let path = ClosedPath(l)
            let d = path.point(at: path.param(nearest: p)).dist(p)
            if d <= within, d < (best?.1 ?? .infinity) { best = (k, d) }
        }
        return best?.0
    }

    func profileLoops(_ op: Operation, extra: Double = 0) -> [Loop] {
        let r = Float(profileOffset(op) + op.profileLeaveXY + extra)
        let edges = op.edges
        let sunk = countersinkHoles(op)
        let area = profileArea(op)
        let g = silhouetteDistance
        // Right next to the outline (a V-bit's point on it) the distance field's contour is a staircase of cells; trace
        // a couple of cells out, where it's clean, and let `refine` move it in onto the exact offset.
        let trace = max(r, Float(2 * g.res))
        let loops = Contours.isolines(g, levels: [trace])[0]
        let fp = footprint
        let edge = g.res * 2
        let maxX = g.origin.x + Double(g.width - 1) * g.res, maxY = g.origin.y + Double(g.height - 1) * g.res
        return loops.compactMap { l0 -> Loop? in
            // The contour tracer can start a loop anywhere, and automatic tabs are spaced from the start. Begin at
            // the front-left-most point so the tabs stay put every time the toolpath is recalculated (and side B
            // can find them).
            guard let first = l0.points.min(by: { ($0.y, $0.x) < ($1.y, $1.x) }) else { return nil }
            let l = l0.starting(near: first)
            let bb = l.bounds
            if bb.min.x < g.origin.x + edge || bb.min.y < g.origin.y + edge || bb.max.x > maxX - edge || bb.max.y > maxY - edge { return nil }
            if l.perimeter < op.tool.diameter { return nil }
            if let area, !l.points.allSatisfy({ area.contains($0, inflate: Double(r) + 1) }) { return nil }
            let isHole = l.signedArea > 0  // free space on the left => CCW loops sit inside holes
            if isHole && edges == .outline { return nil }
            if !isHole && edges == .holes { return nil }
            // Holes that are countersunk get the countersink, not a bevel.
            if isHole && sunk.contains(where: { $0.center.x >= bb.min.x && $0.center.x <= bb.max.x && $0.center.y >= bb.min.y && $0.center.y <= bb.max.y && max(bb.max.x - bb.min.x, bb.max.y - bb.min.y) <= $0.diameter + 0.5 }) {
                return nil
            }
            // The grid contour wobbles by up to half a cell; put it on the exact offset of the model outline.
            let exact = fp.refine(l, level: Double(r), maxShift: Double(trace - r) + 2 * g.res)
            return Polyline.simplify(loop: exact, tolerance: 0.01)
        }
    }

    /// Tab centres (XY) on the finished outlines, so roughing and finishing loops leave the same tabs.
    func tabAnchors(_ op: Operation, finishLoops: [Loop]) -> [V2] {
        let tabs = op.tabs
        guard tabs.enabled else { return [] }
        let R = op.tool.radius
        var out: [V2] = []
        for loop in finishLoops {
            let path = ClosedPath(loop)
            let P = path.perimeter
            guard P >= tabs.minLoopLength else { continue }
            if !tabs.manualPositions.isEmpty {
                let maxDist = max(10, R * 4)
                for m in tabs.manualPositions {
                    let q = path.point(at: path.param(nearest: m))
                    if q.dist(m) < maxDist { out.append(q) }
                }
            } else {
                let count = max(1, tabs.countPerLoop)
                let spacing = P / Double(count)
                for i in 0..<count {
                    let nominal = (Double(i) + 0.5) * spacing
                    // Prefer straight stretches within ±25% of the spacing.
                    var best = nominal, bestScore = Double.infinity
                    let search = spacing * 0.25
                    var s = nominal - search
                    while s <= nominal + search {
                        let score = path.turning(at: s, window: tabs.width / 2 + R) + abs(s - nominal) / max(1, spacing) * 0.05
                        if score < bestScore { bestScore = score; best = s }
                        s += max(0.5, search / 10)
                    }
                    out.append(path.point(at: (best + P).truncatingRemainder(dividingBy: P)))
                }
            }
        }
        return out
    }

    func cutout(_ op: Operation, progress: ProgressHandler?) throws -> Toolpath {
        var b = builder(op)
        let holesFirst: (Loop, Loop) -> Bool = { ($0.signedArea > 0 ? 0 : 1) < ($1.signedArea > 0 ? 0 : 1) }
        let finishLoops = cutoutLoops(op).sorted(by: holesFirst)
        guard !finishLoops.isEmpty else {
            if let a = profileArea(op) {
                throw CAMError.nothingToCut("No whole outline or hole lies inside the area \"\(a.name)\". A cutout cuts complete loops: draw the area around the whole hole (or the whole part).")
            }
            throw CAMError.nothingToCut("No outline found for the cutout.")
        }
        let fin = op.cutoutFinishSettings
        let vOut = op.kind == .vOutline ? op.vOutlineSettings : nil
        // A V-bit's kerf is narrow at the bottom: roughing further out than its width there would leave a loose sliver
        // between the roughing and finishing kerfs, so the allowance is capped to what they overlap by.
        var allowance = max(0, fin.allowance)
        if vOut?.mode == .bevel {
            let kerf = 2 * (max(0, op.tool.tipDiameter / 2) + max(0, -cutoutBottom(op)) * op.tool.vHalfTan)
            allowance = min(allowance, 0.9 * kerf)
        }
        let chamfer = op.bevelsCutEdge
        if chamfer && vOut?.mode == .bevel && holdingCutout(op) == nil {
            throw CAMError.invalidSettings("\(op.name): square sections need a straight-bit Cutout before this operation. It cuts the outline (square where you marked it), and the V-bit then bevels its wall down to the bottom everywhere else. Click \u{201C}Add the straight-bit cutout\u{201D} in the inspector.")
        }
        // A chamfer is one light pass along the edge: no roughing, no tabs. An onion skin holds the part instead of tabs.
        let finishing = fin.enabled && allowance > 1e-6 && !chamfer
        let useTabs = !chamfer && !op.onionSkin.enabled
        // In plastics that melt, the finishing lap's chip is thinner than the feed per tooth (it cuts only `allowance` of
        // the flat bit's width), so the bit rubs. That lap runs faster, by the chip-thinning factor (at most double, and
        // no faster than the machine), so its chip is as thick as the roughing passes'.
        let finishFeed: Double? = {
            guard finishing, op.tool.kind != .vBit, Material.named(self.job.stock.materialID).meltsWhenRubbing else { return nil }
            let k = FeedsCalculator.chipThinning(engagementPercent: allowance / max(0.01, op.tool.diameter) * 100)
            let f = (min(op.cutting.feed * min(2, k), max(op.cutting.feed, MachineProfile.find(self.job.machineID).maxFeed)) / 10).rounded() * 10
            return f > op.cutting.feed + 1 ? f : nil
        }()
        var restCutoutWarning: String? = nil
        if chamfer, let h = holdingCutout(op), h.partShrink > 0 {
            restCutoutWarning = String(format: "%@ makes the part %g mm smaller on each side, but this chamfer follows the model's outline, so it runs %g mm off the cut edge.", h.name, h.partShrink, h.partShrink)
        }
        let zTop = stockTop
        let zBot = cutoutBottom(op)
        var roughZ = op.tool.passLevels(top: zTop, bottom: zBot, stepdown: op.cutting.stepdown)
        // After an earlier cutout that stopped higher (a hogging bit leaving the bottom for this one), the roughing
        // passes start where it stopped. Only when this cutter stays within about a millimetre of the slot it left on
        // both sides (the skin on the wall, a sliver on the waste side): it ramps down through that full height once.
        if let ref = restReference(op), ref.kind == .cutout {
            let refBot = cutoutBottom(ref)
            let mine = max(0, op.stockToLeaveXY) - op.partShrink + (finishing ? allowance : 0)
            let refIn = max(0, ref.stockToLeaveXY) - ref.partShrink, refOut = refIn + ref.tool.diameter + ref.trenchExtra
            let maxBite = 1.0
            let fits = refIn - mine <= maxBite + 1e-9 && mine + op.tool.diameter + op.trenchExtra - refOut <= maxBite + 1e-9
            if refBot > zBot + 1e-6 && fits {
                roughZ = [refBot] + roughZ.filter { $0 < refBot - 1e-6 }
            } else if refBot > zBot + 1e-6 {
                restCutoutWarning = "This cutout is wider than the slot the earlier one left, so it cuts the full depth again."
            }
        }
        let finishZ = op.tool.passLevels(top: zTop, bottom: zBot, stepdown: op.finishStepdown)
        var anchors = useTabs ? tabAnchors(op, finishLoops: finishLoops) : []
        var tabs = op.tabs
        var tabTop = tabs.height
        var tabSnapExtra = 0.0
        // A chamfer after the cutout that holds the part: the cone widens above its point, so where the chamfer runs
        // deeper than that cutout's tabs it rises over them (its point stays just above the tab tops).
        if chamfer, let h = holdingCutout(op), h.tabs.enabled, !h.onionSkin.enabled, h.tabs.height + 0.1 > zBot {
            tabs = h.tabs
            tabTop = h.tabs.height + 0.1
            anchors = tabAnchors(h, finishLoops: cutoutLoops(h))
            tabSnapExtra = max(0, profileOffset(h) + h.profileLeaveXY - profileOffset(op))
        }
        // Square sections: the chamfer fades out over the blend length into each one, its point rising along the wall
        // to the top surface, and lifts clear along it.
        let blendL = max(0.5, vOut?.blendLength ?? 10)
        let spans: [(span: EdgeSpan, minD: Double)] = chamfer ? (vOut?.squareSections ?? []).compactMap { sp in
            let d = finishLoops.map { l -> Double in let p = ClosedPath(l); return p.point(at: p.param(nearest: sp.a)).dist(sp.a) }.min()
            return d.map { (sp, $0) }
        } : []

        // With a trench, each roughing loop gets passes further out from the part (outermost first), matched to it by
        // distance: the offset loops of a hole that's too small for the trench vanish, and that hole is cut as a plain slot.
        let roughLoops = finishing ? cutoutLoops(op, extra: allowance).sorted(by: holesFirst) : finishLoops
        let base = finishing ? allowance : 0
        let trenchExtra = op.trenchExtra
        var outer = [[(loop: Loop, offset: Double)]](repeating: [], count: roughLoops.count)
        if trenchExtra > 1e-6 {
            let n = max(1, Int(ceil(trenchExtra / (0.75 * op.tool.diameter) - 1e-9)))
            let paths = roughLoops.map(ClosedPath.init)
            for k in stride(from: n, through: 1, by: -1) {
                let off = trenchExtra * Double(k) / Double(n)
                for o in cutoutLoops(op, extra: base + off) {
                    guard let p = o.points.min(by: { ($0.y, $0.x) < ($1.y, $1.x) }) else { continue }
                    var best = -1, bestD = Double.infinity
                    for (i, l) in roughLoops.enumerated() where (l.signedArea > 0) == (o.signedArea > 0) {
                        let d = paths[i].point(at: paths[i].param(nearest: p)).dist(p)
                        if d < bestD { bestD = d; best = i }
                    }
                    if best >= 0 && abs(bestD - off) < 0.5 + 2 * res { outer[best].append((o, off)) }
                }
            }
        }
        let noRoom = trenchExtra > 1e-6 ? outer.filter(\.isEmpty).count : 0

        // Holes before outer profiles (parts stay held longest); within each, roughing before finishing.
        var jobs: [(passes: [(loop: Loop, snap: Double)], levels: [Double], finish: Bool)] = []
        for hole in [true, false] {
            for (i, l) in roughLoops.enumerated() where (l.signedArea > 0) == hole {
                let own = (l, finishing ? allowance + 1 : max(10, op.tool.radius * 4))
                jobs.append((outer[i].map { ($0.loop, base + $0.offset + 1) } + [own], roughZ, false))
            }
            if finishing {
                for l in finishLoops where (l.signedArea > 0) == hole { jobs.append(([(l, 1)], finishZ, true)) }
            }
        }

        let ramp = max(0.5, op.cutting.rampAngle) * .pi / 180
        let R = op.tool.radius
        var warned = false

        /// A pass loop with its tabs: the lowest Z allowed at each arc length, and where that changes. `lifts` are the
        /// square sections on it, as [start, end] arc lengths (end > start, possibly past the perimeter).
        struct Tabbed { let path: ClosedPath; let P: Double; let breaks: [Double]; let lifts: [(Double, Double)]; let tabZ: (Double) -> Double }
        func tabbed(_ l: Loop, snap: Double) -> Tabbed {
            let path = ClosedPath(l)
            let P = path.perimeter
            var centres: [Double] = []
            for a in anchors {
                let s = path.param(nearest: a)
                if path.point(at: s).dist(a) < snap + tabSnapExtra + 1e-6 { centres.append(s) }
            }
            let lifts = Self.squareLifts(path, spans: spans)
            let L = min(blendL, P / 4)
            func mod(_ x: Double) -> Double { let r = x.truncatingRemainder(dividingBy: P); return r < 0 ? r + P : r }
            let half = tabs.width / 2 + R
            let flank = tabs.shape == .triangular ? tabs.height : 0
            var breaks: [Double] = []
            for c in centres {
                for o in [-half - flank, -half, half, half + flank] {
                    var s = (c + o).truncatingRemainder(dividingBy: P)
                    if s < 0 { s += P }
                    breaks.append(s)
                }
            }
            for (a, e) in lifts {
                breaks += [mod(a), mod(e)]
                let n = max(4, Int(ceil(L / 0.25)))
                for i in 1..<n { let o = L * Double(i) / Double(n); breaks += [mod(a - o), mod(e + o)] }
            }
            return Tabbed(path: path, P: P, breaks: breaks, lifts: lifts) { s in
                var z = -Double.infinity
                let u = mod(s)
                if let f = Self.chamferAmount(at: u, lifts: lifts, perimeter: P, blend: L) {
                    z = max(z, f == 0 ? zTop + 0.5 : zTop - (zTop - zBot) * f)
                }
                for c in centres {
                    var d = abs(u - c)
                    d = min(d, P - d)
                    if d <= half { z = max(z, tabTop) } else if d < half + flank { z = max(z, tabTop - (d - half)) }
                }
                return z
            }
        }

        /// Carries on along a finishing loop from `s0` for a few millimetres, moving smoothly sideways (away from the
        /// part, the way the silhouette distance grows) until the cutter sits `allowance` off the finished wall, where
        /// the roughing passes already cut. The part only ever gets further away, so it can't gouge.
        func leadOut(_ t: Tabbed, from s0: Double, z: Double, feed: Double?) {
            let L = min(t.P / 4, max(R, 4 * allowance))
            guard L > 1e-6 else { return }
            let g = silhouetteDistance
            func normal(at s: Double) -> V2 {
                let d = t.path.point(at: s + 0.05) - t.path.point(at: s - 0.05)
                let len = simd_length(d)
                return len > 1e-12 ? V2(-d.y, d.x) / len : V2(0, 0)
            }
            let pEnd = t.path.point(at: s0), nEnd = normal(at: s0)
            let side: Double = g.sample(pEnd + nEnd * allowance) >= g.sample(pEnd - nEnd * allowance) ? 1 : -1
            var params = t.path.samples(from: s0, to: s0 + L, breaks: t.breaks).map(\.0)
            let n = max(8, Int(ceil(L / 0.25)))
            params += (1..<n).map { s0 + L * Double($0) / Double(n) }
            params = Array(Set(params)).sorted()
            for s in params.dropFirst() {
                let u = min(1, max(0, (s - s0) / L))
                let w = u * u * (3 - 2 * u)  // smoothstep: leaves the wall tangentially
                let p = t.path.point(at: s) + normal(at: s) * (side * allowance * w)
                b.cut(V3(p, max(z, t.tabZ(s))), feed: feed)
            }
        }

        // Countersinks first, while the outline still holds the part.
        var notes: [String] = [], extraWarnings: [String] = []
        if vOut?.countersink == true { (notes, extraWarnings) = try countersinks(op, &b) }

        for (li, job) in jobs.enumerated() {
            try Task.checkCancellation()
            let loops = job.passes.map { p -> (Loop, Double) in (op.direction == .conventional ? p.loop.reversed() : p.loop, p.snap) }
            if !regions(for: op).isEmpty && !warned && loops.contains(where: { l in l.0.points.contains { isForbiddenXY($0, z: zBot, op: op, inflate: R) } }) {
                warned = true
            }
            if loops.count == 1, let lift = tabbed(loops[0].0, snap: loops[0].1).lifts.first {
                // A chamfer with square sections: start and end inside one, where the bit is clear of the part, and let
                // the fades take it down and up: a lap per level, no ramp and no mark where it starts.
                let t = tabbed(loops[0].0, snap: loops[0].1)
                let s0 = (lift.0 + lift.1) / 2
                b.travel(to: V3(t.path.point(at: s0), zTop + 0.5), approachZ: zTop + 1)
                for z in job.levels {
                    for (s, p) in t.path.samples(from: s0, to: s0 + t.P, breaks: t.breaks).dropFirst() {
                        b.cut(V3(p, max(z, t.tabZ(s))))
                    }
                }
            } else if loops.count == 1 {
                // One pass: ramp down continuously, lap after lap.
                let loop = loops[0].0.starting(near: b.pos.xy)
                let t = tabbed(loop, snap: loops[0].1)
                var cursor = 0.0
                var zPrev = zTop
                b.travel(to: V3(loop.points[0], zTop), approachZ: zTop + 1)
                let lapFeed = job.finish ? finishFeed : nil
                for z in job.levels {
                    let dz = zPrev - z
                    let rampLen = min(t.P, dz / tan(ramp))
                    for (s, p) in t.path.samples(from: cursor, to: cursor + rampLen, breaks: t.breaks).dropFirst() {
                        let zr = zPrev - dz * min(1, (s - cursor) / max(rampLen, 1e-9))
                        b.cut(V3(p, max(zr, t.tabZ(s))), feed: lapFeed)
                    }
                    for (s, p) in t.path.samples(from: cursor + rampLen, to: cursor + rampLen + t.P, breaks: t.breaks).dropFirst() {
                        b.cut(V3(p, max(z, t.tabZ(s))), feed: lapFeed)
                    }
                    cursor += rampLen + t.P
                    zPrev = z
                }
                // Finishing: stopping on the finished wall and lifting there leaves a mark. Run on past the end of the
                // last lap while easing off the wall by the allowance, into the slot the roughing left, then lift.
                if job.finish { leadOut(t, from: cursor, z: zPrev, feed: lapFeed) }
            } else {
                // Trench: at each level, the outer passes and then the one at the part. Between passes the tool stays
                // down, crossing at the last level that is cleared all the way across (raised over any tab). The pass at
                // the part cuts only part of the cutter's width, so it runs at the trench's faster feed.
                let ts = loops.map { tabbed($0.0, snap: $0.1) }
                let innerFeed = op.cutting.feed * op.cutoutTrenchSettings.innerFeedFactor
                // Outer passes beyond the stock edge (a small stock margin) cut air: those stretches run at the
                // machine's top feed. A move counts only if the whole cutter stays clear of the stock all along it.
                let airFeed = max(op.cutting.feed, MachineProfile.find(self.job.machineID).maxFeed)
                let sz = placed.stockSize
                func inAir(_ a: V2, _ c: V2) -> Bool {
                    !Self.segmentHitsRect(a, c, min: V2(-R - 0.01, -R - 0.01), max: V2(sz.x + R + 0.01, sz.y + R + 0.01))
                }
                let first = ts[0].path.point(at: ts[0].path.param(nearest: b.pos.xy))
                b.travel(to: V3(first, zTop), approachZ: zTop + 1)
                var cleared = zTop
                for z in job.levels {
                    for (k, t) in ts.enumerated() {
                        let f: Double? = k == ts.count - 1 ? innerFeed : nil
                        let s0 = t.path.param(nearest: b.pos.xy)
                        let p0 = t.path.point(at: s0)
                        let h = max(cleared, t.tabZ(s0))
                        let over = max(h, b.pos.z)
                        if b.pos.z < over { b.cut(V3(b.pos.xy, over)) }
                        if b.pos.xy.dist(p0) > 1e-6 { b.cut(V3(p0, over)) }
                        if over > h { b.cut(V3(p0, h)) }
                        let dz = h - z
                        let rampLen = min(t.P, max(0, dz) / tan(ramp))
                        let outerPass = k < ts.count - 1
                        func feed(to p: V2) -> Double? { outerPass && airFeed > op.cutting.feed && inAir(b.pos.xy, p) ? airFeed : f }
                        for (s, p) in t.path.samples(from: s0, to: s0 + rampLen, breaks: t.breaks).dropFirst() {
                            let zr = h - dz * min(1, (s - s0) / max(rampLen, 1e-9))
                            b.cut(V3(p, max(zr, t.tabZ(s))), feed: feed(to: p))
                        }
                        for (s, p) in t.path.samples(from: s0 + rampLen, to: s0 + rampLen + t.P, breaks: t.breaks).dropFirst() {
                            b.cut(V3(p, max(z, t.tabZ(s))), feed: feed(to: p))
                        }
                    }
                    cleared = z
                }
            }
            b.retract()
            progress?(Double(li + 1) / Double(jobs.count))
        }
        var tp = makeToolpath(op, b)
        tp.moves = simplifyLinear(tp.moves)
        tp.notes += notes
        tp.warnings += extraWarnings
        if let w = restCutoutWarning { tp.warnings.append(w) }
        if vOut != nil { tp.engraveMask = bevelMask(tp) } else if op.partShrink > 0 { tp.engraveMask = shrinkMask(tp, shrink: op.partShrink) }
        if op.kind == .cutout && op.tool.kind == .vBit {
            tp.warnings.append("A cutout keeps a V-bit's centre a full radius off the part, so its point runs outside the outline and the part comes out oversize. Use a V-Bit Outline operation to put the point on the outline.")
        }
        if op.kind == .cutout && Material.named(job.stock.materialID).meltsWhenRubbing && finishing && op.tool.kind != .vBit {
            // Even after speeding up, a thin skin leaves the finishing chip thinner than the roughing passes'. The machine's
            // top feed limits the speed-up; the skin that it covers is where 1 / (2√(ae(1 − ae))) equals the speed-up.
            let k = FeedsCalculator.chipThinning(engagementPercent: allowance / max(0.01, op.tool.diameter) * 100)
            let m = max(1, (finishFeed ?? op.cutting.feed) / op.cutting.feed)
            if k > m * 1.05 || allowance < Self.meltSafeAllowance - 1e-9 {
                let ae = (1 - (max(0, 1 - 1 / (m * m))).squareRoot()) / 2
                let need = max(Self.meltSafeAllowance, (op.tool.diameter * ae * 10).rounded(.up) / 10)
                tp.warnings.append(String(format: "Risk of melting: a %.2f mm finishing skin makes a chip only %.0f%% as thick as the roughing passes', even at %.0f mm/min, so the bit rubs and heats the edge. Leave about %.1f mm for the finishing pass, or lower the spindle speed.", allowance, 100 * m / k, finishFeed ?? op.cutting.feed, need))
            }
        }
        if let v = vOut, v.mode == .bevel {
            let depth = stockTop - (chamfer ? zBot : 0)  // the bevel meets the outline at the stock bottom
            tp.notes.append(String(format: "Bevel %.1f° from vertical, %.2f mm wide at the top.", op.tool.vAngle / 2, depth * op.tool.vHalfTan))
        } else if let v = vOut {
            tp.notes.append(String(format: "Chamfer %.2f mm wide and %.2f mm deep.", v.chamferWidth, stockTop - zBot))
        }
        if let f = finishFeed {
            tp.notes.append(String(format: "Finishing pass at %.0f mm/min (×%.2f): it cuts only %.2f mm of the bit's width, so it goes faster to keep the chip thick enough not to melt %@.", f, f / op.cutting.feed, allowance, Material.named(job.stock.materialID).name))
        }
        if warned { tp.warnings.append("Cutout passes through a keep-out region; keep-outs are not applied to cutouts.") }
        if noRoom > 0 {
            tp.warnings.append(noRoom == 1 ? "One outline has no room for the trench (a small hole, or too near the stock edge); it is cut as a plain slot."
                               : "\(noRoom) outlines have no room for the trench (small holes, or too near the stock edge); they are cut as plain slots.")
        }
        return tp
    }

    /// True when the segment a–c touches the rectangle [min, max] (Liang–Barsky clipping).
    static func segmentHitsRect(_ a: V2, _ c: V2, min lo: V2, max hi: V2) -> Bool {
        var t0 = 0.0, t1 = 1.0
        let d = c - a
        for (p, q) in [(-d.x, a.x - lo.x), (d.x, hi.x - a.x), (-d.y, a.y - lo.y), (d.y, hi.y - a.y)] {
            if abs(p) < 1e-12 {
                if q < 0 { return false }
            } else {
                let r = q / p
                if p < 0 { t0 = Swift.max(t0, r) } else { t1 = Swift.min(t1, r) }
                if t0 > t1 { return false }
            }
        }
        return true
    }

    /// Lowest Z a cutout cuts to: through the stock by `throughDepth`, unless a depth limit or the Z stock to leave
    /// (a hogging bit stopping above the stock bottom so the finishing bit cuts the part free) stops it higher.
    public func cutoutBottom(_ op: Operation) -> Double {
        var z = max(-op.throughDepth, depthFloor(op) ?? -.infinity)
        if op.stockToLeaveZ.isFinite && op.stockToLeaveZ > 0 { z = max(z, op.stockToLeaveZ) }
        if op.bevelsCutEdge {
            // A chamfer stops at its depth; a bevel with square sections runs down the straight-bit cutout's wall to the
            // stock bottom (that cutout already cut through, so going deeper would only leave a step at the bottom edge).
            z = op.vOutlineSettings.mode == .chamfer
                ? max(z, stockTop - max(0.01, op.vOutlineSettings.chamferWidth) / op.tool.vHalfTan)
                : max(0, depthFloor(op) ?? 0)
            // An onion skin holding the part: the point stays above it (the cone only widens upwards).
            if let h = holdingCutout(op), h.onionSkin.enabled { z = max(z, max(0.05, h.onionSkin.thickness) + 0.05) }
            return z
        }
        if op.kind.cutsProfile && op.onionSkin.enabled { z = max(z, max(0.05, op.onionSkin.thickness)) }
        return z
    }

    /// The cutout that holds the part while a chamfer runs: the last enabled flat-cut profile before it on its side.
    func holdingCutout(_ op: Operation) -> Operation? {
        guard let i = job.operations.firstIndex(where: { $0.id == op.id }) else { return nil }
        return job.operations[..<i].last { h in
            h.enabled && h.machiningSide == op.machiningSide && h.kind.cutsProfile
                && !h.bevelsCutEdge
        }
    }

    /// Merge collinear consecutive feed moves.
    func simplifyLinear(_ moves: [Move]) -> [Move] {
        var out: [Move] = []
        var i = 0
        while i < moves.count {
            let m = moves[i]
            guard m.kind == .feed else { out.append(m); i += 1; continue }
            var run = [out.last?.to ?? m.to, m.to]
            var j = i + 1
            while j < moves.count, moves[j].kind == .feed, moves[j].feed == m.feed { run.append(moves[j].to); j += 1 }
            let s = Polyline.simplify(run, tolerance: 0.002)
            for p in s.dropFirst() { out.append(Move(.feed, p, feed: m.feed)) }
            i = j
        }
        return out
    }
}

extension CAMContext {
    /// Cells a shrunk cutout cuts away from the model on purpose, for `StockSimulator.analyze(engraved:)`: those the
    /// cutter sweeps that lie no deeper inside the outline than the shrink (plus a cell for the grid). A cut any deeper
    /// still counts as a gouge.
    func shrinkMask(_ tp: Toolpath, shrink: Double) -> Grid2D {
        var m = bevelMask(tp)
        let h = heights
        let depth = DistanceTransform.distance(width: h.width, height: h.height, res: h.res) { h.data[$0] <= Grid2D.none / 2 }
        let band = Float(shrink + 1.5 * h.res)
        for i in m.data.indices where m.data[i] > 0.5 && depth[i] > band { m.data[i] = 0 }
        return m
    }

    /// Cells a V-Bit Outline's cone sweeps, for `StockSimulator.analyze(engraved:)`: the bevel and countersinks cut into the
    /// model's vertical walls on purpose, so the simulation shouldn't call them gouges. (The tests check the cone itself.)
    func bevelMask(_ tp: Toolpath) -> Grid2D {
        var m = Grid2D(like: heights, data: [Float](repeating: 0, count: heights.data.count))
        let res = m.res, top = stockTop
        func stamp(_ c: V2, _ r: Double) {
            let lo = m.cellCoord(c - V2(r, r)), hi = m.cellCoord(c + V2(r, r))
            let x0 = max(0, Int(lo.x.rounded(.down))), x1 = min(m.width - 1, Int(hi.x.rounded(.up)))
            let y0 = max(0, Int(lo.y.rounded(.down))), y1 = min(m.height - 1, Int(hi.y.rounded(.up)))
            guard x0 <= x1, y0 <= y1 else { return }
            for y in y0...y1 { for x in x0...x1 where { let d = m.world(x, y) - c; return d.x * d.x + d.y * d.y <= r * r }() { m[x, y] = 1 } }
        }
        var prev: V3?
        for mv in tp.moves {
            defer { prev = mv.to }
            guard mv.kind != .rapid, let a = prev else { continue }
            let b = mv.to
            let len = hypot(b.x - a.x, b.y - a.y)
            let n = max(1, Int((len / (res * 0.5)).rounded(.up)))
            for i in 0...n {
                let t = Double(i) / Double(n)
                let z = a.z + (b.z - a.z) * t
                guard z < top else { continue }
                stamp(V2(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t), tp.tool.cuttingRadius(depth: top - z) + res)
            }
        }
        return m
    }
}
