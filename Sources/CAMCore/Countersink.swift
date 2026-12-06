import Foundation
import simd

extension CAMContext {
    /// Finishing skins thinner than this rub rather than cut in plastics that melt (mm).
    static let meltSafeAllowance = 0.3

    /// Countersinks each round through-hole a V-bit outline is set to (`countersinkHoles`): a cone of the countersink's
    /// angle, `headDiameter` across at the hole's rim, cut with the operation's V-bit. Returns notes for the toolpath.
    ///
    /// A bit of the same angle plunges once at the centre. A narrower bit can't: its point traces the cone instead, level by
    /// level, clearing the inside with circles from the centre out. Its flanks are steeper than the cone, so they stay
    /// inside it. Either way the point may go below the stock bottom into the spoilboard, but no further than
    /// `maxIntoSpoilboard`; below that the cone isn't needed, because it is inside the screw hole.
    func countersinks(_ op: Operation, _ b: inout PathBuilder) throws -> (notes: [String], warnings: [String]) {
        let v = op.vOutlineSettings
        let holes = countersinkHoles(op)
        guard !holes.isEmpty else {
            return ([], [String(format: "Countersinks are on, but the part has no round through-holes up to %g mm across.", v.countersinkMaxHole)])
        }
        let t = op.tool
        let tanB = t.vHalfTan
        let tanC = tan(min(170, max(10, v.countersinkAngle)) / 2 * .pi / 180)
        guard tanB <= tanC + 1e-3 else {
            throw CAMError.invalidSettings(String(format: "%@: a %g° bit can't cut a %g° countersink; it needs a bit of %g° or less.",
                                                  op.name, t.vAngle, v.countersinkAngle, v.countersinkAngle))
        }
        let tipR = max(0, t.tipDiameter / 2)
        let headR = max(0.1, v.headDiameter / 2)
        let zMin = -max(0, v.maxIntoSpoilboard)
        let matching = abs(tanB - tanC) < 1e-3
        var notes: [String] = []
        var warnings: [String] = []
        var skipped = 0
        var widestBottom = 0.0
        for h in holes.sorted(by: { ($0.center.y, $0.center.x) < ($1.center.y, $1.center.x) }) {
            try Task.checkCancellation()
            guard headR > h.diameter / 2 + 0.05 else {
                skipped += 1
                notes.append(String(format: "The %.1f mm hole at X%.1f Y%.1f is as wide as the countersink head; it is left alone.", h.diameter, h.center.x, h.center.y))
                continue
            }
            let rim = h.rimZ
            // Centre-path radius when the point is at z: the point's edge on the cone.
            func rho(_ z: Double) -> Double { headR - (rim - z) * tanC - tipR }
            let zApex = rim - (headR - tipR) / tanC
            let zEnd = max(zApex, zMin)
            // A cone deeper than the sheet comes out of the bottom wider than the hole. Where it would need the point
            // further into the spoilboard than allowed, it is traced down to the limit instead of plunged, so the part of it
            // inside the sheet is still complete.
            let bottomD = 2 * (headR - rim * tanC)
            if bottomD > h.diameter + 0.05 { widestBottom = max(widestBottom, bottomD) }
            b.travel(to: V3(h.center, rim), approachZ: rim + 1)
            if matching && zApex >= zMin - 1e-9 {
                b.cut(V3(h.center, zApex))
                b.retract()
                continue
            }
            let dz = max(0.02, min(0.15, op.cutting.stepdown))
            let n = max(1, Int(ceil((rim - zEnd) / dz - 1e-9)))
            for k in 1...n {
                let z = rim - (rim - zEnd) * Double(k) / Double(n)
                let r = max(0, rho(z))
                // Ridges between circles no taller than the step down.
                let step = max(0.05, 1.8 * (tipR + dz * tanB))
                var radii: [Double] = []
                var q = r
                while q > 1e-6 { radii.append(q); q -= step }
                b.cut(V3(h.center, b.pos.z))
                b.cut(V3(h.center, z))
                for q in radii.reversed() {
                    let segs = max(24, Int(ceil(2 * .pi * q / 0.2)))
                    let start = h.center + V2(q, 0)
                    b.cut(V3(start, z))
                    for i in 1...segs {
                        let a = 2 * .pi * Double(i) / Double(segs)
                        // Climb (clockwise from above) unless conventional.
                        let s = op.direction == .climb ? -a : a
                        b.cut(V3(h.center + V2(cos(s), sin(s)) * q, z))
                    }
                }
            }
            b.retract()
        }
        let sunk = holes.count - skipped
        if widestBottom > 0 {
            warnings.append(String(format: "The countersink is deeper than the sheet, so the screw holes come out up to %.2f mm across at the bottom. Use a smaller head diameter or thicker material if that is too loose.", widestBottom))
        }
        if sunk > 0 {
            notes.insert(String(format: "Countersinks %d screw hole%@, %g mm across at %g°.", sunk, sunk == 1 ? "" : "s",
                                v.headDiameter, v.countersinkAngle), at: 0)
            // Bored by a drill, or by a cutout whose bit fits in the hole.
            let d = holes.map(\.diameter).min() ?? 0
            let drilled = job.operations.contains {
                $0.enabled && $0.machiningSide == side
                    && ($0.kind == .drill || ($0.kind == .cutout && $0.edges != .outline && $0.tool.diameter < d - 0.1))
            }
            if !drilled { notes.append("No Drill operation bores the screw holes: the countersinks make only the cone.") }
        }
        return (notes, warnings)
    }
}
