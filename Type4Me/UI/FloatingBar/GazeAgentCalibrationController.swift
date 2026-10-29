import AppKit
import SwiftUI

/// Bounded timing for two separately captured calibration rounds.
private enum GazeAgentCalibrationTiming {
    static let settleDuration: TimeInterval = 0.6
    static let trainingDuration: TimeInterval = 3.0
    static let validationDuration: TimeInterval = 2.4
    static let refreshInterval: TimeInterval = 0.1
    static let nearbyOffset: CGFloat = 72
    static let panelSize = NSSize(width: 390, height: 224)
    static let markerSize = NSSize(width: 26, height: 26)
    static let maximumSamplesPerTarget = 64
    static let maximumObservationAge = GazeAgentConfiguration().maximumObservationAge
}

@Observable @MainActor
private final class GazeAgentCalibrationPresentation {
    var phase = 0
    var target: GazeAgentTarget = .agent
    var progress = 0.0
    var sampleCount = 0
    var result: Bool?
    var error: GazeAgentCalibrationError?
    var started = false
}

/// Follows real screen targets; it never starts a microphone or stores camera data.
@MainActor
final class GazeAgentCalibrationController: NSObject, NSWindowDelegate {
    var onCompletion: ((Result<GazeAgentModel, GazeAgentCalibrationError>?) -> Void)?
    private(set) var isActive = false
    private let presentation = GazeAgentCalibrationPresentation()
    private var panel: NSPanel?
    private var marker: NSPanel?
    private var timer: Timer?
    private var companionFrame = NSRect.zero
    private var screenFrame = NSRect.zero
    private var stepStartedAt: TimeInterval?
    private var lastSampleAt: TimeInterval?
    private var training: [GazeAgentTarget: [LookToSpeakObservation]] = [:]
    private var validation: [GazeAgentTarget: [LookToSpeakObservation]] = [:]
    private let targets: [GazeAgentTarget] = [.agent, .dictation, .nearby, .nearby, .agent, .dictation]

    deinit { timer?.invalidate() }

