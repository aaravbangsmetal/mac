import SwiftUI

/// SwiftUI content of the notch panel: a solid black shape with white type
/// and compact native controls. The panel itself is click-through except when
/// a real control is visible.
public struct NotchView: View {
    let model: NotchModel
    let relay: NotchActionRelay

    public var body: some View {
        let state = model.snapshot
        let size = NotchLayout.size(for: state, hasHardwareNotch: model.hasHardwareNotch)
        let expanded = NotchLayout.isExpanded(for: state)

        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                filledShape(size: size)

                if expanded {
                    ExpandedNotchContent(model: model, relay: relay, size: size)
                } else {
                    CompactNotchContent(model: model, size: size)
                }
            }
            .frame(width: size.width, height: size.height)
            .scaleEffect(model.isPresented ? 1 : 0.94, anchor: .top)
            .opacity(model.isPresented ? 1 : 0)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, model.hasHardwareNotch ? 0 : NotchLayout.pillTopGap)
        .allowsHitTesting(expanded)
        .accessibilityElement(children: expanded ? .contain : .ignore)
        .accessibilityLabel(expanded ? "" : L10n.shared.t(.notchAccessibilityState, phaseTitle(model.phase).lowercased()))
    }

    @ViewBuilder
    private func filledShape(size: CGSize) -> some View {
        if model.hasHardwareNotch {
            NotchShape(
                topCornerRadius: min(10, size.height / 3),
                bottomCornerRadius: min(16, size.height / 2)
            )
            .fill(Color.black)
        } else {
            Capsule(style: .continuous)
                .fill(Color.black)
        }
    }
}

@MainActor
private func phaseTitle(_ phase: NotchPhase) -> String {
    let key: L10nKey
    switch phase {
    case .idle: key = .phaseIdle
    case .listening: key = .phaseListening
    case .thinking: key = .phaseThinking
    case .acting: key = .phaseActing
    case .speaking: key = .phaseSpeaking
    case .failed: key = .phaseFailed
    }
    return L10n.shared.t(key)
}

private func phaseSymbol(_ phase: NotchPhase) -> String {
    switch phase {
    case .idle: return "sparkle"
    case .listening: return "waveform"
    case .thinking: return "ellipsis"
    case .acting: return "cursorarrow"
    case .speaking: return "speaker.wave.2"
    case .failed: return "exclamationmark.triangle"
    }
}

private struct NotchGlyph: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let phase: NotchPhase
    var size: CGFloat = 12

    var body: some View {
        Image(systemName: phaseSymbol(phase))
            .symbolEffect(.bounce, options: .nonRepeating, value: !reduceMotion && (phase == .acting || phase == .thinking))
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(Color.white)
            .frame(width: size + 4, height: size + 4)
            .accessibilityHidden(true)
    }
}

/// Live level meter drawn as five capsules driven directly by the audio level.
private struct LevelBars: View {
    let level: Float

    private static let weights: [CGFloat] = [0.4, 0.75, 1.0, 0.7, 0.45]

    var body: some View {
        let clamped = CGFloat(min(max(level.isFinite ? level : 0, 0), 1))
        HStack(alignment: .center, spacing: 2.5) {
            ForEach(Array(Self.weights.enumerated()), id: \.offset) { item in
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.9))
                    .frame(width: 2.5, height: 3 + clamped * item.element * 12)
            }
        }
        .frame(height: 16)
        .animation(.easeOut(duration: 0.08), value: level)
        .accessibilityHidden(true)
    }
}

private struct CompactNotchContent: View {
    let model: NotchModel
    let size: CGSize

    var body: some View {
        HStack(spacing: 8) {
            NotchGlyph(phase: model.phase, size: 12)
            switch model.phase {
            case .listening, .speaking:
                LevelBars(level: model.level)
                    .frame(width: 56)
            case .thinking, .acting:
                ProgressView()
                    .controlSize(.mini)
                    .tint(.white)
            case .idle, .failed:
                EmptyView()
            }
        }
        .frame(width: size.width, height: size.height)
    }
}

