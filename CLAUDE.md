# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

SwarfPath is a Mac-native (macOS 15+, Swift 6, SwiftPM only, no Xcode project) CAM app that turns an STL into
G-code. Its default target is the Ooznest WorkBee Z1+ on Duet/RepRapFirmware. MIT licensed.

It was called Swarf until November 2026 and is part of the Swarf Suite (GitHub org `Swarf-Suite`, with SwarfGRBL
at `~/src/SwarfGRBL` and SwarfEngrave). Internal names such as `SwarfDocument`, the `Swarf*` developer-hook defaults
keys, the `.swarf` extension and the `io.github.swarfcam.project` type stay as they are on purpose.

Open work and loose ends are listed in `ROADMAP.md`. Check it when starting work, and update it when an item
is done or a new one comes up.

## Commands

```bash
swift test -c release                                  # all engine tests (always use release: CAM tests are slow in debug)
swift test -c release --filter DrillTests              # one suite
swift test -c release --filter DrillTests/pecksMatchingHoles   # one test
scripts/build-app.sh [debug|release]                   # builds build/SwarfPath.app (needed for document types to register)
scripts/release.sh 0.2                                 # a release in dist/ (universal, signed, notarized dmg + zip + appcast); CI runs it on a v* tag
swift build -c release && .build/release/swarfpath-cli Tests/Fixtures/dome_relief.stl --out out --simulate
.build/release/swarfpath-cli model.stl --png preview.png [--png-no-paths]   # top view: gouges red, leftover blue
.build/release/swarfpath-cli ~/Desktop/Project.swarf --out out --simulate   # reproduce a user's project exactly
.build/release/swarfpath-cli Project.swarf --png-underside back.png         # side B result: leftover blue, gouges red
.build/release/swarfpath-cli --help                        # all flags: --machine, --ops, --flip, --rest, --keepout, --test-cut, ...
.build/release/swarfpath-cli --list-machines
scripts/make-guide.sh                                  # docs/guide/user-guide.html -> docs/SwarfPath-User-Guide.pdf (headless Chrome)
```

CI (`.github/workflows/ci.yml`) runs release tests, builds the app bundle, and smoke-tests the CLI on
`dome_relief.stl` and `pocket_plate.stl` (with `--machine grbl`). There is no linter. Releases (`.github/workflows/release.yml`, Developer ID signing, notarization, Sparkle updates
from GitHub Releases) are described in `docs/RELEASING.md`; only a signed and notarized build is ever published.

## Architecture

Three targets share one engine:

- **`Sources/CAMCore`**: UI-free engine. Release builds use `-Ounchecked`, so out-of-bounds bugs are not
  trapped there; tests in release won't catch them either.
- **`Sources/SwarfPathApp`**: SwiftUI + Metal app (Swift 5 language mode).
- **`Sources/swarfpath-cli`**: headless front end over the same engine; the easiest way to debug toolpaths.

### Engine pipeline (height-field CAM)

1. `Job` (Job.swift) is the whole Codable project description: orientation, stock, work origin, regions
   (keep-out / machine-only boxes), operations, quality, test-cut settings.
2. `PlacedModel` (Setup.swift) applies orientation and puts the mesh in **stock space**: X/Y from 0 at the
   stock's front-left corner, Z = 0 at the stock bottom, `stockTop` = stock height. Everything in the engine
   works in stock space. Only `PostProcessor` subtracts the work origin when writing G-code.
3. `CAMContext` (CAMContext.swift) rasterises the mesh into a `Grid2D` height field (`Heightmap.rasterizeTop`,
   which also stamps triangle edges) plus a silhouette distance field. The context is shared by all operations
   of a job. `Grid2D.none` (-1e9) means no surface; `Grid2D.forbid` (1e9) means the tool may never be there.