    /// Presents a temporary guide anchored to the actual visible puppy.
    ///
    /// Args:
    ///   companionFrame: Visible puppy bounds in AppKit screen coordinates.
    ///   screen: Display containing that companion.
    /// Returns:
    ///   True when the native guide became visible.
    @discardableResult
    func show(companionFrame: NSRect, screen: NSScreen) -> Bool {
        dismiss(notify: false)
        self.companionFrame = companionFrame
        screenFrame = screen.frame
        isActive = true
        presentation.started = false
        presentation.result = nil
        presentation.error = nil
        let size = GazeAgentCalibrationTiming.panelSize
        let frame = NSRect(x: screen.visibleFrame.midX - size.width / 2,
                           y: screen.visibleFrame.minY + screen.visibleFrame.height * 0.20,
                           width: size.width, height: size.height)
        let panel = NSPanel(contentRect: frame, styleMask: [.titled, .closable],
                            backing: .buffered, defer: false)
        panel.title = AppLanguage.current == .en ? "Personal Agent gaze calibration" : "Personal Agent 注视校准"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: GazeAgentCalibrationGuide(
            presentation: presentation,
            onStart: { [weak self] in self?.beginRound() },
            onClose: { [weak self] in self?.dismiss() },
            onLanguageChange: { [weak self] english in
                self?.panel?.title = english ? "Personal Agent gaze calibration" : "Personal Agent 注视校准"
            }
        ))
        self.panel = panel
        let visible = bringToFront()
        DebugFileLogger.log("gaze-agent: calibration guide presented visible=\(visible)")
        if !visible { dismiss(notify: false) }
        return visible
    }

    /// Recovers an existing guide without discarding an in-progress calibration round.
    ///
    /// Returns:
    ///   True when the retained native window is visible after the explicit request.
    @discardableResult
    func bringToFront() -> Bool {
        guard let panel else { return false }
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        return panel.isVisible
    }

    /// Retains distinct, valid scalar samples only after the target settles.
    ///
    /// Args:
    ///   observation: Camera measurement captured during the visible target step.
    func receive(_ observation: LookToSpeakObservation) {
        guard isActive, presentation.started, presentation.result == nil,
              let stepStartedAt,
              observation.timestamp >= stepStartedAt + GazeAgentCalibrationTiming.settleDuration,
              observation.timestamp <= ProcessInfo.processInfo.systemUptime,
              ProcessInfo.processInfo.systemUptime - observation.timestamp <= GazeAgentCalibrationTiming.maximumObservationAge,
              lastSampleAt.map({ observation.timestamp > $0 }) ?? true,
              GazeAgentModel.acceptsCalibrationObservation(observation) else { return }
        lastSampleAt = observation.timestamp
        let target = targets[presentation.phase]
        if presentation.phase < 3 {
            if training[target, default: []].count < GazeAgentCalibrationTiming.maximumSamplesPerTarget {
                training[target, default: []].append(observation)
            }
            presentation.sampleCount = training[target, default: []].count
        } else {
            if validation[target, default: []].count < GazeAgentCalibrationTiming.maximumSamplesPerTarget {
                validation[target, default: []].append(observation)
            }
            presentation.sampleCount = validation[target, default: []].count
        }
    }

    /// Cancels collection and removes the temporary guide and target marker.
    ///
    /// Args:
    ///   notify: Whether cancellation should release the camera owner's calibration state.
    func dismiss(notify: Bool = true) {
        let wasActive = isActive
        if wasActive {
            DebugFileLogger.log("gaze-agent: calibration guide dismissed notify=\(notify)")
        }
        isActive = false
        timer?.invalidate()
        timer = nil
        marker?.orderOut(nil)
        marker = nil
        panel?.orderOut(nil)
        panel = nil
        training.removeAll()
        validation.removeAll()
        if notify, wasActive { onCompletion?(nil) }
    }

    /// Stops an invalid round while retaining its guide for an explicit retry.
    ///
    /// Args:
    ///   reason: Bounded lifecycle diagnostic without sensor measurements.
    func interrupt(reason: String) {
        guard isActive else { return }
        DebugFileLogger.log("gaze-agent: calibration interrupted reason=\(reason); guide retained")
        isActive = false
        timer?.invalidate()
        timer = nil
        marker?.orderOut(nil)
        marker = nil
        training.removeAll()
        validation.removeAll()
        presentation.result = false
        presentation.error = .interrupted
        onCompletion?(.failure(.interrupted))
    }

    /// Treats the system close button as cancellation of an unfinished round.
    ///
    /// Args:
    ///   notification: Window close notification from the calibration guide.
    func windowWillClose(_ notification: Notification) { dismiss() }

    /// Starts a fresh learning round followed by a different validation order.
    private func beginRound() {
        DebugFileLogger.log("gaze-agent: calibration sampling started")
        training.removeAll()
        validation.removeAll()
        lastSampleAt = nil
        presentation.phase = 0
        presentation.target = targets[0]
        presentation.progress = 0
        presentation.sampleCount = 0
        presentation.result = nil
        presentation.error = nil
        presentation.started = true
        isActive = true
        showTarget()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: GazeAgentCalibrationTiming.refreshInterval, repeats: true) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.advance() }
        }
    }

    /// Advances one timed target without reusing learning samples as validation.
    private func advance() {
        guard isActive, let stepStartedAt else { return }
        let duration = presentation.phase < 3
            ? GazeAgentCalibrationTiming.trainingDuration : GazeAgentCalibrationTiming.validationDuration
        let elapsed = ProcessInfo.processInfo.systemUptime - stepStartedAt
        presentation.progress = min(1, elapsed / duration)
        guard elapsed >= duration else { return }
        if presentation.phase + 1 < targets.count {
            presentation.phase += 1
            presentation.target = targets[presentation.phase]
            presentation.progress = 0
            presentation.sampleCount = 0
            showTarget()
        } else {
            finishRound()
        }
    }

    /// Places a passive marker at the puppy, neighboring menu, or reading position.
    private func showTarget() {
        stepStartedAt = ProcessInfo.processInfo.systemUptime
        let target = targets[presentation.phase]
        let center: NSPoint
        switch target {
        case .agent: center = NSPoint(x: companionFrame.midX, y: companionFrame.midY)
        case .nearby:
            center = NSPoint(x: max(screenFrame.minX + 24, companionFrame.minX - GazeAgentCalibrationTiming.nearbyOffset),
                             y: companionFrame.midY)
        case .dictation: center = NSPoint(x: screenFrame.midX, y: screenFrame.minY + screenFrame.height * 0.58)
        }
        let size = target == .agent
            ? NSSize(width: companionFrame.width + 6, height: companionFrame.height + 4)
            : GazeAgentCalibrationTiming.markerSize
        let marker = self.marker ?? NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                            backing: .buffered, defer: false)
        marker.level = .statusBar
        marker.backgroundColor = .clear
        marker.isOpaque = false
        marker.hasShadow = false
        marker.ignoresMouseEvents = true
        marker.hidesOnDeactivate = false
        marker.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        marker.setFrame(NSRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                               width: size.width, height: size.height), display: false)
        marker.contentView = NSHostingView(rootView: GazeAgentTargetMarker(isPuppy: target == .agent))
        marker.orderFrontRegardless()
        self.marker = marker
    }

    /// Installs a model only when separately captured validation passes.
    private func finishRound() {
        timer?.invalidate()
        timer = nil
        marker?.orderOut(nil)
        marker = nil
        let result: Result<GazeAgentModel, GazeAgentCalibrationError>
        do {
            result = .success(try GazeAgentModel.fit(training: training, validation: validation))
        } catch let error as GazeAgentCalibrationError {
            result = .failure(error)
        } catch {
            result = .failure(.invalidConfiguration)
        }
        isActive = false
        switch result {
        case .success: presentation.result = true
        case .failure(let error):
            presentation.result = false
            presentation.error = error
        }
        training.removeAll()
        validation.removeAll()
        onCompletion?(result)
    }
}

