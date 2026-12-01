# SwarfPath

**Free, open-source, Mac-native CAM for hobby CNC.** SwarfPath turns an STL into G-code. It writes
G-code for GRBL machines (including grblHAL and FluidNC), Duet / RepRapFirmware, Mach3 / 4, LinuxCNC and
more, with a post-processor for each popular hobby machine.

SwarfPath is part of the **[Swarf Suite](https://github.com/Swarf-Suite)**: SwarfPath (3D CAM) and
**[SwarfEngrave](https://github.com/Swarf-Suite/SwarfEngrave)** (V-carve design, planned) make the G-code, and
**[SwarfGRBL](https://github.com/Swarf-Suite/SwarfGRBL)** sends it to the machine. SwarfPath was called **Swarf**
until November 2026; its first launch brings over Swarf's settings and tool library, and `.swarf` projects open as
before.

![A guitar body with pocket, drilling and cutout toolpaths](docs/screenshot-toolpaths.png)

> [!WARNING]
> **SwarfPath is experimental software. You use it at your own discretion and risk.** Check every
> toolpath before you run it, air-cut new jobs with Z zeroed above the stock, and try new jobs on
> inexpensive material such as MDF or scrap first. SwarfPath is provided under the MIT License
> **without warranty of any kind**. The app asks you to acknowledge this every time it starts.

📘 **[User guide (PDF)](docs/SwarfPath-User-Guide.pdf)**: step-by-step instructions from importing an STL to running the job.

## Contents

- [What it does](#what-it-does)
- [Screenshots](#screenshots)
- [Getting started](#getting-started)
- [A typical job](#a-typical-job)
- [Operations](#operations)
- [Tool library](#tool-library)
- [Machines](#machines)
- [Command line](#command-line)
- [How it works](#how-it-works)
- [Safety](#safety)
- [Contributing](#contributing)
- [License](#license)

## What it does

- **Import and orient** a model: rotate in 90° steps, click the face that should point up or lie on
  the bed, or let SwarfPath lay the largest flat face down. Faces a 3-axis machine can't reach are
  highlighted.
- **Set up the stock and work zero.** The default is the centre of the left edge, top of
  stock.
- **Build the toolpaths.** One click on *Full Processing* analyses the model and adds the operations
  it needs, or you can add them one at a time: facing, pockets, 3D roughing and finishing, V-carving,
  peck drilling and cutouts with holding tabs.
- **Plan from your own bits.** *Auto Plan from Tool Library* (⇧⌘A) picks the bits for the part from your
  tool library: the biggest flat end mill and ball nose that reach deep enough, then smaller bits only where
  the bigger ones leave material in corners, slots or tight curves. It shows the bits in order, why each was
  chosen, the bit changes and the run time before changing anything. Each bit is its own G-code file, so
  SwarfGRBL runs them in order with a bit change between them.
- **Machine both sides** of a part, such as a guitar body with a carved top and control cavities in the
  back. SwarfPath drills dowel holes through the stock into the spoilboard, machines and cuts out side A,
  then machines side B after you roll the stock over onto dowels. Each step is exported as its own file.
- **Rest machining**: follow a big bit with a small one that cuts only what the big one couldn't reach (square
  inside corners, narrow slots, tight curves), in a few minutes instead of re-cutting the whole pocket.
- **Protect features** with keep-out boxes you drag over the model. Click a box to select it, then
  drag it, nudge it with the arrow keys, or delete it with ⌫.
- **Areas with their own operations**: draw a box (⌥⌘A) over a feature that needs a different bit, such as a
  truss-rod slot in a neck, and add operations that machine only inside it, each with its own bit and feeds.
- **Says where Z zero goes**: a badge in the status bar (TOP of stock or SPOILBOARD), and the same in plain words in
  each G-code file's header, which SwarfGRBL shows before you start.
- **Simulate** material removal, with a gouge check, a leftover-stock heat map, keep-out checks and a
  run-time estimate.
- **Export** G-code for your machine, plus a printable PDF setup sheet.

## Screenshots

| | |
|---|---|
| ![Simulation](docs/screenshot-simulation.png) | ![Cutout settings](docs/screenshot-cutout.png) |
| **Simulation** after pocketing, peck drilling and cutting out a guitar body: no gouges and no leftover material. | **Cutout** with roughing passes that stay 0.5 mm off the part, a finishing pass at 4× the roughing depth, and ramped holding tabs. |
| ![Machining area](docs/screenshot-area.png) | ![Export](docs/screenshot-export.png) |
| **Machining area** over a pickup cavity: Auto Plan, Full Processing or one operation, limited to the box. | **Export** with the G-code preview, a setup sheet and sending straight to SwarfGRBL. |

![Launch disclaimer](docs/screenshot-disclaimer.png)

## Getting started

SwarfPath runs on **macOS 15 or later**, on Apple silicon and Intel Macs.

**Download** [SwarfPath.dmg](https://github.com/Swarf-Suite/SwarfPath/releases/latest/download/SwarfPath.dmg),
open it and drag SwarfPath to Applications. It's signed with a Developer ID and notarized by Apple, so it opens
without warnings. It checks for updates by itself, or use **SwarfPath → Check for Updates…**.

### Building from source

With Xcode 16 or later (Swift 6):

```bash
git clone https://github.com/Swarf-Suite/SwarfPath.git
cd SwarfPath
scripts/build-app.sh          # builds build/SwarfPath.app
open build/SwarfPath.app
```

You can copy `build/SwarfPath.app` to `/Applications`. To run the engine tests:

```bash
swift test -c release
```

## A typical job

1. **Import STL** (⇧⌘I), or drop the file on the window.
2. **Model & Orientation**: make sure the face you want to machine points up.
3. **Stock & Work Zero**: check the stock size, the material and where you'll zero the machine.
4. **Machine & Output**: choose your machine or controller. Any GRBL machine can start from the generic GRBL profile.
5. **Operations**: click **Auto Plan from Tool Library** or **Full Processing**, or **+** to add operations yourself. Select an
   operation to edit its tool, feeds and settings in the inspector on the right.
6. **Simulate** (⌘R): check for red gouges, blue leftover stock and keep-out warnings.
7. **Export G-code** (⌘E). Machines without a tool changer get one file per tool. Zero XY on the corner shown,
   and probe Z before each file.
8. **Air-cut** above the stock, then cut in scrap before cutting good material.

**Test cuts.** Turn on **Test cut mode** in Stock & Work Zero to try a job on scrap such as 9 mm MDF.
Cutouts stop 8 mm below the stock top (the thin skin left holds the part), pockets, carving and V-carving
stop at 4 mm, and drilled holes at 4 mm. The depths can be changed. Exported files are named `_TEST` and
say so in their header. Zero Z on the top of the test board.

The [user guide](docs/SwarfPath-User-Guide.pdf) covers each step in detail.

## Operations

| Operation | What it does |
|---|---|
| Facing | Surfaces the stock top |
| Pocket / Cavity | 2.5D clearing inside the model outline, with exact passes on every flat floor |
| 3D Roughing | Waterline offset clearing with ramped entries and stock to leave. When a 3D finish follows, it stays higher wherever that finish can't get as low (a big flat end mill in a cove a smaller bit went into), so the finish takes off every roughing step and no shelves are left |
| 3D Finish – Parallel | Raster passes, optionally only on shallow slopes. The direction is **automatic** by default: passes run the way the surface curves most and step over where it is straightest (a neck lying along X has its fretboard-to-headstock curve cut along X), or at a set angle |
| 3D Finish – Waterline | Constant-Z contours, optionally only on steep walls |
| V-Carve | Engraves text and logos with a V-bit. Corners stay sharp and the depth follows the stroke width. Optional flat-bottom depth limit |
| Drill (Peck) | Finds round holes that match the tool diameter and pecks them, with a full retract to clear chips or a short chip-break lift. Blind holes stop at their floor; through holes go below the stock. Output is plain G0/G1, so it runs on any firmware |
| Cutout (Profile) | Cuts the part free, internal holes first, with **holding tabs**. Roughing passes stay 0.5 mm off the part, then a finishing pass takes off the last skin at a deeper cut (4× the roughing stepdown by default) for a clean edge. An optional **wide trench** roughs each level twice, outer pass first, so the slot is 1.5× the cutter and chips clear (stretches beyond the stock run at the machine's top feed). **Stop above bottom** leaves a skin under the part for a later cutout to cut through |
| Dowel Holes (Flip) | Two-sided jobs: registration holes through the stock and 5 mm into the spoilboard, in pairs mirrored across the stock's centre line. Placed automatically (beyond each end of the part, or either side of a waist) or by clicking, with a green/red preview |

In a two-sided job, pockets, 3D roughing and finishing, and drilling can also be set to machine **side B**
(the back). Side B is never cut out, faced or engraved: the part is cut out from side A, and side B
leaves the stock frame and the tabs alone. Keep-outs can apply to side A, side B or both, since clamps move after the flip.

**Rest machining.** Pockets, 3D roughing and both 3D finishes can follow a larger tool and cut only the material it
left. Choose **+ ▸ Rest Clearing**, or pick an earlier operation under *Only cut what was left by*: the rest pass then
models that operation exactly (its tool, area, depth and stock to leave). It works one corner or slot at a time from the
top down. Small bits often have a shank wider than the cutter (a 0.9 mm bit on a 1/8" or 4 mm shank):
SwarfPath keeps that shank off the walls above the flutes, so beside a wall the bit only reaches its flute length below the
top of the wall, and it tells you how much it had to leave. After a simulation, SwarfPath suggests a rest pass when a
clearing operation leaves material a smaller bit in your library could reach.

**Areas.** Some features need their own bit: a truss-rod slot is narrower than the bit that cuts out the neck.
Choose **Toolpaths ▸ Draw Area for Its Own Operation** (⌥⌘A) or the dashed-box button above the region list, and drag
a box over the feature. SwarfPath asks for the operation (pocket, roughing, finishing, cutout and so on) and the bit,
shows the feeds and speeds for that bit in the stock's material, and adds the operation limited to the box; change its
feeds in its inspector as usual. An area's inspector lists its operations and adds more (**New Operation in This
Area…**, also in its right-click menu), and any operation can be moved into an area with *Machine only in*. Areas are
blue in the view. They limit only their own operations: the neck's roughing still cuts over the slot, so draw a
keep-out as well if the other operations must stay out. An operation whose area is deleted, turned off or set to the
other side is refused rather than cutting the whole part with the small bit.

**Where Z zero goes.** The status bar shows **Z zero: TOP of stock** or **Z zero: SPOILBOARD** (orange) for the job's
origin; click it to change it in the stock settings. Each exported file's header says the same in words
(`Z0 = TOP of stock: touch off Z on the material surface`), and SwarfGRBL shows it beside the file before it runs.

**Fewer Bit Changes**, under the operation list, regroups the operations so each bit does all its work in one go (one
G-code file per bit change), keeping the orders that matter: rest passes after what they follow, 3D finishing after
roughing, the freeing cutout last, and two-sided steps in sequence.

Every operation has its own tool, spindle speed, feed, plunge rate, stepdown and stepover. You can
also set climb or conventional cutting, stock to leave, which keep-out regions apply, and the area it is limited to.

## Tool library

Click **Edit Tool Library…** in an operation's Tool section (or press ⇧⌘T, or open **SwarfPath ▸ Settings ▸ Tool Library**) to add, edit, duplicate or delete tools. Flat, roughing (hogging), ball nose,
bull nose, V-bit and drill tools are supported, picked from a dialog with a picture of each. Each tool stores its diameter, flute length,
length out of the collet (from the collet nut's face to the tip), flute style and default cutting data, with a labelled diagram of the bit, and SwarfPath shows the chip load with warnings when values look
risky. A **Feeds & Speeds calculator** (in the library and in each operation) aims for a chip load in the recommended
range for the bit and material, corrects for chip thinning at light side cuts, and caps the feed at the machine's
maximum, slowing the spindle to keep the chip load when that limit decides. It also allows for a ball or bull nose
cutting shallower than its corner (a smaller cutting circle, a thinner chip). With a hogging bit in the library, pockets,
cutouts and 3D roughing use it: pockets leave 0.3 mm on walls and 3 mm on floors, cutouts stop 3 mm above the stock
bottom, and a flat bit finishes in a separate file (so Z can be re-zeroed after the swap). Change a pocket's or cutout's
tool to a hogging bit and SwarfPath offers the finishing pass. A bit whose shank is no wider than its cutter may cut below its
flutes; its length out of the collet (less 2 mm clearance) is the limit. Where a bit really sticks out further than the library says,
you can acknowledge the collet warning for that one operation (in the operation's inspector, or by ticking it when Auto Plan offers it). The library is saved in `~/Library/Application Support/SwarfPath/tools.json`. You can import
Fusion 360 tool libraries, and import or export SwarfPath's own JSON.

The starter library includes 6 mm flat and ball-nose compression cutters, smaller flat and ball
cutters, a bull nose, 60° and 45° V-bits, and 2 mm, 1 mm and 0.9 mm flat bits on 1/8" and 4 mm shanks for rest
machining. **Measure your own bits and correct the library before
your first job.** If you edit a tool, open projects pick up the change, while each operation keeps
its own feeds.

## Machines

| Machine | Notes |
|---|---|
| **Ooznest WorkBee Z1+ (Duet / RRF)** (default) | `;` comments, `G4 S` dwell, arcs, one file per tool |
| Generic Duet / RepRapFirmware | Single file with an `M291` tool-change prompt |
| Generic GRBL 1.1 | |
| FoxAlien XE-Pro Ultra (GRBL, 1.5 kW VFD spindle) | `()` comments, 5 s spin-up, 6000-24000 rpm, one file per tool for the offline controller |
| Carbide 3D Shapeoko / Nomad | `M6` for Carbide Motion and BitSetter |
| Sienci LongMill / AltMill | `M6` handled by gSender |
| Inventables X-Carve | |
| SainSmart Genmitsu | |
| Onefinity (Buildbotics) | |
| grblHAL / FluidNC | |
| MASSO G3 | |
| LinuxCNC | |
| Mach3 / Mach4 | |
| UCCNC | |
| Marlin (MPCNC / LowRider) | |

Arc fitting (G2/G3) keeps files small and motion smooth. Profiles are
best-effort. Check the header, spindle and tool-change commands against your controller before your
first cut.

## Command line

`swarfpath-cli` runs the same engine without the app, which is handy for batch jobs and debugging.

```bash
swift build -c release
.build/release/swarfpath-cli model.stl --out ./gcode --simulate --png preview.png
.build/release/swarfpath-cli MyGuitar.swarf --out ./gcode --simulate   # a saved project, machined as saved
.build/release/swarfpath-cli --list-machines
```

Given a `.swarf` project, the CLI uses its saved operations, regions, stock and work zero.

### Sending to SwarfGRBL

[SwarfGRBL](https://github.com/Swarf-Suite/SwarfGRBL) is a networked GRBL sender. In the Export
dialog, **Send to GRBL Controller** delivers the G-code straight to its library instead of saving files.
Multi-file jobs (one file per tool, or side A and side B) arrive grouped, in run order. The address
defaults to `http://localhost:8080` (the hub running on this Mac). Change it in **Settings → General**.
From the command line:

```bash
.build/release/swarfpath-cli model.stl --machine foxalien-xe-pro-ultra --out ./gcode --send
.build/release/swarfpath-cli model.stl --out ./gcode --send http://studio.local:8080
```

Options: `--machine <id>`, `--material <id>`, `--quality draft|normal|fine`, `--lay-flat`,
`--rotate x:90`, `--ops facing,pocket,roughing,parallelFinish,waterlineFinish,vcarve,drill,cutout`,
`--keepout x0,y0,x1,y1`, `--vcarve-source recesses|silhouette`, `--vcarve-depth <mm>`,
`--rest <mm>` (add a rest pass with the flat bit closest to that size after each pocket and 3D roughing),
`--trench <x>` (cutouts rough a slot x × the tool diameter wide so chips clear), `--trench-feed <x>` (its second
pass's feed multiple, default 1.25),
`--test-cut [cutout,pocket,drill]` (depths in mm, default `8,4,4`), `--margin <mm>`,
`--flip [spoilboard mm]` (two-sided job; with `--ops`, prefix side-B operations with `b:`, e.g.
`--ops dowelHoles,pocket,cutout,b:pocket`).

## How it works

The engine (`CAMCore`) is pure Swift and uses no GPL code.

1. The oriented mesh is rasterised into a height field. Triangle edges are stamped too, so thin walls
   and ridges are never missed.
2. For each operation, the height field is offset by the exact cutter shape (flat, ball, bull nose or
   V) on the GPU. That gives the lowest safe tool-tip height everywhere.
3. Keep-outs and boundaries raise the height field *before* that offset, so every strategy keeps the
   right clearance.
4. Offsets come from exact Euclidean distance transforms, and contours from marching squares. Wherever size
   matters (cutout outlines, pocket, roughing and waterline walls, hole centres, V-carve depths), contour points
   are then moved onto the true mesh geometry, for any cutter shape, so walls land within microns rather than
   a grid cell.
5. The simulator removes material from a stock height field and compares the result with the model.

## Safety

CNC machines can cause serious injury. Check toolpaths in the simulator. Air-cut new jobs with Z
zeroed above the stock. Test on inexpensive material, keep hands clear, never leave the machine
running unattended, and wear eye and hearing protection.

## Contributing

Bug reports and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md). Planned work
includes a separate clearing tool for
V-carving, editable post-processors and a G-code panel linked to the 3D view.

## License

[MIT](LICENSE) © SwarfPath contributors. Provided "as is", without warranty of any kind.
