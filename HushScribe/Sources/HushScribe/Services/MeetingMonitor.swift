import AppKit
import CoreAudio
import Foundation
import Observation

/// Detects active meetings by combining two signals:
///   1. A watched conferencing app is running (NSWorkspace).
///   2. The default microphone is actively in use (CoreAudio).
///
/// Recording only starts when both are true, preventing false triggers when
/// the meeting app is open but idle (no call in progress).
@Observable
@MainActor
final class MeetingMonitor {

    /// Bundle IDs treated as meeting apps.
    static let watchedApps: [String: String] = [
        "com.microsoft.teams2":       "Teams",
        "com.microsoft.teams":        "Teams",
        "us.zoom.xos":                "Zoom",
        "com.apple.FaceTime":         "FaceTime",
        "com.tinyspeck.slackmacgap":  "Slack",
        "com.cisco.webexmeetingsapp": "Webex",
        "Cisco-Systems.Spark":        "Webex",
        "com.google.meet":            "Google Meet",
        "com.discord":                "Discord",
        "com.loom.desktop":           "Loom",
    ]

    // local-meeting-ai: a capture used to start whenever a watched app was merely open and ANY
    // app used the microphone, so dictating with Slack open started one. It now starts only
    // when a call app or a web browser is itself using the microphone, which is what a call is.

    /// Apps whose use of the microphone means a call (matched by bundle-ID prefix, so helper
    /// processes count too).
    static let callAppPrefixes: [String] = [
        "us.zoom.xos", "com.microsoft.teams", "com.cisco.webexmeetingsapp", "Cisco-Systems.Spark",
        "com.tinyspeck.slackmacgap", "com.hnc.Discord", "com.discord", "com.google.meet",
        "com.apple.FaceTime", "com.apple.avconferenced", "com.apple.TelephonyUtilities",
        "net.whatsapp.WhatsApp", "org.whispersystems.signal-desktop", "ru.keepcoder.Telegram",
        "com.skype.skype", "com.loom.desktop",
    ]
    /// Web browsers: a meeting in a browser tab (Google Meet, Teams, Zoom on the web).
    static let browserPrefixes: [String] = [
        "com.google.Chrome", "com.apple.Safari", "com.apple.WebKit.GPU", "company.thebrowser.Browser",
        "company.thebrowser.dia", "com.microsoft.edgemac", "org.mozilla.firefox", "com.brave.Browser",
        "com.operasoftware.Opera", "com.vivaldi.Vivaldi",
    ]

