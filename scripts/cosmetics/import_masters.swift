// Cosmetic art import pipeline: validates 1024×1024 transparent PNG masters and
// exports the @2x / @3x PNGs the app ships.
//
// Usage (from the repository root):
//   swift scripts/cosmetics/import_masters.swift --source <dir> --check
//       Validate only. Writes the report, touches no asset or manifest.
//   swift scripts/cosmetics/import_masters.swift --source <dir> --status <final|fallback|provisional>
//       Validate, then (only if every master passes) export into the asset catalog
//       ios/PerfectTap/Assets.xcassets/Cosmetics/<Collection>/<id>.imageset/
//       (Contents.json kept) and update design/cosmetics/asset_manifest.json
//       (readiness, canvas, pixels, bytes, master sha256) and the import-status
//       block of docs/cosmetics/ASSET_MANIFEST.md.
//       `--status final` additionally needs `--owner-approved "<who/when>"`.
//   swift scripts/cosmetics/import_masters.swift --source <dir> --out <dir> --status fallback
//       Same exports, but into <dir>/<Collection>/<id>.imageset/ (mirror of the
//       catalog layout) instead of the catalog. The manifest's `readiness` is not
//       changed; each asset gets a `fallback` record pointing at the exports.
//
// Options:
//   --source <dir>     folder holding <id>.png masters (required)
//   --check            dry run (validate + report only)
//   --out <dir>        export somewhere other than the asset catalog
//   --status <s>       final | fallback | provisional (required unless --check)
//   --owner-approved   free text recorded in the manifest; required with --status final
//   --svg-dir <dir>    record the SVG source of each master (fallback art) in the manifest
//   --allow-partial    accept a subset of the 13 ids (pairs must still be complete)
//   --report <path>    report path without extension (default: <out or design/cosmetics>/import_report)
//
// Master requirements (docs/cosmetics/PRODUCTION_ART_CHECKLIST.md): square PNG,
// ≥ 1024 px (1024 expected), real alpha channel, transparent corners and edges (no
// panel, no clipping), content padding inside the per-slot safe area, active/lost
// pairs on the same canvas with matching bounding box and centroid.
//
// No third-party dependencies: CoreGraphics + ImageIO only. Output PNGs carry no
// metadata (iCCP/tEXt/iTXt/zTXt/eXIf/tIME/pHYs chunks are stripped; an sRGB chunk
// is kept), and the smaller of two ImageIO filter strategies is written.

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// MARK: - Spec

struct SlotSpec {
    let slot: String
    let pointSize: Int            // canvas (pt) exported; @2x / @3x = 2× / 3×
    let minPad: (top: Double, right: Double, bottom: Double, left: Double)
    let minFill: Double           // largest bbox side / canvas, lower bound
    let maxBytes: Int             // per exported PNG
}

// Recommended canvases from docs/cosmetics/ART_REPLACEMENT_SPEC.md.
let slots: [String: SlotSpec] = [
    "lifeIcon": SlotSpec(slot: "lifeIcon", pointSize: 32, minPad: (0.04, 0.04, 0.04, 0.04), minFill: 0.70, maxBytes: 12 * 1024),
    "tapButton": SlotSpec(slot: "tapButton", pointSize: 96, minPad: (0.02, 0.06, 0.10, 0.06), minFill: 0.60, maxBytes: 80 * 1024),
    "lifeLostEffect": SlotSpec(slot: "lifeLostEffect", pointSize: 56, minPad: (0.06, 0.06, 0.06, 0.06), minFill: 0.60, maxBytes: 25 * 1024),
    "gameOverEffect": SlotSpec(slot: "gameOverEffect", pointSize: 168, minPad: (0.06, 0.06, 0.06, 0.06), minFill: 0.60, maxBytes: 150 * 1024),
]

struct AssetDef { let id: String; let folder: String; let slot: String; let pair: String? }

