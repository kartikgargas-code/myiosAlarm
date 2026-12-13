import AVFoundation
import Observation
import Foundation
import os.log
import AlarmKit
import AlarmClockShared
import UIKit

enum SilentLoopWakeReason: String {
    case interruptionEnded
    case sceneChange
    case chargingChange
    case batteryChange
    case loopDied

    var logGuess: String {
        switch self {
        case .interruptionEnded: return "notification"
        case .sceneChange: return "sceneActive"
        case .chargingChange: return "charging"
        case .batteryChange: return "battery"
        case .loopDied: return "unknown"
        }
    }
}

/// Background audio session manager for "Smart Wake" feature
/// Keeps a silent/near-silent loop running overnight so the app stays alive
/// and can play the real song at alarm time with Now Playing info
@MainActor
@Observable
final class SmartWakeService {
    static let shared = SmartWakeService()
    
    // Configuration: when true, locked/background devices use native AlarmKit alarm first
    // (our floor WAV plays user's songs with native Stop/Snooze). Our process observes
    // AlarmManager.alarmUpdates for .alerting -> .gone (Stop) or .countdown (Snooze).
    // If Stop: wait 300ms, then start in-app playback for that alarm's playlist.
    // If Snooze: log and let AlarmKit handle re-ring.
    static let nativeFirstWhenLocked = false
    
    // Phase 7a: Delayed backup for playlist alarms when Smart Wake is enabled
    // Schedule AlarmKit backup at occurrence.effectiveDate + backupDelaySeconds
    static let backupDelaySeconds = 30
    
    private let log = OSLog(subsystem: "com.example.alarmclock", category: "SmartWake")
    private let fileManager = FileManager.default
    private var player: AVAudioPlayer?
    private var isSessionActive = false
    private var isEnabled = false
    private var silentLoopURL: URL?
    private weak var coordinator: AlarmCoordinator?
    
    // Track intentional stops (takeover, snooze) to avoid logging as death
    private var intentionalStop = false
    
    // Silent loop run time tracking
    private var silentLoopStartTime: Date?
    private var lastSuccessfulTickAt = Date()
    private var batteryObserverTokens: [NSObjectProtocol] = []
    private var interruptionObserversRegistered = false
    private var selfHealRetryTask: Task<Void, Never>?
    private var selfHealStartInProgress = false
    private var recoveryBlockedUntil = Date.distantPast
    private var lastStartFailureCode = "unknown"
    private var lastTickSawAlertingAlarm = false
    private var lastTickSawInAppPlayback = false
    private let silentLoopSecondsByDayKey = "silentLoopSecondsByDay"
    
    // Alerting time tracking (for Diagnostics proxy)
    private var alertingStartTime: Date?
    private var accumulatedAlertingSeconds: TimeInterval = 0
    private let alertingSecondsKey = "smartWakeAlertingSeconds"
    
    // Transition arming
    private var transitionCheckTask: Task<Void, Never>?
    private var armedOccurrences: Set<String> = [] // Composite keys: "alarmID|occurrenceKey"
    /// Track which occurrence keys have already fired transition wake to prevent duplicates
    private var firedTransitionWakes: Set<String> = []

    /// Current tick interval for the status tick loop (2s default, may adapt)
    private var tickInterval: TimeInterval = 2

    // User preference key
    private let enabledKey = "SmartWakeEnabled"

    /// Stable per-selection hash so schedule identity changes when the chosen
    /// song set changes — reconcile then reschedules with the fresh precomposed file.
    private func desiredSelectionHash(for sound: AlarmSound) -> String? {
        if case .precomposedPlaylist(let playlistID, _) = sound,
           let playlist = try? SoundLibrary.shared.playlist(for: playlistID) {
            let key = playlist.selectedSoundIDs.map { $0.uuidString }.sorted().joined(separator: "-")
            return SoundSelectionHash.make(from: key)
        }
        return nil
    }

    // Status string for UI - only updates when value changes to prevent render churn
    private var statusText: String = "Waiting for next alarm..."
    var statusTextPublished: String {
        statusText
    }
    
    // Alerting song name for banner visibility during system rings (updated by status tick)
    private var _alertingSongName: String? = nil
    var alertingSongName: String? {
        get { _alertingSongName }
        set {
            if _alertingSongName != newValue {
                _alertingSongName = newValue
            }
        }
    }

    var isRunning: Bool {
        isSessionActive && player?.isPlaying == true
    }

    var silentPlayerIsPlaying: Bool { player?.isPlaying == true }
    var audioSessionIsActive: Bool { isSessionActive }
    
    /// True when the transition arming task is active (an occurrence is within ~10 minutes)
    var isArming: Bool {
        armingSleepTask != nil
    }
    
    /// Current tick interval for the status tick loop (2s default, may adapt)
    var tickIntervalValue: TimeInterval {
        tickInterval
    }

    init() {
        loadPreference()
        prepareSilentLoop()
        startStatusTick()
    }
    
    /// Generate composite arming key from alarm ID and occurrence key (includes fire time for uniqueness)
    /// Key format: "alarmID_prefix|effectiveDate_timestamp"
    private func makeArmingKey(alarmID: UUID, occurrenceKey: String, effectiveDate: Date) -> String {
        let timestamp = Int(effectiveDate.timeIntervalSince1970)
        return "\(alarmID.uuidString.prefix(8))|\(timestamp)"
    }
    
