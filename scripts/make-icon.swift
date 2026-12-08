// Draws the app icon: a disk-usage treemap inside a rounded square. Run: swift scripts/make-icon.swift OUT.png
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.dropFirst().first ?? "icon.png"
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()
let ctx = NSGraphicsContext.current!.cgContext

// macOS icon grid: 824 pt body centred in 1024, corner radius ~185.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let shape = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: NSColor.black.withAlphaComponent(0.35).cgColor)
ctx.addPath(shape)
ctx.setFillColor(NSColor(calibratedRed: 0.10, green: 0.12, blue: 0.16, alpha: 1).cgColor)
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(shape)
ctx.clip()
// Treemap tiles in the four cost colours.
let green = NSColor(calibratedRed: 0.20, green: 0.66, blue: 0.42, alpha: 1)
let blue = NSColor(calibratedRed: 0.24, green: 0.50, blue: 0.86, alpha: 1)
let purple = NSColor(calibratedRed: 0.58, green: 0.40, blue: 0.84, alpha: 1)
let red = NSColor(calibratedRed: 0.86, green: 0.36, blue: 0.30, alpha: 1)
let inset: CGFloat = 170
let area = CGRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
let gap: CGFloat = 18
let tiles: [(CGRect, NSColor)] = [
    (CGRect(x: area.minX, y: area.minY, width: area.width * 0.58, height: area.height), blue),
    (CGRect(x: area.minX + area.width * 0.58, y: area.minY + area.height * 0.45, width: area.width * 0.42, height: area.height * 0.55), green),
    (CGRect(x: area.minX + area.width * 0.58, y: area.minY + area.height * 0.18, width: area.width * 0.42, height: area.height * 0.27), purple),
    (CGRect(x: area.minX + area.width * 0.58, y: area.minY, width: area.width * 0.42, height: area.height * 0.18), red),
]
for (r, c) in tiles {
    let rr = r.insetBy(dx: gap / 2, dy: gap / 2)
    ctx.addPath(CGPath(roundedRect: rr, cornerWidth: 36, cornerHeight: 36, transform: nil))
    ctx.setFillColor(c.cgColor)
    ctx.fillPath()
}
// Sub-tiles inside the big blue block.
let big = tiles[0].0.insetBy(dx: gap / 2, dy: gap / 2)
for (i, f) in [0.5, 0.3, 0.2].enumerated() {
    let y = big.minY + big.height * CGFloat([0, 0.5, 0.8][i])
    let r = CGRect(x: big.minX + 28, y: y + 28, width: big.width - 56, height: big.height * CGFloat(f) - 40)
    ctx.addPath(CGPath(roundedRect: r, cornerWidth: 22, cornerHeight: 22, transform: nil))
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.16).cgColor)
    ctx.fillPath()
}
ctx.restoreGState()
image.unlockFocus()

let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
