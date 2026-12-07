import CAMCore
import MetalKit
import SwiftUI

/// MTKView subclass that turns mouse / trackpad input into camera moves and picking.
final class ViewportMTKView: MTKView {
    var renderer: Renderer?
    weak var model: ProjectModel?
    private var dragStart: NSPoint?
    private var rectStart: V2?
    private var rectEnd: V2?
    private var lastHoverTri: Int?
    private var didDrag = false
    private var movingRegion: Region?
    private var moveStart: V2?
    private var moveDelta = V2.zero

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    /// A ring with a centre dot, hot spot in the middle: shown over the stock in the modes that pick a point by clicking.
    static let pickCursor: NSCursor = {
        let s: CGFloat = 25
        let img = NSImage(size: NSSize(width: s, height: s), flipped: false) { _ in
            let ring = NSBezierPath(ovalIn: NSRect(x: 3, y: 3, width: s - 6, height: s - 6))
            let dot = NSBezierPath(ovalIn: NSRect(x: s / 2 - 1.5, y: s / 2 - 1.5, width: 3, height: 3))
            NSColor.black.withAlphaComponent(0.8).setStroke(); ring.lineWidth = 4; ring.stroke()
            NSColor.white.setStroke(); ring.lineWidth = 2; ring.stroke()
            NSColor.black.setStroke(); dot.lineWidth = 1; dot.stroke()
            NSColor.white.setFill(); dot.fill()
            return true
        }
        return NSCursor(image: img, hotSpot: NSPoint(x: s / 2, y: s / 2))
    }()

    /// The pick cursor while a click-to-pick mode is on and the pointer is over the stock; the arrow otherwise.
    private func updateCursor(_ e: NSEvent) {
        guard let model, let placed = model.placed,
              [.placeTab, .pickEdges, .markSquare, .placeDowel].contains(model.mode),
              let p = planeHit(e, z: placed.stockTop),
              p.x >= 0, p.y >= 0, p.x <= placed.stockSize.x, p.y <= placed.stockSize.y
        else { NSCursor.arrow.set(); return }
        Self.pickCursor.set()
    }

    override func cursorUpdate(with e: NSEvent) { updateCursor(e) }

    private func ndc(_ e: NSEvent) -> SIMD2<Float> {
        let p = convert(e.locationInWindow, from: nil)
        return SIMD2(Float(p.x / bounds.width) * 2 - 1, Float(p.y / bounds.height) * 2 - 1)
    }

    /// Nil when there is no renderer (Metal unavailable) or the view has no size yet.
    private func ray(_ e: NSEvent) -> (SIMD3<Float>, SIMD3<Float>)? {
        guard let renderer, bounds.width > 0, bounds.height > 0 else { return nil }
        return renderer.camera.ray(ndc: ndc(e), aspect: Float(bounds.width / max(1, bounds.height)))
    }

    private var ortho: Bool { renderer?.camera.ortho ?? false }

    private func planeHit(_ e: NSEvent, z: Double) -> V2? {
        guard let (o, d) = ray(e), abs(d.z) > 1e-6 else { return nil }
        let t = (Float(z) - o.z) / d.z
        guard t > 0 || ortho else { return nil }
        let p = o + d * t
        return V2(Double(p.x), Double(p.y))
    }

    private func pickTriangle(_ e: NSEvent) -> Int? {
        guard let placed = model?.placed, let (o, d) = ray(e) else { return nil }
        return placed.mesh.raycast(origin: V3(Double(o.x), Double(o.y), Double(o.z)), direction: V3(Double(d.x), Double(d.y), Double(d.z)))?.index
    }

    /// Nearest region box under the cursor (boxes as drawn: from just below the bed to above the stock).
    private func pickRegion(_ e: NSEvent) -> Region? {
        guard let model, let top = model.placed?.stockTop, let (o, d) = ray(e) else { return nil }
        var best: (Region, Float)? = nil
        for r in model.job.regions where r.enabled {
            let zTop = Float(r.kind == .keepOut && !r.isArea ? (r.protectBelowZ ?? top + 2) : top + 2)
            let lo = SIMD3<Float>(Float(r.min.x), Float(r.min.y), -0.5), hi = SIMD3<Float>(Float(r.max.x), Float(r.max.y), zTop)
            var t0: Float = -.greatestFiniteMagnitude, t1: Float = .greatestFiniteMagnitude
            var hit = true
            for k in 0..<3 {
                if abs(d[k]) < 1e-9 {
                    if o[k] < lo[k] || o[k] > hi[k] { hit = false; break }
                } else {
                    var a = (lo[k] - o[k]) / d[k], b = (hi[k] - o[k]) / d[k]
                    if a > b { swap(&a, &b) }
                    t0 = max(t0, a); t1 = min(t1, b)
                }
            }
            guard hit, t0 <= t1, t1 > 0 || ortho else { continue }
            if best == nil || t0 < best!.1 { best = (r, t0) }
        }
        return best?.0
    }

