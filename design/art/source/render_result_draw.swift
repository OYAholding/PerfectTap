// Renders design/art/masters/result_draw.png (1024 x 1024, transparent).
// Original procedural 3D geometry for PerfectTap 1.2.1: no third-party models, images or fonts.
// Owner revision 2026-12-18: the draw symbol must be a clear, premium 3D equals sign.
//
//   swift design/art/source/render_result_draw.swift <out.png>
import AppKit
import Metal
import SceneKit

let out = CommandLine.arguments.dropFirst().first ?? "result_draw.png"
let side = 1024, oversample = 2

func color(_ hex: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
}

// Studio environment: dark room, bright softbox upper left, warm strip on the right.
let env = NSImage(size: NSSize(width: 1024, height: 512), flipped: false) { r in
    NSGradient(colors: [color(0x1A1410), color(0x4A4450), color(0xB9BECB)])!.draw(in: r, angle: 90)
    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ c: NSColor) {
        c.setFill(); NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: 24, yRadius: 24).fill()
    }
    box(120, 300, 230, 150, .white); box(430, 360, 160, 90, .white)
    box(470, 150, 90, 190, color(0xFFF3DC)); box(700, 180, 70, 240, color(0xFFC470)); box(880, 260, 90, 140, color(0x9DBBFF))
    return true
}

func pbr(_ c: NSColor, metal: CGFloat, rough: CGFloat, coat: CGFloat = 0) -> SCNMaterial {
    let m = SCNMaterial(); m.lightingModel = .physicallyBased
    m.diffuse.contents = c; m.metalness.contents = metal; m.roughness.contents = rough
    m.clearCoat.contents = coat; m.clearCoatRoughness.contents = 0.06
    return m
}
let bar = pbr(color(0xFFD46A), metal: 0.45, rough: 0.24, coat: 1)
let gold = pbr(color(0xFFBE3C), metal: 1, rough: 0.2), deepGold = pbr(color(0xE58A1C), metal: 1, rough: 0.26)
let enamel = pbr(color(0x0A1F86), metal: 0.3, rough: 0.28, coat: 1)

let scene = SCNScene(); scene.background.contents = NSColor.clear
scene.lightingEnvironment.contents = env; scene.lightingEnvironment.intensity = 1.9
let root = SCNNode(); scene.rootNode.addChildNode(root)

func add(_ g: SCNGeometry, _ m: SCNMaterial, _ p: SCNVector3, upright: Bool = false) {
    g.materials = [m]; let n = SCNNode(geometry: g); n.position = p
    if upright { n.eulerAngles.x = .pi / 2 }
    root.addChildNode(n)
}
func ring(_ r: CGFloat, _ pipe: CGFloat, _ m: SCNMaterial, _ z: CGFloat) {
    let t = SCNTorus(ringRadius: r, pipeRadius: pipe); t.ringSegmentCount = 180; t.pipeSegmentCount = 72
    add(t, m, SCNVector3(0, 0, z), upright: true)
}
// Medallion: enamel disc, broad gold rim, thin inner ring.
let disc = SCNCylinder(radius: 3.55, height: 0.7); disc.radialSegmentCount = 180
add(disc, enamel, SCNVector3(0, 0, -0.1), upright: true)
ring(3.62, 0.46, gold, 0.1); ring(3.05, 0.09, deepGold, 0.3)
// The equals sign: two identical bevelled bars, equal width, height and spacing.
let path = { () -> NSBezierPath in
    let p = NSBezierPath(roundedRect: NSRect(x: -2.1, y: -0.58, width: 4.2, height: 1.16), xRadius: 0.36, yRadius: 0.36); p.flatness = 0.005; return p
}
for y in [0.9, -0.9] as [CGFloat] {
    let s = SCNShape(path: path(), extrusionDepth: 1.3); s.chamferRadius = 0.34; s.chamferMode = .both
    let round = NSBezierPath(); round.move(to: NSPoint(x: 0, y: 1)); round.curve(to: NSPoint(x: 1, y: 0), controlPoint1: NSPoint(x: 0.55, y: 1), controlPoint2: NSPoint(x: 1, y: 0.55))
    round.flatness = 0.02; s.chamferProfile = round
    add(s, bar, SCNVector3(0, y, 0.85))
}
root.eulerAngles = SCNVector3(0.14, 0.2, 0)

func light(_ type: SCNLight.LightType, _ intensity: CGFloat, _ c: NSColor, _ p: SCNVector3, shadow: Bool = false) {
    let n = SCNNode(); let l = SCNLight(); l.type = type; l.intensity = intensity; l.color = c
    l.castsShadow = shadow; l.shadowRadius = 10; l.shadowSampleCount = 32; l.shadowMapSize = CGSize(width: 4096, height: 4096)
    l.shadowColor = NSColor(white: 0, alpha: 0.55); l.orthographicScale = 6
    n.light = l; n.position = p; n.look(at: SCNVector3Zero); scene.rootNode.addChildNode(n)
}
light(.directional, 1100, .white, SCNVector3(-5, 7, 9), shadow: true)
light(.directional, 350, color(0xFFB35C), SCNVector3(7, -3, 6))

let cam = SCNNode(); cam.camera = SCNCamera(); cam.camera!.fieldOfView = 24; cam.camera!.wantsHDR = false
cam.position = SCNVector3(0, 0, 23.5); scene.rootNode.addChildNode(cam)

let r = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil); r.scene = scene; r.pointOfView = cam
let big = r.snapshot(atTime: 0, with: CGSize(width: side * oversample, height: side * oversample), antialiasingMode: .multisampling4X)
let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.interpolationQuality = .high
ctx.draw(big.cgImage(forProposedRect: nil, context: nil, hints: nil)!, in: CGRect(x: 0, y: 0, width: side, height: side))
let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
