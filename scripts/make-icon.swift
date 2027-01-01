// Draws app/AppIcon.icns. Run it after changing the drawing: swift scripts/make-icon.swift
import AppKit

let canvas: CGFloat = 1024
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: Int) -> CGColor {
    CGColor(colorSpace: sRGB, components: [CGFloat(hex >> 16 & 255) / 255, CGFloat(hex >> 8 & 255) / 255, CGFloat(hex & 255) / 255, 1])!
}

/// One sound that goes to three places.
func draw(_ context: CGContext) {
    // The shape and margin of macOS app icons.
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: tile, cornerWidth: 186, cornerHeight: 186, transform: nil)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: CGColor(gray: 0, alpha: 0.3))
    context.addPath(shape)
    context.setFillColor(color(0x3A4CE0))
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(shape)
    context.clip()
    let gradient = CGGradient(colorsSpace: sRGB, colors: [color(0x38B6FF), color(0x3A3FD8)] as CFArray, locations: [0, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 300, y: 924), end: CGPoint(x: 724, y: 100), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    context.restoreGState()

    let start = CGPoint(x: 322, y: 512), white = CGColor(gray: 1, alpha: 1)
    let ends = [724, 512, 300].map { CGPoint(x: 706, y: CGFloat($0)) }
    context.setStrokeColor(white)
    context.setFillColor(white)
    context.setLineWidth(46)
    for end in ends {
        context.move(to: start)
        context.addCurve(to: end, control1: CGPoint(x: 540, y: start.y), control2: CGPoint(x: 490, y: end.y))
        context.strokePath()
    }
    func dot(_ center: CGPoint, _ radius: CGFloat) {
        context.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius))
    }
    dot(start, 92)
    ends.forEach { dot($0, 62) }
}

func png(_ pixels: Int) -> Data {
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.scaleBy(x: CGFloat(pixels) / canvas, y: CGFloat(pixels) / canvas)
    context.interpolationQuality = .high
    draw(context)
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

let folder = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: folder) }
for size in [16, 32, 128, 256, 512] {
    try png(size).write(to: folder.appendingPathComponent("icon_\(size)x\(size).png"))
    try png(size * 2).write(to: folder.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let target = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("app/AppIcon.icns")
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["--convert", "icns", "--output", target.path, folder.path]
try tool.run()
tool.waitUntilExit()
guard tool.terminationStatus == 0 else { fatalError("iconutil failed") }
print("Made \(target.lastPathComponent)")
