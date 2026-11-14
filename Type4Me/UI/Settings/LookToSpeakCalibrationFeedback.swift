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
                    if state != .calibrated {
                        Text(state.help(english: english))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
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
    let english: Bool
    let calibrationEnabled: Bool
    let onCalibrate: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LookToSpeakCalibrationFeedback(state: state, english: english)
            HStack(spacing: 10) {
                Button(state.buttonTitle(english: english), action: onCalibrate)
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .font(.system(size: 12, weight: .medium))
                    .disabled(state.isRunning || !calibrationEnabled)
                    .accessibilityIdentifier("lookToSpeakRecalibrate")

                if state.isRunning {
                    Button(english ? "Cancel" : "取消", action: onCancel)
                        .buttonStyle(.borderless)
                        .controlSize(.regular)
                        .font(.system(size: 12))
                        .accessibilityIdentifier("lookToSpeakCancelCalibration")
                }
            }
        }
    }
}
