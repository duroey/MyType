import SwiftUI

/// Keeps direction-calibration feedback visible independently of listening readiness.
struct LookToSpeakCalibrationFeedback: View {
    let state: LookToSpeakCalibrationState
    let english: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 8) {
                if state.isRunning {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 16, height: 16)
                } else {
                    Image(systemName: state.symbolName)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(statusColor)
                        .frame(width: 16, height: 16)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(state.title(english: english))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(state.help(english: english))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let progress = state.progress {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .accessibilityLabel(state.title(english: english))
                    .accessibilityValue("\(Int(progress * 100))%")
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("lookToSpeakCalibrationStatus")
    }

    private var statusColor: Color {
        switch state {
        case .calibrated: return .green
        case .failed: return .orange
        case .calibrating: return .accentColor
        case .notCalibrated, .cancelled: return .secondary
        }
    }
}

/// Uses the same native controls for Settings and hardware-free visual previews.
struct LookToSpeakCalibrationControl: View {
    let state: LookToSpeakCalibrationState
    let runtimeState: LookToSpeakState
    let english: Bool
    let calibrationEnabled: Bool
    let autoDictationEnabled: Bool
    let onCalibrate: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LookToSpeakCalibrationFeedback(state: state, english: english)
            HStack(spacing: 10) {
                Button(state.buttonTitle(english: english), action: onCalibrate)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(.system(size: 11, weight: .semibold))
                    .disabled(state.isRunning || !calibrationEnabled)
                    .accessibilityIdentifier("lookToSpeakRecalibrate")

                if state.isRunning {
                    Button(english ? "Cancel" : "取消", action: onCancel)
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .font(.system(size: 11))
                        .accessibilityIdentifier("lookToSpeakCancelCalibration")
                }
            }
            if autoDictationEnabled, !state.isRunning {
                Text(runtimeState == .disabled
                     ? (english ? "Standing by. Focus a text field to prepare for speech." : "当前待机，聚焦文本框后准备接话。")
                     : (english ? "Current: " : "当前：") + runtimeState.title(english: english))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
