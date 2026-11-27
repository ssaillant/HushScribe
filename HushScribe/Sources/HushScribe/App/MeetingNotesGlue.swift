import AppKit
import Foundation
import MeetingNotesKit
import Observation

/// local-meeting-ai: connects HushScribe's recorder to the Meeting Notes window.
/// The window starts and stops recordings through the same notifications the
/// status-bar menu uses, and mirrors the recorder's state.
@MainActor
final class MeetingNotesGlue {
    static let shared = MeetingNotesGlue()
    let bridge = RecorderBridge()
    private var recordingState: RecordingState?
    private var engine: TranscriptionEngine?
    private var store: TranscriptStore?
    private var lastSpeech = Date()            // when anyone was last heard speaking
    private var silenceTimer: Timer?
    /// Stop a recording by itself after this long with no speech on either side.
    static let silenceLimit: TimeInterval = 60

    func configure(recordingState: RecordingState, engine: TranscriptionEngine, store: TranscriptStore? = nil,
                   openSettings: @escaping () -> Void) {
        guard self.recordingState == nil else { return }
        self.recordingState = recordingState
        self.engine = engine
        self.store = store
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkSilence() }
        }
        bridge.startCall = { NotificationCenter.default.post(name: .hushscribeStartCallCapture, object: nil) }
        bridge.stop = { NotificationCenter.default.post(name: .hushscribeStopRecording, object: nil) }
        bridge.pause = { NotificationCenter.default.post(name: .hushscribePauseRecording, object: nil) }
        bridge.resume = { NotificationCenter.default.post(name: .hushscribeResumeRecording, object: nil) }
        bridge.openSettings = openSettings
        sync()
        observe()
    }

    func show() {
        MeetingNotesUI.show(bridge: bridge)
    }

    func showNotesSettings() {
        MeetingNotesUI.showNotesSettings(bridge: bridge)
    }

    /// A recording left running after the call has ended stops by itself: if nobody has been
    /// heard on either side for a minute, it is finished exactly as if Stop had been pressed.
    private func checkSilence() {
        guard let state = recordingState, state.isRecording, !state.isPaused else { return }
        if engine?.isSpeechDetected == true { lastSpeech = Date() }
        if let t = store?.lastUtteranceTimestamp, t > lastSpeech { lastSpeech = t }
        guard MeetingNotesUI.autoStopOnSilence, Date().timeIntervalSince(lastSpeech) >= Self.silenceLimit else { return }
        bridge.notice = "The last capture stopped by itself after a minute with no speech."
        lastSpeech = Date()
        bridge.stop()
    }

    private func sync() {
        let recording = recordingState?.isRecording ?? false
        if recording && !bridge.isRecording {       // a recording has just started
            lastSpeech = Date()
            bridge.notice = nil
        }
        if recordingState?.isPaused == true { lastSpeech = Date() }     // a pause is not silence
        bridge.isRecording = recordingState?.isRecording ?? false
        bridge.isPaused = recordingState?.isPaused ?? false
        bridge.status = engine?.assetStatus ?? "Ready"
        bridge.error = engine?.lastError
    }

    private func observe() {
        withObservationTracking {
            _ = recordingState?.isRecording
            _ = recordingState?.isPaused
            _ = engine?.assetStatus
            _ = engine?.lastError
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.sync()
                self?.observe()
            }
        }
    }
}
