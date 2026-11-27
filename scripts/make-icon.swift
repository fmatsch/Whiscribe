// Erzeugt das App-Icon: swift scripts/make-icon.swift <ausgabe.png> [größe]
import AppKit

let args = CommandLine.arguments
let out = args.count > 1 ? args[1] : "icon.png"
let size = CGFloat(args.count > 2 ? Double(args[2])! : 1024)

let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()
let inset = size * 0.09
let rect = NSRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
let path = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.225, yRadius: rect.width * 0.225)
NSGradient(colors: [NSColor(red: 0.13, green: 0.20, blue: 0.42, alpha: 1),
                    NSColor(red: 0.36, green: 0.27, blue: 0.78, alpha: 1)])!.draw(in: path, angle: -60)

// Wellenform-Balken
let bars: [CGFloat] = [0.22, 0.42, 0.68, 0.48, 0.82, 0.56, 0.34, 0.6, 0.28]
let barW = rect.width * 0.052, gap = rect.width * 0.038
let total = CGFloat(bars.count) * barW + CGFloat(bars.count - 1) * gap
var x = rect.midX - total / 2
let midY = rect.midY + rect.height * 0.06
NSColor.white.setFill()
for h in bars {
    let bh = rect.height * 0.5 * h
    NSBezierPath(roundedRect: NSRect(x: x, y: midY - bh / 2, width: barW, height: bh),
                 xRadius: barW / 2, yRadius: barW / 2).fill()
    x += barW + gap
}
// Textzeilen darunter (Transkript)
NSColor.white.withAlphaComponent(0.55).setFill()
for (i, w) in [0.62, 0.44].enumerated() {
    let lw = rect.width * CGFloat(w), lh = rect.height * 0.045
    let ly = rect.minY + rect.height * 0.2 - CGFloat(i) * lh * 1.9
    NSBezierPath(roundedRect: NSRect(x: rect.midX - lw / 2, y: ly, width: lw, height: lh),
                 xRadius: lh / 2, yRadius: lh / 2).fill()
}
// Roter Aufnahmepunkt
NSColor(red: 0.95, green: 0.27, blue: 0.27, alpha: 1).setFill()
let d = rect.width * 0.13
NSBezierPath(ovalIn: NSRect(x: rect.maxX - d * 1.55, y: rect.maxY - d * 1.55, width: d, height: d)).fill()
image.unlockFocus()

let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
