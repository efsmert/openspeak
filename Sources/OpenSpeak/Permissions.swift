import AppKit
import ApplicationServices
import AVFoundation
import Speech

@MainActor
final class Permissions {
    enum Kind: CaseIterable {
        case microphone, speech, accessibility

        var title: String {
            switch self {
            case .microphone: "Microphone"
            case .speech: "Speech Recognition"
            case .accessibility: "Accessibility"
            }
        }

        var settingsURL: URL {
            let anchor = switch self {
            case .microphone: "Privacy_Microphone"
            case .speech: "Privacy_SpeechRecognition"
            case .accessibility: "Privacy_Accessibility"
            }
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
        }
    }

    func isGranted(_ kind: Kind) -> Bool {
        switch kind {
        case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case .speech: SFSpeechRecognizer.authorizationStatus() == .authorized
        case .accessibility: AXIsProcessTrusted()
        }
    }

    var missing: [Kind] { Kind.allCases.filter { !isGranted($0) } }

    /// Shows the system prompt where macOS still allows one, otherwise opens
    /// the matching System Settings pane.
    func request(_ kind: Kind, completion: @escaping () -> Void = {}) {
        switch kind {
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in DispatchQueue.main.async(execute: completion) }
            } else {
                NSWorkspace.shared.open(kind.settingsURL)
                completion()
            }
        case .speech:
            if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                SFSpeechRecognizer.requestAuthorization { _ in DispatchQueue.main.async(execute: completion) }
            } else {
                NSWorkspace.shared.open(kind.settingsURL)
                completion()
            }
        case .accessibility:
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            if !AXIsProcessTrustedWithOptions(options) {
                NSWorkspace.shared.open(kind.settingsURL)
            }
            completion()
        }
    }

    /// Asks for microphone, then speech recognition, one prompt at a time.
    func requestAudioPermissions(completion: @escaping () -> Void) {
        let needsMic = AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
        let needsSpeech = SFSpeechRecognizer.authorizationStatus() == .notDetermined
        let askSpeech = {
            if needsSpeech { self.request(.speech, completion: completion) } else { completion() }
        }
        if needsMic { request(.microphone, completion: askSpeech) } else { askSpeech() }
    }
}
