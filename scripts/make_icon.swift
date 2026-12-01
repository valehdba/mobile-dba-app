#!/usr/bin/env swift
// Draws the MobileDBA app icon (1024x1024, opaque, no rounded corners: iOS applies the mask) with CoreGraphics.
//
//   swift scripts/make_icon.swift [output.png]     default: ios/MobileDBA/Assets.xcassets/AppIcon.appiconset/AppIcon.png
//
// A database cylinder with a heartbeat line across it ("monitoring a database"), on a navy-to-teal background. Bold shapes and
// high contrast so it still reads at the smallest home-screen size.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let size = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1]
    : "ios/MobileDBA/Assets.xcassets/AppIcon.appiconset/AppIcon.png"

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!
// noneSkipLast = no alpha channel: App Store icons must be opaque.
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
ctx.translateBy(x: 0, y: CGFloat(size))
ctx.scaleBy(x: 1, y: -1)  // work with the origin at the top left, y growing downward

// Background: navy at the top to teal at the bottom.
let gradient = CGGradient(colorsSpace: space, colors: [color(0x0B1F3A), color(0x0E7490)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: CGFloat(size)), options: [])

// The cylinder.
let cx: CGFloat = 512, rx: CGFloat = 270, ry: CGFloat = 86
let topY: CGFloat = 300, bottomY: CGFloat = 724

func halfEllipse(_ path: CGMutablePath, y: CGFloat, lower: Bool, from left: Bool) {
    let steps = 240
    for i in 0 ... steps {
        let t = CGFloat(i) / CGFloat(steps) * .pi          // 0...pi
        let angle = left ? .pi - t : t                      // left-to-right or right-to-left
        let x = cx + rx * cos(angle)
        let yy = y + (lower ? 1 : -1) * ry * sin(angle)
        i == 0 && path.isEmpty ? path.move(to: CGPoint(x: x, y: yy)) : path.addLine(to: CGPoint(x: x, y: yy))
    }
}

// Soft shadow under the cylinder so it lifts off the background.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: 22), blur: 46, color: color(0x000000, 0.35))
let body = CGMutablePath()
body.move(to: CGPoint(x: cx - rx, y: topY))
body.addLine(to: CGPoint(x: cx - rx, y: bottomY))
halfEllipse(body, y: bottomY, lower: true, from: true)   // round bottom, left to right
body.addLine(to: CGPoint(x: cx + rx, y: topY))
halfEllipse(body, y: topY, lower: false, from: false)    // top edge back to the left
body.closeSubpath()
ctx.setFillColor(color(0xF1F5F9))
ctx.addPath(body)
ctx.fillPath()
ctx.restoreGState()

// Top face, a little lighter and tinted.
ctx.setFillColor(color(0xCFFAFE))
ctx.addEllipse(in: CGRect(x: cx - rx, y: topY - ry, width: 2 * rx, height: 2 * ry))
ctx.fillPath()

// The two "disk" seams, clipped to the cylinder so their rounded ends cannot poke out past its edges.
ctx.saveGState()
ctx.addPath(body)
ctx.clip()
ctx.setStrokeColor(color(0x0E7490, 0.85))
ctx.setLineWidth(26)
ctx.setLineCap(.butt)
for y in [topY + (bottomY - topY) / 3, topY + 2 * (bottomY - topY) / 3] {
    let seam = CGMutablePath()
    halfEllipse(seam, y: y, lower: true, from: true)
    ctx.addPath(seam)
    ctx.strokePath()
}
ctx.restoreGState()

// The heartbeat: a dark outline for contrast against the pale cylinder, then the green line, running past both edges.
let pulse: [CGPoint] = [(130, 548), (326, 548), (392, 496), (434, 548), (474, 548), (528, 372), (584, 716), (630, 548), (894, 548)]
    .map { CGPoint(x: $0.0, y: $0.1) }
let line = CGMutablePath()
line.addLines(between: pulse)
ctx.setLineJoin(.round)
ctx.setLineCap(.round)
for (width, hex) in [(CGFloat(64), UInt32(0x0B1F3A)), (CGFloat(36), UInt32(0x22C55E))] {
    ctx.setStrokeColor(color(hex))
    ctx.setLineWidth(width)
    ctx.addPath(line)
    ctx.strokePath()
}

// Write the PNG.
let image = ctx.makeImage()!
try FileManager.default.createDirectory(atPath: (out as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: out) as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else { fatalError("could not write \(out)") }
print("wrote \(out) (\(size)x\(size))")
