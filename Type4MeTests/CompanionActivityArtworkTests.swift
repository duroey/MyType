import AppKit
import QuartzCore
import XCTest
@testable import Type4Me

@MainActor
final class CompanionActivityArtworkTests: XCTestCase {
    /// Real occurrence animations stop completely when reduced motion or hidden is requested.
    func testReducedMotionAndHideStopEveryLayerAnimation() throws {
        let view = CameraCompanionPuppyView()
        view.frame = NSRect(origin: .zero, size: CameraCompanionPuppyStyle.preferredSize)
        view.setVisible(true, animated: false)
        for (index, reduced) in [false, true].enumerated() {
            let activity = CompanionActivity(lifecycle: .success, agent: .none, event: .success,
                eventSequence: UInt32(index + 1), hostEpoch: 42)
            view.configure(presentation: .standby, language: .zh, compact: false, scale: 2,
                reduceMotion: reduced, acknowledge: true, stopMotion: false, activity: activity)
            var pending = [try XCTUnwrap(view.layer)]
            var keys: [String] = []
            while let layer = pending.popLast() {
                keys += layer.animationKeys() ?? []
                pending += layer.sublayers ?? []
            }
            if reduced { XCTAssertTrue(keys.isEmpty) }
            else { XCTAssertTrue(keys.contains("activityReceipt")) }
        }
        view.setVisible(false, animated: false)
        XCTAssertEqual(view.layer?.opacity, 0)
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