    // MARK: Mouse

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        dragStart = convert(e.locationInWindow, from: nil)
        didDrag = false
        movingRegion = nil
        guard let model else { return }
        if model.mode.drawsBox, let top = model.placed?.stockTop, let p = planeHit(e, z: top) {
            rectStart = p; rectEnd = p
        }
        // Dragging an already-selected box moves it; anywhere else the drag orbits as usual.
        if model.mode == .orbit, !model.simMode, let sel = model.selectedRegionID, let top = model.placed?.stockTop,
           let r = pickRegion(e), r.id == sel, let p = planeHit(e, z: top) {
            movingRegion = r; moveStart = p; moveDelta = .zero
        }
    }

    override func mouseDragged(with e: NSEvent) {
        didDrag = true
        guard let model else { return }
        if let r = movingRegion, let start = moveStart, let top = model.placed?.stockTop {
            if let p = planeHit(e, z: top) { moveDelta = p - start }
            renderer?.setOverlay(rect: (r.min + moveDelta, r.max + moveDelta), z: top, tool: nil)
            needsDisplay = true
            return
        }
        if model.mode.drawsBox, rectStart != nil, let top = model.placed?.stockTop {
            if let p = planeHit(e, z: top) { rectEnd = p }
            renderer?.setOverlay(rect: (rectStart!, rectEnd!), z: top, tool: nil)
            needsDisplay = true
            return
        }
        if e.modifierFlags.contains(.option) || e.modifierFlags.contains(.shift) {
            pan(dx: e.deltaX, dy: e.deltaY)
        } else {
            orbit(dx: e.deltaX, dy: e.deltaY)
        }
    }

    override func mouseUp(with e: NSEvent) {
        defer { dragStart = nil }
        guard let model else { return }
        if let r = movingRegion {
            movingRegion = nil
            renderer?.setOverlay(rect: nil, z: 0, tool: nil)
            needsDisplay = true
            if didDrag && simd_length(moveDelta) > 0.01 { model.moveRegion(r.id, by: moveDelta) }
            return
        }
        switch model.mode {
        case .drawKeepOut, .drawArea:
            if let a = rectStart, let b = rectEnd, abs(a.x - b.x) > 0.5, abs(a.y - b.y) > 0.5 {
                if model.mode == .drawArea { model.addArea(min: simd_min(a, b), max: simd_max(a, b)) }
                else { model.addRegion(min: simd_min(a, b), max: simd_max(a, b)) }
            } else if let r = pickRegion(e) {
                model.selection = .region(r.id)  // a click (not a drag) on an existing box selects it
            }
            rectStart = nil; rectEnd = nil
            renderer?.setOverlay(rect: nil, z: 0, tool: nil)
            needsDisplay = true
        case .faceUp, .faceDown:
            if !didDrag, let t = pickTriangle(e) { model.pickFace(triangle: t, up: model.mode == .faceUp) }
        case .placeTab:
            if !didDrag, let p = planeHit(e, z: (model.selectedOperation?.tabs.height ?? 0) / 2) { model.addTab(at: p) }
        case .markSquare:
            if !didDrag, let top = model.placed?.stockTop, let p = planeHit(e, z: top) { model.clickSquare(at: p) }
        case .pickEdges:
            if !didDrag, let top = model.placed?.stockTop, let p = planeHit(e, z: top / 2) { model.toggleEdgePick(at: p) }
        case .placeDowel:
            if !didDrag, let top = model.placed?.stockTop, let p = planeHit(e, z: top) { model.clickDowel(at: p) }
        case .orbit:
            guard !didDrag, !model.simMode else { break }
            if let r = pickRegion(e) {
                model.selection = .region(r.id)
            } else if model.selectedRegionID != nil {
                model.selection = nil
            }
        }
    }

    override func mouseMoved(with e: NSEvent) {
        updateCursor(e)
        if let model, model.mode == .placeDowel, let top = model.placed?.stockTop {
            model.dowelHover = planeHit(e, z: top)
            return
        }
        if let model, model.dowelHover != nil { model.dowelHover = nil }
        guard let model, model.mode == .faceUp || model.mode == .faceDown, let placed = model.placed else {
            if lastHoverTri != nil { lastHoverTri = nil; self.model?.highlightTriangles = [] }
            return
        }
        let t = pickTriangle(e)
        if t != lastHoverTri {
            lastHoverTri = t
            model.highlightTriangles = t.map { placed.mesh.coplanarGroup(of: $0) } ?? []
        }
    }

    override func rightMouseDragged(with e: NSEvent) { pan(dx: e.deltaX, dy: e.deltaY) }
    override func otherMouseDragged(with e: NSEvent) { pan(dx: e.deltaX, dy: e.deltaY) }

    override func scrollWheel(with e: NSEvent) {
        if e.hasPreciseScrollingDeltas {
            // Trackpad: two-finger drag orbits, ⇧ or ⌥ pans, ⌘ zooms.
            if e.modifierFlags.contains(.command) {
                zoom(Float(1 - e.scrollingDeltaY * 0.01))
            } else if e.modifierFlags.contains(.shift) || e.modifierFlags.contains(.option) {
                pan(dx: e.scrollingDeltaX, dy: -e.scrollingDeltaY)
            } else {
                orbit(dx: -e.scrollingDeltaX * 0.6, dy: -e.scrollingDeltaY * 0.6)
            }
        } else {
            zoom(Float(1 - e.scrollingDeltaY * 0.08))
        }
    }

    override func magnify(with e: NSEvent) { zoom(Float(1 - e.magnification)) }
    override func rotate(with e: NSEvent) {
        renderer?.camera.yaw -= e.rotation * .pi / 180
        needsDisplay = true
    }

    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53 { model?.mode = .orbit; return }  // Esc
        if let model, let id = model.selectedRegionID {
            switch e.keyCode {
            case 51, 117:  // delete, forward delete
                model.deleteRegion(id); return
            case 123, 124, 125, 126:  // arrows nudge 1 mm (⇧ 10 mm, ⌥ 0.1 mm)
                let step = e.modifierFlags.contains(.shift) ? 10.0 : e.modifierFlags.contains(.option) ? 0.1 : 1.0
                let d: V2 = e.keyCode == 123 ? V2(-step, 0) : e.keyCode == 124 ? V2(step, 0) : e.keyCode == 125 ? V2(0, -step) : V2(0, step)
                model.moveRegion(id, by: d, actionName: "Nudge Region"); return
            default: break
            }
        }
        super.keyDown(with: e)
    }

    func orbit(dx: CGFloat, dy: CGFloat) {
        renderer?.camera.yaw -= Float(dx) * 0.008
        guard let renderer else { return }
        renderer.camera.pitch = max(-1.5707, min(1.5707, renderer.camera.pitch + Float(dy) * 0.008))
        needsDisplay = true
    }

    func pan(dx: CGFloat, dy: CGFloat) {
        guard let renderer else { return }
        let c = renderer.camera
        let v = c.view()
        let right = SIMD3<Float>(v[0][0], v[1][0], v[2][0])
        let up = SIMD3<Float>(v[0][1], v[1][1], v[2][1])
        let scale = c.distance * 2 * tan(c.fovY / 2) / Float(max(1, bounds.height))
        renderer.camera.target += (-right * Float(dx) + up * Float(dy)) * scale
        needsDisplay = true
    }

    func zoom(_ f: Float) {
        guard let renderer, f.isFinite else { return }
        renderer.camera.distance = max(5, min(20000, renderer.camera.distance * max(0.5, min(1.5, f))))
        needsDisplay = true
    }
}

