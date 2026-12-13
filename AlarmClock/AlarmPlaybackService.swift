import Foundation
import AVFoundation
import MediaPlayer
import Observation
import os.log
import AlarmKit
import AlarmClockShared
import UIKit
import AudioToolbox
import WidgetKit
@preconcurrency import UserNotifications

/// Notification identifiers shared by the app delegate and the playback service.
enum AlarmNotificationIDs {
    static let snoozeChoiceCategory = "ALARM_SNOOZE_CHOICE"

    static func snoozeChoice(alarmID: UUID, occurrenceKey: String) -> String {
        "ALARM_SNOOZE_CHOICE_\(alarmID.uuidString)_\(occurrenceKey)"
    }
}

/// Alarm playback service for playing selected local playlist tracks at alarm fire time.
/// Integrates with system Now Playing and remote command center for lock screen control.
@MainActor
@Observable
final class AlarmPlaybackService: NSObject {
    static let shared = AlarmPlaybackService()

    private let log = OSLog(subsystem: "com.example.alarmclock", category: "AlarmPlayback")
    private let fileManager = FileManager.default

    private var player: AVAudioPlayer?
    private var pausedKeepAlivePlayer: AVAudioPlayer?
    private var pauseDiagnosticTask: Task<Void, Never>?
    private var pausedSessionObserver: NSObjectProtocol?
    private var currentPlaylistID: UUID?
    private var currentLoudness: AlarmLoudness?
    private var currentAlarmID: UUID? // Snapshot of the alarm ID at takeover start
    private var currentAlarm: AlarmRecord?
    private var currentOccurrence: AlarmOccurrence?
    private var currentTrackIndex = 0
    private var selectedSoundIDs: [UUID] = []
    private weak var coordinator: AlarmCoordinator?
    // Track armed occurrences to prevent double-start using composite keys: "alarmID|occurrenceKey"
    private var isArmedForOccurrence: Set<String> = []
    private var transitionCheckTask: Task<Void, Never>?
    private var consecutiveFailures = 0 // Track consecutive play failures to prevent infinite recursion
    
    // Resume state (no companion)
    private var resumeAttempts = 0
    private var maxResumeAttempts = 3
    
    // Remote command state
    private var pendingBackupAlarmID: UUID?
    private var pendingSnoozeAlarmID: UUID?
    private var pendingSnoozeAlarmRecordID: UUID?
    private var snoozePlaylistTask: Task<Void, Error>?
    private var remoteCommandTargetNames = Set<String>()
    private var lockScreenDiagnosticTask: Task<Void, Never>?
    private var lockScreenDiagnosticStartedAt: Date?
    private var lockScreenDiagnosticOccurrenceKey: String?
    // Track which track indices have been recorded for history in the current ring
    private var recordedTrackIndices: Set<Int> = []
    // Snapshot for snooze takeover: lets SmartWakeService restart the playlist
    // when the snoozed AlarmKit alarm fires while our process is still alive.
    private(set) var snoozeTakeoverContext: (alarm: AlarmRecord, playlistID: UUID, occurrenceKey: String)?

    /// The snooze AlarmKit alarm ID while the snooze window is running.
    /// SmartWakeService polls this to detect the snooze alarm firing.
    var pendingSnoozeIDForTakeover: UUID? { pendingSnoozeAlarmID }

    /// Consume the snooze takeover state (called by SmartWakeService at fire).
    func consumeSnoozeForTakeover() {
        pendingSnoozeAlarmID = nil
        snoozeTakeoverContext = nil
    }

    /// Whether a snooze is waiting to ring for this alarm.
    func hasPendingSnooze(for alarmID: UUID) -> Bool {
        pendingSnoozeAlarmID != nil && pendingSnoozeAlarmRecordID == alarmID
    }

    /// Cancel a pending snooze because the user skipped it. Stops the exact-deadline
    /// playlist restart and the delayed AlarmKit backup, then clears the stored state.
    /// Returns whether a snooze was pending and whether the backup cancel succeeded.
    func cancelPendingSnoozeForSkip(alarmID: UUID) async -> (cancelled: Bool, backup: String) {
        guard pendingSnoozeAlarmID != nil, pendingSnoozeAlarmRecordID == alarmID else {
            return (false, "none")
        }
        snoozePlaylistTask?.cancel()
        snoozePlaylistTask = nil
        var backup = "none"
        if let backupID = pendingSnoozeAlarmID {
            do {
                try await AlarmManager.shared.cancel(id: backupID)
                backup = "cancelled"
            } catch {
                backup = "failed"
            }
            AlarmCoordinator.sharedInstance?.removeEmergencyReRingID(backupID)
        }
        pendingSnoozeAlarmID = nil
        pendingSnoozeAlarmRecordID = nil
        snoozeTakeoverContext = nil
        return (true, backup)
    }
    // 1-second dedupe gates for remote commands
    private var lastStopCommandTime: Date?
    private var lastSnoozeCommandTime: Date?
    
    // TASK 4: Alarm behaviour options for in-app playback (applied from alarm record)
    private var currentVibrate: Bool = true
    private var currentFadeInEnabled: Bool = false
    private var currentFadeInSeconds: Int = 10
    private var currentSilenceAfterMinutes: Int? = nil
    private var currentLoopSound: Bool = true
    private var silenceAfterTask: Task<Void, Never>?
    private var vibrateTimer: Timer?
    
    // Published state
    private(set) var isPlaying = false
    private(set) var currentTrackName: String?
    private(set) var lastError: String?
    private var lastSessionDump: String = ""

    // Lock-screen card hint. iOS draws the Previous / Next buttons and they cannot be
    // relabelled, so the artist line carries the button mapping instead.
    // Separators are named per word so the emoji gap can differ from the group gap.
    // Total width matters: too many spaces clip the last emoji on the phone.
    static let hintStopEmojiSpaces = 1
    static let hintPauseEmojiSpaces = 0
    static let hintSnoozeEmojiSpaces = 1
    static let hintGapSpaces = 4
    static let nowPlayingHintText =
        "\u{1D5E6}\u{1D601}\u{1D5FC}\u{1D5FD}" +
        String(repeating: " ", count: AlarmPlaybackService.hintStopEmojiSpaces) +
        "\u{1F6D1}" +
        String(repeating: " ", count: AlarmPlaybackService.hintGapSpaces) +
        "\u{1D5E3}\u{1D5EE}\u{1D602}\u{1D600}\u{1D5F2}" +
        String(repeating: " ", count: AlarmPlaybackService.hintPauseEmojiSpaces) +
        "\u{23EF}\u{FE0F}" +
        String(repeating: " ", count: AlarmPlaybackService.hintGapSpaces) +
        "\u{1D5E6}\u{1D5FB}\u{1D5FC}\u{1D5FC}\u{1D607}\u{1D5F2}" +
        String(repeating: " ", count: AlarmPlaybackService.hintSnoozeEmojiSpaces) +
        "\u{1F634}"
    private var nowPlayingHintLoggedKey: String?

    // Hold-to-choose snooze notice (one per alarm occurrence)
    private var snoozeChoiceNotifiedKey: String?
    private var snoozeChoiceNotificationID: String?

    // The snooze confirmation has no built-in expiry. A timer removes it 60 s after
    // posting, and every wake path removes one that outlived the timer.
    private static let snoozeConfirmationID = "confirm-snooze"
    private let snoozeConfirmationLifetime: TimeInterval = 60
    private var snoozeConfirmationRemovalTask: Task<Void, Never>?

    // The Control Center confirmations (posted by the widget extension) have no
    // built-in expiry either. The extension starts a 5 s removal; these safety nets
    // catch one whose extension was suspended before its timer fired.
    private static let controlCenterConfirmationActions = ["skip", "minus10", "plus10"]
    private let controlCenterConfirmationLifetime: TimeInterval = 5
    private var controlCenterConfirmationRemovalTasks: [String: Task<Void, Never>] = [:]

    private override init() {
        super.init()
        os_log(.info, log: log, "AlarmPlaybackService initialized")
        registerForInterruptions()
    }
    