let assets: [AssetDef] = [
    AssetDef(id: "cos_quack_emblem", folder: "QuackAttack", slot: "tapButton", pair: nil),
    AssetDef(id: "cos_paw_emblem", folder: "PurrfectTap", slot: "tapButton", pair: nil),
    AssetDef(id: "cos_boom_emblem", folder: "BoomMode", slot: "tapButton", pair: nil),
    AssetDef(id: "cos_quack_life", folder: "QuackAttack", slot: "lifeIcon", pair: "cos_quack_life_lost"),
    AssetDef(id: "cos_quack_life_lost", folder: "QuackAttack", slot: "lifeIcon", pair: "cos_quack_life"),
    AssetDef(id: "cos_paw_life", folder: "PurrfectTap", slot: "lifeIcon", pair: "cos_paw_life_lost"),
    AssetDef(id: "cos_paw_life_lost", folder: "PurrfectTap", slot: "lifeIcon", pair: "cos_paw_life"),
    AssetDef(id: "cos_boom_life", folder: "BoomMode", slot: "lifeIcon", pair: "cos_boom_life_lost"),
    AssetDef(id: "cos_boom_life_lost", folder: "BoomMode", slot: "lifeIcon", pair: "cos_boom_life"),
    AssetDef(id: "cos_quack_gameover", folder: "QuackAttack", slot: "gameOverEffect", pair: nil),
    AssetDef(id: "cos_paw_gameover", folder: "PurrfectTap", slot: "gameOverEffect", pair: nil),
    AssetDef(id: "cos_boom_gameover", folder: "BoomMode", slot: "gameOverEffect", pair: nil),
    AssetDef(id: "cos_quack_feather", folder: "QuackAttack", slot: "lifeLostEffect", pair: nil),
]

let catalogRoot = "ios/PerfectTap/Assets.xcassets/Cosmetics"
let manifestPath = "design/cosmetics/asset_manifest.json"
let manifestMD = "docs/cosmetics/ASSET_MANIFEST.md"
let alphaOn: UInt8 = 8            // a pixel counts as content above this alpha

// MARK: - Arguments

var args = Array(CommandLine.arguments.dropFirst())
func flag(_ name: String) -> Bool {
    if let i = args.firstIndex(of: name) { args.remove(at: i); return true }
    return false
}
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name) else { return nil }
    guard i + 1 < args.count else { fail("\(name) needs a value") }
    let v = args[i + 1]; args.removeSubrange(i...(i + 1)); return v
}
func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(("error: " + msg + "\n").data(using: .utf8)!)
    exit(2)
}

let checkOnly = flag("--check")
let allowPartial = flag("--allow-partial")
let sourceDir = option("--source")
let outDir = option("--out")
let status = option("--status")
let ownerApproved = option("--owner-approved")
let svgDir = option("--svg-dir")
let reportArg = option("--report")
if !args.isEmpty { fail("unknown arguments: \(args.joined(separator: " "))") }
guard let sourceDir else { fail("--source <dir> is required") }
guard FileManager.default.fileExists(atPath: catalogRoot) else { fail("run from the repository root (missing \(catalogRoot))") }
if !checkOnly {
    guard let status, ["final", "fallback", "provisional"].contains(status) else {
        fail("--status final|fallback|provisional is required (or use --check)")
    }
    if status == "final" && (ownerApproved ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
        fail("--status final requires --owner-approved \"<who, when>\": final art needs owner approval")
    }
    if outDir == nil && status == "final" && sourceDir.contains("fallback") {
        fail("refusing to mark fallback masters as final")
    }
}

// MARK: - Image I/O

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

struct Pixels {
    let w: Int, h: Int
    var rgba: [UInt8]             // premultiplied RGBA, row 0 = top
    func a(_ x: Int, _ y: Int) -> UInt8 { rgba[(y * w + x) * 4 + 3] }
}

