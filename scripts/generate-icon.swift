import AppKit
import CoreGraphics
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

func srgbColor(_ hex: UInt32, alpha: CGFloat = 1.0) -> NSColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
}

func makeShadow(blur: CGFloat, xOffset: CGFloat = 0, yOffset: CGFloat, color shadowColor: NSColor) -> NSShadow {
    let shadow = NSShadow()
    shadow.shadowBlurRadius = blur
    shadow.shadowOffset = NSSize(width: xOffset, height: yOffset)
    shadow.shadowColor = shadowColor
    return shadow
}

func withSavedState(_ block: () -> Void) {
    NSGraphicsContext.saveGraphicsState()
    block()
    NSGraphicsContext.restoreGraphicsState()
}

func strokeSegment(
    from p1: NSPoint,
    to p2: NSPoint,
    width: CGFloat,
    color strokeColor: NSColor,
    cap: NSBezierPath.LineCapStyle = .butt
) {
    let path = NSBezierPath()
    path.move(to: p1)
    path.line(to: p2)
    path.lineWidth = width
    path.lineCapStyle = cap
    strokeColor.setStroke()
    path.stroke()
}

func drawParallelStripes(
    in bounds: NSRect,
    angleDegrees: CGFloat,
    bandWidth: CGFloat,
    gutterWidth: CGFloat,
    colors: [NSColor],
    gutterColor: NSColor
) {
    let cx = bounds.midX
    let cy = bounds.midY
    let diag = hypot(bounds.width, bounds.height) * 1.15
    let pitch = bandWidth + gutterWidth

    withSavedState {
        gutterColor.setFill()
        NSBezierPath(rect: bounds).fill()

        let transform = NSAffineTransform()
        transform.translateX(by: cx, yBy: cy)
        transform.rotate(byDegrees: angleDegrees)
        transform.concat()

        let count = Int(ceil(diag / pitch)) + 2
        for i in -count...count {
            let y = CGFloat(i) * pitch
            let colorIdx = ((i % colors.count) + colors.count) % colors.count
            colors[colorIdx].setFill()
            NSBezierPath(rect: NSRect(x: -diag, y: y, width: diag * 2, height: bandWidth)).fill()
        }
    }
}

func drawCapsuleHandle(
    in cgContext: CGContext,
    start: NSPoint,
    end: NSPoint,
    width: CGFloat,
    outlineWidth: CGFloat,
    outlineColor: NSColor,
    shadowColor: NSColor,
    drawInterior: (_ ptAt: (CGFloat) -> NSPoint, _ makeBar: (CGFloat, CGFloat, CGFloat) -> NSBezierPath, _ totalLen: CGFloat, _ perp: NSPoint) -> Void
) {
    let dx = end.x - start.x
    let dy = end.y - start.y
    let totalLen = hypot(dx, dy)
    let dir = NSPoint(x: dx / totalLen, y: dy / totalLen)
    let perp = NSPoint(x: -dir.y, y: dir.x)

    let ptAt: (CGFloat) -> NSPoint = { d in
        NSPoint(x: start.x + dir.x * d, y: start.y + dir.y * d)
    }

    let makeBar: (CGFloat, CGFloat, CGFloat) -> NSBezierPath = { d0, d1, halfW in
        let a = ptAt(d0)
        let b = ptAt(d1)
        let path = NSBezierPath()
        path.move(to: NSPoint(x: a.x + perp.x * halfW, y: a.y + perp.y * halfW))
        path.line(to: NSPoint(x: b.x + perp.x * halfW, y: b.y + perp.y * halfW))
        path.line(to: NSPoint(x: b.x - perp.x * halfW, y: b.y - perp.y * halfW))
        path.line(to: NSPoint(x: a.x - perp.x * halfW, y: a.y - perp.y * halfW))
        path.close()
        return path
    }

    withSavedState {
        makeShadow(blur: 28, xOffset: 5, yOffset: -16, color: shadowColor).set()
        strokeSegment(from: start, to: end, width: width + outlineWidth, color: outlineColor, cap: .round)
    }

    strokeSegment(from: start, to: end, width: width + outlineWidth * 2, color: outlineColor, cap: .round)

    withSavedState {
        let spine = NSBezierPath()
        spine.move(to: start)
        spine.line(to: end)
        let clipPath = spine.cgPath.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 10)
        cgContext.addPath(clipPath)
        cgContext.clip()

        drawInterior(ptAt, makeBar, totalLen, perp)
    }
}

