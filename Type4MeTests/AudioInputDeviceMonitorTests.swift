import XCTest
@testable import Type4Me

@MainActor
final class AudioInputDeviceMonitorTests: XCTestCase {
    private let builtIn = AudioInputDevice(uid: "built-in", name: "Built-in", category: .builtIn)
    private let usb = AudioInputDevice(uid: "usb", name: "USB microphone", category: .external)

    /// Verifies that reconnect/settings refreshes cannot silently change the capture device.
    func testPartialCacheRefreshPublishesDeviceChange() async {
        let center = NotificationCenter()
        let monitor = AudioInputDeviceMonitor(notificationCenter: center)
        monitor.replaceCachedDevices([builtIn], systemDefaultInput: builtIn)
        await drainNotifications()
        var changeCount = 0
        let observer = center.addObserver(forName: .audioInputDevicesDidChange, object: nil, queue: .main) { _ in
            changeCount += 1
        }
        defer { center.removeObserver(observer) }

        monitor.replaceCachedDevices([builtIn, usb])
        await drainNotifications()

        XCTAssertEqual(changeCount, 1)
        XCTAssertEqual(monitor.currentSnapshot().devices, [builtIn, usb])
        XCTAssertEqual(monitor.currentSnapshot().systemDefaultInput, builtIn)
    }

    /// Verifies that duplicate system events and enumeration order changes stay silent.
    func testUnchangedInputsDoNotPublishAnotherChange() async {
        let center = NotificationCenter()
        let monitor = AudioInputDeviceMonitor(notificationCenter: center)
        monitor.replaceCachedDevices([builtIn, usb], systemDefaultInput: builtIn)
        await drainNotifications()
        var changeCount = 0
        let observer = center.addObserver(forName: .audioInputDevicesDidChange, object: nil, queue: .main) { _ in
            changeCount += 1
        }
        defer { center.removeObserver(observer) }

        monitor.replaceCachedDevices([builtIn, usb], systemDefaultInput: builtIn)
        monitor.replaceCachedDevices([usb, builtIn])
        await drainNotifications()

        XCTAssertEqual(changeCount, 0)
    }

    /// Verifies that related device callbacks publish one consistent, latest snapshot.
    func testRapidChangesCoalesceBeforeNotifyingObservers() async {
        let center = NotificationCenter()
        let monitor = AudioInputDeviceMonitor(notificationCenter: center)
        var changeCount = 0
        let observer = center.addObserver(forName: .audioInputDevicesDidChange, object: nil, queue: .main) { _ in
            changeCount += 1
        }
        defer { center.removeObserver(observer) }

        monitor.replaceCachedDevices([builtIn], systemDefaultInput: builtIn)
        monitor.replaceCachedDevices([builtIn, usb])
        monitor.replaceCachedDevices([builtIn, usb], systemDefaultInput: usb)
        await drainNotifications()

        XCTAssertEqual(changeCount, 1)
        XCTAssertEqual(monitor.currentSnapshot().devices, [builtIn, usb])
        XCTAssertEqual(monitor.currentSnapshot().systemDefaultInput, usb)
    }

    /// Verifies that a real default-input switch still reaches the floating-bar observer.
    func testDefaultInputChangePublishesWithUnchangedDeviceList() async {
        let center = NotificationCenter()
        let monitor = AudioInputDeviceMonitor(notificationCenter: center)
        monitor.replaceCachedDevices([builtIn, usb], systemDefaultInput: builtIn)
        await drainNotifications()
        var changeCount = 0
        let observer = center.addObserver(forName: .audioInputDevicesDidChange, object: nil, queue: .main) { _ in
            changeCount += 1
        }
        defer { center.removeObserver(observer) }

        monitor.replaceCachedDevices([builtIn, usb], systemDefaultInput: usb)
        await drainNotifications()

        XCTAssertEqual(changeCount, 1)
        XCTAssertEqual(monitor.currentSnapshot().systemDefaultInput, usb)
    }

    /// Waits for already queued main-thread notifications without opening audio hardware.
    private func drainNotifications() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