func makeContext(_ w: Int, _ h: Int) -> CGContext {
    CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: sRGB,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

func loadImage(_ path: String) -> (CGImage, hasAlphaChannel: Bool)? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
    let ai = img.alphaInfo
    let has = !(ai == .none || ai == .noneSkipFirst || ai == .noneSkipLast)
    return (img, has)
}

func pixels(of img: CGImage) -> Pixels {
    let ctx = makeContext(img.width, img.height)
    ctx.clear(CGRect(x: 0, y: 0, width: img.width, height: img.height))
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
    let ptr = ctx.data!.bindMemory(to: UInt8.self, capacity: img.width * img.height * 4)
    return Pixels(w: img.width, h: img.height, rgba: Array(UnsafeBufferPointer(start: ptr, count: img.width * img.height * 4)))
}

/// High-quality downscale: halve with .high interpolation until within 2× of the
/// target, then one final draw. Premultiplied contexts, so edges get no halo.
func downscale(_ img: CGImage, to px: Int) -> CGImage {
    var cur = img
    while cur.width / 2 >= px * 2 {
        let w = cur.width / 2, h = cur.height / 2
        let ctx = makeContext(w, h); ctx.interpolationQuality = .high
        ctx.draw(cur, in: CGRect(x: 0, y: 0, width: w, height: h))
        cur = ctx.makeImage()!
    }
    let ctx = makeContext(px, px); ctx.interpolationQuality = .high
    ctx.draw(cur, in: CGRect(x: 0, y: 0, width: px, height: px))
    return ctx.makeImage()!
}

// CRC-32 (PNG chunk checksums).
let crcTable: [UInt32] = (0..<256).map { n -> UInt32 in
    var c = UInt32(n)
    for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
    return c
}
func crc32(_ bytes: [UInt8]) -> UInt32 {
    var c: UInt32 = 0xFFFF_FFFF
    for b in bytes { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
    return c ^ 0xFFFF_FFFF
}
func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }

/// Drops metadata chunks and guarantees an sRGB chunk right after IHDR.
func stripPNG(_ data: [UInt8]) -> [UInt8] {
    let drop: Set<String> = ["iCCP", "tEXt", "iTXt", "zTXt", "eXIf", "tIME", "pHYs", "gAMA", "cHRM", "iDOT"]
    var out = Array(data[0..<8])
    var i = 8
    var hasSRGB = false
    var chunks: [(String, [UInt8])] = []
    while i + 8 <= data.count {
        let len = Int(data[i]) << 24 | Int(data[i + 1]) << 16 | Int(data[i + 2]) << 8 | Int(data[i + 3])
        let type = String(bytes: data[(i + 4)..<(i + 8)], encoding: .ascii) ?? "????"
        let body = Array(data[(i + 8)..<(i + 8 + len)])
        if type == "sRGB" { hasSRGB = true }
        if !drop.contains(type) { chunks.append((type, body)) }
        i += 12 + len
        if type == "IEND" { break }
    }
    for (type, body) in chunks {
        let t = Array(type.utf8)
        out += be32(UInt32(body.count)) + t + body + be32(crc32(t + body))
        if type == "IHDR" && !hasSRGB {
            let st: [UInt8] = Array("sRGB".utf8), sb: [UInt8] = [0]  // perceptual
            out += be32(1) + st + sb + be32(crc32(st + sb))
        }
    }
    return out
}

func encodePNG(_ img: CGImage) -> [UInt8] {
    var best: [UInt8]? = nil
    // ImageIO default filter vs. adaptive "all filters"; keep the smaller.
    let variants: [[CFString: Any]] = [
        [:],
        [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGCompressionFilter: 0xF8, kCGImagePropertyPNGInterlaceType: 0]],
    ]
    for props in variants {
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { continue }
        let bytes = stripPNG([UInt8](data as Data))
        if best == nil || bytes.count < best!.count { best = bytes }
    }
    return best!
}

