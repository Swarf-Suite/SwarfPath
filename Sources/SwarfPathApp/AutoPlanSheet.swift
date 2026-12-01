import CAMCore
import SwiftUI

/// The plan Auto Plan worked out, bit by bit in the order they're fitted, with why each bit was chosen. Nothing
/// changes until "Use This Plan".
struct AutoPlanSheet: View {
    @ObservedObject var model: ProjectModel
    let proposal: ProjectModel.AutoPlanProposal
    @Environment(\.dismiss) private var dismiss
    /// Optional passes the user has chosen to include.
    @State private var included = Set<UUID>()

    /// Consecutive operations on the same bit: one G-code file each.
    var runs: [(tool: Tool, ops: [CAMCore.Operation])] {
        var out: [(tool: Tool, ops: [CAMCore.Operation])] = []
        for op in (proposal.areaID != nil ? proposal.plan.operations : proposal.operations) where op.enabled {
            if let last = out.last, last.tool.id == op.tool.id { out[out.count - 1].ops.append(op) } else { out.append((op.tool, [op])) }
        }
        return out
    }

    var body: some View {
        let changes = JobTemplates.toolChanges(proposal.areaID != nil ? proposal.plan.operations : proposal.operations)
        VStack(alignment: .leading, spacing: 12) {
            Text(proposal.areaName.map { "Auto Plan for \($0)" } ?? "Auto Plan").font(.headline)
            if let name = proposal.areaName {
                Text("Only the features inside \(name), with every operation limited to it. The rest of the job is kept as it is.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text("\(runs.count) bit\(runs.count == 1 ? "" : "s") · \(changes) bit change\(changes == 1 ? "" : "s") · about \(duration(proposal.seconds))")
                .font(.title3.weight(.semibold))
            Text("Each bit is its own G-code file. SwarfGRBL runs them in order and stops between them to change the bit and re-probe Z.")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(runs.enumerated()), id: \.offset) { i, run in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Bit \(i + 1): T\(run.tool.number) \(run.tool.name)").font(.body.weight(.semibold))
                            ForEach(run.ops) { op in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Image(systemName: op.kind.symbol).frame(width: 16)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(op.name + (op.areaID != nil && proposal.areaID == nil ? " (its area)" : ""))
                                        if let why = proposal.plan.reasons[op.id] {
                                            Text(why).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
                    }
                    ForEach(proposal.plan.notes, id: \.self) { n in
                        Label(n, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                    }
                    if !proposal.plan.optional.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Optional: closer to the model").font(.body.weight(.semibold))
                            ForEach(proposal.plan.optional) { o in
                                Toggle(isOn: Binding(get: { included.contains(o.id) },
                                                     set: { if $0 { included.insert(o.id) } else { included.remove(o.id) } })) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text("\(o.operation.name) with T\(o.operation.tool.number) \(o.operation.tool.name)")
                                        Text(o.reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                        if let w = o.colletWarning {
                                            Label("Collet clearance: " + w, systemImage: "exclamationmark.triangle.fill")
                                                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                }
                                .toggleStyle(.checkbox)
                            }
                            Text("Not counted in the bits, bit changes or time above. Each one adds a bit change. Ticking a pass with a collet warning acknowledges it; untick it later in the operation if you change your mind.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: [4])))
                    }
                }
            }
            .frame(maxHeight: 420)
            if let name = proposal.areaName, proposal.replacing > 0 {
                Text("Replaces the \(proposal.replacing) operation\(proposal.replacing == 1 ? "" : "s") already in \(name) (undo with ⌘Z).")
                    .font(.caption).foregroundStyle(.secondary)
            } else if proposal.areaID == nil, proposal.replacing > 0 || proposal.areaOps > 0 {
                Text([proposal.replacing > 0 ? "Replaces the \(proposal.replacing) operation\(proposal.replacing == 1 ? "" : "s") in the job (undo with ⌘Z)." : nil,
                      proposal.areaOps > 0 ? "Keeps the \(proposal.areaOps) operation\(proposal.areaOps == 1 ? "" : "s") in areas." : nil]
                    .compactMap { $0 }.joined(separator: " "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Use This Plan") {
                    let p = proposal, chosen = included
                    dismiss()
                    model.applyAutoPlan(p, including: chosen)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 540)
    }

    func duration(_ s: Double) -> String {
        let m = Int((s / 60).rounded())
        return m >= 60 ? "\(m / 60) h \(m % 60) min" : "\(max(1, m)) min"
    }
}

/// The library's bits with a checkbox each, grouped by kind: the ones Auto Plan may choose from. Every bit offered is
/// tried (rest passes and finishing simulate the candidates one by one), so a big library plans faster with fewer
/// ticked. The choice is remembered (`ProjectModel.autoPlanSkippedBits`).
struct AutoPlanBitList: View {
    @ObservedObject var tools = ToolLibraryStore.shared
    @Binding var chosen: Set<UUID>

    /// The ticked bits from the library, as last left: everything except the bits unticked last time.
    static func initialChoice() -> Set<UUID> {
        let skipped = ProjectModel.autoPlanSkippedBits
        return Set(ToolLibraryStore.shared.tools.map(\.id).filter { !skipped.contains($0) })
    }
    /// Remembers what's unticked for next time.
    static func remember(_ chosen: Set<UUID>) {
        ProjectModel.autoPlanSkippedBits = Set(ToolLibraryStore.shared.tools.map(\.id).filter { !chosen.contains($0) })
    }
    /// Why the choice can't be planned with, nil when it can.
    static func problem(_ chosen: Set<UUID>) -> String? {
        let picked = ToolLibraryStore.shared.tools.filter { chosen.contains($0.id) }
        if picked.isEmpty { return "Tick at least one bit." }
        if !picked.contains(where: { $0.kind == .flat }) { return "Tick at least one flat end mill: clearing and the cutout need one." }
        return nil
    }

    var groups: [(kind: ToolKind, tools: [Tool])] {
        ToolKind.allCases.compactMap { k in
            let ts = tools.tools.filter { $0.kind == k }.sorted { ($0.diameter, $0.number) > ($1.diameter, $1.number) }
            return ts.isEmpty ? nil : (k, ts)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Bits to choose from").font(.subheadline.weight(.semibold))
                Text("\(chosen.intersection(tools.tools.map(\.id)).count) of \(tools.tools.count)").foregroundStyle(.secondary)
                Spacer()
                Button("All") { chosen = Set(tools.tools.map(\.id)) }
                Button("None") { chosen = [] }
            }
            .controlSize(.small)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(groups, id: \.kind) { g in
                        VStack(alignment: .leading, spacing: 2) {
                            Toggle(isOn: Binding(
                                get: { g.tools.allSatisfy { chosen.contains($0.id) } },
                                set: { on in for t in g.tools { if on { chosen.insert(t.id) } else { chosen.remove(t.id) } } }
                            )) {
                                Text(g.kind.displayName).font(.callout.weight(.medium))
                            }
                            ForEach(g.tools) { t in
                                Toggle(isOn: Binding(
                                    get: { chosen.contains(t.id) },
                                    set: { if $0 { chosen.insert(t.id) } else { chosen.remove(t.id) } }
                                )) {
                                    HStack(spacing: 6) {
                                        Text("T\(t.number) \(t.name)")
                                        Spacer(minLength: 8)
                                        Text(String(format: "Ø%g mm", t.diameter)).monospacedDigit().foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.leading, 18)
                                .help(t.kind != .drill && t.diameter > CAMContext.autoPlanMaxDiameter
                                      ? "Auto Plan doesn't clear or finish with bits over \(String(format: "%g", CAMContext.autoPlanMaxDiameter)) mm." : "")
                            }
                        }
                    }
                }
                .toggleStyle(.checkbox)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            .frame(minHeight: 120, maxHeight: 320)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
            Text("Auto Plan tries every ticked bit to find the best ones, so ticking only the bits you'd use for this job makes it much faster.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Before Auto Plan runs: which of the library's bits it may use.
struct AutoPlanBitsSheet: View {
    @ObservedObject var model: ProjectModel
    let request: ProjectModel.AutoPlanBitsRequest
    @Environment(\.dismiss) private var dismiss
    @State private var chosen = AutoPlanBitList.initialChoice()

    var body: some View {
        let areaName = request.area.flatMap { id in model.job.regions.first { $0.id == id }?.name }
        VStack(alignment: .leading, spacing: 12) {
            Text(areaName.map { "Auto Plan for \($0)" } ?? "Auto Plan").font(.headline)
            AutoPlanBitList(chosen: $chosen)
            if let p = AutoPlanBitList.problem(chosen) {
                Label(p, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Plan") {
                    AutoPlanBitList.remember(chosen)
                    let area = request.area, bits = chosen
                    dismiss()
                    model.runAutoPlan(area: area, bits: bits)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(AutoPlanBitList.problem(chosen) != nil || model.autoPlanning)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// Shown over the viewport while Auto Plan works: what it's doing, how long it has taken, and a way out.
struct AutoPlanProgressPanel: View {
    let status: ProjectModel.AutoPlanStatus
    let cancel: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ProgressView().controlSize(.small).padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("Auto Plan is working").font(.body.weight(.semibold))
                    TimelineView(.periodic(from: status.started, by: 1)) { ctx in
                        Text(elapsed(ctx.date.timeIntervalSince(status.started))).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                Text(status.step).font(.callout).fixedSize(horizontal: false, vertical: true)
                Text(hint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("Cancel", action: cancel)
        }
        .padding(14)
        .frame(maxWidth: 560)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.25)))
        .shadow(radius: 6, y: 2)
    }

    var hint: String {
        if let d = status.smallestBit, d < 2 {
            return String(format: "With a Ø%g mm bit this can take several minutes: small bits cut thin layers, and each one is checked against the model. You'll see the plan before anything changes.", d)
        }
        return "This can take a minute or two on a detailed model. You'll see the plan before anything changes."
    }

    func elapsed(_ s: Double) -> String {
        let t = Int(s)
        return t < 60 ? "\(t) s" : "\(t / 60) min \(t % 60) s"
    }
}