4. Per operation, `obstacleHeights(op)` folds floor, stock-to-leave, boundary mode and regions into the height
   field **before** `ToolDilation.dilate` (Dilation.swift, Metal GPU with CPU fallback) offsets it by the exact
   cutter shape. The result, `toolField(op)`, is the lowest safe tool-tip Z everywhere. It is cached by a
   string key, so **any new setting that affects the field must be added to that key**. 3D strategies
   (roughing / parallel / waterline) get an extra conservative half-cell max pass. With "inside model only",
   holes the part surrounds (`enclosedHoleFill`) are not forbidden in a band a cutter width inside their edge, near
   walls, filled to the lowest surface around the hole, so pockets can clear floor strips narrower than the cutter.
   With `Operation.runsPastOpenEdges` (pockets and Full Processing's curve finish default to it), a band past the
   outline (`edgeOverrunBand`) is filled with the height of the nearest part-edge cell (`edgeExtension`, a Dijkstra out
   from the silhouette), so faces are cut right to their open edges. It never goes below `edgeOverrunFloor` (the
   cutouts' tab height + 1 mm), and `isPastOpenEdge` keeps rest and leftover logic from counting that waste as work.
5. Strategies are `CAMContext` extensions: Operations.swift (facing, pocket+roughing via `clearing`, parallel,
   waterline, cutout with tabs), VCarve.swift, Drill.swift, Slots.swift / SlotMilling.swift (slots a bit fits
   exactly). They read the tool field, build contours (marching squares in Contours.swift, distance transforms in
   Grid.swift) and emit `Move`s via `PathBuilder`. The source's doc comments explain each mechanism; these are the
   rules that cut across files:
   - **Exact walls.** Grid contours are only good to about a cell. Anything that produces a finished wall moves its
     points onto the true geometry with `refine` on `Footprint` (flat cutters) or `ToolFootprint` (other shapes), both
     in Silhouette.swift, or parts come out a few tenths undersize and curves become wobbling micro-segments. Limits
     with no exact geometry (silhouette holes, keep-outs, the side-B frame) are cell staircases that
     `straightenGridRuns` replaces with chords. Judge smoothness on real output by counting turn-direction flips
     between consecutive G1 moves.
   - **Rest and leftover depend on other operations.** `restFromOp` (Rest.swift) models an earlier operation as it is;
     `cutsLeftoverOnly` (Leftover.swift) simulates every enabled earlier operation on the same side (`priorStock`);
     `ignoresDrilledHoles` fills holes an enabled drill will make. So `generate` caches by `generationKey` (all
     operations), the app calls `CAMContext.updateOperations` before each run, and its `opKey` includes every operation.
     Full Processing turns these on through `JobTemplates.linkUp`.
   - **Hogging bits** (`.roughing`, cut like a flat) leave skins (`Operation.applyHogSkins`), and
     `JobTemplates.finishing(after:)` adds the flat pass that follows. A cutout's `stockToLeaveZ` means "stop above the
     bottom" (`cutoutBottom`).
   - **Profiles.** Cutout and `.vOutline` (V-Bit Outline: bevel through or chamfer top edge) share `cutout()` and `cutsProfile`.
     `profileOffset(op)` is the cutter's centre offset from the outline (the radius for a cutout; for a V-bit, the point on the
     outline at `cutoutBottom`); the finished wall sits `profileLeaveXY` outside the outline (XY stock to leave less a
     cutout's `partShrink`, which makes inlays: negative when shrunk, and `shrinkMask` tells the simulation the band is
     intended). `Operation.edges` (`CutEdges`, replacing `cutHoles`) picks outline, holes or both.
     Countersink.swift adds optional countersinks on small round holes; their planned dips into the spoilboard skip the
     below-stock warning.
   - **Feeds and speeds** (FeedsCalculator.swift) come from a chip-load table for MDF, scaled by material and bit, and
     kept inside `FeedsAndSpeeds.window`, the range the warnings accept. Materials with `meltsWhenRubbing` (PVC, acrylic, HDPE)
     get thick chips: `Material.apply(_:tool:)` slows the spindle first, then raises the feed.
6. `CAMContext.generate(op)` is the single entry point: it validates settings, dispatches by
   `OperationKind`, rejects non-finite moves, and appends warnings (feeds, depth vs flutes or collet stick-out,
   hogging skins, test-cut, below stock). `JobTemplates.fullProcessing` (Templates.swift) picks operations from model traits;
   `JobTemplates.orderedForFewestToolChanges` (Ordering.swift) regroups a job by tool under fixed ordering rules (the
   sidebar's "Fewer Bit Changes"; a V-bit chamfer (`Operation.bevelsCutEdge`: Chamfer mode, or Bevel through with square sections) always stays after the profile it finishes, and `holdingCutout(op)` is
   that profile, whose tabs and onion skin the chamfer avoids). `VOutlineSettings.squareSections` (`EdgeSpan`s) leave
   parts of a chamfered edge square, fading over `blendLength` through the same `Tabbed` lifts as tabs. `CAMContext.autoPlan(library:material:)` (AutoPlan.swift) is Full Processing with
   bits chosen from the tool library (largest that reach, capped at `autoPlanMaxDiameter`), plus rest passes with
   smaller ticked bits (any size; `clearlySmaller`) only where real material is left, then ordered for fewest changes.
   A helpful bit that is too short for the depth gets a note. `extras` (unticked bits) never go in the plan: the best
   one for a pocket's leftover becomes an `AutoPlan.optional` pass, which `AutoPlanSheet` offers as a checkbox and
   `operations(including:)` slots in after the pass it follows.
   Its cost grows with the library (rest passes and finishing simulate candidates one by one), so the app first asks
   which bits to use (`AutoPlanBitsSheet` / `AutoPlanBitList`, remembered as `SwarfAutoPlanSkippedBits`) and
   `ProjectModel.runAutoPlan(area:bits:)` passes only those as the library.
   Areas: a `Region` with `isArea` is ignored by every operation except those whose `Operation.areaID` names it, which
   machine only inside it (like `machineOnly`). `validate` refuses an operation whose area is missing, off, or on the
   other side, rather than letting a small bit machine the whole part. Simulation keep-out checks skip areas.
   `autoPlan(..., area:)` and `JobTemplates.areaProcessing` plan one area from `traits(_:within:)`: no facing, cutout or
   dowels, every operation limited to the area (side B when the area is B-only), names suffixed " · <area>". In the
   app, drawing an area (toolbar "Machine Area", ⌥⌘A) opens `AreaOperationSheet` (Auto Plan / Full Processing / one
   operation); `-SwarfArea x0,y0,x1,y1` draws one at launch for screenshots.
   Parallel finish direction (FinishDirection.swift): with `autoRaster` on, `rasterChoice(op)` takes the angle from
   the surface's principal curvature (passes along the direction it curves most, snapped to X/Y when close);
   `rasterAngle` is the fallback where there's no clear direction (a dome).
7. Two-sided jobs (Flip.swift): `Job.flip` turns them on and `Operation.side` (Optional) puts an operation on side B.
   Side B uses its own `CAMContext` (`makeSideB`/`sideB`), built from `PlacedModel.rolledAboutX()`: (x, y, z) →
   (x, W − y, T − z), so side-B toolpaths are in the machine's coordinates after the flip. `FrameProtection` keeps
   side B off the stock frame and side A's tabs. `Region.sides` limits a keep-out to one side (clamps move after the
   flip); `regions(for:)` filters by the context's `side`. Side-A cutout settings therefore feed side B's cache key
   (`ProjectModel.cutoutsKey`). The slot a cutout leaves (cutter, allowance, optional wide trench) is
   `Operation.cutoutSlotWidth`; the frame and dowel clearances use it. `.dowelHoles` drills pairs mirrored across the Y centre line: hand-placed `DowelSettings.picks` (validated by
   `dowelProblem`) or automatic (`dowelPositions`). `Toolpath.rolledAboutX` maps side B back
   for display and simulation, and `PostProcessor.process` writes one file set per `FlipStage`.