func sha256(_ path: String) -> String {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/shasum"); p.arguments = ["-a", "256", path]
    let pipe = Pipe(); p.standardOutput = pipe
    try! p.run(); p.waitUntilExit()
    let s = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    return String(s.split(separator: " ").first ?? "")
}

func writeJSON(_ obj: Any, to path: String) {
    let data = try! JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
    try! (String(data: data, encoding: .utf8)! + "\n").write(toFile: path, atomically: true, encoding: .utf8)
}

// MARK: - Analysis

struct Analysis {
    var id: String
    var path: String
    var width = 0, height = 0
    var bbox = (x0: 0, y0: 0, x1: -1, y1: -1)  // inclusive, content pixels
    var pad = (top: 0.0, right: 0.0, bottom: 0.0, left: 0.0)
    var fill = 0.0
    var centroid = (x: 0.0, y: 0.0)              // fractions of the canvas
    var opaqueFraction = 0.0
    var hazeFraction = 0.0
    var errors: [String] = []
    var warnings: [String] = []
    var sha = ""
    var image: CGImage? = nil
}

func analyse(_ def: AssetDef, path: String) -> Analysis {
    var r = Analysis(id: def.id, path: path)
    guard let loaded = loadImage(path) else { r.errors.append("not a readable PNG"); return r }
    let (img, hasAlpha) = loaded
    r.image = img; r.width = img.width; r.height = img.height; r.sha = sha256(path)
    if img.width != img.height { r.errors.append("canvas \(img.width)×\(img.height) is not square") }
    if min(img.width, img.height) < 1024 { r.errors.append("canvas \(img.width)×\(img.height) is below 1024×1024") }
    else if img.width != 1024 || img.height != 1024 { r.warnings.append("canvas \(img.width)×\(img.height) (1024×1024 expected; accepted)") }
    if !hasAlpha { r.errors.append("no alpha channel (RGB PNG): masters must be RGBA with a transparent background") }
    let px = pixels(of: img)
    let w = px.w, h = px.h, n = w * h
    var minA: UInt8 = 255, opaque = 0, haze = 0
    var x0 = w, y0 = h, x1 = -1, y1 = -1
    var sx = 0.0, sy = 0.0, sa = 0.0
    for y in 0..<h {
        for x in 0..<w {
            let a = px.a(x, y)
            if a < minA { minA = a }
            if a >= 250 { opaque += 1 }
            if a > 0 && a <= 32 { haze += 1 }
            if a > alphaOn {
                if x < x0 { x0 = x }; if x > x1 { x1 = x }
                if y < y0 { y0 = y }; if y > y1 { y1 = y }
                let fa = Double(a); sx += fa * Double(x); sy += fa * Double(y); sa += fa
            }
        }
    }
    r.opaqueFraction = Double(opaque) / Double(n)
    r.hazeFraction = Double(haze) / Double(n)
    if minA == 255 { r.errors.append("fully opaque: no transparent pixel at all") }
    if x1 < 0 { r.errors.append("empty: no visible content"); return r }
    r.bbox = (x0, y0, x1, y1)
    r.pad = (Double(y0) / Double(h), Double(w - 1 - x1) / Double(w), Double(h - 1 - y1) / Double(h), Double(x0) / Double(w))
    r.fill = Double(max(x1 - x0 + 1, y1 - y0 + 1)) / Double(max(w, h))
    r.centroid = (sx / sa / Double(w), sy / sa / Double(h))

    // Corners (2 % squares) must be fully transparent: catches baked panels / cards.
    let c = max(4, w / 50)
    var cornerMax: UInt8 = 0
    for (cx, cy) in [(0, 0), (w - c, 0), (0, h - c), (w - c, h - c)] {
        for y in cy..<(cy + c) { for x in cx..<(cx + c) { cornerMax = max(cornerMax, px.a(x, y)) } }
    }
    if cornerMax > 2 { r.errors.append("corner pixels not transparent (max alpha \(cornerMax)): background panel or vignette baked in") }
    // Outer 2 px ring: content touching the edge = clipped art.
    var edgeMax: UInt8 = 0
    for y in 0..<h { for x in 0..<w where x < 2 || y < 2 || x >= w - 2 || y >= h - 2 { edgeMax = max(edgeMax, px.a(x, y)) } }
    if edgeMax > alphaOn { r.errors.append("content touches the canvas edge (max alpha \(edgeMax) in the outer 2 px): art is clipped") }
    if r.opaqueFraction > 0.85 { r.errors.append(String(format: "%.0f %% of the canvas is opaque: looks like a background panel", r.opaqueFraction * 100)) }
    if r.hazeFraction > 0.25 { r.warnings.append(String(format: "%.0f %% of the canvas is faint (alpha 1–32): baked glow or haze? the renderer adds its own glow", r.hazeFraction * 100)) }

    let spec = slots[def.slot]!
    let sides: [(String, Double, Double)] = [("top", r.pad.top, spec.minPad.top), ("right", r.pad.right, spec.minPad.right),
                                             ("bottom", r.pad.bottom, spec.minPad.bottom), ("left", r.pad.left, spec.minPad.left)]
    for (name, got, need) in sides where got + 1e-9 < need {
        r.errors.append(String(format: "%@ padding %.1f %% < %.0f %% safe area", name, got * 100, need * 100))
    }
    if r.fill < spec.minFill { r.errors.append(String(format: "content fills only %.0f %% of the canvas (≥ %.0f %% expected): too small", r.fill * 100, spec.minFill * 100)) }
    if def.slot == "tapButton" && r.centroid.x > 0.62 {
        r.warnings.append(String(format: "visual centre at x = %.0f %%: keep the weight in the left 75 %% so the TAP! label stays clear (QA-10)", r.centroid.x * 100))
    }
    if def.slot == "lifeLostEffect" && hypot(r.centroid.x - 0.5, r.centroid.y - 0.5) > 0.10 {
        r.warnings.append("feather is off-centre: it rotates around the canvas centre")
    }
    return r
}