func drawIcon(in cgContext: CGContext) {
    let squircleRect = NSRect(x: 82, y: 82, width: 860, height: 860)
    let squircleRadius: CGFloat = 192
    let makeSquircle: (CGFloat) -> NSBezierPath = { inset in
        NSBezierPath(
            roundedRect: squircleRect.insetBy(dx: inset, dy: inset),
            xRadius: max(0, squircleRadius - inset),
            yRadius: max(0, squircleRadius - inset)
        )
    }

    let warmIvory = srgbColor(0xF4ECDC)
    let linenLight = srgbColor(0xFAF5EA)
    let obsidian = srgbColor(0x181C24)
    let cobalt = srgbColor(0x1A488C)
    let vermilion = srgbColor(0xD63B28)
    let brass = srgbColor(0xDF9F28)
    let emerald = srgbColor(0x147059)
    let oxblood = srgbColor(0x8C212C)

    let squircle = makeSquircle(0)

    // 1. Squircle base with native macOS Dock ambient drop shadow
    withSavedState {
        makeShadow(blur: 28, yOffset: -14, color: NSColor(white: 0, alpha: 0.30)).set()
        warmIvory.setFill()
        squircle.fill()
    }

    withSavedState {
        squircle.addClip()

        let bgGrad = NSGradient(starting: linenLight, ending: srgbColor(0xE8DCC7))
        bgGrad?.draw(in: squircleRect, angle: -70)

        // Subtle Stella shaped-canvas V-chevron architectural relief bands
        let chevronSpecs: [(CGFloat, NSColor)] = [
            (0,   srgbColor(0xDFD0B5, alpha: 0.62)),
            (64,  srgbColor(0xEFE5D3, alpha: 0.72)),
            (128, srgbColor(0xDFD0B5, alpha: 0.56)),
            (192, srgbColor(0xF3EBDC, alpha: 0.65))
        ]
        for (idx, spec) in chevronSpecs.enumerated() {
            let yTop = CGFloat(82 + 860) - spec.0
            let drop: CGFloat = 310
            let band = NSBezierPath()
            band.move(to: NSPoint(x: 82, y: yTop))
            band.line(to: NSPoint(x: 512, y: yTop - drop))
            band.line(to: NSPoint(x: 942, y: yTop))
            band.line(to: NSPoint(x: 942, y: yTop - 56))
            band.line(to: NSPoint(x: 512, y: yTop - drop - 56))
            band.line(to: NSPoint(x: 82, y: yTop - 56))
            band.close()
            spec.1.setFill()
            band.fill()
            if idx < 3 {
                let divider = NSBezierPath()
                divider.move(to: NSPoint(x: 82, y: yTop - 56))
                divider.line(to: NSPoint(x: 512, y: yTop - drop - 56))
                divider.line(to: NSPoint(x: 942, y: yTop - 56))
                divider.lineWidth = 3.0
                srgbColor(0xFAF5EA, alpha: 0.75).setStroke()
                divider.stroke()
            }
        }

        let matFrame = makeSquircle(28)
        matFrame.lineWidth = 3.5
        srgbColor(0xB8A382, alpha: 0.42).setStroke()
        matFrame.stroke()

        // 2. Sculptural Sherlock Deerstalker Cap in Frank Stella parallel-stripe relief
        let hatCenterX: CGFloat = 512
        let brimY: CGFloat = 528
        let crownTopY: CGFloat = 842

        let hatSilhouette = NSBezierPath()
        hatSilhouette.move(to: NSPoint(x: 132, y: 492))
        hatSilhouette.curve(
            to: NSPoint(x: 274, y: 632),
            controlPoint1: NSPoint(x: 174, y: 564),
            controlPoint2: NSPoint(x: 222, y: 608)
        )
        hatSilhouette.curve(
            to: NSPoint(x: hatCenterX, y: crownTopY),
            controlPoint1: NSPoint(x: 304, y: 766),
            controlPoint2: NSPoint(x: 400, y: crownTopY)
        )
        hatSilhouette.curve(
            to: NSPoint(x: 750, y: 632),
            controlPoint1: NSPoint(x: 624, y: crownTopY),
            controlPoint2: NSPoint(x: 720, y: 766)
        )
        hatSilhouette.curve(
            to: NSPoint(x: 892, y: 492),
            controlPoint1: NSPoint(x: 802, y: 608),
            controlPoint2: NSPoint(x: 850, y: 564)
        )
        hatSilhouette.curve(
            to: NSPoint(x: 702, y: 538),
            controlPoint1: NSPoint(x: 836, y: 492),
            controlPoint2: NSPoint(x: 764, y: 524)
        )
        hatSilhouette.curve(
            to: NSPoint(x: 322, y: 538),
            controlPoint1: NSPoint(x: 604, y: 558),
            controlPoint2: NSPoint(x: 420, y: 558)
        )
        hatSilhouette.curve(
            to: NSPoint(x: 132, y: 492),
            controlPoint1: NSPoint(x: 260, y: 524),
            controlPoint2: NSPoint(x: 188, y: 492)
        )
        hatSilhouette.close()

        withSavedState {
            makeShadow(blur: 28, yOffset: -15, color: srgbColor(0x16120B, alpha: 0.34)).set()
            obsidian.setFill()
            hatSilhouette.fill()
        }

        withSavedState {
            hatSilhouette.addClip()

            let hatBounds = hatSilhouette.bounds.insetBy(dx: -40, dy: -40)

            let leftWing = NSBezierPath(rect: NSRect(x: 100, y: 460, width: hatCenterX - 100, height: 420))
            withSavedState {
                leftWing.addClip()
                drawParallelStripes(
                    in: hatBounds,
                    angleDegrees: 40,
                    bandWidth: 34,
                    gutterWidth: 6.5,
                    colors: [cobalt, warmIvory, vermilion, brass, emerald],
                    gutterColor: obsidian
                )
            }

            let rightWing = NSBezierPath(rect: NSRect(x: hatCenterX, y: 460, width: 924 - hatCenterX, height: 420))
            withSavedState {
                rightWing.addClip()
                drawParallelStripes(
                    in: hatBounds,
                    angleDegrees: -40,
                    bandWidth: 34,
                    gutterWidth: 6.5,
                    colors: [emerald, warmIvory, brass, oxblood, cobalt],
                    gutterColor: obsidian
                )
            }

            strokeSegment(
                from: NSPoint(x: hatCenterX, y: 520),
                to: NSPoint(x: hatCenterX, y: crownTopY + 10),
                width: 8.5,
                color: obsidian
            )

            let leftVisor = NSBezierPath()
            leftVisor.move(to: NSPoint(x: 124, y: 490))
            leftVisor.curve(to: NSPoint(x: 312, y: 630), controlPoint1: NSPoint(x: 176, y: 568), controlPoint2: NSPoint(x: 242, y: 616))
            leftVisor.line(to: NSPoint(x: 340, y: 534))
            leftVisor.line(to: NSPoint(x: 124, y: 484))
            leftVisor.close()

            let rightVisor = NSBezierPath()
            rightVisor.move(to: NSPoint(x: 900, y: 490))
            rightVisor.curve(to: NSPoint(x: 712, y: 630), controlPoint1: NSPoint(x: 848, y: 568), controlPoint2: NSPoint(x: 782, y: 616))
            rightVisor.line(to: NSPoint(x: 684, y: 534))
            rightVisor.line(to: NSPoint(x: 900, y: 484))
            rightVisor.close()

            for (visor, stripeAngle) in [(leftVisor, CGFloat(20)), (rightVisor, CGFloat(-20))] {
                withSavedState {
                    visor.addClip()
                    drawParallelStripes(
                        in: visor.bounds.insetBy(dx: -20, dy: -20),
                        angleDegrees: stripeAngle,
                        bandWidth: 22,
                        gutterWidth: 5.5,
                        colors: [obsidian, brass, warmIvory, obsidian],
                        gutterColor: obsidian
                    )
                }
                visor.lineWidth = 8
                obsidian.setStroke()
                visor.stroke()
            }

            // Concentric chevron earflap relief shield
            let makeShield: (CGFloat) -> NSBezierPath = { scale in
                let path = NSBezierPath()
                let cx = hatCenterX
                let topY = brimY + 18 + 210 * scale
                let midY = brimY + 18 + 88 * scale
                let botY = brimY + 6
                let halfW = 132 * scale
                path.move(to: NSPoint(x: cx, y: topY))
                path.line(to: NSPoint(x: cx + halfW, y: midY))
                path.line(to: NSPoint(x: cx + halfW * 0.72, y: botY))
                path.line(to: NSPoint(x: cx - halfW * 0.72, y: botY))
                path.line(to: NSPoint(x: cx - halfW, y: midY))
                path.close()
                return path
            }

            withSavedState {
                makeShadow(blur: 18, yOffset: -8, color: NSColor(white: 0, alpha: 0.44)).set()
                obsidian.setFill()
                makeShield(1.0).fill()
            }

            let shieldLayers: [(CGFloat, NSColor)] = [
                (1.00, obsidian),
                (0.90, vermilion),
                (0.75, warmIvory),
                (0.62, cobalt),
                (0.46, brass),
                (0.30, obsidian)
            ]
            for (scale, fillCol) in shieldLayers {
                fillCol.setFill()
                makeShield(scale).fill()
            }

            let brimBand = NSBezierPath()
            brimBand.move(to: NSPoint(x: 130, y: 496))
            brimBand.curve(
                to: NSPoint(x: 894, y: 496),
                controlPoint1: NSPoint(x: 338, y: 564),
                controlPoint2: NSPoint(x: 686, y: 564)
            )
            brimBand.lineWidth = 18
            obsidian.setStroke()
            brimBand.stroke()

            let brimBrass = NSBezierPath()
            brimBrass.move(to: NSPoint(x: 162, y: 504))
            brimBrass.curve(
                to: NSPoint(x: 862, y: 504),
                controlPoint1: NSPoint(x: 355, y: 558),
                controlPoint2: NSPoint(x: 669, y: 558)
            )
            brimBrass.lineWidth = 5.5
            brass.setStroke()
            brimBrass.stroke()
        }

        hatSilhouette.lineWidth = 10
        hatSilhouette.lineJoinStyle = .round
        obsidian.setStroke()
        hatSilhouette.stroke()

        // Crown apex brass medallion
        let buttonCenter = NSPoint(x: hatCenterX, y: crownTopY + 4)
        obsidian.setFill()
        NSBezierPath(ovalIn: NSRect(x: buttonCenter.x - 24, y: buttonCenter.y - 24, width: 48, height: 48)).fill()
        brass.setFill()
        NSBezierPath(ovalIn: NSRect(x: buttonCenter.x - 15, y: buttonCenter.y - 15, width: 30, height: 30)).fill()
        warmIvory.setFill()
        NSBezierPath(ovalIn: NSRect(x: buttonCenter.x - 6, y: buttonCenter.y - 6, width: 12, height: 12)).fill()

        // 3. Interlocking Geometric Magnifying Glass
        let lensCenter = NSPoint(x: 472, y: 374)
        let glassRadius: CGFloat = 136
        let bezelWidth: CGFloat = 34
        let outerRingRadius = glassRadius + bezelWidth

        let handleAngle: CGFloat = -40.0 * .pi / 180.0
        let handleStart = NSPoint(
            x: lensCenter.x + cos(handleAngle) * (outerRingRadius - 10),
            y: lensCenter.y + sin(handleAngle) * (outerRingRadius - 10)
        )
        let handleLength: CGFloat = 204
        let handleEnd = NSPoint(
            x: handleStart.x + cos(handleAngle) * handleLength,
            y: handleStart.y + sin(handleAngle) * handleLength
        )

        drawCapsuleHandle(
            in: cgContext,
            start: handleStart,
            end: handleEnd,
            width: 54,
            outlineWidth: 7.5,
            outlineColor: obsidian,
            shadowColor: srgbColor(0x16120B, alpha: 0.40)
        ) { ptAt, makeBar, totalLen, perp in
            srgbColor(0x212734).setFill()
            makeBar(-40, totalLen + 40, 36).fill()

            let hiStart = NSPoint(x: ptAt(36).x + perp.x * 11, y: ptAt(36).y + perp.y * 11)
            let hiEnd = NSPoint(x: ptAt(totalLen - 18).x + perp.x * 11, y: ptAt(totalLen - 18).y + perp.y * 11)
            strokeSegment(from: hiStart, to: hiEnd, width: 10, color: srgbColor(0x4D5E7E, alpha: 0.55), cap: .round)

            let brassGrad = NSGradient(colorsAndLocations:
                (srgbColor(0xFCE4A0), 0.0),
                (srgbColor(0xDEA32E), 0.50),
                (srgbColor(0x9E6B18), 1.0)
            )
            let collar = makeBar(-20, 36, 36)
            withSavedState {
                collar.addClip()
                brassGrad?.draw(in: collar.bounds, angle: 45)
            }
            obsidian.setFill()
            makeBar(36, 43, 36).fill()

            vermilion.setFill()
            makeBar(43, 59, 36).fill()
            obsidian.setFill()
            makeBar(59, 65, 36).fill()
            warmIvory.setFill()
            makeBar(65, 78, 36).fill()
            obsidian.setFill()
            makeBar(78, 84, 36).fill()

            let pommel = makeBar(totalLen - 16, totalLen + 40, 36)
            withSavedState {
                pommel.addClip()
                brassGrad?.draw(in: pommel.bounds, angle: 45)
            }
            obsidian.setFill()
            makeBar(totalLen - 22, totalLen - 16, 36).fill()
        }

        // Separation halo where the lens interlocks with the deerstalker brim
        let haloR = outerRingRadius + 10
        let halo = NSBezierPath(ovalIn: NSRect(x: lensCenter.x - haloR, y: lensCenter.y - haloR, width: haloR * 2, height: haloR * 2))
        warmIvory.setFill()
        halo.fill()

        let bezelOuterPath = NSBezierPath(ovalIn: NSRect(
            x: lensCenter.x - outerRingRadius, y: lensCenter.y - outerRingRadius,
            width: outerRingRadius * 2, height: outerRingRadius * 2
        ))
        withSavedState {
            makeShadow(blur: 28, yOffset: -14, color: srgbColor(0x16120B, alpha: 0.36)).set()
            obsidian.setFill()
            bezelOuterPath.fill()
        }

        let glassRect = NSRect(
            x: lensCenter.x - glassRadius, y: lensCenter.y - glassRadius,
            width: glassRadius * 2, height: glassRadius * 2
        )
        let glassPath = NSBezierPath(ovalIn: glassRect)

        withSavedState {
            glassPath.addClip()

            let glassGrad = NSGradient(colorsAndLocations:
                (srgbColor(0xEDF8F6), 0.0),
                (srgbColor(0x88C8C4), 0.56),
                (srgbColor(0x236E72), 1.0)
            )
            glassGrad?.draw(
                fromCenter: NSPoint(x: lensCenter.x - 38, y: lensCenter.y + 44), radius: 10,
                toCenter: lensCenter, radius: glassRadius * 1.15,
                options: [.drawsBeforeStartingLocation, .drawsAfterEndingLocation]
            )

            withSavedState {
                cgContext.setAlpha(0.24)
                drawParallelStripes(
                    in: glassRect.insetBy(dx: -20, dy: -20),
                    angleDegrees: 40,
                    bandWidth: 26,
                    gutterWidth: 14,
                    colors: [srgbColor(0xFFFFFF), srgbColor(0x134B52)],
                    gutterColor: NSColor.clear
                )
            }

            let innerRim = NSBezierPath(ovalIn: glassRect.insetBy(dx: 2, dy: 2))
            innerRim.lineWidth = 10
            srgbColor(0x0D2C31, alpha: 0.28).setStroke()
            innerRim.stroke()

            let glint = NSBezierPath()
            glint.appendArc(withCenter: lensCenter, radius: glassRadius - 22, startAngle: 108, endAngle: 164, clockwise: false)
            glint.lineWidth = 15
            glint.lineCapStyle = .round
            srgbColor(0xFFFFFF, alpha: 0.92).setStroke()
            glint.stroke()

            let smallGlint = NSBezierPath(ovalIn: NSRect(x: lensCenter.x + 50, y: lensCenter.y - 72, width: 16, height: 16))
            srgbColor(0xFFFFFF, alpha: 0.58).setFill()
            smallGlint.fill()
        }

        let midR = glassRadius + bezelWidth / 2
        let midRect = NSRect(x: lensCenter.x - midR, y: lensCenter.y - midR, width: midR * 2, height: midR * 2)
        let midPath = NSBezierPath(ovalIn: midRect)

        withSavedState {
            let strokePath = midPath.cgPath.copy(strokingWithWidth: bezelWidth, lineCap: .round, lineJoin: .round, miterLimit: 10)
            cgContext.addPath(strokePath)
            cgContext.clip()
            let brassGrad = NSGradient(colorsAndLocations:
                (srgbColor(0xFCE4A0), 0.0),
                (srgbColor(0xDEA32E), 0.45),
                (srgbColor(0x9E6B18), 1.0)
            )
            brassGrad?.draw(in: midRect.insetBy(dx: -bezelWidth, dy: -bezelWidth), angle: -52)
        }

        bezelOuterPath.lineWidth = 9.5
        obsidian.setStroke()
        bezelOuterPath.stroke()

        glassPath.lineWidth = 6.5
        obsidian.setStroke()
        glassPath.stroke()

        // 4. Native macOS overhead lighting sheen, bottom grounding shade, and inner bevel rim
        let topGlow = NSGradient(
            starting: NSColor(white: 1.0, alpha: 0.10),
            ending: NSColor(white: 1.0, alpha: 0.0)
        )
        topGlow?.draw(in: NSRect(x: 82, y: 540, width: 860, height: 402), angle: -90)

        let bottomShade = NSGradient(
            starting: NSColor(white: 0.0, alpha: 0.09),
            ending: NSColor(white: 0.0, alpha: 0.0)
        )
        bottomShade?.draw(in: NSRect(x: 82, y: 82, width: 860, height: 260), angle: 90)

        let innerRim = makeSquircle(3.5)
        let rimGradient = NSGradient(
            starting: NSColor(white: 1.0, alpha: 0.55),
            ending: NSColor(white: 1.0, alpha: 0.10)
        )
        withSavedState {
            let stroked = innerRim.cgPath.copy(strokingWithWidth: 5, lineCap: .round, lineJoin: .round, miterLimit: 10)
            cgContext.addPath(stroked)
            cgContext.clip()
            rimGradient?.draw(in: squircleRect, angle: -90)
        }

        let outerRim = makeSquircle(1.5)
        outerRim.lineWidth = 3
        srgbColor(0x181C24, alpha: 0.18).setStroke()
        outerRim.stroke()
    }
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
