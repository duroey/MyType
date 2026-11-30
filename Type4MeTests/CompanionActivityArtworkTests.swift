import AppKit
import QuartzCore
import XCTest
@testable import Type4Me

@MainActor
final class CompanionActivityArtworkTests: XCTestCase {
    /// The oval shows through the ear gap while the waveform keeps its own contrast and clear margin.
    func testLightPortraitBackplateAndSeparateWaveformAcrossAppearances() throws {
        for compact in [false, true] {
            let size = compact ? CameraCompanionPuppyStyle.compactSize : CameraCompanionPuppyStyle.preferredSize
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                for scale in [1, 2] {
                    let view = CameraCompanionPuppyView()
                    view.frame = CGRect(origin: .zero, size: size)
                    view.appearance = NSAppearance(named: appearance)
                    view.configure(presentation: .listening, language: .zh, compact: compact, scale: CGFloat(scale),
                                   reduceMotion: true, acknowledge: false, stopMotion: true)
                    view.setVisible(true, animated: false)
                    view.layoutSubtreeIfNeeded()

                    let id = "\(appearance.rawValue), compact=\(compact), scale=\(scale)"
                    XCTAssertEqual(view.bounds.size, compact ? CGSize(width: 14, height: 18) : CGSize(width: 36, height: 28), id)
                    let earGap = compact ? CGRect(x: 7, y: 15, width: 2, height: 1)
                                         : CGRect(x: 12, y: 21, width: 3, height: 3)
                    let gap = try render(view, in: earGap, scale: scale)
                    XCTAssertTrue(stride(from: 0, to: gap.count, by: 4).allSatisfy { offset in
                        let channels = gap[offset..<(offset + 3)]
                        return gap[offset + 3] >= 220 && channels.allSatisfy { $0 >= 180 }
                    }, "Light backplate between the ears: \(id)")

                    let side: CGFloat = 8
                    let bottom = compact ? 0 : (size.height - side) / 2
                    let signal = CGRect(x: size.width - side, y: bottom, width: side, height: side)
                    let rgba = try render(view, in: signal, scale: scale)
                    let pixels = stride(from: 0, to: rgba.count, by: 4)
                    let opaque = pixels.filter { rgba[$0 + 3] >= 230 }
                    XCTAssertTrue(opaque.contains { min(rgba[$0], rgba[$0 + 1], rgba[$0 + 2]) >= 200 }, id)
                    XCTAssertTrue(opaque.contains { max(rgba[$0], rgba[$0 + 1], rgba[$0 + 2]) <= 70 }, id)
                    let clearPixels = pixels.filter { rgba[$0 + 3] < 64 }.count
                    let clearFraction = Double(clearPixels) / Double(rgba.count / 4)
                    XCTAssertGreaterThanOrEqual(clearFraction, 0.25, "Wallpaper around the waveform: \(id)")
                    let upperCorner = CGRect(x: 0, y: size.height - 2, width: 1, height: 2)
                    let lowerCorner = CGRect(x: 0, y: 0, width: 1, height: 2)
                    let besideWave = CGRect(x: signal.maxX - 1, y: signal.maxY - 1, width: 1, height: 1)
                    for clearRegion in [upperCorner, lowerCorner, besideWave] {
                        let sample = try render(view, in: clearRegion, scale: scale)
                        XCTAssertTrue(stride(from: 3, to: sample.count, by: 4).allSatisfy { sample[$0] < 64 },
                                      "Wallpaper at \(clearRegion): \(id)")
                    }
                }
            }
        }
    }

    /// Captures a small native layer region on a transparent surface.
    /// Args:
    ///   view: Configured puppy in its actual menu layout.
    ///   rect: Sample rectangle in the view's point coordinates.
    ///   scale: Device pixels per point.
    /// Returns: Premultiplied RGBA bytes in sRGB.
    private func render(_ view: CameraCompanionPuppyView, in rect: CGRect, scale: Int) throws -> [UInt8] {
        let width = Int(rect.width) * scale
        let height = Int(rect.height) * scale
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        context.translateBy(x: -rect.minX, y: -rect.minY)
        try XCTUnwrap(view.layer).render(in: context)
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: bytes, count: width * height * 4))
    }

    /// The waveform animates during capture and immediately respects reduced motion.
    func testReducedMotionAndHideStopEveryLayerAnimation() throws {
        let view = CameraCompanionPuppyView()
        view.frame = NSRect(origin: .zero, size: CameraCompanionPuppyStyle.preferredSize)
        view.setVisible(true, animated: false)
        for reduced in [false, true] {
            view.configure(presentation: .listening, language: .zh, compact: false, scale: 2,
                reduceMotion: reduced, acknowledge: false, stopMotion: false)
            var pending = [try XCTUnwrap(view.layer)]
            var keys: [String] = []
            while let layer = pending.popLast() {
                keys += layer.animationKeys() ?? []
                pending += layer.sublayers ?? []
            }
            if reduced { XCTAssertTrue(keys.isEmpty) }
            else { XCTAssertTrue(keys.contains("listeningBar")) }
        }
        view.setVisible(false, animated: false)
        XCTAssertEqual(view.layer?.opacity, 0)
    }

    func testBackgroundWorkClearsTheWaveformAndKeepsLocalizedDetailsOnTheSameView() throws {
        let view = CameraCompanionPuppyView()
        view.frame = NSRect(origin: .zero, size: CameraCompanionPuppyStyle.preferredSize)
        view.configure(presentation: .listening, language: .zh, compact: false, scale: 2,
                       reduceMotion: true, acknowledge: false, stopMotion: true)
        view.setVisible(true, animated: false)
        let region = CGRect(x: view.bounds.maxX - 9, y: view.bounds.midY - 5, width: 9, height: 10)
        let waveform = try render(view, in: region, scale: 2)
        XCTAssertTrue(waveform.contains { $0 != 0 })

        let activity = CompanionActivity(lifecycle: .neutral, agent: .running, event: .none,
                                         eventSequence: 0, hostEpoch: 42)
        for (language, detail) in [(AppLanguage.zh, "Agent 正在工作"), (.en, "Agent working")] {
            view.configure(presentation: .standby, language: language, compact: false, scale: 2,
                           reduceMotion: true, acknowledge: false, stopMotion: false, activity: activity)
            let pixels = try render(view, in: region, scale: 2)
            XCTAssertTrue(pixels.allSatisfy { $0 == 0 })
            XCTAssertTrue(try XCTUnwrap(view.accessibilityLabel()).contains(detail))
        }
    }

    /// Renders the actual native layers offscreen, preserving small layouts and reduced motion.
    func testSemanticArtworkAtBothSizesAndScales() throws {
        let activities: [(String, CompanionActivity.Lifecycle, CompanionActivity.Agent)] = [
            ("Listening", .listening, .approval), ("Processing", .processing, .none),
            ("Recovery", .recovering, .none), ("Success", .success, .none),
            ("Failure", .failure, .none), ("Warning", .warning, .none),
            ("Working", .neutral, .running), ("Waiting", .neutral, .waiting),
            ("Input", .neutral, .input), ("Approval", .neutral, .approval),
            ("Completed", .neutral, .completed), ("Interrupted", .neutral, .interrupted),
            ("Idle", .neutral, .idle), ("Unknown", .neutral, .unknown),
        ]
        for scale in [1, 2] {
            let width = 640 * scale
            let height = activities.count * 40 * scale
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32))
            let graphics = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            let context = graphics.cgContext
            context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            context.setFillColor(NSColor.white.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 320, height: activities.count * 40))
            context.setFillColor(NSColor(calibratedWhite: 0.08, alpha: 1).cgColor)
            context.fill(CGRect(x: 320, y: 0, width: 320, height: activities.count * 40))
            for (index, item) in activities.enumerated() {
                let activity = CompanionActivity(lifecycle: item.1, agent: item.2, event: .success,
                    eventSequence: UInt32(index + 1), hostEpoch: 42)
                let presentation: LookToSpeakIndicatorPresentation = item.1 == .listening ? .listening
                    : [.processing, .recovering].contains(item.1) ? .thinking : .standby
                for dark in [false, true] {
                    let start = dark ? 320 : 0
                    let y = (activities.count - index - 1) * 40
                    (item.0 as NSString).draw(at: CGPoint(x: start + 8, y: y + 13), withAttributes: [
                        .font: NSFont.systemFont(ofSize: 11), .foregroundColor: dark ? NSColor.white : NSColor.black,
                    ])
                    for compact in [false, true] {
                        let view = CameraCompanionPuppyView()
                        let size = compact ? CameraCompanionPuppyStyle.compactSize : CameraCompanionPuppyStyle.preferredSize
                        view.frame = NSRect(origin: .zero, size: size)
                        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                        // The fixture supplies no finite event so each row shows its persistent state.
                        view.configure(presentation: presentation, language: .en, compact: compact,
                            scale: CGFloat(scale), reduceMotion: true, acknowledge: true, stopMotion: true,
                            activity: activity.withoutEvent)
                        view.setVisible(true, animated: false)
                        view.layoutSubtreeIfNeeded()
                        let layer = try XCTUnwrap(view.layer)
                        XCTAssertTrue(layer.animationKeys()?.isEmpty ?? true)
                        XCTAssertEqual(view.frame.size, size)
                        context.saveGState()
                        context.translateBy(x: CGFloat(start + (compact ? 220 : 150)), y: CGFloat(y + 6))
                        layer.render(in: context)
                        context.restoreGState()
                    }
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            if let directory = ProcessInfo.processInfo.environment["MYTYPE_COMPANION_PREVIEW_DIRECTORY"] {
                let output = URL(fileURLWithPath: directory).appendingPathComponent("activity-\(scale)x.png")
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output)
            }
        }
    }
}