func iou(_ a: Analysis, _ b: Analysis) -> Double {
    let ix0 = max(a.bbox.x0, b.bbox.x0), iy0 = max(a.bbox.y0, b.bbox.y0)
    let ix1 = min(a.bbox.x1, b.bbox.x1), iy1 = min(a.bbox.y1, b.bbox.y1)
    let inter = Double(max(0, ix1 - ix0 + 1) * max(0, iy1 - iy0 + 1))
    func area(_ r: Analysis) -> Double { Double((r.bbox.x1 - r.bbox.x0 + 1) * (r.bbox.y1 - r.bbox.y0 + 1)) }
    return inter / (area(a) + area(b) - inter)
}

// MARK: - Run

let fm = FileManager.default
var isDir: ObjCBool = false
guard fm.fileExists(atPath: sourceDir, isDirectory: &isDir), isDir.boolValue else { fail("source folder not found: \(sourceDir)") }
let files = (try? fm.contentsOfDirectory(atPath: sourceDir)) ?? []
let pngs = Set(files.filter { $0.lowercased().hasSuffix(".png") }.map { String($0.dropLast(4)) })
let known = Set(assets.map(\.id))
var globalErrors: [String] = []
let unknown = pngs.subtracting(known).sorted()
if !unknown.isEmpty { globalErrors.append("unknown file name(s), not an asset id: \(unknown.map { $0 + ".png" }.joined(separator: ", "))") }
let missing = known.subtracting(pngs).sorted()
if !missing.isEmpty && !allowPartial { globalErrors.append("missing master(s): \(missing.map { $0 + ".png" }.joined(separator: ", "))") }
let selected = assets.filter { pngs.contains($0.id) }
if allowPartial {
    for d in selected { if let p = d.pair, !pngs.contains(p) { globalErrors.append("\(d.id).png delivered without its pair \(p).png") } }
}

