import Foundation
import Testing
import simd
@testable import CAMCore

/// Auto Plan picks the bits for the part from the library, adds smaller ones only where needed, and orders the
/// result for the fewest bit changes.
@Suite struct AutoPlanTests {
    let lib = ToolLibrary.starter
    let hardwood = Material.named("hardwood")

    func context(_ mesh: Mesh, extraTop: Double = 2) -> CAMContext {
        var job = Job()
        job.quality = .draft
        job.stock.extraTop = extraTop
        return CAMContext(raw: mesh, job: job)
    }

    func run(_ plan: AutoPlan, _ mesh: Mesh) throws -> (CAMContext, [Toolpath]) {
        var job = context(mesh).job
        job.operations = plan.operations
        let ctx = CAMContext(raw: mesh, job: job)
        return (ctx, try plan.operations.filter(\.enabled).map { try ctx.generate($0) })
    }

    func simulate(_ tps: [Toolpath], _ ctx: CAMContext) -> StockSimulator.Analysis {
        var sim = StockSimulator(stockSize: ctx.placed.stockSize, resolution: 0.25)
        sim.run(tps)
        return sim.analyze(model: ctx.placed, tolerance: 0.1)
    }

    /// The neck blank with a 5 mm truss-rod slot: the biggest flat clears it, a 1/8" bit follows only for the slot,
    /// and between them they leave the slot clean without gouging anything.
    @Test func theSlotGetsASmallerBit() throws {
        let mesh = AreaOperationTests.slottedBoard()
        let plan = context(mesh).autoPlan(library: lib, material: hardwood)
        let clearing = try #require(plan.operations.first { $0.kind == .pocket && $0.restFrom == nil })
        let biggest = lib.tools.filter { $0.kind == .flat }.map(\.diameter).max()!
        #expect(clearing.tool.diameter == biggest)
        let rest = try #require(plan.operations.first { $0.kind == .pocket && $0.restFromOp == clearing.id })
        #expect(rest.tool.diameter < 5, "rest bit Ø\(rest.tool.diameter)")
        #expect(plan.reasons[rest.id]?.contains("can't reach") == true)
        // The cutout comes last, and each bit's work is together.
        #expect(plan.operations.last?.kind == .cutout)
        #expect(plan.toolChanges == plan.bits.count - 1, "\(plan.operations.map { "\($0.name) T\($0.tool.number)" })")

        let (ctx, tps) = try run(plan, mesh)
        let a = simulate(tps, ctx)
        #expect(a.gougeCells == 0, "max gouge \(a.maxGouge)")
        let s = AreaOperationTests()
        #expect(s.leftInSlot(a, ctx) < 0.5, "slot left \(s.leftInSlot(a, ctx)) mm")
    }

    /// A plain board with nothing narrow: no rest pass.
    @Test func noSmallBitWhenNothingNeedsIt() {
        let mesh = FinishDirectionTests.heightSolid(w: 100, d: 60, step: 1) { x, y in
            x > 20 && x < 80 && y > 15 && y < 45 ? 12 : 20
        }
        let plan = context(mesh).autoPlan(library: lib, material: hardwood)
        #expect(!plan.operations.contains { $0.restFromOp != nil && $0.kind == .pocket })
    }

    /// Without a bit small enough, the plan says so rather than leaving the slot without a word.
    @Test func saysWhatItCantReach() {
        var big = ToolLibrary(tools: lib.tools.filter { $0.kind != .flat || $0.diameter >= 6 })
        big.tools.removeAll { $0.kind == .roughing }
        let plan = context(AreaOperationTests.slottedBoard()).autoPlan(library: big, material: hardwood)
        #expect(!plan.operations.contains { $0.restFromOp != nil && $0.kind == .pocket })
        #expect(plan.notes.contains { $0.contains("narrower than the smallest bit") }, "\(plan.notes)")
    }

    /// A carved top with a cove tighter than the big ball nose: a smaller ball follows it.
    @Test func tightCurvesGetASmallerBall() throws {
        let mesh = FinishDirectionTests.heightSolid(w: 80, d: 40) { x, y in
            let r = 2.5, dx = abs(x - 40)
            let dome = 20 - 0.002 * ((x - 40) * (x - 40) + (y - 20) * (y - 20))
            return dx >= r ? dome : min(dome, dome + 1 - (r * r - dx * dx).squareRoot())
        }
        let plan = context(mesh).autoPlan(library: lib, material: hardwood)
        let fin = try #require(plan.operations.first { $0.kind == .parallelFinish && $0.restFrom == nil })
        let rest = try #require(plan.operations.first { $0.kind == .parallelFinish && $0.restFromOp == fin.id })
        #expect(rest.tool.diameter < fin.tool.diameter)
        #expect(rest.tool.kind == .ball)
        // One rest roughing at most, and no complaint about curves a flat can't reach.
        #expect(plan.operations.filter { $0.kind == .roughing && $0.restFrom != nil }.count <= 1)
        #expect(plan.notes.isEmpty, "\(plan.notes)")
    }