private struct GazeAgentTargetMarker: View {
    let isPuppy: Bool
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: isPuppy ? 8 : 13).stroke(.black.opacity(0.65), lineWidth: 4)
            RoundedRectangle(cornerRadius: isPuppy ? 8 : 13).stroke(.white, lineWidth: 2)
            if !isPuppy { Circle().fill(Color.orange).frame(width: 8, height: 8) }
        }.padding(3).accessibilityHidden(true)
    }
}

private struct GazeAgentCalibrationGuide: View {
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    let presentation: GazeAgentCalibrationPresentation
    let onStart: () -> Void
    let onClose: () -> Void
    let onLanguageChange: (Bool) -> Void

    private var english: Bool { language == "en" }
    private var title: String {
        if let result = presentation.result {
            return result ? L("这一轮校准通过", "This calibration round passed")
                : GazeAgentStatus.failed(presentation.error ?? .invalidConfiguration).title(english: english)
        }
        guard presentation.started else { return L("校准注视位置", "Calibrate gaze positions") }
        switch presentation.target {
        case .agent: return L("看摄像头旁的 Personal Agent", "Look at Personal Agent beside the camera")
        case .nearby: return L("看 Personal Agent 左边的标记", "Look at the marker left of Personal Agent")
        case .dictation: return L("看屏幕中间的标记", "Look at the screen-center marker")
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.system(size: 18, weight: .semibold))
            if let result = presentation.result {
                Text(result
                    ? L("看向 Personal Agent 开口使用 Agent 模式；看其他位置，按原规则听写。开始说话后可以移开视线，去向保持不变。", "Look at Personal Agent and speak for Agent mode; elsewhere, use ordinary dictation. You can look away after speaking starts; the destination stays the same.")
                    : GazeAgentStatus.failed(presentation.error ?? .invalidConfiguration).help(english: english))
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if presentation.started {
                Text(presentation.phase < 3 ? L("第一轮：学习三个位置", "Round 1: learn three positions")
                    : L("第二轮：换序独立验证", "Round 2: validate separately in a new order"))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                ProgressView(value: presentation.progress)
                Text(L("保持坐姿，只转眼睛，不必说话。", "Keep your head steady; move your eyes without speaking."))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            } else {
                Text(L("看三个位置：摄像头旁的 Personal Agent、它左边的标记、屏幕中间的标记；再换序独立验证。不必说话，期间自动接话暂停。", "Three positions: Personal Agent beside the camera, its left marker, screen center. A separate check follows. Do not speak; automatic recording pauses."))
                    .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                Text(L("本机分析，不保存画面；校准仅在本次运行有效。", "Local analysis; images are not saved. Calibration lasts for this app session."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            HStack {
                Button(presentation.result == nil ? L("取消", "Cancel") : L("完成", "Done"), action: onClose)
                Spacer()
                if presentation.result == false {
                    Button(L("重新开始", "Try again")) {
                        NotificationCenter.default.post(name: .gazeAgentCalibrationRequested, object: nil)
                    }
                    .buttonStyle(.borderedProminent)
                } else if !presentation.started {
                    Button(L("开始校准", "Start calibration"), action: onStart).buttonStyle(.borderedProminent)
                }
            }
        }.padding(22).frame(width: GazeAgentCalibrationTiming.panelSize.width,
                           height: GazeAgentCalibrationTiming.panelSize.height)
            .onChange(of: language) { _, _ in onLanguageChange(english) }
    }

    /// Selects copy from the observed language without retaining translated labels.
    private func L(_ chinese: String, _ english: String) -> String { self.english ? english : chinese }
}