var results: [String: Analysis] = [:]
for d in selected { results[d.id] = analyse(d, path: "\(sourceDir)/\(d.id).png") }

// Active / lost pairs: same canvas, same silhouette footprint, same centre.
var pairNotes: [String] = []
for d in selected where d.pair != nil && !d.id.hasSuffix("_lost") {
    guard var a = results[d.id], var b = results[d.pair!], a.bbox.x1 >= 0, b.bbox.x1 >= 0 else { continue }
    var errs: [String] = []
    if a.width != b.width || a.height != b.height { errs.append("pair canvases differ (\(a.width)×\(a.height) vs \(b.width)×\(b.height))") }
    let o = iou(a, b)
    let dc = hypot(a.centroid.x - b.centroid.x, a.centroid.y - b.centroid.y)
    pairNotes.append(String(format: "%@ ↔ %@: bbox IoU %.3f, centroid shift %.1f %%", d.id, d.pair!, o, dc * 100))
    if o < 0.85 { errs.append(String(format: "active/lost bounding boxes differ (IoU %.2f < 0.85): the HUD would jump", o)) }
    if dc > 0.03 { errs.append(String(format: "active/lost centroids differ by %.1f %% of the canvas (> 3 %%)", dc * 100)) }
    a.errors += errs; b.errors += errs.map { $0 + " (pair)" }
    results[d.id] = a; results[d.pair!] = b
}

// Exports (rendered in memory, also in --check so sizes are reported).
struct Export { let scale: Int; let px: Int; let bytes: [UInt8] }
var exports: [String: [Export]] = [:]
for d in selected {
    guard let r = results[d.id], let img = r.image, r.errors.isEmpty || checkOnly, r.width == r.height else { continue }
    let spec = slots[d.slot]!
    var list: [Export] = []
    for scale in [2, 3] {
        let px = spec.pointSize * scale
        let data = encodePNG(downscale(img, to: px))
        list.append(Export(scale: scale, px: px, bytes: data))
        if data.count > spec.maxBytes {
            results[d.id]!.warnings.append("@\(scale)x export is \(data.count) bytes (> \(spec.maxBytes) budget)")
        }
    }
    exports[d.id] = list
}

let failed = !globalErrors.isEmpty || results.values.contains { !$0.errors.isEmpty }

// MARK: - Report

