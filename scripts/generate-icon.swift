import AppKit
import Foundation

guard CommandLine.arguments.count == 2 else { exit(2) }
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let iconset = root.appendingPathComponent("FindAnything.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
var iconBlocks = Data()
let blockTypes = [16: "icp4", 32: "icp5", 64: "icp6", 128: "ic07", 256: "ic08", 512: "ic09", 1024: "ic10"]
var savedSizes = Set<Int>()

func bigEndianLength(_ length: Int) -> Data {
    var value = UInt32(length).bigEndian
    return withUnsafeBytes(of: &value) { Data($0) }
}

func makeShadow(blur: CGFloat, yOffset: CGFloat, alpha: CGFloat) -> NSShadow {
    let shadow = NSShadow()
    shadow.shadowBlurRadius = blur
    shadow.shadowOffset = NSSize(width: 0, height: yOffset)
    shadow.shadowColor = NSColor(red: 0.02, green: 0.12, blue: 0.11, alpha: alpha)
    return shadow
}

func drawIcon(in cgContext: CGContext) {
    // 1. Squircle base with soft ambient Dock shadow and layered teal lighting
    let squircleRect = NSRect(x: 82, y: 82, width: 860, height: 860)
    let squircle = NSBezierPath(roundedRect: squircleRect, xRadius: 192, yRadius: 192)

    NSGraphicsContext.saveGraphicsState()
    makeShadow(blur: 28, yOffset: -14, alpha: 0.30).set()
    NSColor(red: 0.06, green: 0.27, blue: 0.26, alpha: 1).setFill()
    squircle.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.saveGraphicsState()
    squircle.addClip()

    let baseGradient = NSGradient(colorsAndLocations:
        (NSColor(red: 0.14, green: 0.52, blue: 0.48, alpha: 1), 0.0),
        (NSColor(red: 0.09, green: 0.39, blue: 0.37, alpha: 1), 0.52),
        (NSColor(red: 0.05, green: 0.23, blue: 0.23, alpha: 1), 1.0)
    )
    baseGradient?.draw(in: squircle, angle: -65)

    // Soft overhead radial highlight for macOS depth
    let glowGradient = NSGradient(
        starting: NSColor(red: 0.55, green: 0.92, blue: 0.84, alpha: 0.24),
        ending: NSColor(red: 0.55, green: 0.92, blue: 0.84, alpha: 0.0)
    )
    glowGradient?.draw(
        fromCenter: NSPoint(x: 340, y: 820),
        radius: 20,
        toCenter: NSPoint(x: 420, y: 740),
        radius: 560,
        options: [.drawsBeforeStartingLocation]
    )

    // Subtle bottom vignette
    let bottomShade = NSGradient(
        starting: NSColor(red: 0.0, green: 0.06, blue: 0.06, alpha: 0.22),
        ending: NSColor(red: 0.0, green: 0.06, blue: 0.06, alpha: 0.0)
    )
    bottomShade?.draw(in: NSRect(x: 82, y: 82, width: 860, height: 280), angle: 90)

    // Inner glass bevel rim
    let innerRim = NSBezierPath(roundedRect: squircleRect.insetBy(dx: 4, dy: 4), xRadius: 188, yRadius: 188)
    let rimGradient = NSGradient(
        starting: NSColor(white: 1.0, alpha: 0.34),
        ending: NSColor(white: 1.0, alpha: 0.04)
    )
    NSGraphicsContext.saveGraphicsState()
    innerRim.lineWidth = 5
    cgContext.setLineWidth(5)
    let stroked = innerRim.cgPath.copy(strokingWithWidth: 5, lineCap: .round, lineJoin: .round, miterLimit: 10)
    cgContext.addPath(stroked)
    cgContext.clip()
    rimGradient?.draw(in: squircleRect, angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // 2. Back archive sheet (gives layered library depth)
    NSGraphicsContext.saveGraphicsState()
    let backTransform = NSAffineTransform()
    backTransform.translateX(by: 430, yBy: 525)
    backTransform.rotate(byDegrees: 5.5)
    backTransform.translateX(by: -430, yBy: -525)
    backTransform.concat()
    let backSheet = NSBezierPath(roundedRect: NSRect(x: 222, y: 274, width: 410, height: 520), xRadius: 38, yRadius: 38)
    makeShadow(blur: 20, yOffset: -10, alpha: 0.16).set()
    NSColor(red: 0.84, green: 0.91, blue: 0.87, alpha: 0.48).setFill()
    backSheet.fill()
    NSGraphicsContext.restoreGraphicsState()

    // 3. Foreground parchment document card
    let docRect = NSRect(x: 256, y: 238, width: 428, height: 548)
    let document = NSBezierPath(roundedRect: docRect, xRadius: 40, yRadius: 40)

    NSGraphicsContext.saveGraphicsState()
    makeShadow(blur: 32, yOffset: -16, alpha: 0.28).set()
    NSColor(red: 0.97, green: 0.96, blue: 0.91, alpha: 1).setFill()
    document.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.saveGraphicsState()
    document.addClip()
    let paperGradient = NSGradient(
        starting: NSColor(red: 0.995, green: 0.99, blue: 0.96, alpha: 1),
        ending: NSColor(red: 0.91, green: 0.90, blue: 0.84, alpha: 1)
    )
    paperGradient?.draw(in: document, angle: -90)

    // Accent heading bar at top of document
    let titleBar = NSBezierPath(roundedRect: NSRect(x: 316, y: 696, width: 174, height: 24), xRadius: 12, yRadius: 12)
    NSColor(red: 0.10, green: 0.45, blue: 0.42, alpha: 0.85).setFill()
    titleBar.fill()

    // Highlighted passage band (representing exact match discovery)
    let highlightBand = NSBezierPath(roundedRect: NSRect(x: 302, y: 546, width: 320, height: 54), xRadius: 14, yRadius: 14)
    NSColor(red: 0.27, green: 0.72, blue: 0.62, alpha: 0.24).setFill()
    highlightBand.fill()

    // Crisp text lines
    let lineSpecs: [(y: CGFloat, width: CGFloat, color: NSColor)] = [
        (642, 294, NSColor(red: 0.12, green: 0.36, blue: 0.34, alpha: 0.24)),
        (566, 268, NSColor(red: 0.08, green: 0.38, blue: 0.35, alpha: 0.72)),
        (498, 250, NSColor(red: 0.12, green: 0.36, blue: 0.34, alpha: 0.22)),
        (434, 180, NSColor(red: 0.12, green: 0.36, blue: 0.34, alpha: 0.18)),
        (370, 145, NSColor(red: 0.12, green: 0.36, blue: 0.34, alpha: 0.14))
    ]
    for spec in lineSpecs {
        let bar = NSBezierPath(roundedRect: NSRect(x: 316, y: spec.y, width: spec.width, height: 18), xRadius: 9, yRadius: 9)
        spec.color.setFill()
        bar.fill()
    }
    NSGraphicsContext.restoreGraphicsState()

    // Subtle crisp paper edge highlight
    NSColor(white: 1.0, alpha: 0.65).setStroke()
    document.lineWidth = 3
    document.stroke()

    // 4. Dimensional magnifier handle + metallic collar
    let lensCenter = NSPoint(x: 598, y: 392)
    let lensRadius: CGFloat = 132

    NSGraphicsContext.saveGraphicsState()
    makeShadow(blur: 24, yOffset: -14, alpha: 0.30).set()

    let handleStart = NSPoint(x: lensCenter.x + 92, y: lensCenter.y - 92)
    let handleEnd = NSPoint(x: 804, y: 186)

    // Handle outer metallic body with crisp contrast against deep teal base
    let handlePath = NSBezierPath()
    handlePath.move(to: handleStart)
    handlePath.line(to: handleEnd)
    handlePath.lineWidth = 56
    handlePath.lineCapStyle = .round
    NSColor(red: 0.14, green: 0.44, blue: 0.42, alpha: 1).setStroke()
    handlePath.stroke()

    // Handle subtle lower shading for cylindrical depth
    let handleShade = NSBezierPath()
    handleShade.move(to: NSPoint(x: handleStart.x - 9, y: handleStart.y - 9))
    handleShade.line(to: NSPoint(x: handleEnd.x - 9, y: handleEnd.y - 9))
    handleShade.lineWidth = 18
    handleShade.lineCapStyle = .round
    NSColor(red: 0.04, green: 0.19, blue: 0.19, alpha: 0.55).setStroke()
    handleShade.stroke()

    // Handle specular cylindrical ridge
    let handleHighlight = NSBezierPath()
    handleHighlight.move(to: NSPoint(x: handleStart.x + 8, y: handleStart.y + 8))
    handleHighlight.line(to: NSPoint(x: handleEnd.x + 8, y: handleEnd.y + 8))
    handleHighlight.lineWidth = 14
    handleHighlight.lineCapStyle = .round
    NSColor(red: 0.56, green: 0.89, blue: 0.81, alpha: 0.62).setStroke()
    handleHighlight.stroke()

    // Bright metallic ferrule / collar
    let collar = NSBezierPath()
    collar.move(to: NSPoint(x: handleStart.x - 4, y: handleStart.y + 4))
    collar.line(to: NSPoint(x: handleStart.x + 22, y: handleStart.y - 22))
    collar.lineWidth = 46
    collar.lineCapStyle = .butt
    NSColor(red: 0.48, green: 0.84, blue: 0.76, alpha: 0.95).setStroke()
    collar.stroke()
    NSGraphicsContext.restoreGraphicsState()

    // 5. Magnifier glass lens & beveled metallic ring
    let lensRect = NSRect(
        x: lensCenter.x - lensRadius,
        y: lensCenter.y - lensRadius,
        width: lensRadius * 2,
        height: lensRadius * 2
    )
    let lensCircle = NSBezierPath(ovalIn: lensRect)

    // Cast shadow beneath ring
    NSGraphicsContext.saveGraphicsState()
    makeShadow(blur: 28, yOffset: -16, alpha: 0.32).set()
    NSColor(red: 0.06, green: 0.25, blue: 0.25, alpha: 1).setStroke()
    lensCircle.lineWidth = 38
    lensCircle.stroke()
    NSGraphicsContext.restoreGraphicsState()

    // Translucent tinted glass interior
    NSGraphicsContext.saveGraphicsState()
    lensCircle.addClip()

    let glassFill = NSGradient(
        starting: NSColor(red: 0.74, green: 0.96, blue: 0.89, alpha: 0.72),
        ending: NSColor(red: 0.30, green: 0.72, blue: 0.65, alpha: 0.52)
    )
    glassFill?.draw(
        fromCenter: NSPoint(x: lensCenter.x - 36, y: lensCenter.y + 44),
        radius: 10,
        toCenter: lensCenter,
        radius: lensRadius * 1.15,
        options: [.drawsBeforeStartingLocation, .drawsAfterEndingLocation]
    )

    // Subtle magnified passage accent inside the glass
    let magnifiedLine = NSBezierPath(roundedRect: NSRect(x: lensCenter.x - 86, y: lensCenter.y - 14, width: 156, height: 28), xRadius: 14, yRadius: 14)
    NSColor(red: 0.07, green: 0.36, blue: 0.34, alpha: 0.22).setFill()
    magnifiedLine.fill()

    // Crisp curved glass specular reflection in upper-left quadrant
    let glint = NSBezierPath()
    glint.appendArc(
        withCenter: lensCenter,
        radius: lensRadius - 28,
        startAngle: 106,
        endAngle: 162,
        clockwise: false
    )
    glint.lineWidth = 14
    glint.lineCapStyle = .round
    NSColor(white: 1.0, alpha: 0.68).setStroke()
    glint.stroke()

    let smallGlint = NSBezierPath(ovalIn: NSRect(x: lensCenter.x + 48, y: lensCenter.y - 70, width: 16, height: 16))
    NSColor(white: 1.0, alpha: 0.35).setFill()
    smallGlint.fill()
    NSGraphicsContext.restoreGraphicsState()

    // Beveled metallic outer ring with directional sheen
    NSGraphicsContext.saveGraphicsState()
    let ringStroke = lensCircle.cgPath.copy(strokingWithWidth: 38, lineCap: .round, lineJoin: .round, miterLimit: 10)
    cgContext.addPath(ringStroke)
    cgContext.clip()
    let ringGradient = NSGradient(colorsAndLocations:
        (NSColor(red: 0.26, green: 0.62, blue: 0.56, alpha: 1), 0.0),
        (NSColor(red: 0.09, green: 0.33, blue: 0.32, alpha: 1), 0.45),
        (NSColor(red: 0.04, green: 0.19, blue: 0.19, alpha: 1), 1.0)
    )
    ringGradient?.draw(in: lensRect.insetBy(dx: -24, dy: -24), angle: -55)
    NSGraphicsContext.restoreGraphicsState()

    // Bright inner ring highlight
    let innerGlassRim = NSBezierPath(ovalIn: lensRect.insetBy(dx: 18, dy: 18))
    NSColor(white: 1.0, alpha: 0.40).setStroke()
    innerGlassRim.lineWidth = 3
    innerGlassRim.stroke()

    NSGraphicsContext.restoreGraphicsState()
}

for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixels,
            pixelsHigh: pixels,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else { continue }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        context.shouldAntialias = true

        let factor = CGFloat(pixels) / 1024
        let transform = NSAffineTransform()
        transform.scale(by: factor)
        transform.concat()

        drawIcon(in: context.cgContext)

        NSGraphicsContext.restoreGraphicsState()

        if let data = bitmap.representation(using: .png, properties: [:]) {
            let suffix = scale == 2 ? "@2x" : ""
            try data.write(to: iconset.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
            if savedSizes.insert(pixels).inserted, let blockType = blockTypes[pixels] {
                iconBlocks.append(Data(blockType.utf8))
                iconBlocks.append(bigEndianLength(data.count + 8))
                iconBlocks.append(data)
            }
        }
    }
}

var icns = Data("icns".utf8)
icns.append(bigEndianLength(iconBlocks.count + 8))
icns.append(iconBlocks)
try icns.write(to: root.appendingPathComponent("AppIcon.icns"))