    /// Register for audio session interruption notifications
    private func registerForInterruptions() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance()
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance()
        )
    }
    
    @objc private func handleInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        
        switch type {
        case .began:
            let reasonValue = userInfo[AVAudioSessionInterruptionReasonKey] as? UInt ?? 0
            SmartWakeDebugLog.log("AVAUDIOSESSION INTERRUPTION began reason=\(reasonValue)")
            logLockScreenAudioEvent("audio-interruption=began reason=\(reasonValue)")
            SmartWakeDebugLog.log("PLAYBACK INTERRUPTED")
        case .ended:
            let reasonValue = userInfo[AVAudioSessionInterruptionReasonKey] as? UInt
            let optionsRawValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt
            let reason = reasonValue.map { String($0) } ?? "not-provided"
            let optionsText = optionsRawValue.map { String($0) } ?? "not-provided"
            logLockScreenAudioEvent("audio-interruption=ended reason=\(reason) options=\(optionsText)")
            guard let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt else { return }
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            SmartWakeDebugLog.log("INTERRUPTION ended options=\(options.rawValue) shouldResume=\(options.contains(.shouldResume))")
            
            // If playback should resume, or if it's supposed to be playing but isn't (2s tick fallback)
            if options.contains(.shouldResume) || (isPlaying && player?.isPlaying != true) {
                attemptPlaybackResume()
            }
        @unknown default:
            break
        }
    }

    @objc private func handleRouteChange(_ notification: Notification) {
        let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let reason = rawReason
            .flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) }
            .map { String(describing: $0) } ?? "not-provided"
        logLockScreenAudioEvent("audio-route-change reason=\(reason)")
    }

    /// Start playback for the given alarm occurrence
    /// - Parameters:
    ///   - playlistID: The playlist ID to play from
    ///   - loudness: The alarm loudness setting
    ///   - alarm: The alarm record
    ///   - occurrence: The alarm occurrence being fired
    func start(
        playlistID: UUID,
        loudness: AlarmLoudness,
        alarm: AlarmRecord,
        occurrence: AlarmOccurrence
    ) {
        os_log(.info, log: log, "start(playlistID:%{public}s, loudness:%{public}d%%, alarmID:%{public}s, occurrenceKey:%{public}s)",
               playlistID.uuidString, loudness.percentage, alarm.id.uuidString, occurrence.occurrenceKey)
        SmartWakeDebugLog.log("PLAYBACK start attempt playlist=\(playlistID.uuidString.prefix(8))")
        
        // Guard against double-start for same occurrence using composite key
        let armingKey = "\(alarm.id.uuidString.prefix(8))|\(occurrence.occurrenceKey)"
        guard !isArmedForOccurrence.contains(armingKey) else {
            os_log(.info, log: log, "Already armed for occurrence %{public}s, skipping", occurrence.occurrenceKey)
            return
        }
        isArmedForOccurrence.insert(armingKey)

        // Reset consecutive failures on new start
        consecutiveFailures = 0

        // Resolve playlist and selected sound IDs
        do {
            let playlist = try SoundLibrary.shared.playlist(for: playlistID)
            var soundIDs = playlist.selectedSoundIDs
            
            // Randomize track order if playlist is set to random play order
            if playlist.playOrder == .random {
                soundIDs.shuffle()
            }
            selectedSoundIDs = soundIDs
            
            // Check for empty playlist - will be handled by fallback logic
            let isEmptyPlaylist = selectedSoundIDs.isEmpty
            
            currentPlaylistID = playlistID
            currentLoudness = loudness
            currentAlarmID = alarm.id // Snapshot the alarm ID for validation
            currentAlarm = alarm
            currentOccurrence = occurrence
            currentTrackIndex = 0
            recordedTrackIndices.removeAll() // Reset recorded track indices for new ring
            coordinator = AlarmCoordinator.sharedInstance // Will need access to coordinator for play history
            
            // TASK 4: Capture alarm behaviour options for in-app playback
            currentVibrate = alarm.vibrate
            currentFadeInEnabled = alarm.fadeInEnabled
            currentFadeInSeconds = alarm.fadeInSeconds
            currentSilenceAfterMinutes = alarm.silenceAfterMinutes
            currentLoopSound = alarm.loopSound
            
            SmartWakeDebugLog.log("PLAYBACK: options vibrate=\(currentVibrate ? "on" : "off") fadeIn=\(currentFadeInEnabled ? "\(currentFadeInSeconds)s" : "off") silenceAfter=\(currentSilenceAfterMinutes?.description ?? "never") loop=\(currentLoopSound ? "on" : "off")")
            
            // Compute and store the backup alarm SystemScheduleID for remote commands to cancel
            let backupOccurrenceKey = "\(occurrence.occurrenceKey)-BACKUP"
            let backupOccurrence = AlarmOccurrence(
                alarmID: alarm.id,
                occurrenceKey: backupOccurrenceKey,
                baseDate: occurrence.baseDate,
                effectiveDate: occurrence.effectiveDate.addingTimeInterval(30),
                isAdjusted: false
            )
            pendingBackupAlarmID = SystemScheduleID.make(
                for: backupOccurrence,
                label: alarm.label.isEmpty ? "Alarm" : alarm.label,
                sound: alarm.sound,
                loudness: alarm.loudness,
                selectionHash: nil // Selection hash computed in AlarmCoordinator
            )
            
            // Ensure audio session is active (don't deactivate, only activate if needed)
            try ensureAudioSessionActive()
            // Then claim primary session for lock-screen Now Playing visibility
            try activatePrimaryAudioSession()
            
            SmartWakeDebugLog.log("PLAYBACK start attempt playlist=\(playlistID.uuidString.prefix(8)) tracks=\(selectedSoundIDs.count)")
            SmartWakeDebugLog.log("PLAYBACK queued track 1: \(self.selectedSoundIDs.first.map { id in SoundLibrary.shared.importedSounds.first(where: { $0.id == id })?.name ?? "unknown" } ?? "unknown")")
            
            // Handle empty playlist - don't start playback, let AlarmKit backup ring
            if isEmptyPlaylist {
                SmartWakeDebugLog.log("TAKEOVER FALLBACK reason=emptyPlaylist action=backupLeftRinging")
                let armingKey = "\(alarm.id.uuidString.prefix(8))|\(occurrence.occurrenceKey)"
                isArmedForOccurrence.remove(armingKey)
                // Don't start playback - leave the backup alarm ringing
                // The stop will be handled by SmartWakeService when it detects the empty playlist
                return
            }
            
            // Start playing the first track
            playTrack(at: 0, skippedCount: 0)
            
            // Alarm fired - reload widgets to update next-alarm display
            WidgetCenter.shared.reloadAllTimelines()
            
        } catch {
            let nsError = error as NSError
            lastError = error.localizedDescription
            os_log(.error, log: log, "Failed to start playback: %{public}s (domain=%{public}s code=%{public}d)", error.localizedDescription, nsError.domain, nsError.code)
            SmartWakeDebugLog.log("PLAYBACK FAILED: \(nsError.domain) code=\(nsError.code) \(error.localizedDescription)")
            let armingKey = "\(alarm.id.uuidString.prefix(8))|\(occurrence.occurrenceKey)"
            isArmedForOccurrence.remove(armingKey)
            // A missing or empty playlist must never silence the alarm:
            // do not touch any AlarmKit alarm, leave the backup ringing.
            switch error {
            case SoundLibraryError.emptyPlaylist:
                SmartWakeDebugLog.log("TAKEOVER FALLBACK reason=emptyPlaylist action=backupLeftRinging")
                return
            case SoundLibraryError.playlistNotFound:
                SmartWakeDebugLog.log("TAKEOVER FALLBACK reason=playlistMissing action=backupLeftRinging")
                return
            default:
                break
            }
        }
    }
    
    /// Check if the original alarm still exists and is enabled.
    /// Call this before advancing to the next track or on a timer tick.
    /// Returns true if playback should continue, false if it should stop.
    func validateStillRinging() -> Bool {
        guard let alarmID = currentAlarmID,
              let coordinator = AlarmCoordinator.sharedInstance else {
            os_log(.info, log: log, "PLAYBACK validation: missing alarmID or coordinator, stopping")
            SmartWakeDebugLog.log("PLAYBACK validation: missing alarmID or coordinator, stopping")
            return false
        }
        
        // Check if the alarm still exists and is enabled
        if let alarm = coordinator.alarms.first(where: { $0.id == alarmID }),
           alarm.isEnabled {
            return true
        }
        
        os_log(.info, log: log, "PLAYBACK stopped: alarm disabled/deleted (alarmID: %{public}s)", alarmID.uuidString)
        SmartWakeDebugLog.log("PLAYBACK stopped: alarm disabled/deleted (alarmID: \(alarmID.uuidString.prefix(8)))")
        return false
    }

    /// Ensure the audio session is active (for background playback)
    func ensureAudioSessionActive() throws {
        let session = AVAudioSession.sharedInstance()
        // ALWAYS set category and activate - no shortcuts. isOtherAudioPlaying is true due to AlarmKit sound, not our active session.
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            os_log(.info, log: log, "Audio session activated (mixable)")
            SmartWakeDebugLog.log("PLAYBACK: session activated (mixable)")
        } catch {
            let nsError = error as NSError
            os_log(.error, log: log, "Failed to activate session: %{public}s (domain=%{public}s code=%{public}d)", error.localizedDescription, nsError.domain, nsError.code)
            SmartWakeDebugLog.log("PLAYBACK: session activation FAILED (domain=\(nsError.domain) code=\(nsError.code) desc=\(error.localizedDescription))")
            throw error
        }
    }
    
    /// Log a complete session state dump for debugging
    /// Call at: after play() returns false, after each retry in retry-B, promote failed, activation failed
    /// Do NOT call at start() entry - that's not a failure
    func logSessionDump(_ tag: String) {
        let session = AVAudioSession.sharedInstance()
        let appState = UIApplication.shared.applicationState.rawValue
        let sceneState = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.activationState.rawValue ?? -1
        let silentPlayerRunning = SmartWakeService.shared.isRunning
        
        var dump = "SESSION DUMP [\(tag)]: "
        dump += "cat=\(session.category.rawValue) mode=\(session.mode.rawValue) opts=\(session.categoryOptions.rawValue) "
        dump += "isOtherAudioPlaying=\(session.isOtherAudioPlaying) secondaryAudioShouldBeSilencedHint=\(session.secondaryAudioShouldBeSilencedHint) "
        dump += "outputVolume=\(session.outputVolume) "
        let routeOutputs = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        dump += "routeOutputs=\(routeOutputs) "
        dump += "silentPlayer=\(silentPlayerRunning) appState=\(appState) sceneState=\(sceneState)"
        
        lastSessionDump = dump
        SmartWakeDebugLog.logSessionDump(dump)
    }
    
    /// Activate primary audio session for lock-screen Now Playing visibility
    /// Called when takeover playback starts - claims primary session ONLY when app is foregroundActive
    /// When backgrounded/locked, keeps mixable posture to avoid 561015905 (nonmixable activation in background)
    private func activatePrimaryAudioSession() throws {
        // Check scene state - only claim primary when foregroundActive
        let scenes = UIApplication.shared.connectedScenes
        let foregroundActive = scenes.compactMap { $0 as? UIWindowScene }.first?.activationState == .foregroundActive
        
        guard foregroundActive else {
            SmartWakeDebugLog.log("PLAYBACK: keep MIXABLE session (scene=\(scenes.compactMap { $0 as? UIWindowScene }.first?.activationState.rawValue ?? -1))")
            return
        }
        
        let session = AVAudioSession.sharedInstance()
        // Claim PRIMARY session (no .mixWithOthers) so iOS shows Now Playing on lock screen
        try session.setCategory(.playback, mode: .default, options: [])
        try session.setActive(true)
        os_log(.info, log: log, "Audio session activated as PRIMARY (no mixWithOthers) for lock-screen Now Playing")
        SmartWakeDebugLog.log("PLAYBACK: audio session activated as PRIMARY (scene=foregroundActive)")
    }
    
    /// Restore mixable audio session when playback stops
    /// If Smart Wake's silent loop is running, reactivate with .mixWithOthers
    private func restoreMixableAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        if SmartWakeService.shared.isRunning {
            // Smart Wake's silent loop is running - reactivate with mixWithOthers
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            os_log(.info, log: log, "Audio session restored to MIXABLE for Smart Wake silent loop")
            SmartWakeDebugLog.log("PLAYBACK: audio session restored to MIXABLE for Smart Wake")
        } else {
            // No silent loop running - just ensure category is mixable (don't activate)
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            os_log(.info, log: log, "Audio session category set to MIXABLE (no activation needed)")
            SmartWakeDebugLog.log("PLAYBACK: audio session category set to MIXABLE (no silent loop)")
        }
    }
    
    /// Try to promote to primary (non-mixable) session for lock screen controls.
    /// Only called after playback is confirmed AND scene is NOT foregroundActive.
    /// Best effort - if it fails, we revert to mixable and continue playback.
    func promoteToPrimarySessionIfNeeded() {
        let scenePhase = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?.activationState
        
        guard scenePhase != .foregroundActive else {
            SmartWakeDebugLog.log("PRIMARY PROMOTE: already foregroundActive, skipping")
            return
        }
        
        let session = AVAudioSession.sharedInstance()
        
        // Save current player state
        let wasPlaying = player?.isPlaying ?? false
        let currentTime = player?.currentTime ?? 0
        let currentTrack = currentTrackName
        let currentIndex = currentTrackIndex
        
        do {
            logSessionDump("PRIMARY PROMOTE attempt")
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
            SmartWakeDebugLog.log("PRIMARY PROMOTE ok")
            logSessionDump("PRIMARY PROMOTE ok")
            
            // Verify player is still playing
            if !(player?.isPlaying ?? false) {
                // Player stopped during promotion - restart current track
                SmartWakeDebugLog.log("PRIMARY PROMOTE: player stopped during promotion, restarting track")
                if let trackName = currentTrack, let index = selectedSoundIDs.firstIndex(where: { soundID in 
                    SoundLibrary.shared.importedSounds.first(where: { $0.id == soundID })?.name == trackName 
                }) {
                    playTrack(at: index, skippedCount: 0)
                }
            }
            
            // Re-publish Now Playing info with playbackState = .playing
            if let trackName = currentTrackName,
               let sound = SoundLibrary.shared.importedSounds.first(where: { $0.name == currentTrackName }),
               let currentPlayer = player {
                let displayTrackName = displayName(for: sound.name)
                publishNowPlayingInfo(for: sound, player: currentPlayer, displayName: displayTrackName)
                MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] = 1.0
                SmartWakeDebugLog.log("LOCKSCREEN CONTROLS published")
            }
            
        } catch {
            // Revert to mixable session
            SmartWakeDebugLog.log("PRIMARY PROMOTE failed code=\((error as NSError).code) desc=\(error.localizedDescription)")
            logSessionDump("PRIMARY PROMOTE FAILED")
            
            do {
                try restoreMixableAudioSession()
                SmartWakeDebugLog.log("PRIMARY PROMOTE REVERTED")
                
                // Restart current track if it was playing
                if let trackName = currentTrackName, let index = selectedSoundIDs.firstIndex(where: { soundID in 
                    SoundLibrary.shared.importedSounds.first(where: { $0.id == soundID })?.name == currentTrackName 
                }) {
                    playTrack(at: currentTrackIndex, skippedCount: 0)
                }
            } catch {
                SmartWakeDebugLog.log("PRIMARY PROMOTE REVERT failed: \(error.localizedDescription)")
            }
        }
    }
    
    // Retained for the protected playlist takeover callers.
    func setupStopNotification(alarm: AlarmRecord, occurrence: AlarmOccurrence) {}

    // MARK: - Silent action confirmations

    /// One silent confirmation banner per successful action. A fixed identifier per
    /// action type means a repeat replaces the previous banner instead of stacking.
    private func postActionConfirmation(action: String, text: String, removeAfterFiveSeconds: Bool = false) {
        let identifier = "confirm-\(action)"
        let content = UNMutableNotificationContent()
        content.title = text
        content.body = ""
        content.sound = nil
        content.interruptionLevel = .active
        content.relevanceScore = 1.0
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                SmartWakeDebugLog.log("CONFIRM FAILED action=\(action) id=\(identifier) error=\(error.localizedDescription)")
            } else {
                SmartWakeDebugLog.log("CONFIRM POSTED action=\(action) id=\(identifier)")
                if removeAfterFiveSeconds {
                    Task { @MainActor in
                        self.scheduleControlCenterConfirmationRemoval(action: action)
                    }
                }
            }
        }

        // Only the snooze confirmation expires. A repeat snooze replaces the banner and
        // restarts the countdown; the Control Center confirmations are left alone.
        if identifier == Self.snoozeConfirmationID {
            scheduleSnoozeConfirmationRemoval()
        }
    }

    func postQuickActionConfirmation(action: String, text: String) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["confirm-\(action)"])
        postActionConfirmation(action: action, text: text, removeAfterFiveSeconds: true)
    }

    /// Remove the delivered snooze confirmation 60 s after it is posted. A newer
    /// snooze cancels this countdown by scheduling its own.
    private func scheduleSnoozeConfirmationRemoval() {
        snoozeConfirmationRemovalTask?.cancel()
        SmartWakeDebugLog.log("CONFIRM SCHEDULED REMOVE action=snooze after=60s")
        snoozeConfirmationRemovalTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard let self, !Task.isCancelled else { return }
            await self.removeStaleSnoozeConfirmation(via: "timer")
        }
    }

    /// Safety net for a suspended app: remove the snooze confirmation only once it is
    /// older than 60 s, so an older countdown can never remove a newer confirmation.
    func removeStaleSnoozeConfirmation(via source: String) async {
        let identifier = Self.snoozeConfirmationID
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        guard let match = delivered.first(where: { $0.request.identifier == identifier }),
              Date().timeIntervalSince(match.date) >= snoozeConfirmationLifetime else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
        SmartWakeDebugLog.log("CONFIRM REMOVED action=snooze via=\(source)")
    }

    /// Safety net for the Control Center confirmations. The extension starts a 5 s
    /// removal, but it can be suspended before that fires, so every wake path removes
    /// one that is already older than 5 s. A banner from a newer press is younger than
    /// that, so an older countdown can never remove it.
    func removeStaleControlCenterConfirmations(via source: String) async {
        let now = Date()
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        for action in Self.controlCenterConfirmationActions {
            let identifier = "confirm-\(action)"
            guard let match = delivered.first(where: { $0.request.identifier == identifier }),
                  now.timeIntervalSince(match.date) >= controlCenterConfirmationLifetime else { continue }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
            SmartWakeDebugLog.log("CONFIRM REMOVED action=\(action) via=\(source)")
        }
    }

    /// Start the 5 s removal in the app when a Control Center action arrives while the
    /// app is alive. The extension also tries; whichever fires first removes the banner,
    /// and the age check keeps an older timer from removing a newer banner.
    func scheduleControlCenterConfirmationRemoval(action: String) {
        controlCenterConfirmationRemovalTasks[action]?.cancel()
        SmartWakeDebugLog.log("CONFIRM SCHEDULED REMOVE action=\(action) after=5s via=app")
        controlCenterConfirmationRemovalTasks[action] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, !Task.isCancelled else { return }
            await self.removeControlCenterConfirmationIfStale(action: action, via: "timer")
        }
    }

    /// Remove one Control Center confirmation only once it is at least 5 s old.
    func removeControlCenterConfirmationIfStale(action: String, via source: String) async {
        let identifier = "confirm-\(action)"
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        guard let match = delivered.first(where: { $0.request.identifier == identifier }),
              Date().timeIntervalSince(match.date) >= controlCenterConfirmationLifetime else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
        SmartWakeDebugLog.log("CONFIRM REMOVED action=\(action) via=\(source)")
    }

    /// Post the hold-to-choose snooze notice once per alarm occurrence, at the same
    /// point the lock-screen controls are published. The banner is silent, and
    /// the three choices run without unlocking.
    /// Without notification permission it is skipped.
    private func postSnoozeChoiceNotificationIfNeeded() {
        guard let alarm = currentAlarm, let occurrence = currentOccurrence else { return }
        let key = "\(alarm.id.uuidString)|\(occurrence.occurrenceKey)"
        guard snoozeChoiceNotifiedKey != key else { return }
        snoozeChoiceNotifiedKey = key
        guard alarm.snoozeChoiceBannerEnabled else {
            SmartWakeDebugLog.log("SNOOZE CHOICE skipped id=\(alarm.id.uuidString) reason=alarm-setting-off")
            return
        }

        let identifier = AlarmNotificationIDs.snoozeChoice(
            alarmID: alarm.id,
            occurrenceKey: occurrence.occurrenceKey
        )
        snoozeChoiceNotificationID = identifier

        // The notice is named after the alarm: its title is the alarm label (possibly
        // empty), with no subtitle. The three snooze lengths are offered in the body.
        let label = alarm.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = label
        let body = "Hold to \u{1D5E6}\u{1D5FB}\u{1D5FC}\u{1D5FC}\u{1D5FC}\u{1D5FC}\u{1D5FC}\u{1D5FC}\u{1D607}\u{1D5F2}"

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = nil
        content.categoryIdentifier = AlarmNotificationIDs.snoozeChoiceCategory
        content.interruptionLevel = .active
        content.relevanceScore = 1.0
        content.userInfo = [
            "alarmID": alarm.id.uuidString,
            "occurrenceKey": occurrence.occurrenceKey
        ]

        let request = UNNotificationRequest(
            identifier: identifier,
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                UNUserNotificationCenter.current().add(request) { error in
                    if let error = error {
                        SmartWakeDebugLog.log("SNOOZE CHOICE post FAILED id=\(identifier) error=\(error.localizedDescription)")
                    } else {
                        SmartWakeDebugLog.log("SNOOZE CHOICE posted id=\(identifier) title=\(title) body=\(body)")
                    }
                }
            default:
                SmartWakeDebugLog.log("SNOOZE CHOICE skipped reason=not-authorized status=\(settings.authorizationStatus.rawValue)")
            }
        }
    }

    /// True while this alarm is the one ringing.
    func isRinging(alarmID: UUID) -> Bool {
        isPlaying && currentAlarmID == alarmID
    }

    /// Stop from the notification: playback, and its backup alarm if still scheduled.
    /// Does nothing when another alarm is ringing.
    func stopRingingAlarmFromNotification(alarmID: UUID, occurrenceKey: String) {
        guard currentAlarmID == alarmID, player != nil else {
            SmartWakeDebugLog.log("NOTIFY ALARM stop ignored reason=not-ringing alarm=\(alarmID.uuidString.prefix(8)) occurrence=\(occurrenceKey)")
            return
        }

        let backupID = pendingBackupAlarmID
        pendingBackupAlarmID = nil
        if let id = backupID {
            Task {
                try? await AlarmManager.shared.cancel(id: id)
                SmartWakeDebugLog.log("NOTIFY ALARM stop: cancelled pending backup alarm \(id.uuidString)")
            }
        }

        stop(reason: "notification-stop")
    }

    /// Snooze from the hold-to-choose notice. A tap for an occurrence that has already
    /// ended or was already snoozed does nothing.
    func snoozeRingingAlarmFromNotification(alarmID: UUID, occurrenceKey: String, minutes: Int) {
        let identifier = AlarmNotificationIDs.snoozeChoice(
            alarmID: alarmID,
            occurrenceKey: occurrenceKey
        )
        guard player != nil,
              currentAlarmID == alarmID,
              currentOccurrence?.occurrenceKey == occurrenceKey else {
            SmartWakeDebugLog.log("SNOOZE CHOICE action=\(minutes) id=\(identifier) result=stale")
            return
        }
        SmartWakeDebugLog.log("SNOOZE CHOICE action=\(minutes) id=\(identifier) result=ok")
        handleSnoozeCommand(minutes: minutes)
    }

    /// Play a track at the given index in selectedSoundIDs
    private func playTrack(at index: Int, skippedCount: Int = 0) {
        guard index < selectedSoundIDs.count else {
            // Completed full playlist cycle - check if we've skipped all tracks
            if skippedCount >= selectedSoundIDs.count {
                // All tracks in the playlist are unavailable - fall back to default alarm sound
                os_log(.error, log: log, "PLAYBACK: all tracks unavailable, falling back to default alarm sound")
                SmartWakeDebugLog.log("PLAYBACK: all tracks unavailable, falling back to default alarm sound")
                playDefaultAlarmSound()
                return
            }
            // Loop back to start but track skipped count
            currentTrackIndex = 0
            playTrack(at: 0, skippedCount: skippedCount)
            return
        }

        let soundID = selectedSoundIDs[index]
        guard let sound = SoundLibrary.shared.importedSounds.first(where: { $0.id == soundID }) else {
            os_log(.error, log: log, "Sound not found for ID %{public}s, skipping", soundID.uuidString)
            SmartWakeDebugLog.log("PLAYBACK: track \(index) failed - sound not found in library, skipping")
            // Skip broken track, advance to next
            currentTrackIndex = index + 1
            playTrack(at: currentTrackIndex, skippedCount: skippedCount + 1)
            return
        }

        // Use resolvedURL which handles both copied and linked sounds
        guard let localURL = SoundLibrary.shared.resolvedURL(for: sound) else {
            os_log(.error, log: log, "Sound file unavailable for %{public}s (%{public}s, linked=%{public}d), skipping", sound.name, sound.fileName, sound.isLinked ? 1 : 0)
            SmartWakeDebugLog.log("PLAYBACK: skipped unavailable track \"\(sound.name)\" (linked=\(sound.isLinked))")
            // Skip missing file, advance to next
            currentTrackIndex = index + 1
            playTrack(at: currentTrackIndex, skippedCount: skippedCount + 1)
            return
        }

        do {
            let newPlayer = try AVAudioPlayer(contentsOf: localURL)
            newPlayer.numberOfLoops = 0 // Play once, we handle sequencing
            let targetVolume = currentLoudness?.gainFactor ?? 1.0
            
            // TASK 4: Fade In - start at 0 volume if enabled
            if currentFadeInEnabled {
                newPlayer.volume = 0.0
            } else {
                newPlayer.volume = targetVolume
            }
            newPlayer.delegate = self
            newPlayer.prepareToPlay()
            
            guard newPlayer.play() else {
                // Log session state on play() failure
                logSessionDump("play() FALSE")
                throw NSError(domain: "AlarmPlayback", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to start playback"])
            }
            
            player = newPlayer
            currentTrackIndex = index
            currentTrackName = sound.name
            isPlaying = true
            lastError = nil
            consecutiveFailures = 0 // Reset on success
            
            let displayTrackName = displayName(for: sound.name)
            
            os_log(.info, log: log, "Now playing: %{public}s (index %{public}d/%{public}d) volume=%{public}.2f (loudness %{public}d%%)", 
                   displayTrackName, index + 1, selectedSoundIDs.count, newPlayer.volume, currentLoudness?.percentage ?? 100)
            SmartWakeDebugLog.log("PLAYBACK started track \(index + 1): \(displayTrackName) volume=\(String(format: "%.2f", newPlayer.volume)) (loudness \(currentLoudness?.percentage ?? 100)%)")
            
            // Record history at track START (not finish) - only once per track per ring
            if !recordedTrackIndices.contains(index) {
                recordedTrackIndices.insert(index)
                recordHistoryForCurrentTrack()
            }
            
            // TASK 4: Fade In - ramp volume from 0 to target over fadeInSeconds
            if currentFadeInEnabled {
                startFadeIn(targetVolume: targetVolume, duration: currentFadeInSeconds)
            }
            
            // TASK 4: Vibrate - start repeating vibration if enabled
            if currentVibrate {
                startVibration()
            }
            
            // TASK 4: Silence After - schedule stop after N minutes if set
            if let silenceMinutes = currentSilenceAfterMinutes {
                scheduleSilenceAfter(minutes: silenceMinutes)
            }
            
            // Publish Now Playing info with stripped display name
            publishNowPlayingInfo(for: sound, player: newPlayer, displayName: displayTrackName)
            
            // Setup remote command center
            setupRemoteCommands()
            postSnoozeChoiceNotificationIfNeeded()
            scheduleLockScreenDiagnosticsIfNeeded()
            
        } catch {
            lastError = error.localizedDescription
            os_log(.error, log: log, "Failed to play track %{public}s: %{public}s", sound.name, error.localizedDescription)
            SmartWakeDebugLog.log("PLAYBACK: track \(index) failed to start: \(error.localizedDescription), skipping")
            // Skip failed track, advance to next
            consecutiveFailures += 1
            if consecutiveFailures >= self.selectedSoundIDs.count {
                // All tracks failed - fall back to the default alarm sound so the
                // alarm keeps making noise (the backup may already be cancelled).
                os_log(.error, log: log, "PLAYBACK ABORT: all \(self.selectedSoundIDs.count) tracks failed to start, falling back to default alarm sound")
                SmartWakeDebugLog.log("PLAYBACK ABORT: all \(self.selectedSoundIDs.count) tracks failed to start, falling back to default alarm sound")
                isPlaying = false
                playDefaultAlarmSound()
                return
            }
            // Skip failed track, advance to next
            currentTrackIndex = index + 1
            playTrack(at: currentTrackIndex, skippedCount: skippedCount + 1)
        }
    }
    
    /// Play the default alarm sound as fallback for an alarm whose playlist is
    /// missing or has no playable songs. Used when no AlarmKit backup alarm is
    /// present - if a backup alarm exists it must be left ringing instead.
    func startDefaultSound(alarm: AlarmRecord, occurrence: AlarmOccurrence) {
        let armingKey = "\(alarm.id.uuidString.prefix(8))|\(occurrence.occurrenceKey)"
        guard !isArmedForOccurrence.contains(armingKey) else { return }
        isArmedForOccurrence.insert(armingKey)

        currentAlarmID = alarm.id
        currentAlarm = alarm
        currentOccurrence = occurrence
        currentPlaylistID = nil
        currentLoudness = alarm.loudness
        currentTrackIndex = -1
        recordedTrackIndices.removeAll()
        coordinator = AlarmCoordinator.sharedInstance

        currentVibrate = alarm.vibrate
        currentFadeInEnabled = alarm.fadeInEnabled
        currentFadeInSeconds = alarm.fadeInSeconds
        currentSilenceAfterMinutes = alarm.silenceAfterMinutes
        currentLoopSound = alarm.loopSound

        SmartWakeDebugLog.log("PLAYBACK: default-sound fallback for \(occurrence.occurrenceKey)")
        playDefaultAlarmSound()
    }

    /// Play the default alarm sound as fallback
    private func playDefaultAlarmSound() {
        guard let defaultURL = SoundPreviewService.bundledSoundURL(for: "bright.wav") else {
            os_log(.error, log: log, "PLAYBACK: default alarm sound not available")
            SmartWakeDebugLog.log("PLAYBACK: default alarm sound not available")
            isPlaying = false
            stop()
            return
        }
        
        do {
            let newPlayer = try AVAudioPlayer(contentsOf: defaultURL)
            newPlayer.numberOfLoops = 0
            let targetVolume = currentLoudness?.gainFactor ?? 1.0
            
            if currentFadeInEnabled {
                newPlayer.volume = 0.0
            } else {
                newPlayer.volume = targetVolume
            }
            newPlayer.delegate = self
            newPlayer.prepareToPlay()
            
            guard newPlayer.play() else {
                logSessionDump("play() FALSE (default)")
                throw NSError(domain: "AlarmPlayback", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to start default playback"])
            }
            
            player = newPlayer
            currentTrackIndex = -1 // Mark as default sound
            currentTrackName = "Default Alarm"
            isPlaying = true
            lastError = nil
            consecutiveFailures = 0
            
            os_log(.info, log: log, "Now playing: Default Alarm (fallback)")
            SmartWakeDebugLog.log("PLAYBACK started default alarm sound (fallback)")
            
            if currentFadeInEnabled {
                startFadeIn(targetVolume: targetVolume, duration: currentFadeInSeconds)
            }
            
            if currentVibrate {
                startVibration()
            }
            
            if let silenceMinutes = currentSilenceAfterMinutes {
                scheduleSilenceAfter(minutes: silenceMinutes)
            }
            
            publishNowPlayingInfo(for: ImportedSound(id: UUID(), name: "Default Alarm", fileName: "bright.wav", duration: nil, dateAdded: Date()), player: newPlayer, displayName: "Default Alarm")
            
            setupRemoteCommands()
            postSnoozeChoiceNotificationIfNeeded()
            scheduleLockScreenDiagnosticsIfNeeded()
            
        } catch {
            lastError = error.localizedDescription
            os_log(.error, log: log, "Failed to play default alarm sound: %{public}s", error.localizedDescription)
            SmartWakeDebugLog.log("PLAYBACK: default alarm sound failed to start: \(error.localizedDescription)")
            isPlaying = false
            stop()
        }
    }

    /// Publish Now Playing info for the current track
    private func publishNowPlayingInfo(for sound: ImportedSound, player: AVAudioPlayer, displayName: String) {
        var nowPlayingInfo: [String: Any] = [:]
        
        nowPlayingInfo[MPMediaItemPropertyTitle] = displayName
        nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = player.duration
        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.currentTime
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = 1.0
        
        // Best-effort metadata from AVAsset
        let asset = AVURLAsset(url: player.url!)
        let metadata = asset.commonMetadata
        
        // Artist line: carries the button hint (the lock-screen card cannot be relabelled)
        nowPlayingInfo[MPMediaItemPropertyArtist] = Self.nowPlayingHintText
        
        // Album
        if let albumItem = metadata.first(where: { $0.commonKey == .commonKeyAlbumName }),
           let album = albumItem.stringValue {
            nowPlayingInfo[MPMediaItemPropertyAlbumTitle] = album
        }
        
        // Artwork: embedded art from the track, else the app icon as fallback
        var artworkImage: UIImage?
        if let artworkItem = metadata.first(where: { $0.commonKey == .commonKeyArtwork }),
           let data = artworkItem.dataValue {
            artworkImage = UIImage(data: data)
        }
        if artworkImage == nil {
            artworkImage = Self.appIconImage()
        }
        if let artwork = artworkImage {
            nowPlayingInfo[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
        }
        
        let hintKey = "\(currentAlarmID?.uuidString ?? "none")|\(currentOccurrence?.occurrenceKey ?? "none")"
        if nowPlayingHintLoggedKey != hintKey {
            nowPlayingHintLoggedKey = hintKey
            SmartWakeDebugLog.log("NOWPLAYING hint set line=artist text=\(Self.nowPlayingHintText) characters=\(Self.nowPlayingHintText.count) spaces=\(Self.nowPlayingHintText.filter { $0 == " " }.count) hintStopEmojiSpaces=\(Self.hintStopEmojiSpaces) hintPauseEmojiSpaces=\(Self.hintPauseEmojiSpaces) hintSnoozeEmojiSpaces=\(Self.hintSnoozeEmojiSpaces) hintGapSpaces=\(Self.hintGapSpaces)")
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
        MPNowPlayingInfoCenter.default().playbackState = .playing
        os_log(.info, log: log, "Published Now Playing info for: %{public}s", displayName)
    }

    /// Best-effort app icon for artwork fallback — uses asset catalog
    private static func appIconImage() -> UIImage? {
        // Modern apps use asset catalog with CFBundleIconName; try common names
        if let img = UIImage(named: "AppIcon") {
            return img
        }
        if let img = UIImage(named: "AppIcon60x60") {
            return img
        }
        if let img = UIImage(named: "AppIcon-1") {
            return img
        }
        // Fallback: legacy CFBundleIcons lookup (pre-asset-catalog)
        guard let icons = Bundle.main.object(forInfoDictionaryKey: "CFBundleIcons") as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String],
              let last = files.last else { return nil }
        return UIImage(named: last)
    }

    /// Update elapsed time in Now Playing info
    private func updateElapsedTime() {
        guard let player = player else { return }
        var nowPlayingInfo = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.currentTime
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = player.isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
    }

    private func scheduleLockScreenDiagnosticsIfNeeded() {
        guard let occurrence = currentOccurrence else { return }
        let occurrenceKey = "\(currentAlarmID?.uuidString ?? "unknown")|\(occurrence.occurrenceKey)"
        guard lockScreenDiagnosticOccurrenceKey != occurrenceKey else { return }

        lockScreenDiagnosticTask?.cancel()
        lockScreenDiagnosticOccurrenceKey = occurrenceKey
        lockScreenDiagnosticStartedAt = Date()

        lockScreenDiagnosticTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let checkpoints: [(offset: UInt64, wait: UInt64)] = [(0, 0), (3, 3), (15, 12), (60, 45)]
            for checkpoint in checkpoints {
                if checkpoint.wait > 0 {
                    do {
                        try await Task.sleep(nanoseconds: checkpoint.wait * 1_000_000_000)
                    } catch {
                        return
                    }
                }
                guard !Task.isCancelled else { return }
                if checkpoint.offset == 3,
                   let reason = self.lockScreenRepublishReason() {
                    self.republishLockScreenControls(reason: reason)
                }
                self.logLockScreenCheck(checkpoint: checkpoint.offset)
            }
        }
    }

    private func lockScreenRepublishReason() -> String? {
        let center = MPNowPlayingInfoCenter.default()
        let commandCenter = MPRemoteCommandCenter.shared()
        var reasons: [String] = []
        if center.nowPlayingInfo == nil { reasons.append("nowPlayingInfo-nil") }
        if !commandCenter.stopCommand.isEnabled { reasons.append("stop-command-disabled") }
        return reasons.isEmpty ? nil : reasons.joined(separator: ",")
    }

    private func republishLockScreenControls(reason: String) {
        SmartWakeDebugLog.log("LOCKSCREEN REPUBLISH reason=\(reason)")
        guard let currentPlayer = player,
              let trackName = currentTrackName else {
            SmartWakeDebugLog.log("LOCKSCREEN REPUBLISH FAILED reason=current-track-unavailable")
            return
        }
        let sound = SoundLibrary.shared.importedSounds.first(where: { $0.name == trackName })
            ?? (trackName == "Default Alarm"
                ? ImportedSound(id: currentAlarmID ?? UUID(), name: trackName, fileName: "bright.wav", duration: nil, dateAdded: Date())
                : nil)
        guard let sound else {
            SmartWakeDebugLog.log("LOCKSCREEN REPUBLISH FAILED reason=current-track-unavailable")
            return
        }
        publishNowPlayingInfo(for: sound, player: currentPlayer, displayName: displayName(for: trackName))
        setupRemoteCommands()
    }

    private func logLockScreenCheck(checkpoint: UInt64) {
        let center = MPNowPlayingInfoCenter.default()
        let info = center.nowPlayingInfo
        let title = info?[MPMediaItemPropertyTitle] as? String ?? "nil"
        let commandCenter = MPRemoteCommandCenter.shared()
        let commands = [
            lockScreenCommandStatus("stop", command: commandCenter.stopCommand),
            lockScreenCommandStatus("togglePlayPause", command: commandCenter.togglePlayPauseCommand),
            lockScreenCommandStatus("play", command: commandCenter.playCommand),
            lockScreenCommandStatus("pause", command: commandCenter.pauseCommand),
            lockScreenCommandStatus("previousTrack", command: commandCenter.previousTrackCommand),
            lockScreenCommandStatus("nextTrack", command: commandCenter.nextTrackCommand),
            lockScreenCommandStatus("changePlaybackPosition", command: commandCenter.changePlaybackPositionCommand),
            lockScreenCommandStatus("skipForward", command: commandCenter.skipForwardCommand),
            lockScreenCommandStatus("skipBackward", command: commandCenter.skipBackwardCommand),
            lockScreenCommandStatus("changePlaybackRate", command: commandCenter.changePlaybackRateCommand)
        ].joined(separator: ";")
        let session = AVAudioSession.sharedInstance()
        let mixWithOthers = session.categoryOptions.contains(.mixWithOthers) ? "yes" : "no"
        let protectedData = UIApplication.shared.isProtectedDataAvailable
        let locked = protectedData ? "no" : "yes"
        let loopAge = SmartWakeDebugLog.silentLoopElapsedSeconds.map { String(format: "%.1f", $0) } ?? "unknown"
        let wake = currentOccurrence?.occurrenceKey.hasSuffix("-BACKUP") == true ? "backup" : "playlist-first"
        let elapsed = lockScreenDiagnosticStartedAt.map { String(format: "%.1f", Date().timeIntervalSince($0)) } ?? "unknown"
        let playing = player.map { $0.isPlaying ? "yes" : "no" } ?? "nil"
        let rate = player.map { String(format: "%.2f", $0.rate) } ?? "nil"
        let scene: String
        switch UIApplication.shared.applicationState {
        case .active: scene = "active"
        case .inactive: scene = "inactive"
        case .background: scene = "background"
        @unknown default: scene = "unknown"
        }

        SmartWakeDebugLog.log(
            "LOCKSCREEN CHECK checkpoint=+\(checkpoint)s elapsed=+\(elapsed)s " +
            "nowPlayingInfo=\(info == nil ? "nil" : "present") playbackState=\(String(describing: center.playbackState)) title=\"\(title)\" " +
            "commands=[\(commands)] sessionCategory=\(session.category.rawValue) sessionMode=\(session.mode.rawValue) " +
            "sessionOptions=\(session.categoryOptions.rawValue) mixWithOthers=\(mixWithOthers) " +
            "isOtherAudioPlaying=\(session.isOtherAudioPlaying ? "yes" : "no") " +
            "secondaryAudioShouldBeSilenced=\(session.secondaryAudioShouldBeSilencedHint ? "yes" : "no") " +
            "playerIsPlaying=\(playing) playerRate=\(rate) scene=\(scene) protectedDataAvailable=\(protectedData ? "yes" : "no") " +
            "phoneLocked=\(locked) silentLoopSeconds=\(loopAge) wake=\(wake)"
        )
    }

    private func lockScreenCommandStatus(_ name: String, command: MPRemoteCommand) -> String {
        let enabled = command.isEnabled ? "yes" : "no"
        let hasTarget = remoteCommandTargetNames.contains(name) ? "yes" : "no"
        return "\(name)(enabled=\(enabled),hasTarget=\(hasTarget))"
    }

    private func logLockScreenAudioEvent(_ event: String) {
        guard let startedAt = lockScreenDiagnosticStartedAt else { return }
        let elapsed = Date().timeIntervalSince(startedAt)
        guard elapsed <= 60 else { return }
        SmartWakeDebugLog.log("LOCKSCREEN CHECK event=\(event) elapsed=+\(String(format: "%.1f", elapsed))s")
    }

    /// Setup remote command center for lock screen controls
    /// During alarm ringing: STOP (■) + PAUSE/PLAY (⏯) + SNOOZE (⏭) all enabled
    /// Pause trap code kept for internal use if pause ever re-enabled
    private func setupRemoteCommands() {
        let commandCenter = MPRemoteCommandCenter.shared()
        
        // Real Stop button (■ = stop alarm) - ENABLED
        commandCenter.stopCommand.isEnabled = true
        if remoteCommandTargetNames.insert("stop").inserted {
            commandCenter.stopCommand.addTarget { [weak self] _ in
                guard let self, self.player != nil else {
                    SmartWakeDebugLog.log("REMOTE COMMAND: stop result=failed")
                    return .commandFailed
                }
                self.handleStopCommand()
                SmartWakeDebugLog.log("REMOTE COMMAND: stop result=success")
                return .success
            }
        }
        
        // Play/Pause toggle (⏯ = pause/resume) - ENABLED with pause trap
        commandCenter.togglePlayPauseCommand.isEnabled = true
        if remoteCommandTargetNames.insert("togglePlayPause").inserted {
            commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
                guard let self, self.player != nil else {
                    SmartWakeDebugLog.log("REMOTE COMMAND: togglePlayPause result=failed")
                    return .commandFailed
                }
                let wasPlaying = self.player?.isPlaying == true
                self.togglePlayPause()
                let succeeded = (self.player?.isPlaying == true) != wasPlaying
                SmartWakeDebugLog.log("REMOTE COMMAND: togglePlayPause result=\(succeeded ? "success" : "failed")")
                return succeeded ? .success : .commandFailed
            }
        }
        
        commandCenter.playCommand.isEnabled = true
        if remoteCommandTargetNames.insert("play").inserted {
            commandCenter.playCommand.addTarget { [weak self] _ in
                guard let self, self.player != nil else {
                    SmartWakeDebugLog.log("REMOTE COMMAND: play result=failed")
                    return .commandFailed
                }
                self.resumePlayback()
                let succeeded = self.player?.isPlaying == true
                SmartWakeDebugLog.log("REMOTE COMMAND: play result=\(succeeded ? "success" : "failed")")
                return succeeded ? .success : .commandFailed
            }
        }
        
        commandCenter.pauseCommand.isEnabled = true
        if remoteCommandTargetNames.insert("pause").inserted {
            commandCenter.pauseCommand.addTarget { [weak self] _ in
                guard let self, self.player != nil else {
                    SmartWakeDebugLog.log("REMOTE COMMAND: pause result=failed")
                    return .commandFailed
                }
                self.pausePlayback()
                SmartWakeDebugLog.log("REMOTE COMMAND: pause result=success")
                return .success
            }
        }
        
        // Previous track = STOP alarm (■ = stop alarm) - ENABLED as alternate stop
        commandCenter.previousTrackCommand.isEnabled = true
        if remoteCommandTargetNames.insert("previousTrack").inserted {
            commandCenter.previousTrackCommand.addTarget { [weak self] _ in
                guard let self, self.player != nil else {
                    SmartWakeDebugLog.log("REMOTE COMMAND: previousTrack result=failed")
                    return .commandFailed
                }
                self.handleStopCommand()
                SmartWakeDebugLog.log("REMOTE COMMAND: previousTrack result=success")
                return .success
            }
        }
        
        // Next track = SNOOZE (⏭ = snooze) - ENABLED
        commandCenter.nextTrackCommand.isEnabled = true
        if remoteCommandTargetNames.insert("nextTrack").inserted {
            commandCenter.nextTrackCommand.addTarget { [weak self] _ in
                guard let self, self.player != nil else {
                    SmartWakeDebugLog.log("REMOTE COMMAND: nextTrack result=failed")
                    return .commandFailed
                }
                self.handleSnoozeCommand()
                SmartWakeDebugLog.log("REMOTE COMMAND: nextTrack result=success")
                return .success
            }
        }
        
        // Disable seek and rate commands
        commandCenter.changePlaybackPositionCommand.isEnabled = false
        commandCenter.skipForwardCommand.isEnabled = false
        commandCenter.skipBackwardCommand.isEnabled = false
        commandCenter.changePlaybackRateCommand.isEnabled = false
    }

    /// Remove remote command handlers
    private func removeRemoteCommands() {
        let commandCenter = MPRemoteCommandCenter.shared()
        commandCenter.togglePlayPauseCommand.removeTarget(nil)
        commandCenter.playCommand.removeTarget(nil)
        commandCenter.pauseCommand.removeTarget(nil)
        commandCenter.changePlaybackPositionCommand.removeTarget(nil)
        commandCenter.previousTrackCommand.removeTarget(nil)
        commandCenter.nextTrackCommand.removeTarget(nil)
        commandCenter.stopCommand.removeTarget(nil)
        remoteCommandTargetNames.removeAll()
        commandCenter.togglePlayPauseCommand.isEnabled = false
        commandCenter.playCommand.isEnabled = false
        commandCenter.pauseCommand.isEnabled = false
        commandCenter.changePlaybackPositionCommand.isEnabled = false
        commandCenter.previousTrackCommand.isEnabled = false
        commandCenter.nextTrackCommand.isEnabled = false
        commandCenter.stopCommand.isEnabled = false
        commandCenter.skipForwardCommand.isEnabled = false
        commandCenter.skipBackwardCommand.isEnabled = false
        commandCenter.changePlaybackRateCommand.isEnabled = false
    }
    
    /// Handle STOP command from lock screen (previous track)
    private func handleStopCommand() {
        // Snapshot backup ID locally BEFORE async cancel — prevents double-cancel on duplicate deliveries
        let backupID = pendingBackupAlarmID
        pendingBackupAlarmID = nil
        
        // 1-second dedupe gate
        let now = Date()
        if let last = lastStopCommandTime, now.timeIntervalSince(last) < 1.0 {
            SmartWakeDebugLog.log("STOP DUP ignored (within 1s)")
            return
        }
        lastStopCommandTime = now
        
        // Cancel pending backup alarm
        if let id = backupID {
            Task {
                try? await AlarmManager.shared.cancel(id: id)
                SmartWakeDebugLog.log("STOP: cancelled pending backup alarm \(id.uuidString)")
            }
        }
        
        // Stop playback and clean up
        stop(reason: "remote-stop")
        
        // Re-arm next day and restart silent loop via SmartWakeService
        Task { @MainActor in
            await SmartWakeService.shared.checkAndArmUpcomingAlarms()
            await SmartWakeService.shared.startIfReadyForeground()
        }
    }
    
        /// Handle a snooze from any source: the lock-screen Next button, or one of the
        /// choices in the hold-to-choose notice. `minutes` overrides the alarm's saved
        /// snooze length for this ring only; nil keeps the saved length.
    private func handleSnoozeCommand(minutes: Int? = nil) {
        // Snapshot backup ID locally BEFORE async cancel — prevents double-cancel on duplicate deliveries
        let backupID = pendingBackupAlarmID
        pendingBackupAlarmID = nil
        
        // 1-second dedupe gate
        let now = Date()
        if let last = lastSnoozeCommandTime, now.timeIntervalSince(last) < 1.0 {
            SmartWakeDebugLog.log("SNOOZE DUP ignored (within 1s)")
            return
        }
        lastSnoozeCommandTime = now
        
        // Snapshot alarm/occurrence/coordinator BEFORE stop() clears them
        guard let alarm = currentAlarm,
              let occurrence = currentOccurrence,
              let coordinator = AlarmCoordinator.sharedInstance else {
            SmartWakeDebugLog.log("SNOOZE: missing alarm/occurrence/coordinator")
            return
        }
        
        let snoozeMinutes = minutes ?? alarm.snoozeDurationMinutes ?? 10
        let snoozeFireDate = Date().addingTimeInterval(TimeInterval(snoozeMinutes * 60))
        let snoozeDelayedBackupDate = snoozeFireDate.addingTimeInterval(TimeInterval(AlarmCoordinator.backupDelaySeconds))

        // Snapshot playlist info for immediate playlist start at true snooze time
        var playlistID: UUID? = nil
        if case .random(let pid) = alarm.sound { playlistID = pid }
        if case .precomposedPlaylist(let pid, _) = alarm.sound { playlistID = pid }
        
        // Cancel pending backup alarm
        if let id = backupID {
            Task {
                try? await AlarmManager.shared.cancel(id: id)
                SmartWakeDebugLog.log("SNOOZE: cancelled pending backup alarm \(id.uuidString)")
            }
        }
        
        // Stop playback
        stop(reason: "remote-snooze")
        
        // Schedule delayed-backup AlarmKit alarm with floor sound (fires 30s after true snooze time)
        // This mirrors the wake-path architecture: playlist starts at true time, backup is safety net
        Task { @MainActor in
            do {
                // Get the floor sound for this alarm
                let floorSound = try await coordinator.alarmKitSound(for: alarm.sound, loudness: alarm.loudness)
                
                let snoozeID = UUID()
                let snoozeDurationSeconds = TimeInterval(snoozeMinutes * 60)
                let snoozeConfig = AlarmManager.AlarmConfiguration<ScheduledOccurrenceMetadata>(
                    countdownDuration: Alarm.CountdownDuration(preAlert: nil, postAlert: snoozeDurationSeconds),
                    schedule: .fixed(snoozeDelayedBackupDate),  // DELAYED: fires at snoozeTime + 30s (backup)
                    attributes: AlarmAttributes(
                        presentation: AlarmPresentation(
                            alert: AlarmPresentation.Alert(
                                title: LocalizedStringResource(stringLiteral: alarm.label.isEmpty ? "Alarm" : alarm.label),
                                stopButton: AlarmButton(text: "Stop", textColor: .white, systemImageName: "stop.circle.fill"),
                                secondaryButton: AlarmButton(text: "Snooze", textColor: .white, systemImageName: "zzz"),
                                secondaryButtonBehavior: .countdown
                            ),
                            countdown: AlarmPresentation.Countdown(title: LocalizedStringResource(stringLiteral: "Snoozed \(snoozeMinutes) min")),
                            paused: AlarmPresentation.Paused(title: LocalizedStringResource(stringLiteral: "Snoozed \(snoozeMinutes) min"), resumeButton: AlarmButton(text: "Resume", textColor: .white, systemImageName: "play.circle.fill"))
                        ),
                        metadata: ScheduledOccurrenceMetadata(
                            alarmID: alarm.id,
                            occurrenceKey: "SNOOZE-\(occurrence.occurrenceKey)",
                            baseDate: snoozeDelayedBackupDate  // baseDate matches delayed fire time
                        ),
                        tintColor: .orange
                    ),
                    stopIntent: nil,
                    secondaryIntent: nil,
                    sound: floorSound
                )
                _ = try await AlarmManager.shared.schedule(id: snoozeID, configuration: snoozeConfig)
                
                // Register with coordinator for reconcile exclusion
                coordinator.addEmergencyReRingID(snoozeID)
                pendingSnoozeAlarmID = snoozeID
                pendingSnoozeAlarmRecordID = alarm.id
                
                SmartWakeDebugLog.log("SNOOZE: scheduled DELAYED backup alarm id=\(snoozeID.uuidString) at \(snoozeDelayedBackupDate) (true snooze: \(snoozeFireDate)) for \(snoozeMinutes) min")
                
                // Playlist takeover context: if the silent loop keeps us alive,
                // SmartWakeService replaces the floor-sound ring with the playlist.
                if let pid = playlistID {
                    AlarmPlaybackService.shared.snoozeTakeoverContext =
                        (alarm: alarm, playlistID: pid, occurrenceKey: "SNOOZE-\(occurrence.occurrenceKey)")
                }
                
                // Start playlist IMMEDIATELY at true snooze time (playlist-first, like wake path)
                // We schedule a local task to fire at the true snooze time
                let delay = snoozeFireDate.timeIntervalSinceNow
                if delay > 0, let pid = playlistID {
                    snoozePlaylistTask = Task { @MainActor in
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        // Start playlist at true snooze time
                        let occ = AlarmOccurrence(
                            alarmID: alarm.id,
                            occurrenceKey: "SNOOZE-\(occurrence.occurrenceKey)",
                            baseDate: snoozeFireDate,
                            effectiveDate: snoozeFireDate,
                            isAdjusted: false
                        )
                        AlarmPlaybackService.shared.start(
                            playlistID: pid,
                            loudness: alarm.loudness,
                            alarm: alarm,
                            occurrence: occ
                        )
                        SmartWakeDebugLog.log("SNOOZE-PLAYLIST: started playlist at true snooze time \(snoozeFireDate)")
                        
                        // Wait for playback to confirm, then cancel delayed backup
                        var playbackConfirmed = false
                        for _ in 0..<10 {
                            try? await Task.sleep(nanoseconds: 100_000_000)
                            if AlarmPlaybackService.shared.isPlaying {
                                playbackConfirmed = true
                                break
                            }
                        }
                        if playbackConfirmed {
                              // Retry cancel with short delays to ensure the parked floor alarm cannot survive
                              var cancelled = false
                              for attempt in 1...3 {
                                  do {
                                      try await AlarmManager.shared.cancel(id: snoozeID)
                                      cancelled = true
                                      SmartWakeDebugLog.log("SNOOZE-PLAYLIST: cancelled delayed backup alarm \(snoozeID.uuidString) (attempt \(attempt))")
                                      break
                                  } catch {
                                      SmartWakeDebugLog.log("SNOOZE-PLAYLIST: cancel delayed backup attempt \(attempt) FAILED for \(snoozeID.uuidString): \(error.localizedDescription)")
                                      if attempt < 3 {
                                          try? await Task.sleep(nanoseconds: 200_000_000) // 0.2s delay between retries
                                      }
                                  }
                              }
                              if !cancelled {
                                  SmartWakeDebugLog.log("SNOOZE-PLAYLIST: cancel delayed backup GAVE UP after 3 attempts for \(snoozeID.uuidString)")
                              }
                              // Promote to primary session for lock-screen controls (same as wake path)
                              AlarmPlaybackService.shared.promoteToPrimarySessionIfNeeded()
                              SmartWakeDebugLog.log("SNOOZE-PLAYLIST: LOCKSCREEN CONTROLS published")
                              AlarmPlaybackService.shared.consumeSnoozeForTakeover()
                              SmartWakeService.shared.stopSilentPlayerOnly(reason: "snooze playlist takeover completed")
                          } else {
                              SmartWakeDebugLog.log("SNOOZE-PLAYLIST: playback did not confirm; delayed backup left as fallback")
                          }
                    }
                } else {
                    SmartWakeDebugLog.log("SNOOZE: delay <= 0 or no playlist, skipping playlist start (snooze time in past)")
                }
                
                // Keep the app alive during the snooze window so the snooze
                // re-ring can be taken over with the playlist (Task 9e-6).
                Task { @MainActor in
                    await SmartWakeService.shared.startIfReadyForeground()
                    SmartWakeDebugLog.log("SNOOZE: loop after restart running=\(SmartWakeService.shared.isRunning)")
                }
                
                // Update the widget snapshot so the lock-screen widget shows the
                // snoozed ring time instead of the regular next alarm.
                coordinator.publishSnoozeWidgetSnapshot(
                    alarm: alarm,
                    fireDate: snoozeFireDate,
                    occurrenceKey: "SNOOZE-\(occurrence.occurrenceKey)"
                )

                // One banner for this snooze, from the routine every snooze path uses.
                let confirmFormatter = DateFormatter()
                confirmFormatter.setLocalizedDateFormatFromTemplate("j:mm a")
                confirmFormatter.timeZone = TimeZone.current
                postActionConfirmation(
                    action: "snooze",
                    text: "Snoozed until \(confirmFormatter.string(from: snoozeFireDate))"
                )
            } catch {
                let nsError = error as NSError
                SmartWakeDebugLog.log("SNOOZE: scheduling FAILED: \(error.localizedDescription) (domain=\(nsError.domain) code=\(nsError.code))")
            }
        }
    }
    
    /// Toggle play/pause
    private func togglePlayPause() {
        guard let player = player else { return }
        if player.isPlaying {
            pausePlayback()
        } else {
            resumePlayback()
        }
    }
    
    /// Pause without giving up the non-mixable session that owns the lock-screen card.
    private func pausePlayback() {
        guard let player else { return }
        SmartWakeDebugLog.log("PLAYBACK pause branch=dedicated-nonmixable-keepalive")
        startPausedKeepAlive()
        player.pause()
        isPlaying = false
        updateElapsedTime()
        MPNowPlayingInfoCenter.default().playbackState = .paused
        stopVibration()
        schedulePauseDiagnostics()
    }

    /// This silence belongs only to Pause; it never configures or starts Smart Wake.
    private func startPausedKeepAlive() {
        do {
            try keepPausedSessionPrimary()
            if pausedKeepAlivePlayer == nil {
                // One second of 8 kHz mono 16-bit PCM silence, with a WAV header.
                var silence = Data([
                    82, 73, 70, 70, 164, 62, 0, 0, 87, 65, 86, 69,
                    102, 109, 116, 32, 16, 0, 0, 0, 1, 0, 1, 0,
                    64, 31, 0, 0, 128, 62, 0, 0, 2, 0, 16, 0,
                    100, 97, 116, 97, 128, 62, 0, 0
                ])
                silence.append(Data(count: 16_000))
                let loop = try AVAudioPlayer(data: silence)
                loop.numberOfLoops = -1
                loop.prepareToPlay()
                pausedKeepAlivePlayer = loop
            }
            guard pausedKeepAlivePlayer?.play() == true else {
                SmartWakeDebugLog.log("PAUSE KEEPALIVE FAILED reason=play-returned-false")
                return
            }
            if pausedSessionObserver == nil {
                // A later foreground/Smart Wake session change must not make Pause mixable.
                pausedSessionObserver = NotificationCenter.default.addObserver(
                    forName: AVAudioSession.routeChangeNotification,
                    object: AVAudioSession.sharedInstance(), queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.pausedKeepAlivePlayer != nil, !self.isPlaying else { return }
                        do {
                            try self.keepPausedSessionPrimary()
                        } catch {
                            SmartWakeDebugLog.log("PAUSE KEEPALIVE FAILED reason=session-change error=\(error.localizedDescription)")
                        }
                    }
                }
            }
        } catch {
            SmartWakeDebugLog.log("PAUSE KEEPALIVE FAILED reason=start error=\(error.localizedDescription)")
        }
    }

    private func keepPausedSessionPrimary() throws {
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback || !session.categoryOptions.isEmpty {
            try session.setCategory(.playback, mode: .default, options: [])
            SmartWakeDebugLog.log("PAUSE SESSION branch=restore-nonmixable")
        }
        try session.setActive(true)
    }

    private func stopPausedKeepAlive() {
        pauseDiagnosticTask?.cancel()
        pauseDiagnosticTask = nil
        if let observer = pausedSessionObserver {
            NotificationCenter.default.removeObserver(observer)
            pausedSessionObserver = nil
        }
        pausedKeepAlivePlayer?.stop()
        pausedKeepAlivePlayer = nil
    }

    private func schedulePauseDiagnostics() {
        pauseDiagnosticTask?.cancel()
        logPauseDiagnostic(seconds: 0)
        pauseDiagnosticTask = Task { @MainActor [weak self] in
            for checkpoint in [(seconds: 1, wait: 1), (seconds: 3, wait: 2), (seconds: 15, wait: 12)] {
                do {
                    try await Task.sleep(nanoseconds: UInt64(checkpoint.wait) * 1_000_000_000)
                } catch { return }
                guard let self, !Task.isCancelled, self.player != nil, !self.isPlaying else { return }
                self.logPauseDiagnostic(seconds: checkpoint.seconds)
            }
        }
    }

    private func logPauseDiagnostic(seconds: Int) {
        let session = AVAudioSession.sharedInstance()
        let center = MPNowPlayingInfoCenter.default()
        let info = center.nowPlayingInfo
        let commands = MPRemoteCommandCenter.shared()
        let title = info?[MPMediaItemPropertyTitle] as? String ?? "nil"
        let rate = (info?[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)?.stringValue ?? "nil"
        let loop = pausedKeepAlivePlayer?.isPlaying == true ? "running" : "dead"
        let commandStates = "play=\(commands.playCommand.isEnabled ? "on" : "off") " +
            "pause=\(commands.pauseCommand.isEnabled ? "on" : "off") " +
            "toggle=\(commands.togglePlayPauseCommand.isEnabled ? "on" : "off") " +
            "prev=\(commands.previousTrackCommand.isEnabled ? "on" : "off") " +
            "next=\(commands.nextTrackCommand.isEnabled ? "on" : "off")"
        SmartWakeDebugLog.log(
            "PAUSE DIAG t=\(seconds)s sessionCategory=\(session.category.rawValue) " +
            "options=mixWithOthers:\(session.categoryOptions.contains(.mixWithOthers) ? "yes" : "no") " +
            "otherAudioPlaying=\(session.isOtherAudioPlaying) playerIsPlaying=\(player?.isPlaying == true) " +
            "loop=\(loop) playbackState=\(String(describing: center.playbackState)) rate=\(rate) " +
            "nowPlayingInfo=\(info == nil ? "nil" : "present") title=\(title) cmds(\(commandStates))"
        )
    }

    /// Resume the retained player at its paused position before releasing Pause's silence.
    private func resumePlayback() {
        guard let player else { return }
        guard player.play() else {
            SmartWakeDebugLog.log("PLAYBACK resume FAILED reason=play-returned-false")
            return
        }
        isPlaying = true
        stopPausedKeepAlive()
        updateElapsedTime()
        MPNowPlayingInfoCenter.default().playbackState = .playing
        SmartWakeDebugLog.log("PLAYBACK resumed position=\(Int(player.currentTime))")
        if currentVibrate {
            startVibration()
        }
        SmartWakeService.shared.stopSilentPlayerOnly(reason: "playback resumed from pause")
        os_log(.info, log: log, "Playback resumed (silent loop stopped)")
    }

    /// Public resume for external callers (e.g., SmartWakeService backup ring guard)
    func resumePlaybackForBackupGuard() {
        resumePlayback()
    }

    /// Seek to position
    private func seek(to time: TimeInterval) {
        guard let player = player else { return }
        player.currentTime = min(max(time, 0), player.duration)
        updateElapsedTime()
        os_log(.info, log: log, "Seeked to %{public}.1f", time)
    }
    
    // MARK: - TASK 4: Alarm Behaviour Helpers
    
    /// Fade in volume from 0 to target over duration seconds
    private func startFadeIn(targetVolume: Float, duration: Int) {
        guard let player = player else { return }
        let steps = max(duration * 10, 1) // 10 steps per second
        let stepDuration = UInt64(Double(duration) * 1_000_000_000 / Double(steps))
        let volumeStep = targetVolume / Float(steps)
        
        Task { @MainActor in
            for i in 1...steps {
                guard !Task.isCancelled, player.isPlaying else { break }
                player.volume = min(volumeStep * Float(i), targetVolume)
                try? await Task.sleep(nanoseconds: stepDuration)
            }
            // Ensure exact final volume
            if player.isPlaying {
                player.volume = targetVolume
            }
        }
    }
    
    /// Start repeating vibration using system sound
    private func startVibration() {
        stopVibration() // Ensure no existing timer
        SmartWakeDebugLog.log("PLAYBACK: vibrate=on")
        
        vibrateTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if self.isPlaying, self.currentVibrate {
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            } else {
                self.stopVibration()
            }
        }
    }
    
    /// Stop vibration timer
    private func stopVibration() {
        vibrateTimer?.invalidate()
        vibrateTimer = nil
        SmartWakeDebugLog.log("PLAYBACK: vibrate=off")
    }
    
    /// Schedule stop after N minutes
    private func scheduleSilenceAfter(minutes: Int) {
        silenceAfterTask?.cancel()
        SmartWakeDebugLog.log("PLAYBACK: silenceAfter=\(minutes)min")
        
        silenceAfterTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(minutes) * 60_000_000_000)
            if !Task.isCancelled, isPlaying {
                SmartWakeDebugLog.log("PLAYBACK: silenceAfter \(minutes)min elapsed, stopping")
                stop(reason: "silenceAfter")
            }
        }
    }

    /// Stop playback and clean up, restoring mixable audio session
    /// - Parameter reason: Reason for stopping (e.g., "user", "alarm disabled/deleted (tick)", "song-finish validation", "takeover transition")
    func stop(reason: String = "user") {
        os_log(.info, log: log, "stop() called (reason: %{public}s)", reason)
        SmartWakeDebugLog.log("PLAYBACK stopped (reason: \(reason))")
        
        // End security-scoped access for linked sounds
        if let soundID = currentTrackIndex >= 0 && currentTrackIndex < selectedSoundIDs.count ? selectedSoundIDs[currentTrackIndex] : nil,
           let sound = SoundLibrary.shared.importedSounds.first(where: { $0.id == soundID }),
           sound.isLinked {
            SoundLibrary.shared.endAccess(for: sound)
        }
        
        // TASK 4: Clean up behaviour-specific state
        stopVibration()
        silenceAfterTask?.cancel()
        silenceAfterTask = nil
        
        // Remove the hold-to-choose snooze notice when the alarm stops or snoozes
        if let identifier = snoozeChoiceNotificationID {
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [identifier])
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
        }
        snoozeChoiceNotifiedKey = nil
        snoozeChoiceNotificationID = nil

        // Remove from armed occurrences set using composite key
        if let alarmID = currentAlarmID, let occurrenceKey = currentOccurrence?.occurrenceKey {
            let armingKey = "\(alarmID.uuidString.prefix(8))|\(occurrenceKey)"
            isArmedForOccurrence.remove(armingKey)
        }
        
        stopPausedKeepAlive()
        player?.stop()
        player = nil
        
        // Clear Now Playing info
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        
        // Remove remote commands
        removeRemoteCommands()
        
        // Reset state
        isPlaying = false
        currentTrackName = nil
        nowPlayingHintLoggedKey = nil
        currentPlaylistID = nil
        currentLoudness = nil
        currentAlarm = nil
        currentOccurrence = nil
        selectedSoundIDs = []
        currentTrackIndex = 0
        
        // Reset behaviour options
        currentVibrate = true
        currentFadeInEnabled = false
        currentFadeInSeconds = 10
        currentSilenceAfterMinutes = nil
        currentLoopSound = true
        
        // Restore mixable audio session (for Smart Wake silent loop if running)
        do {
            try restoreMixableAudioSession()
        } catch {
            os_log(.error, log: log, "Failed to restore mixable audio session: %{public}s", error.localizedDescription)
            SmartWakeDebugLog.log("PLAYBACK: failed to restore mixable session: \(error.localizedDescription)")
        }
        
        // Refresh next-alarm snapshot for Lock Screen widget after alarm stops
        if let coordinator = AlarmCoordinator.sharedInstance {
            coordinator.publishSnapshot()
            SmartWakeDebugLog.log("PLAYBACK: requested next-alarm snapshot refresh after stop (reason: \(reason))")
        }
    }

    /// Advance to next track in playlist
    private func advanceToNextTrack() {
        // Validate the alarm still exists and is enabled before continuing
        guard validateStillRinging() else {
            stop(reason: "alarm disabled/deleted (tick)")
            return
        }
        
        currentTrackIndex += 1
        if currentTrackIndex >= selectedSoundIDs.count {
            // TASK 4: Loop Sound - if false, stop after one pass; if true, loop back
            if currentLoopSound {
                currentTrackIndex = 0
                playTrack(at: currentTrackIndex, skippedCount: 0)
            } else {
                SmartWakeDebugLog.log("PLAYBACK: loopSound=false, stopping after one pass")
                stop(reason: "loopSound=false")
                return
            }
        } else {
            playTrack(at: currentTrackIndex, skippedCount: 0)
        }
    }

    /// Record a completed song into play history via the app coordinator.
    private func recordHistoryForCurrentTrack() {
        guard let currentTrackName else {
            SmartWakeDebugLog.log("PLAYBACK HISTORY: skipped — no currentTrackName")
            return
        }
        guard let alarm = currentAlarm else {
            SmartWakeDebugLog.log("PLAYBACK HISTORY: skipped — no currentAlarm for track=\(currentTrackName)")
            return
        }
        guard let coordinator = AlarmCoordinator.sharedInstance else {
            SmartWakeDebugLog.log("PLAYBACK HISTORY: skipped — no AlarmCoordinator.sharedInstance for track=\(currentTrackName)")
            return
        }
        
        // Get the sound ID for the currently playing track
        let soundID = currentTrackIndex < selectedSoundIDs.count ? selectedSoundIDs[currentTrackIndex] : nil
        
        SmartWakeDebugLog.log("PLAYBACK HISTORY: recording track=\(currentTrackName) alarm=\(alarm.label.isEmpty ? "Alarm" : alarm.label) soundID=\(soundID?.uuidString.prefix(8) ?? "nil") historyCountBefore=\(coordinator.playHistory.count)")
        
        coordinator.recordPlayHistory(
            songName: currentTrackName,
            alarmID: alarm.id,
            alarmLabel: alarm.label.isEmpty ? "Alarm" : alarm.label,
            soundID: soundID
        )
        
        SmartWakeDebugLog.log("PLAYBACK HISTORY: recorded track=\(currentTrackName) historyCountAfter=\(coordinator.playHistory.count)")
    }

    /// Resume playback after interruption - only while playback is active (currentAlarmID set and stop() not run)
    private func attemptPlaybackResume() {
        // Only resume if we have an active alarm and haven't been stopped
        guard currentAlarmID != nil, isPlaying || (player?.isPlaying ?? false) else {
            SmartWakeDebugLog.log("PLAYBACK RESUME skipped: not active (currentAlarmID=\(currentAlarmID?.uuidString ?? "nil") isPlaying=\(isPlaying))")
            return
        }
        
        resumeAttempts = 0
        maxResumeAttempts = 3
        tryResumePlayback()
    }
    
    private func tryResumePlayback() {
        resumeAttempts += 1
        SmartWakeDebugLog.log("PLAYBACK RESUME attempt \(resumeAttempts)/\(maxResumeAttempts)")
        
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setActive(true)
            
            if player?.play() == true {
                SmartWakeDebugLog.log("PLAYBACK RESUMED ok")
                return
            } else {
                SmartWakeDebugLog.log("PLAYBACK RESUMED failed (play returned false)")
            }
        } catch {
            SmartWakeDebugLog.log("PLAYBACK RESUMED error: \(error.localizedDescription)")
        }
        
        if resumeAttempts < maxResumeAttempts {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.tryResumePlayback()
            }
        } else {
            // All attempts failed - log and stop
            SmartWakeDebugLog.log("PLAYBACK RESUMED: all \(maxResumeAttempts) attempts failed")
            stop(reason: "resume-failed")
        }
    }
    
    /// Strip trailing UUID from sound name for display (format: "name_<36-char-uuid>")
    private func displayName(for soundName: String) -> String {
        // Pattern: name_XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX (36 chars after last _)
        let uuidPattern = "_[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
        if let range = soundName.range(of: uuidPattern, options: .regularExpression) {
            return String(soundName[..<range.lowerBound])
        }
        return soundName
    }

}

// MARK: - AVAudioPlayerDelegate
extension AlarmPlaybackService: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard flag else {
                os_log(.info, log: self.log, "Playback finished unsuccessfully (interrupted/error)")
                SmartWakeDebugLog.log("PLAYBACK finished unsuccessfully (interrupted/error)")
                return
            }

            os_log(.info, log: self.log, "Track finished successfully, advancing to next")
            SmartWakeDebugLog.log("PLAYBACK finished track: \(self.currentTrackName ?? "unknown"), advancing")

            // History is now recorded at track START (playTrack), not at finish.
            // Advance to next track
            self.advanceToNextTrack()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in
            let errorDesc = error?.localizedDescription ?? "Unknown decode error"
            self.lastError = "Audio decode error: \(errorDesc)"
            os_log(.error, log: self.log, "Audio decode error: %{public}s", errorDesc)
            SmartWakeDebugLog.log("PLAYBACK decode error: \(errorDesc)")
            // Skip failed track
            self.currentTrackIndex += 1
            self.playTrack(at: self.currentTrackIndex, skippedCount: 0)
        }
    }
}