private struct ExpandedNotchContent: View {
    let model: NotchModel
    let relay: NotchActionRelay
    let size: CGSize

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            if !model.partialText.isEmpty {
                Text(model.partialText)
                    .font(.callout)
                    .foregroundStyle(Color.white.opacity(0.86))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let label = model.stepLabel, !label.isEmpty {
                stepRow(label: label, status: model.stepStatus)
            }
            if let notice = model.notice {
                noticeRow(notice)
            }
            if let confirmation = model.confirmation {
                confirmationRow(confirmation)
            }
            if let line = model.line {
                Text(line)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.white.opacity(0.75))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    private var header: some View {
        HStack(spacing: 8) {
            NotchGlyph(phase: model.phase, size: 13)
            Text(phaseTitle(model.phase))
                .font(.callout.weight(.semibold))
                .foregroundStyle(Color.white)
                .lineLimit(1)
            Spacer(minLength: 8)
            switch model.phase {
            case .listening, .speaking:
                LevelBars(level: model.level)
                    .frame(width: 54)
            case .thinking, .acting:
                ProgressView()
                    .controlSize(.mini)
                    .tint(.white)
                stopButton
            case .idle, .failed:
                EmptyView()
            }
        }
    }

    private var stopButton: some View {
        Button {
            relay.onStop?()
        } label: {
            Image(systemName: "stop.fill")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(Color.white)
                .frame(width: 18, height: 18)
                .background(Color.white.opacity(0.2), in: Circle())
        }
        .buttonStyle(.plain)
        .help(L10n.shared.t(.actionStop))
        .accessibilityLabel(L10n.shared.t(.actionStop))
    }

    private func stepRow(label: String, status: StepStatus?) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(stepColor(status))
                .frame(width: 6, height: 6)
            Text(label)
                .font(.caption)
                .foregroundStyle(Color.white.opacity(0.82))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.shared.t(.notchStepAccessibility, label))
    }

    private func stepColor(_ status: StepStatus?) -> Color {
        switch status ?? .running {
        case .running: return Color.accentColor
        case .done: return Color.green
        case .failed: return Color.red
        }
    }

    private func noticeRow(_ notice: NoticeState) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(notice.message)
                .font(.callout)
                .foregroundStyle(Color.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if notice.open != nil {
                Button(L10n.shared.t(.actionOpenSettings)) {
                    relay.onOpenSettings?(notice.open)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(.white)
                .accessibilityLabel(L10n.shared.t(.actionOpenSettings))
            }
        }
    }

    private func confirmationRow(_ confirmation: ConfirmationRequest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(ConfirmationPrompt.question(for: confirmation))
                .font(.callout.weight(.medium))
                .foregroundStyle(Color.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(L10n.shared.t(.notchPermissionAccessibility, ConfirmationPrompt.question(for: confirmation)))
            ConfirmationButtons(confirmation: confirmation, relay: relay)
        }
    }
}

/// Deny / Allow pair with keyboard focus on Deny. Esc denies and Return allows
/// through the standard cancel/default button shortcuts.
private struct ConfirmationButtons: View {
    let confirmation: ConfirmationRequest
    let relay: NotchActionRelay
    @Namespace private var focusScope

    var body: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            Button(L10n.shared.t(.actionDeny)) {
                relay.onDeny?(confirmation.id)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .keyboardShortcut(.cancelAction)
            .prefersDefaultFocus(true, in: focusScope)
            .accessibilityLabel(L10n.shared.t(.actionDeny))

            Button(L10n.shared.t(.actionAllow)) {
                relay.onAllow?(confirmation.id)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .keyboardShortcut(.defaultAction)
            .accessibilityLabel(L10n.shared.t(.actionAllow))
        }
        .focusScope(focusScope)
    }
}