let reportBase = reportArg ?? "\(outDir ?? "design/cosmetics")/import_report"
var md = "# Cosmetic master import report\n\n"
md += "- Generator: `swift scripts/cosmetics/import_masters.swift`\n"
md += "- Source: `\(sourceDir)`\n"
md += "- Mode: \(checkOnly ? "**--check** (dry run, nothing written except this report)" : "export to `\(outDir ?? catalogRoot)` with status `\(status!)`")\n"
md += "- Result: **\(failed ? "FAILED" : "PASSED")** (\(selected.count) of \(assets.count) masters)\n\n"
if !globalErrors.isEmpty { md += "## Set errors\n\n" + globalErrors.map { "- \($0)\n" }.joined() + "\n" }
md += "## Per master\n\n| Asset | Slot | Canvas | Pad T/R/B/L % | Fill % | Centroid % | @2x / @3x bytes | Result |\n|---|---|---|---|---|---|---|---|\n"
var jsonRows: [[String: Any]] = []
for d in selected {
    let r = results[d.id]!
    let ex = exports[d.id] ?? []
    let bytes = ex.map { "\($0.bytes.count)" }.joined(separator: " / ")
    let verdict = r.errors.isEmpty ? (r.warnings.isEmpty ? "pass" : "pass (warnings)") : "**FAIL**"
    md += String(format: "| `%@` | %@ | %d×%d | %.1f / %.1f / %.1f / %.1f | %.0f | %.0f, %.0f | %@ | %@ |\n",
                 d.id, d.slot, r.width, r.height, r.pad.top * 100, r.pad.right * 100, r.pad.bottom * 100, r.pad.left * 100,
                 r.fill * 100, r.centroid.x * 100, r.centroid.y * 100, bytes.isEmpty ? "—" : bytes, verdict)
    jsonRows.append(["id": d.id, "slot": d.slot, "width": r.width, "height": r.height, "sha256": r.sha,
                     "padding": ["top": r.pad.top, "right": r.pad.right, "bottom": r.pad.bottom, "left": r.pad.left],
                     "fill": r.fill, "centroid": ["x": r.centroid.x, "y": r.centroid.y],
                     "exports": ex.map { ["scale": "\($0.scale)x", "pixels": "\($0.px)x\($0.px)", "bytes": $0.bytes.count] },
                     "errors": r.errors, "warnings": r.warnings])
}
let issues = selected.compactMap { d -> String? in
    let r = results[d.id]!
    if r.errors.isEmpty && r.warnings.isEmpty { return nil }
    return "- `\(d.id)`\n" + r.errors.map { "  - error: \($0)\n" }.joined() + r.warnings.map { "  - warning: \($0)\n" }.joined()
}
if !issues.isEmpty { md += "\n## Issues\n\n" + issues.joined() }
if !pairNotes.isEmpty { md += "\n## Active / lost pairs\n\n" + pairNotes.map { "- \($0)\n" }.joined() }
md += "\n## Export sizes\n\nLife icons 32 pt (64 / 96 px), emblems 96 pt (192 / 288 px), feather 56 pt (112 / 168 px), Game Over 168 pt (336 / 504 px).\n"
try? fm.createDirectory(atPath: (reportBase as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
try! md.write(toFile: reportBase + ".md", atomically: true, encoding: .utf8)
writeJSON(["source": sourceDir, "check": checkOnly, "passed": !failed, "setErrors": globalErrors, "masters": jsonRows], to: reportBase + ".json")

print(md)
if failed {
    print("FAILED: nothing was written to the asset catalog or the manifest. Report: \(reportBase).md")
    exit(1)
}
if checkOnly {
    print("OK (--check): every master passes; nothing written except \(reportBase).md/.json")
    exit(0)
}

// MARK: - Write exports

func imagesetContents(_ id: String) -> [String: Any] {
    ["images": [["idiom": "universal", "scale": "1x"],
                ["filename": "\(id)@2x.png", "idiom": "universal", "scale": "2x"],
                ["filename": "\(id)@3x.png", "idiom": "universal", "scale": "3x"]],
     "info": ["author": "xcode", "version": 1],
     "properties": ["preserves-vector-representation": false]]
}

let root = outDir ?? catalogRoot
var written: [String: [[String: Any]]] = [:]
for d in selected {
    let set = "\(root)/\(d.folder)/\(d.id).imageset"
    try! fm.createDirectory(atPath: set, withIntermediateDirectories: true)
    let contents = "\(set)/Contents.json"
    if outDir != nil || !fm.fileExists(atPath: contents) { writeJSON(imagesetContents(d.id), to: contents) }
    var outs: [[String: Any]] = []
    for e in exports[d.id]! {
        let path = "\(set)/\(d.id)@\(e.scale)x.png"
        try! Data(e.bytes).write(to: URL(fileURLWithPath: path))
        outs.append(["scale": "\(e.scale)x", "pixels": "\(e.px)x\(e.px)", "bytes": e.bytes.count, "file": path])
    }
    written[d.id] = outs
}

// MARK: - Manifest

guard let mdata = fm.contents(atPath: manifestPath),
      var manifest = (try? JSONSerialization.jsonObject(with: mdata)) as? [String: Any],
      var list = manifest["assets"] as? [[String: Any]] else { fail("cannot read \(manifestPath)") }
for i in list.indices {
    guard let id = list[i]["id"] as? String, let outs = written[id], let r = results[id], let def = assets.first(where: { $0.id == id }) else { continue }
    let spec = slots[def.slot]!
    let master: [String: Any] = ["file": "\(sourceDir)/\(id).png", "sha256": r.sha, "pixels": "\(r.width)x\(r.height)"]
        .merging(svgDir.map { ["svg": "\($0)/\(id).svg"] } ?? [:]) { a, _ in a }
    if outDir != nil {
        list[i]["fallback"] = ["status": status!, "master": master, "canvasPt": spec.pointSize, "outputs": outs,
                               "note": "Not in the catalog. Original SVG fallback for dev/QA; switch only on owner request."]
    } else {
        if list[i]["previousSource"] == nil, let src = list[i]["source"] { list[i]["previousSource"] = src }
        list[i]["source"] = master
        list[i]["canvasPt"] = spec.pointSize
        list[i]["outputs"] = outs
        list[i]["totalBytes"] = outs.reduce(0) { $0 + ($1["bytes"] as! Int) }
        list[i]["readiness"] = status!
        list[i]["transparency"] = "RGBA PNG exported from a transparent master (import_masters.swift)"
        list[i]["scaleFrom3xSource"] = Double(spec.pointSize * 3) / Double(r.width)
        list[i]["upscaled"] = false
        list[i]["importedBy"] = "scripts/cosmetics/import_masters.swift"
        if let ownerApproved { list[i]["ownerApproval"] = ownerApproved } else { list[i].removeValue(forKey: "ownerApproval") }
        if status == "fallback" {
            list[i]["license"] = "Original SVG fallback authored for PerfectTap (docs/cosmetics/ART_PROVENANCE.md). Dev/QA only unless the owner approves."
        } else {
            list[i]["license"] = "Owner-supplied master; provenance and attestation in docs/cosmetics/ART_PROVENANCE.md."
        }
    }
}
manifest["assets"] = list
manifest["totalBytes"] = list.reduce(0) { $0 + (($1["totalBytes"] as? Int) ?? 0) }
if outDir == nil { manifest["importer"] = "scripts/cosmetics/import_masters.swift" }
writeJSON(manifest, to: manifestPath)

// Import-status block in ASSET_MANIFEST.md (the rest of that file belongs to extract_assets.swift).
if var text = try? String(contentsOfFile: manifestMD, encoding: .utf8) {
    let begin = "<!-- import-status:begin -->", end = "<!-- import-status:end -->"
    var block = "\(begin)\n## Import status (written by `import_masters.swift`)\n\n"
    block += "| Asset | Catalog readiness | Catalog canvas | Fallback exports |\n|---|---|---|---|\n"
    for a in list where (a["outputs"] as? [Any]) != nil {
        let fb = (a["fallback"] as? [String: Any]).map { f -> String in
            let o = (f["outputs"] as? [[String: Any]]) ?? []
            return o.map { "\($0["pixels"]!) (\($0["bytes"]!) B)" }.joined(separator: ", ")
        } ?? "—"
        block += "| `\(a["id"]!)` | \(a["readiness"]!) | \(a["canvasPt"]!) pt | \(fb) |\n"
    }
    block += "\n`extract_assets.swift` refuses to run while any catalog asset is imported (readiness `final` or `fallback`) unless `--overwrite-imported-art` is passed.\n\(end)"
    if let r1 = text.range(of: begin), let r2 = text.range(of: end) {
        text.replaceSubrange(r1.lowerBound..<r2.upperBound, with: block)
    } else {
        text += (text.hasSuffix("\n\n") ? "" : "\n") + block + "\n"
    }
    try! text.write(toFile: manifestMD, atomically: true, encoding: .utf8)
}

print("Wrote \(selected.count) asset(s) to \(root); manifest updated (\(outDir == nil ? "readiness=\(status!)" : "fallback records")).")