8. `StockSimulator` (Simulation.swift) removes material from a stock height field and compares it with the
   model (gouges / leftover). It also checks keep-out violations.
9. `PostProcessor` (Post.swift) writes the files. Machine dialects are data: a `MachineProfile` in
   `MachineProfile.builtIn`. The WorkBee profile splits output into one file per tool. `ArcFitter` turns
   linear moves into G2/G3. Names and comments are sanitised to ASCII so they can't inject G-code, and
   file names stay inside the chosen folder. `GCodeHub` (GCodeHub.swift) sends the files to a SwarfGRBL hub (the
   GRBL sender, github.com/Swarf-Suite/SwarfGRBL, localhost by default) as one group; the CLI's `--send [address]`
   does the same.

### App

- `SwarfDocument` (Document.swift) is a `ReferenceFileDocument` for `.swarf` **packages** holding `job.json`,
  `model.stl` and `name.txt`. STLs are always *imported* into a new project and are never documents, so
  autosave can never overwrite the user's STL.
- `ProjectModel` (ProjectModel.swift) owns regeneration: debounced `scheduleGeneration`, a `CAMContext`
  rebuilt only when `makeContextKey` changes (orientation, stock, regions, test cut, quality, safe height,
  margin), and per-operation toolpath caching keyed on the operation's JSON (`opKey`). If you add a
  `Job`-level field that affects geometry, add it to `makeContextKey`. `SimRunner` drives the animated
  simulation.
