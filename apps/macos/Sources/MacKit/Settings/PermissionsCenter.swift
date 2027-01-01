import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import ScreenCaptureKit
import Speech

/// Reads macOS permission state, asks the system for each permission and opens
/// the exact System Settings pane. Never clicks prompts or enters passwords.
@MainActor
public enum PermissionsCenter {
    public enum PermissionState: String, CaseIterable, Identifiable, Sendable {
        case granted
        case denied
        case notDetermined
        case unavailable

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .granted: "Granted"
            case .denied: "Denied"
            case .notDetermined: "Not granted"
            case .unavailable: "Unavailable"
            }
        }

        public var isGranted: Bool { self == .granted }
    }

    public enum PermissionKind: String, CaseIterable, Identifiable, Sendable {
        case accessibility
        case screenRecording
        case microphone
        case speechRecognition

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .accessibility: "Accessibility"
            case .screenRecording: "Screen Recording"
            case .microphone: "Microphone"
            case .speechRecognition: "Speech Recognition"
            }
        }

        public var summary: String {
            switch self {
            case .accessibility:
                "Lets Mac read on-screen controls and click or type for you."
            case .screenRecording:
                "Lets Mac see what is on screen so it can understand what you are working on."
            case .microphone:
                "Lets Mac hear your request when you start a voice session."
            case .speechRecognition:
                "Turns your speech into text for Mac to act on."
            }
        }

        public var systemImage: String {
            switch self {
            case .accessibility: "accessibility"
            case .screenRecording: "record.circle"
            case .microphone: "mic"
            case .speechRecognition: "waveform"
            }
        }

        public var settingsURLString: String {
            switch self {
            case .accessibility:
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
            case .screenRecording:
                "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
            case .microphone:
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
            case .speechRecognition:
                "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition"
            }
        }

        public var settingsURL: URL? {
            URL(string: settingsURLString)
        }
    }

    // MARK: Accessibility

    /// macOS does not reveal whether Accessibility was previously denied, so a
    /// missing grant reads as `notDetermined`.
    public static func accessibilityState() -> PermissionState {
        AXIsProcessTrusted() ? .granted : .notDetermined
    }

    /// Asks macOS to show the Accessibility prompt. `AXIsProcessTrustedWithOptions`
    /// takes the documented `"AXTrustedCheckOptionPrompt"` key; the C global
    /// is not concurrency-safe to reference in Swift 6.
    public static func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    // MARK: Screen Recording

    /// Same limitation as Accessibility: preflight only distinguishes granted
    /// from not granted.
    public static func screenRecordingState() -> PermissionState {
        CGPreflightScreenCaptureAccess() ? .granted : .notDetermined
    }

    /// Triggers the system Screen Recording prompt. Returns whether access is
    /// already granted; the user finishes the grant in System Settings.
    @discardableResult
    public static func requestScreenRecording() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    // MARK: Microphone

    public static func microphoneState() async -> PermissionState {
        Self.state(forMicrophone: AVCaptureDevice.authorizationStatus(for: .audio))
    }

    @discardableResult
    public static func requestMicrophone() async -> PermissionState {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await requestMicrophoneAccessGrant()
        }
        return await microphoneState()
    }

    // MARK: Speech Recognition

    public static func speechState() async -> PermissionState {
        Self.state(forSpeech: SFSpeechRecognizer.authorizationStatus())
    }

    @discardableResult
    public static func requestSpeechRecognition() async -> PermissionState {
        let current = SFSpeechRecognizer.authorizationStatus()
        guard current == .notDetermined else {
            return Self.state(forSpeech: current)
        }
        let status = await requestSpeechAuthorizationGrant()
        return Self.state(forSpeech: status)
    }

    // MARK: Combined helpers

    /// Current state for `kind`, read from the system without prompting.
    public static func state(for kind: PermissionKind) async -> PermissionState {
        switch kind {
        case .accessibility:
            accessibilityState()
        case .screenRecording:
            screenRecordingState()
        case .microphone:
            await microphoneState()
        case .speechRecognition:
            await speechState()
        }
    }

    /// Asks for the permission if it has not been decided, then reports state.
    @discardableResult
    public static func request(_ kind: PermissionKind) async -> PermissionState {
        switch kind {
        case .accessibility:
            requestAccessibility()
            return accessibilityState()
        case .screenRecording:
            requestScreenRecording()
            return screenRecordingState()
        case .microphone:
            return await requestMicrophone()
        case .speechRecognition:
            return await requestSpeechRecognition()
        }
    }

    /// Opens the exact System Settings pane for `kind`.
    public static func openSettings(_ kind: PermissionKind) {
        guard let url = kind.settingsURL else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: Mapping

    nonisolated private static func state(forMicrophone status: AVAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized: .granted
        case .denied: .denied
        case .restricted: .unavailable
        case .notDetermined: .notDetermined
        @unknown default: .unavailable
        }
    }

    nonisolated private static func state(forSpeech status: SFSpeechRecognizerAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized: .granted
        case .denied: .denied
        case .restricted: .unavailable
        case .notDetermined: .notDetermined
        @unknown default: .unavailable
        }
    }
}


// Permission callbacks run on a TCC queue; forming them in nonisolated free
// functions keeps them from inheriting main-actor isolation and trapping.
private func requestMicrophoneAccessGrant() async -> Bool {
    await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            continuation.resume(returning: granted)
        }
    }
}

private func requestSpeechAuthorizationGrant() async -> SFSpeechRecognizerAuthorizationStatus {
    await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
        SFSpeechRecognizer.requestAuthorization { status in
            continuation.resume(returning: status)
        }
    }
}