    private var statusTickTask: Task<Void, Never>?
    private func startStatusTick() {
        statusTickTask = Task { @MainActor in
            var lastLoopRunning = isRunning
            var lastScenePhase: UIApplication.State = .background
            var lastAlertingCount = 0
            var lastPlaybackWasPlaying = AlarmPlaybackService.shared.isPlaying
            var lastSnoozeWatchPhase: String? = nil
            var lastSnoozeWatchLogAt = Date.distantPast
            var tickDelay: TimeInterval = 2
            
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(tickDelay * 1_000_000_000))
                guard !Task.isCancelled else { break }
                lastSuccessfulTickAt = Date()
                
                // Check for any alerting AlarmKit alarm (system ring) - for banner visibility during system rings
                do {
                    var alerting = try AlarmManager.shared.alarms.filter { $0.state == .alerting }

                    // SNOOZE TAKEOVER: if a snoozed AlarmKit alarm is alerting and
                    // our process is alive, silence the floor-sound ring and start
                    // the playlist instead (matches the wake-path takeover).
                    if let snoozeID = AlarmPlaybackService.shared.pendingSnoozeIDForTakeover,
                       let context = AlarmPlaybackService.shared.snoozeTakeoverContext {
                        let kit = alerting.first(where: { $0.id == snoozeID })
                        let kitStillExists = (try? AlarmManager.shared.alarms.contains { $0.id == snoozeID }) ?? false
                        if let kit {
                            _ = kit
                            // Loop visibility: log on phase change or every 30s
                            // (per-tick logging flooded the 300-line ring buffer
                            // and evicted the evidence).
                            let nowTs = Date()
                            if lastSnoozeWatchPhase != "alerting" || nowTs.timeIntervalSince(lastSnoozeWatchLogAt) >= 30 {
                                lastSnoozeWatchPhase = "alerting"
                                lastSnoozeWatchLogAt = nowTs
                                SmartWakeDebugLog.log("SNOOZE-WATCH: kit alerting, loopRunning=\(isRunning) scene=\(scenePhaseString(UIApplication.shared.applicationState))")
                            }
                            SmartWakeDebugLog.log("SNOOZE-TAKEOVER: removing banner, starting playlist for \(context.occurrenceKey)")
                            // Remove the snooze banner FIRST (deterministic ID;
                            // synchronous — no async callback to race the cancel).
                            UNUserNotificationCenter.current().removeDeliveredNotifications(
                                withIdentifiers: ["SNOOZE-\(snoozeID.uuidString)"]
                            )
                            // Establish an active MIXABLE session BEFORE switching to
                            // playback (background activation fails with !pla/!int
                            // when AlarmKit holds audio). Retry with backoff.
                            var sessionReady = false
                            for attempt in 1...3 {
                                do {
                                    try AlarmPlaybackService.shared.ensureAudioSessionActive()
                                    sessionReady = true
                                    break
                                } catch {
                                    SmartWakeDebugLog.log("SNOOZE-TAKEOVER: session attempt \(attempt)/3 FAILED: \(error.localizedDescription)")
                                    try? await Task.sleep(nanoseconds: 300_000_000)
                                }
                            }
                            guard sessionReady else {
                                // Leave the kit alarm ringing (floor sound), keep the
                                // loop and takeover context so the next tick retries.
                                SmartWakeDebugLog.log("SNOOZE-TAKEOVER: session never became active; kit alarm left ringing, will retry")
                                continue
                            }
                            // Start the playlist (synthetic occurrence for play history)
                            let fireDate = Date()
                            let occ = AlarmOccurrence(
                                alarmID: context.alarm.id,
                                occurrenceKey: context.occurrenceKey,
                                baseDate: fireDate,
                                effectiveDate: fireDate,
                                isAdjusted: false
                            )
                            AlarmPlaybackService.shared.start(
                                playlistID: context.playlistID,
                                loudness: context.alarm.loudness,
                                alarm: context.alarm,
                                occurrence: occ
                            )
                            // Confirm playback BEFORE cancelling the kit alarm —
                            // cancelling first left silence when activation failed.
                            var playbackConfirmed = false
                            for _ in 0..<10 {
                                try? await Task.sleep(nanoseconds: 100_000_000)
                                if AlarmPlaybackService.shared.isPlaying {
                                    playbackConfirmed = true
                                    break
                                }
                            }
                            guard playbackConfirmed else {
                                // Keep the kit alarm ringing and the takeover context;
                                // next tick retries the takeover. Loop stays alive.
                                SmartWakeDebugLog.log("SNOOZE-TAKEOVER: playback did not confirm; kit alarm left ringing, will retry")
                                continue
                            }
                            do {
                                try AlarmManager.shared.cancel(id: snoozeID)
                            } catch {
                                SmartWakeDebugLog.log("SNOOZE-TAKEOVER: cancel after playback FAILED: \(error.localizedDescription)")
                            }
                            // Restore the regular next-alarm widget snapshot
                            AlarmCoordinator.sharedInstance?.publishSnapshot()
                            AlarmPlaybackService.shared.promoteToPrimarySessionIfNeeded()
                            // Playlist owns audio now; the silent loop can stop
                            AlarmPlaybackService.shared.consumeSnoozeForTakeover()
                            stopSilentPlayerOnly(reason: "snooze takeover completed for \(context.occurrenceKey)")
                            alerting = try AlarmManager.shared.alarms.filter { $0.state == .alerting }
                        } else if !kitStillExists {
                            // Snooze alarm is gone from AlarmKit (user stopped it via
                            // the floor ring UI) — no takeover is possible anymore.
                            SmartWakeDebugLog.log("SNOOZE-WATCH: kit snooze alarm gone (user stopped?), clearing takeover context")
                            AlarmPlaybackService.shared.consumeSnoozeForTakeover()
                            // Refresh next-alarm snapshot for Lock Screen widget after snooze alarm stops
                            if let coordinator = AlarmCoordinator.sharedInstance {
                                coordinator.publishSnapshot()
                                SmartWakeDebugLog.log("SNOOZE-WATCH: requested next-alarm snapshot refresh after snooze stop")
                            }
                        } else {
                            // Waiting for the snooze alarm to fire; log on phase
                            // change or every 30s (was every tick — flooded log).
                            let nowTs = Date()
                            if lastSnoozeWatchPhase != "waiting" || nowTs.timeIntervalSince(lastSnoozeWatchLogAt) >= 30 {
                                lastSnoozeWatchPhase = "waiting"
                                lastSnoozeWatchLogAt = nowTs
                                SmartWakeDebugLog.log("SNOOZE-WATCH: waiting, loopRunning=\(isRunning) kitExists=\(kitStillExists) alerting=\(alerting.count)")
                            }
                        }
                    }

                    let alertingCount = alerting.count
                    lastTickSawAlertingAlarm = alertingCount > 0
                    if alertingCount > 0 && lastAlertingCount == 0 {
                        SmartWakeDebugLog.logWakeAfterGap(reasonGuess: "alerting")
                    }
                    if alertingCount != lastAlertingCount {
                        let scenePhase = UIApplication.shared.applicationState
                        SmartWakeDebugLog.log("SCENE -> \(scenePhaseString(scenePhase)) alerting=\(alertingCount)")
                        
                        // Track alerting time for Diagnostics proxy
                        if alertingCount > 0 && lastAlertingCount == 0 {
                            // Alerting started
                            alertingStartTime = Date()
                        } else if alertingCount == 0 && lastAlertingCount > 0 {
                            recoveryBlockedUntil = Date().addingTimeInterval(10)
                            // Alerting ended - accumulate the duration
                            if let startTime = alertingStartTime {
                                let duration = Date().timeIntervalSince(startTime)
                                accumulatedAlertingSeconds += duration
                                // Persist to UserDefaults
                                var daily = UserDefaults.standard.dictionary(forKey: alertingSecondsKey) as? [String: Double] ?? [:]
                                let dateKey = dateFormatter.string(from: Date())
                                daily[dateKey, default: 0] += duration
                                UserDefaults.standard.set(daily, forKey: alertingSecondsKey)
                                alertingStartTime = nil
                            }
                        }
                        lastAlertingCount = alertingCount
                    }
                    if !alerting.isEmpty {
                        // Try to get song name from the first alerting alarm via coordinator
                        if let coordinator = AlarmCoordinator.sharedInstance {
                            for kitAlarm in alerting {
                                if let result = coordinator.currentlyRingingAlarm() {
                                    // Update the published property to trigger banner
                                    if _alertingSongName != result.songName {
                                        _alertingSongName = result.songName
                                    }
                                    break
                                }
                            }
                        }
                    } else {
                        // No alerting alarms - clear the song name
                        if _alertingSongName != nil {
                            _alertingSongName = nil
                        }
                        // If we had alerting alarms before and now have none, an alarm just stopped.
                        // Refresh the next-alarm snapshot for Lock Screen widget.
                        if lastAlertingCount > 0 {
                            if let coordinator = AlarmCoordinator.sharedInstance {
                                coordinator.publishSnapshot()
                                SmartWakeDebugLog.log("SMART WAKE: alerting went 0 -> 0, requested next-alarm snapshot refresh")
                            }
                        }
                    }
                    
                    // BACKUP RING GUARD: If a backup alarm starts alerting while our
                    // in-app playlist is playing, stop it at once and resume the playlist.
                    // This is a safety net in case cancelScheduledAlarms didn't catch it.
                    if AlarmPlaybackService.shared.isPlaying {
                        for kitAlarm in alerting {
                            // Check if this is a backup alarm by matching the SystemScheduleID pattern
                            // Backup alarms have occurrenceKey ending with "-BACKUP" which is encoded in the stable ID
                            let alarmIDString = kitAlarm.id.uuidString
                            // The SystemScheduleID for backup alarms includes "|backup" in the key
                            if alarmIDString.contains("-BACKUP") || alarmIDString.contains("|backup") {
                                SmartWakeDebugLog.log("BACKUP RING GUARD stopped id=\(kitAlarm.id.uuidString)")
                                try? AlarmManager.shared.cancel(id: kitAlarm.id)
                                // Resume playlist if it was interrupted
                                AlarmPlaybackService.shared.resumePlaybackForBackupGuard()
                                SmartWakeDebugLog.log("BACKUP RING GUARD: resumed playlist playback")
                            }
                        }
                    }
                } catch {
                    // Ignore errors
                }

                let playbackIsPlaying = AlarmPlaybackService.shared.isPlaying
                lastTickSawInAppPlayback = playbackIsPlaying
                if lastPlaybackWasPlaying && !playbackIsPlaying {
                    recoveryBlockedUntil = Date().addingTimeInterval(10)
                }
                lastPlaybackWasPlaying = playbackIsPlaying
                
                // Check if silent loop died
                if lastLoopRunning && !isRunning {
                    if intentionalStop {
                        SmartWakeDebugLog.log("SILENT LOOP STOPPED (intentional: takeover/snooze)")
                        intentionalStop = false
                    } else {
                        SmartWakeDebugLog.log("SILENT LOOP DIED: wasRunning=true nowRunning=false lastSuccessfulTick=\(lastSuccessfulTickAt.formatted(date: .abbreviated, time: .standard)) \(silentLoopDiagnostics())")
                        // Log run time for DIED case
                        if let startTime = silentLoopStartTime {
                            logSilentLoopRunTime(reason: "DIED - silent loop died unexpectedly", startTime: startTime)
                            silentLoopStartTime = nil
                        }
                        scheduleSilentLoopRestart()
                    }
                    lastLoopRunning = false
                } else if !lastLoopRunning && isRunning {
                    lastLoopRunning = true
                    // Loop restarted - record new start time
                    silentLoopStartTime = Date()
                }
                
                // Update status text only when it changes to prevent render churn
                let newStatus: String
                if AlarmPlaybackService.shared.isPlaying {
                    newStatus = "Ringing — playing your music"
                } else if isRunning {
                    newStatus = "Active — silent loop running"
                } else {
                    newStatus = "Waiting for next alarm..."
                }
                
                if newStatus != statusText {
                    statusText = newStatus
                }
                
                // Validate the ringing alarm still exists and is enabled
                if AlarmPlaybackService.shared.isPlaying {
                    if !AlarmPlaybackService.shared.validateStillRinging() {
                        // Alarm was disabled/deleted - stop playback
                        AlarmPlaybackService.shared.stop()
                        SmartWakeDebugLog.log("PLAYBACK stopped: alarm disabled/deleted (tick)")
                    }
                }
                
                // Adaptive tick rate, decided from the state THIS tick saw: 2s while
                // something needs fast reactions (ringing, snooze watch, in-app
                // playback, or an occurrence within 10 minutes), 30s otherwise. A
                // ring that just ended is still caught by the previous 2s gap.
                let (newDelay, delayReason) = tickDelayAndReason(alertingCount: lastAlertingCount)
                if tickDelay != newDelay {
                    SmartWakeDebugLog.log("TICK DELAY: \(Int(tickDelay))s -> \(Int(newDelay))s (\(delayReason))")
                    tickDelay = newDelay
                }
            }
        }
    }
    
    /// Adaptive status tick delay, with the reason for the change log.
    private func tickDelayAndReason(alertingCount: Int) -> (TimeInterval, String) {
        if alertingCount > 0 {
            return (2, "alarm ringing")
        }
        if AlarmPlaybackService.shared.isPlaying {
            return (2, "in-app playback ringing")
        }
        if AlarmPlaybackService.shared.pendingSnoozeIDForTakeover != nil {
            return (2, "snooze watch")
        }
        if occurrenceWithinTenMinutes() {
            return (2, "occurrence within 10 min")
        }
        return (30, "quiet")
    }
    
    /// True when an occurrence is within the next 10 minutes. Uses the arming
    /// check's fresh candidate when available, plus the coordinator's published
    /// next occurrence as backup (only future dates count - a stale past date
    /// is ignored).
    private func occurrenceWithinTenMinutes() -> Bool {
        let now = Date()
        if let next = nextArmingCandidateDate, next > now, next.timeIntervalSince(now) <= 600 {
            return true
        }
        if let coordinator = coordinator,
           let next = coordinator.nextOccurrence,
           next.effectiveDate > now,
           next.effectiveDate.timeIntervalSince(now) <= 600 {
            return true
        }
        return false
    }
    
    private func scenePhaseString(_ state: UIApplication.State) -> String {
        switch state {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown(\(state.rawValue))"
        }
    }
    
    private func silentLoopDiagnostics() -> String {
        let session = AVAudioSession.sharedInstance()
        let scene: String
        switch UIApplication.shared.applicationState {
        case .active: scene = "active"
        case .inactive: scene = "inactive"
        case .background: scene = "background"
        @unknown default: scene = "unknown"
        }
        return "scene=\(scene) sessionCat=\(session.category.rawValue) mode=\(session.mode.rawValue) "
            + "active=\(isSessionActive) otherAudio=\(session.isOtherAudioPlaying) "
            + "volume=\(session.outputVolume) smartWakeEnabled=\(isSmartWakeEnabled) "
            + "appPlaying=\(AlarmPlaybackService.shared.isPlaying) "
            + "uptime=\(Int(ProcessInfo.processInfo.systemUptime))s"
    }
    
    private func scheduleSilentLoopRestart() {
        scheduleSelfHeal(reason: .loopDied)
    }
    
    private func loadPreference() {
        // Default to ON when no stored value exists (fresh install or backup restore)
        if UserDefaults.standard.object(forKey: enabledKey) == nil {
            isEnabled = true
            UserDefaults.standard.set(true, forKey: enabledKey)
            os_log(.info, log: log, "SMART WAKE default applied: on")
            SmartWakeDebugLog.log("SMART WAKE default applied: on")
        } else {
            isEnabled = UserDefaults.standard.bool(forKey: enabledKey)
        }
    }

    var isSmartWakeEnabled: Bool {
        get { isEnabled }
        set {
            guard newValue != isEnabled else { return }
            isEnabled = newValue
            UserDefaults.standard.set(newValue, forKey: enabledKey)
            if newValue {
                Task { 
                    // Retry once if coordinator not yet available (can happen on fresh launch toggle)
                    var attempts = 0
                    while coordinator == nil && attempts < 2 {
                        attempts += 1
                        if attempts == 2 {
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                        }
                        await startIfAlarmArmedInternal()
                    }
                    if coordinator == nil {
                        SmartWakeDebugLog.log("START attempt: NO coordinator after retry â€” declining")
                    }
                }
            } else {
                stop()
            }
        }
    }

    /// Prepare the silent loop audio file (generates a 1-second near-silent WAV if needed)
    private func prepareSilentLoop() {
        let documentsDir = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        silentLoopURL = documentsDir.appendingPathComponent("smartwake_silent_loop.wav")

        if fileManager.fileExists(atPath: silentLoopURL!.path) {
            return
        }

        // Generate a 1-second near-silent WAV file programmatically
        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.generateSilentLoop()
        }
    }

    private func generateSilentLoop() async {
        guard let url = silentLoopURL else { return }

        let sampleRate = 44100.0
        let duration = 1.0 // 1 second loop
        let frameCount = AVAudioFrameCount(sampleRate * duration)
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            os_log(.error, log: log, "Failed to create silent buffer")
            return
        }
        buffer.frameLength = frameCount

        // Fill with near-silence (very low amplitude to keep audio session alive)
        let channels = Int(format.channelCount)
        let frames = Int(buffer.frameLength)
        let amplitude: Float = 0.0001 // -80 dB, barely audible but keeps session alive

        for channel in 0..<channels {
            guard let channelData = buffer.floatChannelData?[channel] else { continue }
            for frame in 0..<frames {
                // Very low frequency tone at near-zero amplitude
                channelData[frame] = amplitude * sin(2.0 * Float.pi * 20.0 * Float(frame) / Float(sampleRate))
            }
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]

        do {
            let outputFile = try AVAudioFile(forWriting: url, settings: settings)
            try outputFile.write(from: buffer)
            os_log(.info, log: log, "Generated silent loop at %{public}s", url.path)
        } catch {
            os_log(.error, log: log, "Failed to generate silent loop: %{public}s", error.localizedDescription)
        }
    }

    /// Start the background audio session if an alarm is armed for the near future
    func startIfAlarmArmed(coordinator: AlarmCoordinator) async {
        self.coordinator = coordinator
        await startIfAlarmArmedInternal()
    }

    /// Internal version that uses the stored coordinator reference
    private func startIfAlarmArmedInternal() async {
        guard let coordinator = self.coordinator else {
            os_log(.error, log: log, "No coordinator available for Smart Wake")
            SmartWakeDebugLog.log("START attempt: NO coordinator — cannot check alarms")
            return
        }

        let now = Date()

        // Keep the loop alive whenever Smart Wake is enabled AND there is at least
        // one enabled alarm (regardless of how far away it is). The loop is the
        // whole point of Smart Wake; a far-away next alarm must not switch it off.
        let upcoming = coordinator.alarms.filter { alarm in
            guard alarm.isEnabled else { return false }
            if let occurrence = coordinator.occurrence(for: alarm.id) {
                return occurrence.effectiveDate > now
            }
            return false
        }

        guard !upcoming.isEmpty else {
            os_log(.info, log: log, "No enabled alarm with future occurrence; not starting Smart Wake")
            SmartWakeDebugLog.log("START attempt: declined — no enabled alarm with future occurrence (alarms: \(coordinator.alarms.count))")
            return
        }

        let nextFire = upcoming.compactMap { coordinator.occurrence(for: $0.id)?.effectiveDate }.min()?.formatted(date: .omitted, time: .shortened) ?? "?"
        SmartWakeDebugLog.log("START: keeping app alive; next alarm \(nextFire); upcoming count \(upcoming.count)")
        await startBackgroundAudio()
    }

    /// Public foreground-ready entry: same guard as startIfAlarmArmedInternal but
    /// safe to call from foreground at any time (returns immediately if already running).
    /// Called from ContentView when coordinator becomes available or app becomes inactive.
    func startIfReadyForeground() async {
        // Same guard as startIfAlarmArmedInternal, but safe to call from foreground
        guard let coordinator = self.coordinator else {
            SmartWakeDebugLog.log("FOREGROUND START attempt: NO coordinator — cannot check alarms")
            return
        }
        
        // Already running?
        if isRunning {
            SmartWakeDebugLog.log("FOREGROUND START: silent loop already running")
            return
        }
        
        let now = Date()

        // A pending snooze keeps the loop alive even though the alarm's NEXT
        // occurrence is nil (one-time) or ~24h away (daily): the snoozed
        // AlarmKit alarm fires within minutes and 9e-6 takes it over.
        if AlarmPlaybackService.shared.pendingSnoozeIDForTakeover != nil {
            SmartWakeDebugLog.log("FOREGROUND START: snooze window pending — starting loop for takeover")
            await startBackgroundAudio()
            return
        }

        // Keep the loop alive whenever Smart Wake is enabled AND there is at least
        // one enabled alarm with a future occurrence (regardless of how far away).
        let upcoming = coordinator.alarms.filter { alarm in
            guard alarm.isEnabled else { return false }
            if let occurrence = coordinator.occurrence(for: alarm.id) {
                return occurrence.effectiveDate > now
            }
            return false
        }

        guard !upcoming.isEmpty else {
            SmartWakeDebugLog.log("FOREGROUND START attempt: declined — no enabled alarm with future occurrence (alarms: \(coordinator.alarms.count))", force: true)
            return
        }
        
        let nextFire = upcoming.compactMap { coordinator.occurrence(for: $0.id)?.effectiveDate }.min()?.formatted(date: .omitted, time: .shortened) ?? "?"
        SmartWakeDebugLog.log("FOREGROUND START: silent loop active before backgrounding; next alarm \(nextFire); upcoming count \(upcoming.count)")
        await startBackgroundAudio()
        
        // Re-check if loop died and restart
        if isSmartWakeEnabled && !isRunning && !AlarmPlaybackService.shared.isPlaying {
            scheduleSilentLoopRestart()
        }
    }

    /// Keep the audio session alive while a ringing playlist is paused, even when
    /// that alarm has no later occurrence for the regular foreground guard.
    func keepAliveDuringPausedAlarm() async {
        if !isRunning {
            await startBackgroundAudio()
        }
        if AlarmPlaybackService.shared.isPlaying && isRunning {
            stopSilentPlayerOnly(reason: "playback resumed while pause loop started")
        }
    }

    /// Start the silent background audio loop
    private func startBackgroundAudio() async {
        guard let url = silentLoopURL else {
            lastStartFailureCode = "missing-url"
            os_log(.error, log: log, "Silent loop URL not set")
            SmartWakeDebugLog.log("START BACKGROUND: silentLoopURL is nil")
            return
        }
        
        // Wait for file if generation is still in progress
        var attempts = 0
        while !fileManager.fileExists(atPath: url.path) && attempts < 10 {
            SmartWakeDebugLog.log("START BACKGROUND: waiting for silent loop file (attempt \(attempts+1)/10)")
            try? await Task.sleep(nanoseconds: 500_000_000) // 0.5s
            attempts += 1
        }
        
        guard fileManager.fileExists(atPath: url.path) else {
            lastStartFailureCode = "file-not-ready"
            os_log(.error, log: log, "Silent loop file not ready after waiting")
            SmartWakeDebugLog.log("START BACKGROUND: silent loop file not ready after 5s wait â€” giving up")
            return
        }

        // Early exit if already running (foreground start succeeded, then background transition)
        if isRunning {
            SmartWakeDebugLog.log("FOREGROUND: loop already running, nothing to do")
            return
        }

        if selfHealStartInProgress && !canSelfHeal() {
            lastStartFailureCode = "blocked-by-alarm-or-playback"
            return
        }

        do {
            try await configureAudioSession()
            if selfHealStartInProgress && !canSelfHeal() {
                lastStartFailureCode = "blocked-by-alarm-or-playback"
                return
            }
            let newPlayer = try AVAudioPlayer(contentsOf: url)
            newPlayer.numberOfLoops = -1 // Loop indefinitely
            newPlayer.volume = 0.02 // Near-silent (raised from 0.001 for reliability)
            newPlayer.prepareToPlay()
            guard newPlayer.play() else {
                lastStartFailureCode = "play-returned-false"
                os_log(.error, log: log, "Failed to start silent loop playback")
                SmartWakeDebugLog.log("START BACKGROUND: play() returned false")
                return
            }
            player = newPlayer
            isSessionActive = true
            silentLoopStartTime = Date() // Record start time
            os_log(.info, log: log, "Smart Wake silent loop started")
            SmartWakeDebugLog.log("SILENT LOOP started (session active)")

            // Register for interruption notifications
            registerForInterruptions()
            
            // Start transition arming task
            startTransitionArming()
        } catch {
            let nsError = error as NSError
            lastStartFailureCode = String(nsError.code)
            let scenePhase = UIApplication.shared.applicationState
            let sceneDesc: String
            switch scenePhase {
            case .active: sceneDesc = "foregroundActive"
            case .inactive: sceneDesc = "inactive"
            case .background: sceneDesc = "background"
            @unknown default: sceneDesc = "unknown"
            }
            os_log(.error, log: log, "Failed to start background audio: %{public}s (domain=%{public}s code=%{public}d) scene=%{public}s", error.localizedDescription, nsError.domain, nsError.code, sceneDesc)
            SmartWakeDebugLog.log("START BACKGROUND ERROR: \(error.localizedDescription) (domain=\(nsError.domain) code=\(nsError.code)) scene=\(sceneDesc)")
        }
    }

    private func configureAudioSession() async throws {
        try await activateAudioSession()
    }
    
    private func activateAudioSession() async throws {
        let session = AVAudioSession.sharedInstance()
        let scenePhase = UIApplication.shared.applicationState
        let sceneDesc: String
        switch scenePhase {
        case .active: sceneDesc = "foregroundActive"
        case .inactive: sceneDesc = "inactive"
        case .background: sceneDesc = "background"
        @unknown default: sceneDesc = "unknown"
        }

        if selfHealStartInProgress && !canSelfHeal() {
            throw NSError(domain: "SmartWakeSelfHeal", code: -2, userInfo: nil)
        }
        
        // Set category with .mixWithOthers to allow activation in background
        // This is required for Smart Wake to work when app is backgrounded
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        
        // Retry activation up to 3 times
        var attempt = 0
        var lastError: Error?
        
        while attempt < 3 {
            attempt += 1
            if selfHealStartInProgress && !canSelfHeal() {
                throw NSError(domain: "SmartWakeSelfHeal", code: -2, userInfo: nil)
            }
            do {
                try session.setActive(true)
                os_log(.info, log: log, "Audio session activated successfully (attempt %{public}d) scene=%{public}s", attempt, sceneDesc)
                SmartWakeDebugLog.log("AUDIO SESSION active (attempt \(attempt)) scene=\(sceneDesc)")
                return // Success
            } catch {
                if selfHealStartInProgress && !canSelfHeal() {
                    throw error
                }
                lastError = error
                let nsError = error as NSError
                SmartWakeDebugLog.log("ACTIVATION attempt \(attempt) failed: \(error.localizedDescription) (domain=\(nsError.domain) code=\(nsError.code)) scene=\(sceneDesc)")
                if attempt < 3 {
                    try? await Task.sleep(nanoseconds: 500_000_000) // 0.5s delay before retry
                }
            }
        }
        
        // All attempts failed
        if let error = lastError {
            let nsError = error as NSError
            SmartWakeDebugLog.log("ACTIVATION all attempts failed (domain=\(nsError.domain) code=\(nsError.code)) scene=\(sceneDesc)")
            throw error
        } else {
            throw NSError(domain: "SmartWake", code: -1, userInfo: [NSLocalizedDescriptionKey: "Audio session activation failed after 3 attempts"])
        }
    }

    /// Stop the background audio session
    func stop() {
        // Log run time before stopping
        if let startTime = silentLoopStartTime {
            logSilentLoopRunTime(reason: "user toggled OFF", startTime: startTime)
            silentLoopStartTime = nil
        }
        
        statusTickTask?.cancel()
        statusTickTask = nil
        player?.stop()
        player = nil
        isSessionActive = false

        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            os_log(.error, log: log, "Failed to deactivate audio session: %{public}s", error.localizedDescription)
        }

        unregisterForInterruptions()
        stopTransitionArming()
        os_log(.info, log: log, "Smart Wake stopped")
        SmartWakeDebugLog.log("SILENT LOOP stopped (user toggled OFF)")
    }

    /// Stop only the silent player, keeping the audio session active and observers registered
    /// Used when transitioning to real alarm playback
    func stopSilentPlayerOnly(reason: String = "transition to in-app playback") {
        // Log run time before stopping
        if let startTime = silentLoopStartTime {
            logSilentLoopRunTime(reason: reason, startTime: startTime)
            silentLoopStartTime = nil
        }
        
        os_log(.info, log: log, "stopSilentPlayerOnly() called - stopping silent loop, keeping session active (reason: %{public}s)", reason)
        SmartWakeDebugLog.log("SILENT LOOP stopped (\(reason))")
        intentionalStop = true
        player?.stop()
        player = nil
        isSessionActive = false
        // Do NOT deactivate audio session
        // Do NOT unregister for interruptions/route changes
    }

    @MainActor private func logInterruptionBegan(reason: UInt? = nil) {
        os_log(.info, log: log, "Audio interruption began")
        
        let reasonString = reason != nil ? "\(reason!)" : "unknown"
        let wasSuspended = !AVAudioSession.sharedInstance().isOtherAudioPlaying
        
        SmartWakeDebugLog.log("INTERRUPTION began reason=\(reasonString) wasSuspended=\(wasSuspended)")
    }
    
    @MainActor private func logInterruptionEnded(options: AVAudioSession.InterruptionOptions) {
        os_log(.info, log: log, "Audio interruption ended, shouldResume: %{public}d", options.contains(.shouldResume) ? 1 : 0)
    }


    @MainActor private func logRouteChange(reason: AVAudioSession.RouteChangeReason) {
        os_log(.info, log: log, "Audio route changed: %{public}d", reason.rawValue)
        SmartWakeDebugLog.log("AUDIO EVENT routeChange reason=\(reason)")
    }

    @MainActor private func handleInterruptionEnded(shouldResume: Bool) {
        if shouldResume {
            try? AVAudioSession.sharedInstance().setActive(true)
            player?.play()
        } else {
            // Interruption ended without resume -- re-arm check in case we need to restart
            if isSmartWakeEnabled {
                Task { 
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    await checkAndArmUpcomingAlarms()
                    SmartWakeDebugLog.log("RE-ARM scheduled after interruption (no resume)")
                    scheduleSilentLoopRestart()
                }
            }
        }
    }

    @MainActor private func handleRouteChange(oldDeviceUnavailable: Bool) {
        if oldDeviceUnavailable {
            player?.pause()
        }
    }

    private func registerForInterruptions() {
        guard !interruptionObserversRegistered else { return }
        interruptionObserversRegistered = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance()
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMediaServicesWereReset(_:)),
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance()
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSilenceSecondaryAudioHint(_:)),
            name: AVAudioSession.silenceSecondaryAudioHintNotification,
            object: AVAudioSession.sharedInstance()
        )
        batteryObserverTokens.append(NotificationCenter.default.addObserver(
            forName: UIDevice.batteryLevelDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor in self?.appDidWake(reason: .batteryChange) }
        })
        batteryObserverTokens.append(NotificationCenter.default.addObserver(
            forName: UIDevice.batteryStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor in self?.appDidWake(reason: .chargingChange) }
        })
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance()
        )
    }

    private func unregisterForInterruptions() {
        interruptionObserversRegistered = false
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.routeChangeNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.silenceSecondaryAudioHintNotification, object: nil)
        for token in batteryObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
        batteryObserverTokens.removeAll()
    }

    @objc private func handleMediaServicesWereReset(_ notification: Notification) {
        SmartWakeDebugLog.log("AUDIO EVENT mediaServicesWereReset")
    }

    @objc private func handleSilenceSecondaryAudioHint(_ notification: Notification) {
        let type = notification.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt
        let typeDescription = type.map { String($0) } ?? "unknown"
        SmartWakeDebugLog.log("AUDIO EVENT silenceSecondaryAudioHint type=\(typeDescription)")
    }

    func appDidWake(reason: SilentLoopWakeReason) {
        SmartWakeDebugLog.logWakeAfterGap(reasonGuess: reason.logGuess)
        // A suspended app can outlive the snooze confirmation's timer.
        Task { @MainActor in
            await AlarmPlaybackService.shared.removeStaleSnoozeConfirmation(via: "wake")
            await AlarmPlaybackService.shared.removeStaleControlCenterConfirmations(via: "wake")
        }
        let alarmIsAlerting = (try? AlarmManager.shared.alarms.contains { $0.state == .alerting }) ?? true
        if (lastTickSawAlertingAlarm && !alarmIsAlerting)
            || (lastTickSawInAppPlayback && !AlarmPlaybackService.shared.isPlaying) {
            recoveryBlockedUntil = Date().addingTimeInterval(10)
        }
        scheduleSelfHeal(reason: reason)
    }

    private func canSelfHeal() -> Bool {
        guard isSmartWakeEnabled,
              let coordinator,
              coordinator.alarms.contains(where: { $0.isEnabled }),
              !isRunning,
              !AlarmPlaybackService.shared.isPlaying,
              Date() >= recoveryBlockedUntil,
              let kitAlarms = try? AlarmManager.shared.alarms else { return false }
        return !kitAlarms.contains(where: { $0.state == .alerting })
    }

    private func scheduleSelfHeal(reason: SilentLoopWakeReason) {
        guard selfHealRetryTask == nil else { return }
        selfHealRetryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.selfHealStartInProgress = false
                self.selfHealRetryTask = nil
            }

            let startedAt = Date()
            var attempt = 0
            while !Task.isCancelled && Date().timeIntervalSince(startedAt) < 60 {
                guard !self.isRunning, self.canSelfHeal() else { return }
                attempt += 1
                self.lastStartFailureCode = "unknown"
                self.selfHealStartInProgress = true
                await self.startBackgroundAudio()
                self.selfHealStartInProgress = false
                if self.isRunning {
                    SmartWakeDebugLog.log("LOOP SELF-HEAL attempt=\(attempt) reason=\(reason.rawValue) result=ok")
                    return
                }
                SmartWakeDebugLog.log("LOOP SELF-HEAL attempt=\(attempt) reason=\(reason.rawValue) result=failed code=\(self.lastStartFailureCode)")
                guard UIApplication.shared.applicationState == .background,
                      Date().timeIntervalSince(startedAt) + 5 < 60 else { return }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }

        switch type {
        case .began:
            // Get the reason if available
            let reasonValue = userInfo[AVAudioSessionInterruptionReasonKey] as? UInt
            let reasonString = reasonValue != nil ? "\(reasonValue!)" : "unknown"
            let wasSuspended = !AVAudioSession.sharedInstance().isOtherAudioPlaying
            SmartWakeDebugLog.log("INTERRUPTION began reason=\(reasonString) wasSuspended=\(wasSuspended)")
            
            logInterruptionBegan(reason: reasonValue)
            // Log interruption affecting playback if AlarmPlaybackService is playing
            if AlarmPlaybackService.shared.isPlaying {
                SmartWakeDebugLog.log("PLAYBACK: audio session interrupted (reason: began)")
            }
        case .ended:
            guard let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt else { return }
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            logInterruptionEnded(options: options)
            appDidWake(reason: .interruptionEnded)
            SmartWakeDebugLog.log("AUDIO EVENT interruptionEnded shouldResume=\(options.contains(.shouldResume))")
            if options.contains(.shouldResume) {
                handleInterruptionEnded(shouldResume: true)
            } else {
                // Interruption ended without resume - log for playback visibility
                if AlarmPlaybackService.shared.isPlaying {
                    SmartWakeDebugLog.log("PLAYBACK: audio session interrupted (reason: ended without resume)")
                }
            }
        @unknown default:
            break
        }
    }

    @objc private func handleRouteChange(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else { return }

        logRouteChange(reason: reason)
        if reason == .oldDeviceUnavailable {
            handleRouteChange(oldDeviceUnavailable: true)
        }
    }

    // MARK: - Transition Arming

    /// The sleep between arming checks, kept as its own task so an alarm-list
    /// change can cancel it and the loop re-checks immediately.
    private var armingSleepTask: Task<Void, Error>?
    /// Earliest upcoming occurrence seen by the last arming check (nil = none in the ring window)
    private var nextArmingCandidateDate: Date?
    /// Last arming delay applied, for change logging
    private var lastAppliedArmingDelay: TimeInterval?

    /// Start the background task that checks for upcoming alarms and arms transition.
    /// Adaptive: sleeps until ~90s before the next occurrence that could need
    /// arming, clamped to 5s...5min, instead of polling every 30 seconds all day.
    private func startTransitionArming() {
        // Cancel any existing task
        transitionCheckTask?.cancel()

        transitionCheckTask = Task { @MainActor in
            os_log(.info, log: log, "Starting transition arming task (adaptive)")

            while !Task.isCancelled {
                await checkAndArmUpcomingAlarms()

                guard !Task.isCancelled else { break }

                let (delay, reason) = armingDelayAndReason()
                if let last = lastAppliedArmingDelay, last != delay {
                    os_log(.info, log: log, "Arming delay changed %.0fs -> %.0fs (%{public}s)", last, delay, reason)
                    SmartWakeDebugLog.log("ARMING DELAY: \(Int(last))s -> \(Int(delay))s (\(reason))")
                }
                lastAppliedArmingDelay = delay

                // Sleep for the delay; an alarm-list change cancels this early
                let sleepTask = Task { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                armingSleepTask = sleepTask
                _ = try? await sleepTask.value
                armingSleepTask = nil
            }

            os_log(.info, log: log, "Transition arming task ended")
        }
    }

    /// Adaptive delay before the next arming check, with the reason for the change log.
    private func armingDelayAndReason() -> (TimeInterval, String) {
        let now = Date()
        guard let next = nextArmingCandidateDate else {
            return (300, "no upcoming occurrence in ring window")
        }
        let secondsToNext = next.timeIntervalSince(now)
        guard secondsToNext > 600 else {
            return (30, "occurrence within 10 min")
        }
        return (min(max(secondsToNext - 90, 5), 300), "next occurrence in \(Int(secondsToNext))s")
    }

    /// The alarm list changed (save, edit, delete, toggle, backup restore, ...):
    /// wake the arming loop immediately so a new alarm is armed in time and the
    /// sleep is re-aimed at the new next occurrence.
    func alarmListDidChange(reason: String) {
        guard transitionCheckTask != nil else { return }
        SmartWakeDebugLog.log("ARMING WAKEUP: alarm list changed (\(reason))")
        armingSleepTask?.cancel()
    }

    /// Stop the transition arming task
    private func stopTransitionArming() {
        transitionCheckTask?.cancel()
        transitionCheckTask = nil
        armingSleepTask?.cancel()
        armingSleepTask = nil
        armedOccurrences.removeAll()
    }
    
    /// Check App Group alarms.json for upcoming occurrences and arm if within 60 seconds
    func checkAndArmUpcomingAlarms() async {
        guard let coordinator = self.coordinator else {
            os_log(.error, log: log, "No coordinator available for transition arming")
            return
        }
        
        // Prefer the shared copy - widget-initiated changes land there - but fall back to the
        // app's own state. On a phone with no App Group the shared copy does not exist, and
        // without this fallback nothing arms: the playlist never starts at wake time and only
        // the backup alarm rings.
        var sharedSnapshot: AlarmStoreSnapshot?
        if let appGroupIdentifier = AppGroupResolver.resolve(),
           let appGroupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) {
            let alarmsURL = appGroupURL.appendingPathComponent("alarms.json")
            if FileManager.default.fileExists(atPath: alarmsURL.path),
               let data = try? Data(contentsOf: alarmsURL) {
                sharedSnapshot = try? JSONDecoder.alarmDecoder.decode(AlarmStoreSnapshot.self, from: data)
            }
        } else {
            os_log(.info, log: log, "No App Group - arming from the app's own alarm state")
        }
        do {
            let snapshot = sharedSnapshot ?? coordinator.currentSnapshot
            
            // Create engine from snapshot to evaluate occurrences
            let engine = AlarmEngine(snapshot: snapshot, calendar: Calendar.current)
            let now = Date()
            let ringWindowEnd = now.addingTimeInterval(8 * 3600) // 8 hours
            
            // Find ALL unskipped occurrences within the ring window
            let desiredOccurrences = engine.desiredOccurrences(now: now, perAlarmLimit: 5)
            let upcomingOccurrences = desiredOccurrences.filter { occ in
                occ.effectiveDate > now && occ.effectiveDate <= ringWindowEnd
            }
            // The adaptive arming sleep aims at the earliest of these.
            nextArmingCandidateDate = upcomingOccurrences.map { $0.effectiveDate }.min()
            
            guard !upcomingOccurrences.isEmpty else {
                nextArmingCandidateDate = nil
                os_log(.info, log: log, "No upcoming occurrences in ring window")
                return
            }
            
            // Arm EVERY upcoming occurrence with 0 < timeToFire <= 60 that is not already armed
            for occurrence in upcomingOccurrences {
                let timeToFire = occurrence.effectiveDate.timeIntervalSince(now)
                let occurrenceKey = occurrence.occurrenceKey
                let alarmID = occurrence.alarmID
                let armingKey = makeArmingKey(alarmID: alarmID, occurrenceKey: occurrenceKey, effectiveDate: occurrence.effectiveDate)
                
                guard timeToFire > 0 && timeToFire <= 60 && !armedOccurrences.contains(armingKey) else {
                    continue
                }
                
                armedOccurrences.insert(armingKey)
                os_log(.info, log: log, "ARMING %@ %@ fire in %.1fs", String(alarmID.uuidString.prefix(8)), occurrenceKey, timeToFire)
                SmartWakeDebugLog.log("ARMING \(alarmID.uuidString.prefix(8)) \(occurrenceKey) fire in \(Int(timeToFire))s")
                
                // Schedule precise wake at fire time
                scheduleTransitionWake(for: occurrence, snapshot: snapshot, engine: engine)
            }
            
            // Clean up old armed occurrences (past fire time + tolerance)
            let cleanupThreshold = now.addingTimeInterval(-10) // 10 seconds past
            let keysToRemove = armedOccurrences.filter { key in
                // Parse the composite key: "alarmID_prefix|effectiveDate_timestamp"
                let components = key.split(separator: "|")
                guard components.count == 2 else { return true } // Remove if malformed
                let alarmIDString = String(components[0])
                let timestampString = String(components[1])
                guard let effectiveDateTimestamp = Int(timestampString) else { return true }
                let effectiveDate = Date(timeIntervalSince1970: TimeInterval(effectiveDateTimestamp))
                
                // Find the occurrence for this key and check if it's past
                if let occ = desiredOccurrences.first(where: { 
                    $0.alarmID.uuidString.prefix(8) == alarmIDString && $0.effectiveDate == effectiveDate
                }) {
                    return occ.effectiveDate < cleanupThreshold
                }
                return true // Remove if not found
            }
            armedOccurrences.subtract(keysToRemove)
            
        } catch {
            os_log(.error, log: log, "Failed to check upcoming alarms: %{public}s", error.localizedDescription)
        }
    }
    
    /// Cancel the coordinator-scheduled -BACKUP alarm for this occurrence (computed the
    /// same way AlarmCoordinator builds its SystemScheduleID) plus any AlarmKit alarm
    /// still alerting. Retries the backup cancel with verification.
    func cancelScheduledAlarms(forAlarmID alarmID: UUID, backupOccurrence: AlarmOccurrence, label: String, sound: AlarmSound, loudness: AlarmLoudness, selectionHash: String?) async {
        let backupSystemID = SystemScheduleID.make(
            for: backupOccurrence,
            label: label,
            sound: sound,
            loudness: loudness,
            selectionHash: selectionHash
        )
        
        // Retry backup cancel up to 3 times with increasing delays: 0.5s, 2s, 5s
        let delays: [TimeInterval] = [0.5, 2.0, 5.0]
        var cancelled = false
        for attempt in 1...3 {
            // Read current alarm state before attempting cancel
            let kitAlarmsBefore = (try? AlarmManager.shared.alarms) ?? []
            let alarmState = kitAlarmsBefore.first { $0.id == backupSystemID }?.state ?? .scheduled
            SmartWakeDebugLog.log("BACKUP ALARM cancel attempt \(attempt)/3 id=\(backupSystemID.uuidString) state=\(alarmState)")
            
            do {
                try AlarmManager.shared.cancel(id: backupSystemID)
                SmartWakeDebugLog.log("BACKUP ALARM cancel attempt \(attempt)/3 SUCCESS id=\(backupSystemID.uuidString)")
                cancelled = true
                break
            } catch {
                // Log full error details: domain, code, description
                let nsError = error as NSError
                SmartWakeDebugLog.log("BACKUP ALARM cancel attempt \(attempt)/3 FAILED id=\(backupSystemID.uuidString): domain=\(nsError.domain) code=\(nsError.code) description=\(error.localizedDescription)")
                
                // If this was the last attempt, try AlarmKit's stop call as fallback
                if attempt == 3 {
                    SmartWakeDebugLog.log("BACKUP ALARM cancel: all 3 attempts failed, trying stop() fallback for id=\(backupSystemID.uuidString)")
                    // Note: AlarmManager doesn't have a stop() method, but we can try to cancel with a small delay
                    // as a final attempt after the 5s wait
                    try? await Task.sleep(nanoseconds: 1_000_000_000) // 1s additional
                    do {
                        try AlarmManager.shared.cancel(id: backupSystemID)
                        SmartWakeDebugLog.log("BACKUP ALARM cancel: stop fallback SUCCEEDED id=\(backupSystemID.uuidString)")
                        cancelled = true
                    } catch {
                        let nsError2 = error as NSError
                        SmartWakeDebugLog.log("BACKUP ALARM cancel: stop fallback FAILED id=\(backupSystemID.uuidString): domain=\(nsError2.domain) code=\(nsError2.code) description=\(error.localizedDescription)")
                    }
                } else if attempt < 3 {
                    // Wait before next attempt
                    try? await Task.sleep(nanoseconds: UInt64(delays[attempt - 1] * 1_000_000_000))
                }
            }
        }
        
        // Verify against alarm list - read the REAL current list and state from AlarmKit
        let kitAlarms = (try? AlarmManager.shared.alarms) ?? []
        let stillPresent = kitAlarms.contains { $0.id == backupSystemID }
        let stillPresentState = kitAlarms.first { $0.id == backupSystemID }?.state ?? .scheduled
        SmartWakeDebugLog.log("BACKUP ALARM cancel VERIFY: id=\(backupSystemID.uuidString) stillPresent=\(stillPresent ? "yes" : "no") state=\(stillPresentState)")
        if stillPresent {
            SmartWakeDebugLog.log("BACKUP ALARM cancel WARNING: still present after retries id=\(backupSystemID.uuidString)")
        }
        
        // Also cancel any alerting alarms
        for kitAlarm in kitAlarms where kitAlarm.state == .alerting {
            try? AlarmManager.shared.cancel(id: kitAlarm.id)
            SmartWakeDebugLog.log("SILENCE: cancelled alerting alarm \(kitAlarm.id.uuidString)")
        }
    }

    /// Schedule a precise wake at the exact fire time
    private func scheduleTransitionWake(
        for occurrence: AlarmOccurrence,
        snapshot: AlarmStoreSnapshot,
        engine: AlarmEngine
    ) {
        let occurrenceKey = occurrence.occurrenceKey
        let fireDate = occurrence.effectiveDate
        let now = Date()
        let timeUntilFire = fireDate.timeIntervalSince(now)
        
        guard timeUntilFire > 0 else { return }
        
        Task { @MainActor in
            // Sleep until the exact fire time
            do {
                try await Task.sleep(nanoseconds: UInt64(timeUntilFire * 1_000_000_000))
            } catch {
                os_log(.error, log: log, "Transition wake sleep cancelled: %{public}s", error.localizedDescription)
                return
            }
            
            // Verify it's still the right time (Â±5s tolerance)
            let actualNow = Date()
            let tolerance: TimeInterval = 5.0
            if abs(actualNow.timeIntervalSince(fireDate)) > tolerance {
                os_log(.info, log: log, "Missed fire window for %{public}s (diff: %{public}.1fs)",
                       occurrenceKey, actualNow.timeIntervalSince(fireDate))
                SmartWakeDebugLog.log("TRANSITION WAKE MISSED WINDOW for \(occurrenceKey) (diff \(Int(actualNow.timeIntervalSince(fireDate)))s)")
                return
            }
            
            // WAKE DUPLICATE GUARD: one wake run per alarm+occurrence (two alarms may share a minute)
            // Key format: "alarmID|effectiveDate_timestamp" to uniquely identify each fire time
            let effectiveTimestamp = Int(occurrence.effectiveDate.timeIntervalSince1970)
            let wakeKey = "\(occurrence.alarmID.uuidString)|\(effectiveTimestamp)"
            if firedTransitionWakes.contains(wakeKey) {
                os_log(.info, log: log, "WAKE DUPLICATE ignored for %{public}s", wakeKey)
                SmartWakeDebugLog.log("WAKE DUPLICATE ignored for \(wakeKey)")
                return
            }
            firedTransitionWakes.insert(wakeKey)
            
            os_log(.info, log: log, "TRANSITION WAKE: Firing for occurrence %{public}s at %{public}s", 
                   occurrenceKey, actualNow.formatted(date: .omitted, time: .standard))
            SmartWakeDebugLog.log("TRANSITION WAKE fired for \(occurrenceKey)")
            SmartWakeDebugLog.log("WAKE STATE: loopRunning=\(isRunning) silentPlayerPlaying=\(player?.isPlaying == true)")
            
            // Find the alarm for this occurrence
            guard let alarm = engine.alarm(id: occurrence.alarmID) else {
                os_log(.error, log: log, "Alarm not found for occurrence %{public}s", occurrenceKey)
                SmartWakeDebugLog.log("TAKEOVER ABORT: alarm record not found for \(occurrenceKey)")
                return
            }
            
            // Resolve the sound for this occurrence using the same logic as scheduling
            do {
                let (soundToUse, _) = try resolveSoundForOccurrence(alarm: alarm, occurrence: occurrence, engine: engine)
                
                // Determine if it's a playlist (random/precomposedPlaylist) or single imported sound
                if isPlaylistSound(soundToUse) {
                    // PHASE 7: Playlist-first with delayed backup alarm
                    // Start playlist immediately (silent loop already running)
                    // The backup alarm is scheduled by AlarmCoordinator as a -BACKUP occurrence
                    SmartWakeDebugLog.log("PLAYLIST-FIRST: starting playlist for \(occurrenceKey)")

                    // Build the -BACKUP occurrence for cancel (same shape as AlarmCoordinator)
                    let backupOccurrenceForCancel = AlarmOccurrence(
                        alarmID: alarm.id,
                        occurrenceKey: "\(occurrenceKey)-BACKUP",
                        baseDate: occurrence.baseDate,
                        effectiveDate: occurrence.effectiveDate.addingTimeInterval(30),
                        isAdjusted: false
                    )

                    if AlarmPlaybackService.shared.isPlaying {
                        // TAKEOVER SHARED: another same-minute alarm already owns playback.
                        // Keep its playlist running; drop ONLY our own backup alarms.
                        SmartWakeDebugLog.log("TAKEOVER SHARED: playback owner active; cancelling backups for \(occurrenceKey)")
                        await cancelScheduledAlarms(
                            forAlarmID: alarm.id,
                            backupOccurrence: backupOccurrenceForCancel,
                            label: alarm.label.isEmpty ? "Alarm" : alarm.label,
                            sound: soundToUse,
                            loudness: alarm.loudness,
                            selectionHash: AlarmCoordinator.backupFloorSelectionHash(for: soundToUse, occurrenceKey: occurrenceKey)
                        )
                        return
                    }

                    if case .precomposedPlaylist(let resolvedPlaylistID, _) = soundToUse {
                        os_log(.info, log: log, "PLAYLIST-FIRST: starting playlist %{public}s", resolvedPlaylistID.uuidString)
                        SmartWakeDebugLog.log("PLAYLIST-FIRST: starting in-app playlist playback (\(resolvedPlaylistID.uuidString))")
                        AlarmPlaybackService.shared.start(
                            playlistID: resolvedPlaylistID,
                            loudness: alarm.loudness,
                            alarm: alarm,
                            occurrence: occurrence
                        )
                    }
                    
                    // Wait up to 1s for playback to actually start
                    var playbackStarted = false
                    for attempt in 0..<10 {
                        try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
                        if AlarmPlaybackService.shared.isPlaying {
                            playbackStarted = true
                            break
                        }
                    }
                    
                    if playbackStarted {
                        SmartWakeDebugLog.log("PLAYLIST-FIRST SUCCESS: playback confirmed, cancelling backup alarm")
                        // Cancel the backup alarm using its SystemScheduleID (same as AlarmCoordinator creates)
                        let backupOccurrenceKey = "\(occurrenceKey)-BACKUP"
                        let backupOccurrence = AlarmOccurrence(
                            alarmID: alarm.id,
                            occurrenceKey: backupOccurrenceKey,
                            baseDate: occurrence.baseDate,
                            effectiveDate: occurrence.effectiveDate.addingTimeInterval(30),
                            isAdjusted: false
                        )
                        await cancelScheduledAlarms(
                            forAlarmID: alarm.id,
                            backupOccurrence: backupOccurrenceForCancel,
                            label: alarm.label.isEmpty ? "Alarm" : alarm.label,
                            sound: soundToUse,
                            loudness: alarm.loudness,
                            selectionHash: AlarmCoordinator.backupFloorSelectionHash(for: soundToUse, occurrenceKey: occurrenceKey)
                        )
                        
                        // Promote to primary session for lock screen controls (if not foreground)
                        AlarmPlaybackService.shared.promoteToPrimarySessionIfNeeded()
                        stopSilentPlayerOnly(reason: "playlist-first takeover completed for \(occurrenceKey)")
                        SmartWakeDebugLog.log("PLAYLIST-FIRST complete for \(occurrenceKey); silent player stopped")
                    } else {
                        // ATTEMPT A FAILED - check if it's an empty playlist or playback failure
                        // In either case, do NOT cancel any AlarmKit alarm that is alerting.
                        // Leave the backup alarm ringing. If no backup is alerting or scheduled, play default sound.
                        let isEmptyPlaylist: Bool
                        if case .precomposedPlaylist(let playlistID, _) = soundToUse {
                            isEmptyPlaylist = (try? SoundLibrary.shared.playlist(for: playlistID)).map { $0.selectedSoundIDs.isEmpty } ?? false
                        } else if case .random(let playlistID) = soundToUse {
                            isEmptyPlaylist = (try? SoundLibrary.shared.playlist(for: playlistID)).map { $0.selectedSoundIDs.isEmpty } ?? false
                        } else {
                            isEmptyPlaylist = false
                        }
                        
                        if isEmptyPlaylist {
                            SmartWakeDebugLog.log("TAKEOVER FALLBACK reason=emptyPlaylist action=backupLeftRinging")
                        } else {
                            SmartWakeDebugLog.log("TAKEOVER FALLBACK reason=playFailed action=backupLeftRinging")
                        }
                        
                        // Check if there's a backup alarm alerting or scheduled
                        let kitAlarms = (try? AlarmManager.shared.alarms) ?? []
                        let backupAlarmAlerting = kitAlarms.contains { $0.state == .alerting && 
                            ($0.id.uuidString.contains("-BACKUP") || $0.id.uuidString.contains("|backup")) }
                        let backupAlarmScheduled = kitAlarms.contains { $0.state == .scheduled && 
                            ($0.id.uuidString.contains("-BACKUP") || $0.id.uuidString.contains("|backup")) }
                        
                        if backupAlarmAlerting || backupAlarmScheduled {
                            SmartWakeDebugLog.log("TAKEOVER FALLBACK: backup alarm present (alerting=\(backupAlarmAlerting) scheduled=\(backupAlarmScheduled)), leaving it ringing")
                        } else {
                            SmartWakeDebugLog.log("TAKEOVER FALLBACK: no backup alarm, playing default sound in-app")
                            // Play default alarm sound in-app (no playlist involved)
                            AlarmPlaybackService.shared.startDefaultSound(
                                alarm: alarm,
                                occurrence: occurrence
                            )
                        }
                        
                        // Remove from isArmedForOccurrence so we can retry
                        let armingKey = makeArmingKey(alarmID: alarm.id, occurrenceKey: occurrenceKey, effectiveDate: occurrence.effectiveDate)
                        armedOccurrences.remove(armingKey)
                        
                        // DO NOT go to RETRY-B which cancels alerting alarms
                        // The backup alarm will ring, or default sound plays
                        return
                    }
                    
                    // Re-arm check: if there's another alarm coming up, restart the silent loop
                    Task {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        await checkAndArmUpcomingAlarms()
                        SmartWakeDebugLog.log("RE-ARM scheduled after takeover completion")
                    }
                } else {
                    os_log(.info, log: log, "Sound type %{public}s - AlarmKit handles playback", String(describing: soundToUse))
                    SmartWakeDebugLog.log("TAKEOVER skipped: non-playlist sound (AlarmKit plays it): \(String(describing: soundToUse))")
                }
                
            } catch {
                os_log(.error, log: log, "Failed to resolve sound for occurrence: %{public}s", error.localizedDescription)
            }
        }
    }

    private func isPlaylistSound(_ sound: AlarmSound) -> Bool {
        switch sound {
        case .precomposedPlaylist: return true
        case .random: return true
        default: return false
        }
    }
    
    static func isPlaylistSound(_ sound: AlarmSound) -> Bool {
        switch sound {
        case .precomposedPlaylist: return true
        case .random: return true
        default: return false
        }
    }
    
    /// Start observing native AlarmKit alarm for Stop/Snooze detection (NATIVE-FIRST path)
    /// State machine: (previous, current) -> action
    /// - .scheduled -> ignore
    /// - .alerting -> log once
    /// - .alerting -> .gone (Stop): wait 300ms, ensure mixable session, start in-app playback
    /// - .alerting -> .countdown (Snooze): log, do nothing (AlarmKit re-rings)
    /// - .alerting -> .paused -> ignore
    /// - .countdown -> ignore
    private func startNativeAlarmObservation(alarm: AlarmRecord, occurrence: AlarmOccurrence) {
        let alarmKitID = SystemScheduleID.make(
            for: occurrence,
            label: alarm.label.isEmpty ? "Alarm" : alarm.label,
            sound: alarm.sound,
            loudness: alarm.loudness
        )
        
        var previousState: Alarm.State? = nil
        var hasLoggedAlerting = false
        var stopHandled = false
        
        Task { @MainActor in
            for await alarms in AlarmManager.shared.alarmUpdates {
                guard let nativeAlarm = alarms.first(where: { $0.id == alarmKitID }) else {
                    // Native alarm gone - could be Stop
                    if let prev = previousState, prev == .alerting && !stopHandled {
                        SmartWakeDebugLog.log("NATIVE STOP detected for \(occurrence.occurrenceKey)")
                        stopHandled = true
                        
                        // Wait 300ms then start in-app playback
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        
                        // Ensure mixable audio session (as retry-B does)
                        do {
                            try AlarmPlaybackService.shared.ensureAudioSessionActive()
                            
                            // Start in-app playback for this alarm's playlist
                            if case .precomposedPlaylist(let resolvedPlaylistID, _) = alarm.sound {
                                AlarmPlaybackService.shared.start(
                                    playlistID: resolvedPlaylistID,
                                    loudness: alarm.loudness,
                                    alarm: alarm,
                                    occurrence: occurrence
                                )
                            }
                            
                            // Wait up to 1s for playback to start
                            var playbackStarted = false
                            for attempt in 0..<10 {
                                try? await Task.sleep(nanoseconds: 100_000_000)
                                if AlarmPlaybackService.shared.isPlaying {
                                    playbackStarted = true
                                    break
                                }
                            }
                            
                            if playbackStarted {
                                SmartWakeDebugLog.log("CONTINUE-AFTER-STOP SUCCESS for \(occurrence.occurrenceKey)")
                                // Publish lock-screen controls (existing code)
                                AlarmPlaybackService.shared.setupStopNotification(alarm: alarm, occurrence: occurrence)
                                // Note: we don't stop silent player here - it's already running
                                // Ensure Smart Wake re-arms
                                Task {
                                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                                    await checkAndArmUpcomingAlarms()
                                    SmartWakeDebugLog.log("REARM after native stop")
                                }
                            } else {
                                // Retry up to 3 times at 250ms
                                for retry in 1...3 {
                                    try? await Task.sleep(nanoseconds: 250_000_000)
                                    if AlarmPlaybackService.shared.isPlaying {
                                        SmartWakeDebugLog.log("CONTINUE-AFTER-STOP SUCCESS (retry \(retry)) for \(occurrence.occurrenceKey)")
                                        AlarmPlaybackService.shared.setupStopNotification(alarm: alarm, occurrence: occurrence)
                                        break
                                    }
                                }
                                SmartWakeDebugLog.log("CONTINUE-AFTER-STOP FAILED for \(occurrence.occurrenceKey)")
                            }
                        } catch {
                            SmartWakeDebugLog.log("CONTINUE-AFTER-STOP FAILED code=\((error as NSError).code) for \(occurrence.occurrenceKey)")
                        }
                    }
                    return
                }
                
                let currentState = nativeAlarm.state
                
                // Only log alerting once
                if currentState == .alerting && !hasLoggedAlerting {
                    SmartWakeDebugLog.log("NATIVE alarm alerting: \(alarmKitID.uuidString.prefix(8))")
                    hasLoggedAlerting = true
                }
                
                // Detect Snooze
                if previousState == .alerting && currentState == .countdown {
                    SmartWakeDebugLog.log("NATIVE SNOOZE for \(occurrence.occurrenceKey)")
                    // AlarmKit handles re-ring, do nothing
                    // Ensure Smart Wake re-arms
                    Task {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        await checkAndArmUpcomingAlarms()
                        SmartWakeDebugLog.log("REARM after native snooze")
                    }
                    return
                }
                
                previousState = currentState
                
                // Ignore .scheduled, .paused, .countdown (unless from alerting)
            }
        }
    }

    /// Ask AlarmKit to cancel the alerting alarm(s) so the system sound stops.
    /// Managed alarms are scheduled under SystemScheduleID identities (not the
    /// record id), so any alerting alarm at the transition moment is ours.
    /// Waits briefly for the alarm to actually enter .alerting first: if this
    /// wake-up fires a moment before AlarmKit starts ringing, starting playback
    /// immediately would produce double audio once the system sound kicks in.
    /// Returns false when nothing is alerting (no takeover should happen) or
    /// when a cancel call throws.
    private func silenceAlarmKitAlarm(for alarm: AlarmRecord) async -> Bool {
        var alerting: [Alarm] = []
        do {
            // Poll up to ~3s for the alarm to reach .alerting
            for attempt in 0..<10 {
                alerting = try AlarmManager.shared.alarms.filter { $0.state == .alerting }
                if !alerting.isEmpty { break }
                if attempt < 9 { try? await Task.sleep(nanoseconds: 300_000_000) }
            }
        } catch {
            os_log(.error, log: log, "Failed to inspect AlarmKit alarms: %{public}s", error.localizedDescription)
            SmartWakeDebugLog.log("SILENCE: AlarmKit access threw: \(error.localizedDescription)")
            return false
        }
        guard !alerting.isEmpty else {
            os_log(.info, log: log, "No alerting AlarmKit alarm appeared within 3s; skipping takeover")
            SmartWakeDebugLog.log("SILENCE: no .alerting alarm found within 3s of wake â€” takeover skipped (system sound may start later)")
            return false
        }
        var allCancelled = true
        for kitAlarm in alerting {
            do {
                // cancel() is the API proven in this codebase (all reconcile
                // paths); on an alerting alarm it removes it and silences the
                // sound. AlarmManager.stop(id:) is documented but unverified
                // here â€” only switch if cancel fails on device.
                try AlarmManager.shared.cancel(id: kitAlarm.id)
                SmartWakeDebugLog.log("SILENCE: cancelled alerting alarm \(kitAlarm.id.uuidString)")
            } catch {
                allCancelled = false
                SmartWakeDebugLog.log("SILENCE: cancel FAILED for \(kitAlarm.id.uuidString): \(error.localizedDescription)")
                os_log(.error, log: log, "cancel(id:%{public}s) failed: %{public}s", kitAlarm.id.uuidString, error.localizedDescription)
            }
        }
        os_log(.info, log: log, "Cancel requested for %d alerting AlarmKit alarm(s), allCancelled=%{public}d", alerting.count, allCancelled ? 1 : 0)
        return allCancelled
    }
    
    /// Resolve sound for occurrence (mirrors AlarmCoordinator logic)
    private func resolveSoundForOccurrence(alarm: AlarmRecord, occurrence: AlarmOccurrence, engine: AlarmEngine) throws -> (AlarmSound, AlarmOccurrenceOverride?) {
        switch alarm.sound {
        case .systemDefault:
            return (.systemDefault, nil)
        case .builtIn(let name):
            return (.builtIn(name), nil)
        case .imported(let id):
            return (.imported(id), nil)
        case .random(let playlistID):
            // Check if we already have a precomposed playlist for this occurrence
            if let override = alarm.overrides[occurrence.occurrenceKey],
               let selectedSoundID = override.randomSoundID {
                // Verify the sound still exists in the playlist
                if let playlist = try? SoundLibrary.shared.playlist(for: playlistID),
                   playlist.soundIDs.contains(selectedSoundID) {
                    // Check if precomposed playlist exists for this loudness
                    let precomposedSound = AlarmSound.precomposedPlaylist(playlistID, alarm.loudness)
                    return (precomposedSound, nil)
                }
            }

            // Need to select a new random song (but we'll use precomposed playlist)
            // Avoid immediately repeating the previous precomposed playlist if multiple available
            var _previousPlaylistID: UUID?
            // Find the previous occurrence's selected playlist
            let earlierOccurrences = engine.desiredOccurrences(now: Date().addingTimeInterval(-86400 * 7))
                .filter { $0.alarmID == alarm.id && $0.effectiveDate < occurrence.effectiveDate }
                .sorted { $0.effectiveDate > $1.effectiveDate }
            if let prevOccurrence = earlierOccurrences.first,
               let prevOverride = alarm.overrides[prevOccurrence.occurrenceKey],
               let prevSoundID = prevOverride.randomSoundID {
                // The previousSoundID was a playlist ID for precomposed
                _previousPlaylistID = prevSoundID
            }
            
            let precomposedSound = AlarmSound.precomposedPlaylist(playlistID, alarm.loudness)
            let newOverride = AlarmOccurrenceOverride(
                offsetMinutes: nil,
                customDate: nil,
                isSkipped: false,
                randomSoundID: playlistID
            )
            return (precomposedSound, newOverride)
        case .precomposedPlaylist:
            return (alarm.sound, nil)
        }
    }
    
    // MARK: - Silent Loop Run Time Logging
    
    private func logSilentLoopRunTime(reason: String, startTime: Date) {
        let elapsed = Date().timeIntervalSince(startTime)
        let hours = Int(elapsed) / 3600
        let minutes = (Int(elapsed) % 3600) / 60
        let seconds = Int(elapsed) % 60
        
        let timeString: String
        if hours > 0 {
            timeString = "\(hours)h \(minutes)m \(seconds)s"
        } else if minutes > 0 {
            timeString = "\(minutes)m \(seconds)s"
        } else {
            timeString = "\(seconds)s"
        }
        
        os_log(.info, log: log, "SILENT LOOP ran %{public}s (%{public}s)", timeString, reason)
        SmartWakeDebugLog.log("SILENT LOOP ran \(timeString) (\(reason))")
        
        // Accumulate per-day total
        let dateKey = dateFormatter.string(from: startTime)
        var dailyTotals = UserDefaults.standard.dictionary(forKey: silentLoopSecondsByDayKey) as? [String: Double] ?? [:]
        dailyTotals[dateKey, default: 0] += elapsed
        UserDefaults.standard.set(dailyTotals, forKey: silentLoopSecondsByDayKey)
        
        // Check if we crossed into a new day
        let todayKey = dateFormatter.string(from: Date())
        if dateKey != todayKey {
            // Day boundary crossed - log the daily total for the previous day
            logDailyTotal(for: dateKey, total: dailyTotals[dateKey] ?? 0)
        }
    }
    
    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone.current
        return formatter
    }()
    
    private func logDailyTotal(for dateKey: String, total: Double) {
        let hours = Int(total) / 3600
        let minutes = (Int(total) % 3600) / 60
        let timeString = hours > 0 ? "\(hours)h \(minutes)m" : "\(minutes)m"
        os_log(.info, log: log, "SILENT LOOP DAILY TOTAL: %{public}s = %{public}s", dateKey, timeString)
        SmartWakeDebugLog.log("SILENT LOOP DAILY TOTAL: \(dateKey) = \(timeString)")
    }
    
    /// Call at app launch to log the previous day's total
    func logPreviousDayTotal() {
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date()
        let yesterdayKey = dateFormatter.string(from: yesterday)
        let dailyTotals = UserDefaults.standard.dictionary(forKey: silentLoopSecondsByDayKey) as? [String: Double] ?? [:]
        if let total = dailyTotals[yesterdayKey], total > 0 {
            logDailyTotal(for: yesterdayKey, total: total)
        }
    }
    
    /// Get the total alerting time for a specific date (for Diagnostics)
    func getAlertingSeconds(for dateKey: String? = nil) -> Double {
        let key = dateKey ?? dateFormatter.string(from: Date())
        let daily = UserDefaults.standard.dictionary(forKey: alertingSecondsKey) as? [String: Double] ?? [:]
        return daily[key] ?? 0
    }
    
    /// Get today's alerting seconds so far (including current alerting session if active)
    func getCurrentAlertingSeconds() -> Double {
        var total = getAlertingSeconds()
        if let startTime = alertingStartTime {
            total += Date().timeIntervalSince(startTime)
        }
        return total
    }
}