- Model change detection: `Job.modelSource` (`ModelSource`, ModelSource.swift in CAMCore: path, bookmark, size/date
  stamp, SHA-256, a dismissed hash) records the STL a model was imported from. `ModelSourceWatcher` (one per
  `ProjectModel`) watches the file and its folder (DispatchSource) and re-checks on app activation, hashes only when
  size/date change, waits for a settled, complete, parseable file, then sets `ProjectModel.sourceChange` (the Update /
  Keep alert in ContentView). `PendingImports.open` routes an STL that is an open project's source to that project
  (`ProjectModel.project(forSourceSTL:)`) instead of a new one: the FreeCAD macro's `open -b` relies on it.
  `modelSource` never goes into cache keys, and the job sink ignores it.
- `ToolLibraryStore` persists the tool library to `~/Library/Application Support/SwarfPath/tools.json`.
  Operations embed a copy of their `Tool`; open projects pick up library edits, but each operation keeps its
  own feeds.

## Rules (from CONTRIBUTING.md)

- The engine must stay MIT-compatible: no GPL dependencies.
- Every CAM change needs a test (Swift Testing, `Tests/CAMCoreTests`) that simulates the result and asserts
  **zero gouges**. Tests build geometry from `STL.box` / `STL.dome` / `STL.merge` or use `Tests/Fixtures`.
- New machine profile: add it to `MachineProfile.builtIn`, add a `PostTests` case checking header, spindle
  and tool-change output, and cite where the dialect was verified.
- `Job`, `Operation` and `Tool` must keep decoding old projects and `tools.json`. They use synthesized
  Codable (no custom `init(from:)`), which throws on a missing non-Optional key. So make new persisted
  fields Optional with a computed accessor, as `Job.testCut` / `testCutSettings` do, and add a back-compat
  decode test like `offByDefaultAndOldProjectsStillOpen`.
- Never write to a user's source STL.
- Curved walls must come out smooth on the machine: any new profile or wall path goes through `refine` (see "Exact
  walls"). The user notices jerky curves on real cuts, and both the cutout and V-bit outline once had them.
- Changes affecting what reaches the machine (links, retracts, plunges, safe height) need a thought about the
  real cut: the user probes Z on the stock top and runs the files unattended.

## Running the app during development

The user often has `build/SwarfPath.app` open with unsaved work. Never `killall`/`pkill` SwarfPath. Launch your own
copy, track its PID, and kill only that PID. Take screenshots with `scripts/snap.sh <pid> <out.png>`, which
captures by PID rather than window title. Launch with `-ApplePersistenceIgnoreState YES` (plus `-SwarfOpen <copy>`,
`-SwarfSkipDisclaimer YES`, `-SwarfDumpState <file>`): without it your copy restores the user's open documents and can
autosave over them. Work on a copy of a user's `.swarf`, never the original.

`scripts/build-app.sh` starts with `rm -rf build/SwarfPath.app`, so never rebuild while the user's copy is running.
Ask them to quit it, or quit it gracefully with `osascript -e 'tell application "SwarfPath" to quit'` (it still
prompts about unsaved changes), and wait for the process to exit first.

The other developer hooks are `UserDefaults` keys passed as launch arguments, such as `-SwarfAutoProcess`,
`-SwarfAutoSimulate`, `-SwarfAutoExport`, `-SwarfSelectOp` and `-SwarfView`. They aren't documented anywhere
else. `grep -rn '"Swarf[A-Z]' Sources/SwarfPathApp` lists them all along with what each one does.
`Migration.swift` copies settings and the tool library from the old `io.github.swarfcam.Swarf` bundle id once, on
first launch.