    /// With only some of the library's bits ticked (the app's bit list before planning), the plan uses only those.
    @Test func usesOnlyTheTickedBits() throws {
        let ticked = Set(lib.tools.filter { ($0.kind == .flat && $0.diameter < 6.2) || $0.number == 7 }.map(\.id))
        let plan = context(AreaOperationTests.slottedBoard())
            .autoPlan(library: ToolLibrary(tools: lib.tools.filter { ticked.contains($0.id) }), material: hardwood)
        #expect(!plan.operations.isEmpty)
        #expect(plan.operations.allSatisfy { ticked.contains($0.tool.id) }, "\(plan.operations.map { "\($0.name) T\($0.tool.number)" })")
    }

    /// A pocket around a raised block with a 1.2 mm slot in it, like the inside of a raised letter: a 4 mm bit
    /// clears the pocket and can't enter the slot. Planned with the stock flush with the top, like a keyring.
    static func letterBlock() -> Mesh {
        FinishDirectionTests.heightSolid(w: 80, d: 60, step: 0.25) { x, y in
            if x >= 19.5 && x <= 20.75 && y >= 12 && y <= 18 { return 18.5 }
            return x >= 12 && x <= 28 && y >= 10 && y <= 20 ? 20 : 18.5
        }
    }
    func flat(_ n: Int, _ d: Double, stickout: Double = 12) -> Tool {
        Tool(number: n, name: "\(d) mm", kind: .flat, diameter: d, fluteLength: stickout - 2, stickout: stickout,
             defaults: lib.tools[0].defaults)
    }

    /// A ticked bit under 1.5 mm is used for the rest pass where it's the only one that fits.
    @Test func aSmallTickedBitTakesTheRest() throws {
        let four = flat(1, 4), small = flat(2, 0.9)
        let plan = context(Self.letterBlock(), extraTop: 0).autoPlan(library: ToolLibrary(tools: [four, small]), material: hardwood)
        let rest = try #require(plan.operations.first { $0.kind == .pocket && $0.restFromOp != nil })
        #expect(rest.tool.id == small.id)
        #expect(plan.optional.isEmpty)
    }

    /// A smaller bit that wasn't ticked is offered as an optional pass, not used, and goes in after the pass it
    /// follows when chosen.
    @Test func anUntickedSmallerBitIsOptional() throws {
        let four = flat(1, 4), small = flat(2, 0.9)
        let plan = context(Self.letterBlock(), extraTop: 0).autoPlan(library: ToolLibrary(tools: [four]), material: hardwood, extras: [small])
        #expect(!plan.operations.contains { $0.tool.id == small.id })
        let o = try #require(plan.optional.first)
        #expect(o.operation.tool.id == small.id)
        let ops = plan.operations(including: [o.id])
        let i = try #require(ops.firstIndex { $0.id == o.id })
        #expect(ops[i - 1].id == o.after)
        #expect(plan.operations(including: []).count == plan.operations.count)
    }

    /// A ticked bit that would help but is set too short in the library is not used by itself: it's offered as an
    /// optional pass with the collet warning, and including it acknowledges that warning for that operation only.
    @Test func aTooShortBitIsOfferedWithItsColletWarning() throws {
        let four = flat(1, 4), stubby = flat(2, 0.9, stickout: 3)
        let mesh = Self.letterBlock()
        let plan = context(mesh, extraTop: 0).autoPlan(library: ToolLibrary(tools: [four, stubby]), material: hardwood)
        #expect(!plan.operations.contains { $0.tool.id == stubby.id })
        let o = try #require(plan.optional.first { $0.operation.tool.id == stubby.id }, "\(plan.notes)")
        #expect(o.colletWarning?.contains("3 mm out of the collet") == true)
        #expect(o.operation.acceptsColletClearance)
        #expect(!plan.notes.contains { $0.contains("out of the collet") }, "\(plan.notes)")
        #expect(!plan.operations.contains { $0.acceptsColletClearance })

        // Included: no collet warning on its toolpath, a note that it was acknowledged instead, and no gouges.
        let ops = plan.operations(including: [o.id])
        var job = context(mesh, extraTop: 0).job
        job.operations = ops
        let ctx = CAMContext(raw: mesh, job: job)
        let tps = try ops.filter(\.enabled).map { try ctx.generate($0) }
        let tp = try #require(tps.first { $0.id == o.id })
        #expect(!tp.moves.isEmpty)
        #expect(!tp.warnings.contains(where: CAMContext.isColletWarning), "\(tp.warnings)")
        #expect(tp.notes.contains { $0.hasPrefix("Acknowledged:") })
        #expect(simulate(tps, ctx).gougeCells == 0)
    }
}