struct ViewportView: NSViewRepresentable {
    @ObservedObject var model: ProjectModel
    @Environment(\.colorScheme) var scheme

    final class Coordinator {
        var renderer: Renderer?
        var meshVersion = -1, pathVersion = -1, simVersion = -1
        var dowelKey = ""
        var edgeMarkKey = ""
        var pathKey = ""
        var regionKey = ""
        var stockKey = ""
        var highlight: [Int] = []
        var undercuts = false
        var framedOnce = false
        var lastView: ViewPreset?
        var lastLimit: Int? = -1
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ViewportMTKView {
        let v = ViewportMTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        guard let r = Renderer(view: v) else {
            let model = self.model
            DispatchQueue.main.async { model.errorMessage = "The 3D view could not start because Metal graphics are not available on this Mac." }
            return v
        }
        v.renderer = r
        v.delegate = r
        v.model = model
        v.enableSetNeedsDisplay = true
        v.isPaused = true
        v.allowedTouchTypes = [.indirect]
        context.coordinator.renderer = r
        return v
    }

    func updateNSView(_ v: ViewportMTKView, context: Context) {
        guard let r = context.coordinator.renderer else { return }
        let c = context.coordinator
        v.model = model
        r.dark = scheme == .dark
        if c.meshVersion != model.meshVersion || c.undercuts != model.showUndercuts {
            c.meshVersion = model.meshVersion
            c.undercuts = model.showUndercuts
            r.setModel(model.placed, undercuts: model.showUndercuts)
            if !c.framedOnce, let p = model.placed {
                r.camera.frame(AABB3(min: .zero, max: p.stockSize))
                c.framedOnce = true
            }
        }
        let stockKey = "\(String(describing: model.placed?.stockSize))|\(model.job.origin)|\(r.dark)"
        if stockKey != c.stockKey {
            c.stockKey = stockKey
            r.setStock(size: model.placed?.stockSize, origin: model.placed.map { $0.originPoint(model.job.origin) })
        }
        if c.highlight != model.highlightTriangles {
            c.highlight = model.highlightTriangles
            r.setHighlight(model.placed, triangles: model.highlightTriangles)
        }
        var selectedRegion: UUID? = nil
        var selectedOp: UUID? = nil
        if case .region(let id) = model.selection { selectedRegion = id }
        if case .operation(let id) = model.selection { selectedOp = id }
        let rk = "\(model.job.regions)|\(String(describing: selectedRegion))|\(model.placed?.stockTop ?? 0)"
        if rk != c.regionKey {
            c.regionKey = rk
            r.setRegions(model.job.regions, stockTop: model.placed?.stockTop ?? 0, selected: selectedRegion)
        }
        let pk = "\(model.toolpathVersion)|\(String(describing: selectedOp))|\(model.showRapids)"
        if pk != c.pathKey {
            c.pathKey = pk
            r.setToolpaths(model.displayToolpaths, selected: model.simMode ? nil : selectedOp, showRapids: model.showRapids)
            c.lastLimit = -1
        }
        if c.simVersion != model.simVersion {
            c.simVersion = model.simVersion
            r.setSimulation(model.simStock, bottom: model.simBottom, analysis: model.simAnalysis, stockTop: model.placed?.stockTop ?? 0)
            r.setOverlay(rect: nil, z: 0, tool: model.simMode && model.simPosition < 1 ? model.simToolPosition : nil)
        }
        let markOp = model.selectedOperation.flatMap { $0.kind.cutsProfile ? $0 : nil }
        let profiles = markOp == nil ? [] : model.job.operations.filter { $0.kind.cutsProfile }
        let mk = "\(model.toolpathVersion)|\(String(describing: markOp?.id))|\(String(describing: try? JSONEncoder().encode(profiles)))|\(String(describing: model.squareStart))|\(model.placed?.stockTop ?? 0)"
        if mk != c.edgeMarkKey {
            c.edgeMarkKey = mk
            let size = model.placed?.stockSize ?? V3(100, 100, 10)
            let w = min(3, max(0.8, simd_length(V2(size.x, size.y)) / 120))
            r.setEdgeMarks(model.edgeLayers(), z: model.placed?.stockTop ?? 0, width: w, pending: model.squareStart)
        }
        let limit = model.simSegmentLimit
        if limit != c.lastLimit {
            c.lastLimit = limit
            r.setPathLimit(segments: limit)
        }
        r.showModel = model.showModel
        r.showStock = model.showStock
        r.showPaths = model.showToolpaths
        r.showSim = model.simMode && model.simStock != nil
        if let vr = model.viewRequest {
            applyView(vr, r)
            DispatchQueue.main.async { model.viewRequest = nil }
        }
        let dk = "\(model.toolpathVersion)|\(String(describing: model.dowelOperation?.dowel))|\(model.job.activeFlip != nil)|\(model.mode == .placeDowel ? String(describing: model.dowelHover) : "")|\(model.placed?.stockTop ?? 0)"
        if dk != c.dowelKey {
            c.dowelKey = dk
            var marks = model.dowelMarkers()
            if model.mode == .placeDowel, let h = model.dowelHover { marks += model.dowelPreview(at: h).map { ($0.0, $0.1 == nil) } }
            r.setDowels(marks, radius: (model.dowelOperation?.tool.radius ?? 3), stockTop: model.placed?.stockTop ?? 0)
        }
        if model.mode.drawsBox || model.mode == .placeTab || model.mode == .pickEdges || model.mode == .markSquare || model.mode == .placeDowel {
            if !r.camera.ortho || r.camera.pitch < 1.57 { applyView(.top, r) }
        }
        v.needsDisplay = true
    }

    func applyView(_ p: ViewPreset, _ r: Renderer) {
        if let placed = model.placed { r.camera.frame(AABB3(min: .zero, max: placed.stockSize)) }
        switch p {
        case .iso: r.camera.yaw = -0.6; r.camera.pitch = 0.6; r.camera.ortho = false
        case .top: r.camera.yaw = 0; r.camera.pitch = 1.5707; r.camera.ortho = true
        case .front: r.camera.yaw = 0; r.camera.pitch = 0.0; r.camera.ortho = true
        case .right: r.camera.yaw = .pi / 2; r.camera.pitch = 0.0; r.camera.ortho = true
        // From underneath, oriented as the stock lies after it is rolled over for side B (X left to right, back at the bottom).
        case .bottom: r.camera.yaw = .pi; r.camera.pitch = -1.5707; r.camera.ortho = true
        }
    }
}
