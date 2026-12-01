// Draws the Limpet app icon: a limpet shell on a rock, on a sea-blue tile.
// Usage: swift assets/make-icon.swift <output.png>
// To refresh assets/AppIcon.icns, render 1024 points, then make an iconset with sips and run iconutil.

import AppKit

let canvas: CGFloat = 1024
// Apple's macOS icon grid: an 824-point tile, inset 100 points, corner radius 185.
let tileInset: CGFloat = 100
let tileRadius: CGFloat = 185

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func gradient(_ colors: [CGColor]) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: nil)!
}

let output = CommandLine.arguments.dropFirst().first ?? "AppIcon.png"
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let context = CGContext(data: nil, width: Int(canvas), height: Int(canvas), bitsPerComponent: 8,
                        bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

// Tile with a soft drop shadow, then clip everything else to it.
let tileRect = CGRect(x: tileInset, y: tileInset, width: canvas - 2 * tileInset, height: canvas - 2 * tileInset)
let tile = CGPath(roundedRect: tileRect, cornerWidth: tileRadius, cornerHeight: tileRadius, transform: nil)
context.saveGState()
context.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0x000000, 0.35))
context.addPath(tile)
context.setFillColor(color(0x1B6F93))
context.fillPath()
context.restoreGState()

context.addPath(tile)
context.clip()

// Sea: lighter at the surface.
context.drawLinearGradient(gradient([color(0x5BC0DE), color(0x14567A)]),
                           start: CGPoint(x: 0, y: tileRect.maxY), end: CGPoint(x: 0, y: tileRect.minY), options: [])

// Rock along the bottom, with a gently uneven top edge.
let rockTop: CGFloat = 370
let rock = CGMutablePath()
rock.move(to: CGPoint(x: 0, y: 0))
rock.addLine(to: CGPoint(x: 0, y: rockTop - 10))
rock.addCurve(to: CGPoint(x: canvas, y: rockTop - 20),
              control1: CGPoint(x: 340, y: rockTop + 25), control2: CGPoint(x: 700, y: rockTop - 35))
rock.addLine(to: CGPoint(x: canvas, y: 0))
rock.closeSubpath()
context.saveGState()
context.addPath(rock)
context.clip()
context.drawLinearGradient(gradient([color(0x5D6873), color(0x2C343C)]),
                           start: CGPoint(x: 0, y: rockTop), end: CGPoint(x: 0, y: tileRect.minY), options: [])
context.restoreGState()

// Shell: a low, broad cone, apex a little forward of centre, as limpets grow.
let apex = CGPoint(x: 560, y: 640)
let baseLeft = CGPoint(x: 196, y: 374)
let baseRight = CGPoint(x: 828, y: 362)

let shell = CGMutablePath()
shell.move(to: baseLeft)
shell.addCurve(to: apex, control1: CGPoint(x: 236, y: 520), control2: CGPoint(x: 420, y: 640))
shell.addCurve(to: baseRight, control1: CGPoint(x: 690, y: 640), control2: CGPoint(x: 806, y: 520))
shell.addQuadCurve(to: baseLeft, control: CGPoint(x: 512, y: 344))
shell.closeSubpath()

// Contact shadow where the shell sits on the rock.
context.saveGState()
context.setFillColor(color(0x000000, 0.3))
context.fillEllipse(in: CGRect(x: 170, y: 336, width: 690, height: 52))
context.restoreGState()

context.saveGState()
context.addPath(shell)
context.clip()
context.drawLinearGradient(gradient([color(0xFBF0D9), color(0xE2C48F), color(0xA97C45)]),
                           start: CGPoint(x: 330, y: 600), end: CGPoint(x: 780, y: 380),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

// Ribs fanning from the apex to the rim, spread past the rim so they stay
// evenly spaced instead of bunching at the tip.
context.setStrokeColor(color(0x7A5530, 0.5))
context.setLineWidth(11)
context.setLineCap(.round)
let ribCount = 9
let fanLeft: CGFloat = 40, fanRight: CGFloat = 1000, fanFloor: CGFloat = 250
for rib in 0..<ribCount {
    let fraction = CGFloat(rib + 1) / CGFloat(ribCount + 1)
    context.move(to: apex)
    context.addLine(to: CGPoint(x: fanLeft + (fanRight - fanLeft) * fraction, y: fanFloor))
}
context.strokePath()
context.restoreGState()

context.addPath(shell)
context.setStrokeColor(color(0x5E4226))
context.setLineWidth(9)
context.setLineJoin(.round)
context.strokePath()

let image = context.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
