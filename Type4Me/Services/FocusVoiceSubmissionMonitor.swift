import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Confirms the first voice sample using an observed Return and the verified composer becoming empty.
@MainActor
final class FocusVoiceSubmissionMonitor {
    static let shared = FocusVoiceSubmissionMonitor()
    nonisolated static let confirmationSeconds = 60
    nonisolated static let noticePosted = Notification.Name("Type4MeFocusVoiceCalibrationNotice")
    enum Notice: Sendable { case submissionHint, calibrated }

    private var promptedMicrophones: Set<String> = []
    private var observationID: UUID?
    private var keyMonitor: Any?
    private var expiry: Task<Void, Never>?
    private var verification: Task<Void, Never>?

    func observe(_ sample: FocusVoiceStandard.Sample, in context: TrackedInjectionContext, isMessaging: Bool) {
        stop()
        guard needsSample(sample) else { return }
        let id = UUID()
        observationID = id
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard !event.isARepeat, !event.modifierFlags.contains(.shift),
                  event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.observationID == id,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == context.processIdentifier else { return }
                self.verifySubmission(id: id, sample: sample, context: context)
            }
        }
        guard keyMonitor != nil else { stop(); return }
        // Offer the hint at most once per microphone in this app session, never in a document or terminal.
        if isMessaging, promptedMicrophones.insert(sample.deviceUID).inserted {
            NotificationCenter.default.post(name: Self.noticePosted, object: Notice.submissionHint)
        }
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(Self.confirmationSeconds)) }
            catch { return }
            guard let self, self.observationID == id else { return }
            self.stop()
        }
    }

    private func stop() {
        observationID = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        expiry?.cancel()
        expiry = nil
        verification?.cancel()
        verification = nil
    }

    private func verifySubmission(id: UUID, sample: FocusVoiceStandard.Sample, context: TrackedInjectionContext) {
        verification?.cancel()
        verification = Task { [weak self] in
            let settings = await IntelliSenseSettingsStore.shared.load()
            guard let self, self.observationID == id, !Task.isCancelled,
                  settings.privacyPolicyAvailable, !settings.isBlacklisted(bundleIdentifier: context.bundleIdentifier),
                  self.needsSample(sample) else { return }

            // Check the same field after the app has handled Return. A newline leaves its text present.
            for delay in [Duration.milliseconds(100), .milliseconds(200)] {
                do { try await Task.sleep(for: delay) }
                catch { return }
                guard self.observationID == id, self.needsSample(sample) else { return }
                guard let focus = FocusedInputResolver.resolve(),
                      focus.application.processIdentifier == context.processIdentifier,
                      focus.application.bundleIdentifier == context.bundleIdentifier,
                      let element = focus.element, CFEqual(element, context.element),
                      let snapshot = CorrectionInputReader.read(element: element),
                      FocusedInputResolver.isCurrent(focus) else { return }
                let content = UserEditObservedValueSanitizer.contentValue(
                    snapshot.value, placeholderCandidates: context.placeholderCandidates.map(Optional.some)
                )
                if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if FocusVoiceStandard.record(sample) {
                        DebugFileLogger.log("focus wakeup: voice standard set rms=\(sample.rms)")
                        NotificationCenter.default.post(name: Self.noticePosted, object: Notice.calibrated)
                    }
                    self.stop()
                    return
                }
            }
        }
    }

    private func needsSample(_ sample: FocusVoiceStandard.Sample) -> Bool {
        FocusWakeupSettings.isEnabled()
            && AudioInputDevicePreferenceStore.activeCachedInputDevice()?.uid == sample.deviceUID
            && FocusVoiceStandard.openingThreshold(deviceUID: sample.deviceUID) == nil
    }
}