    /// The bundle ID of a call app or browser that is using the microphone right now, if any.
    /// Dictation tools, voice assistants and this app itself are not on the lists, so they
    /// never count.
    static func callProcessUsingMic() -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return nil }
        for id in ids {
            var running: UInt32 = 0
            var rsize = UInt32(MemoryLayout<UInt32>.size)
            var raddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningInput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyData(id, &raddr, 0, nil, &rsize, &running) == noErr, running != 0 else { continue }
            var cf: Unmanaged<CFString>?
            var bsize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var baddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyBundleID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyData(id, &baddr, 0, nil, &bsize, &cf) == noErr,
                  let bundle = cf?.takeRetainedValue() as String?, !bundle.isEmpty else { continue }
            if (callAppPrefixes + browserPrefixes).contains(where: { bundle.hasPrefix($0) }) { return bundle }
        }
        return nil
    }

    /// True when a call app or a browser is using the microphone.
    private(set) var isMeetingActive = false

    private weak var settings: AppSettings?
    private weak var recordingState: RecordingState?
    private var configured = false

    // NSWorkspace observers
    private var launchObserver: Any?
    private var terminateObserver: Any?

    // State
    private var watchedAppRunning = false
    private var micActive = false
    private var micDeviceID: AudioDeviceID = 0
    private var micUser: String?            // the call app or browser that last held the microphone

    // Tasks
    private var pollingTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var triggerBundleID: String?

    // MARK: - Setup

    /// Call once at app startup. Safe to call multiple times.
    func configure(settings: AppSettings, recordingState: RecordingState) {
        guard !configured else { return }
        configured = true
        self.settings = settings
        self.recordingState = recordingState

        watchedAppRunning = Self.anyWatchedAppRunning()
        micDeviceID = Self.defaultInputDeviceID()
        micActive = Self.callProcessUsingMic() != nil

        installAppObservers()
        startPolling()
        updateMeetingActive()
    }

    // MARK: - Mic polling

    private func startPolling() {
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000) // 1.5 s
                guard let self else { return }
                await MainActor.run { self.pollMicState() }
            }
        }
    }

    private func pollMicState() {
        // Re-resolve device ID in case default input changed.
        let deviceID = Self.defaultInputDeviceID()
        if deviceID != micDeviceID { micDeviceID = deviceID }

        let user = Self.callProcessUsingMic()
        let nowActive = user != nil
        if let user { micUser = user }
        guard nowActive != micActive else { return }
        micActive = nowActive
        updateMeetingActive()

        if micActive {
            considerStarting()
        } else {
            considerStopping()
        }
    }

    // MARK: - NSWorkspace observers

    private func installAppObservers() {
        let ws = NSWorkspace.shared.notificationCenter

        launchObserver = ws.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            let bundleID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            Task { @MainActor [weak self] in self?.handleLaunch(bundleID: bundleID) }
        }

        terminateObserver = ws.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            let bundleID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            Task { @MainActor [weak self] in self?.handleTerminate(bundleID: bundleID) }
        }
    }

    private func handleLaunch(bundleID: String?) {
        guard let bundleID, Self.watchedApps[bundleID] != nil else { return }
        watchedAppRunning = true
        updateMeetingActive()
        stopTask?.cancel()
        // Mic may already be active (e.g. FaceTime launched mid-call).
        if micActive { considerStarting() }
    }

    private func handleTerminate(bundleID: String?) {
        guard let bundleID, Self.watchedApps[bundleID] != nil else { return }
        watchedAppRunning = Self.anyWatchedAppRunning()
        updateMeetingActive()
        if let trigger = triggerBundleID, trigger.hasPrefix(bundleID) { considerStopping() }
    }

    // MARK: - Start / stop logic

    private func considerStarting() {
        guard let settings, let recordingState,
              settings.autoMeetingDetect,
              micActive,
              !recordingState.isRecording else { return }

        // The microphone must stay in use by the call for a few seconds: a quick permission
        // check or a voice search in a browser tab is not a meeting.
        let delaySecs = max(8, settings.meetingDetectDelaySecs)
        startTask?.cancel()
        startTask = Task {
            if delaySecs > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delaySecs) * 1_000_000_000)
                guard !Task.isCancelled else { return }
                // Re-check after delay — both signals must still be true.
                guard self.micActive, Self.callProcessUsingMic() != nil,
                      !(self.recordingState?.isRecording ?? true) else { return }
            }
            self.triggerBundleID = self.micUser
            NotificationCenter.default.post(name: .hushscribeStartCallCapture, object: nil)
        }
    }

    private func considerStopping() {
        guard let settings, let recordingState,
              settings.autoMeetingDetect,
              recordingState.isRecording else { return }

        let stopDelaySecs = settings.meetingStopDelaySecs
        stopTask?.cancel()
        stopTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(stopDelaySecs) * 1_000_000_000)
            guard !Task.isCancelled, !self.isMeetingActive else { return }
            self.triggerBundleID = nil
            NotificationCenter.default.post(name: .hushscribeStopRecording, object: nil)
        }
    }

    private func updateMeetingActive() {
        isMeetingActive = micActive
    }

    // MARK: - CoreAudio helpers

    private static func defaultInputDeviceID() -> AudioDeviceID {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr, 0, nil, &size, &deviceID
        )
        return deviceID == kAudioDeviceUnknown ? 0 : deviceID
    }

    private static func queryMicRunning(_ deviceID: AudioDeviceID) -> Bool {
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &running)
        return running != 0
    }

    private static func anyWatchedAppRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            guard let id = $0.bundleIdentifier else { return false }
            return watchedApps[id] != nil
        }
    }
}
