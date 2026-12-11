import SwiftUI
import AlarmKit
import AlarmClockShared
import UniformTypeIdentifiers
import os.log

struct DiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    let coordinator: AlarmCoordinator
    @AppStorage(SmartWakeDebugLog.verboseLoggingDefaultsKey, store: SmartWakeDebugLog.verboseLoggingDefaults)
    private var verboseLoggingEnabled = false
    
    @State private var logLines: [String] = []
    @State private var isLoading = false
    @State private var cacheProcessedCount = 0
    @State private var cacheProcessedMB: Double = 0
    @State private var cacheSoundsCount = 0
    @State private var cacheSoundsMB: Double = 0
    // Imported sounds stats
    @State private var importedSoundsCount = 0
    @State private var importedSoundsMB: Double = 0
    @State private var linkedSoundsCount = 0
    @State private var copiedSoundsCount = 0
    @State private var copiedSoundsMB: Double = 0
    @State private var orphanedFiles: [AudioProcessingService.OrphanedFile] = []
    @State private var armedFileNames: [String] = []
    @State private var lastPruneDate: Date? = nil
    @State private var lastPruneFreedMB: Double = 0
    @State private var showUTCNotice = true
    @State private var buildFingerprint: String? = nil
    @State private var armedRecords: [AlarmCoordinator.ArmedAlarmRecord] = []
    @State private var alertingTimeSeconds: Double = 0
    
    @State private var copySection: LogCopySection = .everything
    
    private enum LogCopySection: String, CaseIterable, Identifiable {
        case everything = "Everything"
        case last100 = "Last 100 lines"
        case alarms = "Alarms only"
        case smartWake = "Smart Wake only"
        case widget = "Widget only"
        case sounds = "Sounds / stitch only"
        case errors = "Errors & warnings"
        var id: String { rawValue }
    }
    
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                verboseLoggingSection

                Divider()

                // 0. Build Fingerprint (always at top)
                buildFingerprintSection
                
                Divider()
                
                // 0b. CAF format experiment
                cafExperimentSection
                
                Divider()
                
                // 0c. Alarm sound cache
                alarmSoundCacheSection
                
                Divider()
                
                // 0d. Armed right now
                armedRightNowSection
                
                Divider()
                
                // 1. Last Alarm Result
                lastAlarmResultSection
                
                Divider()
                
                // 2. Next Alarm Time
                nextAlarmTimeSection
                
                Divider()
                
                // 3. Loop Alive/Dead
                loopStatusSection
                
                Divider()
                
                // 4. AlarmKit alerting time proxy
                alarmKitAlertingTimeSection
                
                Divider()
                
                // 4. Last ~20 useful log lines
                logSection
            }
            .padding()
        }
        .navigationTitle("Diagnostics")
        .safeAreaInset(edge: .bottom) {
            BottomActionsBar(
                leadingActions: [
                    .icon("Copy", systemImage: "doc.on.doc") {
                        copyFilteredLog()
                    }
                    .menu(AnyView(
                        Group {
                            ForEach(LogCopySection.allCases) { section in
                                Button(section.rawValue) {
                                    copySection = section
                                    copyFilteredLog()
                                }
                            }
                        }
                    )),
                    .icon("Clear", systemImage: "trash", destructive: true) { clearLog() },
                    .icon("Refresh", systemImage: "arrow.clockwise") { loadLog() }
                ],
                trailingActions: [
                    .icon("Done", systemImage: "checkmark") { dismiss() }
                ]
            )
        }
        .onAppear {
            loadLog()
            loadBuildFingerprint()
            loadCacheStats()
        }
        .dynamicTypeSize(ThemeManager.shared.interfaceTextSize)
        .edgeSwipeToClose()
    }
    
    // MARK: - Section 0: Build Fingerprint
    private var buildFingerprintSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Build Fingerprint")
                .font(.subheadline.weight(.semibold))
            
            if let fingerprint = buildFingerprint {
                Text(fingerprint)
                    .font(.caption.monospaced())
                    .foregroundStyle(ThemeManager.shared.colors.primaryText)
            } else {
                Text("Build fingerprint not found in log")
                    .font(.caption.monospaced())
                    .foregroundStyle(ThemeManager.shared.colors.secondaryText)
            }
        }
    }
    
    // MARK: - Section 0b: CAF format experiment
    private var cafExperimentSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("CAF Format Experiment")
                .font(.subheadline.weight(.semibold))
            Text("Renders the current 60s floor stitch a second time as compressed CAF (IMA4), logs both byte sizes, and schedules a one-shot test alarm 15 s out using the CAF. If it rings with your playlist audio, AlarmKit accepts compressed files; if it rings with the stock system sound, it refused the CAF.")
                .font(.caption)
                .foregroundStyle(ThemeManager.shared.colors.secondaryText)
            Button("Test CAF floor sound") {
                Task { await AlarmCoordinator.sharedInstance?.scheduleCAFTestAlarm() }
            }
        }
    }
    
    // MARK: - Section 0c: Alarm sound cache
    private var alarmSoundCacheSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Alarm Sound Cache")
                .font(.subheadline.weight(.semibold))
            
            // Stitched files (playlist cache)
            Text("Stitched playlist files:")
                .font(.caption.weight(.semibold))
            Text("Library/ProcessedSounds: \(cacheProcessedCount) files (\(String(format: "%.1f", cacheProcessedMB)) MB)")
                .font(.caption.monospaced())
            Text("Library/Sounds (playlist_): \(cacheSoundsCount) files (\(String(format: "%.1f", cacheSoundsMB)) MB)")
                .font(.caption.monospaced())
            
            Divider()
            
            // Imported sounds
            Text("Imported sound files (Library/Sounds):")
                .font(.caption.weight(.semibold))
            Text("Total: \(importedSoundsCount) files (\(String(format: "%.1f", importedSoundsMB)) MB)")
                .font(.caption.monospaced())
            Text("Linked files: \(linkedSoundsCount) (0 MB, stored on phone)")
                .font(.caption.monospaced())
            Text("Copied files: \(copiedSoundsCount) (\(String(format: "%.1f", copiedSoundsMB)) MB)")
                .font(.caption.monospaced())
            
            // Orphaned files
            if !orphanedFiles.isEmpty {
                Text("Orphaned files (no library entry):")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                ForEach(orphanedFiles, id: \.fileName) { orphan in
                    Text("\(orphan.fileName) — \(String(format: "%.1f", Double(orphan.sizeBytes) / 1_048_576.0)) MB")
                        .font(.caption2.monospaced())
                        .foregroundStyle(ThemeManager.shared.colors.primaryText)
                        .lineLimit(2)
                }
            }
            
            if let lastPruneDate {
                Text("Last cleanup: \(lastPruneDate.formatted(date: .abbreviated, time: .shortened)) (freed \(String(format: "%.1f", lastPruneFreedMB)) MB)")
                    .font(.caption.monospaced())
            } else {
                Text("Last cleanup: never")
                    .font(.caption.monospaced())
                    .foregroundStyle(ThemeManager.shared.colors.secondaryText)
            }
            
            HStack {
                Button("Clear unused files") {
                    AlarmCoordinator.sharedInstance?.pruneStitchCacheNow()
                    loadCacheStats()
                }
                
                if !orphanedFiles.isEmpty {
                    Button("Clean orphaned sound files") {
                        let _ = AudioProcessingService.shared.cleanOrphanedSoundFiles()
                        loadCacheStats()
                    }
                    .foregroundStyle(.red)
                }
            }
        }
    }
    
    private func loadCacheStats() {
        let stats = AudioProcessingService.shared.stitchCacheStats()
        cacheProcessedCount = stats.processed.fileCount
        cacheProcessedMB = Double(stats.processed.totalBytes) / 1_048_576.0
        cacheSoundsCount = stats.sounds.fileCount
        cacheSoundsMB = Double(stats.sounds.totalBytes) / 1_048_576.0
        
        // Load imported sounds stats including orphaned files
        let importedStats = AudioProcessingService.shared.importedSoundsStats()
        importedSoundsCount = importedStats.fileCount
        importedSoundsMB = Double(importedStats.totalBytes) / 1_048_576.0
        orphanedFiles = importedStats.orphanedFiles
        
        // Calculate linked vs copied sounds stats
        let linkedSounds = SoundLibrary.shared.importedSounds.filter { $0.isLinked }
        let copiedSounds = SoundLibrary.shared.importedSounds.filter { !$0.isLinked }
        linkedSoundsCount = linkedSounds.count
        copiedSoundsCount = copiedSounds.count
        
        // Calculate size of copied sounds only
        var copiedTotalBytes: Int64 = 0
        if let soundsDir = SoundLibrary.shared.soundsDirectory {
            for sound in copiedSounds {
                if let url = sound.localURL(soundsDirectory: soundsDir),
                   let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                   let size = attrs[.size] as? Int64 {
                    copiedTotalBytes += size
                }
            }
        }
        copiedSoundsMB = Double(copiedTotalBytes) / 1_048_576.0
        
        armedFileNames = AlarmCoordinator.sharedInstance?.lastArmedSoundFileNames.sorted() ?? []
        lastPruneDate = AlarmCoordinator.sharedInstance?.lastStitchPruneDate
        lastPruneFreedMB = Double(AlarmCoordinator.sharedInstance?.lastStitchPruneFreedBytes ?? 0) / 1_048_576.0
        loadArmedRecords()
    }
    
    private func loadArmedRecords() {
        armedRecords = AlarmCoordinator.sharedInstance?.lastArmedRecords ?? []
    }
    
    // MARK: - Section 0d: Armed right now
    private var armedRightNowSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Armed Right Now")
                .font(.subheadline.weight(.semibold))
            
            if armedRecords.isEmpty {
                Text("No alarms currently armed")
                    .font(.caption.monospaced())
                    .foregroundStyle(ThemeManager.shared.colors.secondaryText)
            } else {
                ForEach(armedRecords, id: \.alarmID) { record in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(record.kind.uppercased())
                                .font(.caption2.monospaced())
                                .foregroundStyle(record.kind == "primary" ? .green : .orange)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color(.systemGray5))
                                .cornerRadius(3)
                            Text(record.soundFileName)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                            Spacer()
                            Text(record.format)
                                .font(.caption2.monospaced())
                                .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                            if record.isCapped {
                                Text("CAPPED")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 3)
                                    .padding(.vertical, 1)
                                    .background(Color.orange.opacity(0.2))
                                    .cornerRadius(3)
                            }
                        }
                        Text("Fire: \(record.effectiveDate.formatted(date: .abbreviated, time: .standard))  Duration: \(String(format: "%.1f", record.duration))s  Bytes: \(record.bytes)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                        if record.firedAt != nil {
                            Text("FIRED at \(record.firedAt!.formatted(date: .abbreviated, time: .standard))")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.red)
                        } else if record.reArmedAt != nil {
                            Text("Re-armed at \(record.reArmedAt!.formatted(date: .abbreviated, time: .standard))")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.blue)
                        } else if record.skipped {
                            Text("SKIPPED")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.orange)
                        } else {
                            Text("Armed at \(record.armedAt.formatted(date: .abbreviated, time: .standard))")
                                .font(.caption2.monospaced())
                                .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                        }
                    }
                    .padding(.vertical, 4)
                    Divider()
                }
            }
        }
    }
    
    // MARK: - Section 1: Last Alarm Result
    private var lastAlarmResultSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Last Alarm Result")
                .font(.subheadline.weight(.semibold))
            
            // Get last playback event from coordinator
            if let lastEvent = coordinator.playlistDiagnostics.playbackHistory.last {
                VStack(alignment: .leading, spacing: 4) {
                    Text(lastEvent.eventType)
                        .font(.caption.monospaced())
                        .foregroundStyle(lastEvent.eventType.contains("FAILED") || lastEvent.eventType.contains("ERROR") ? .red : .green)
                    if let details = lastEvent.details {
                        Text(details)
                            .font(.caption.monospaced())
                            .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                    }
                    Text("At: \(lastEvent.timestamp.formatted(date: .abbreviated, time: .standard))")
                        .font(.caption2)
                        .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                }
            } else {
                Text("No alarm events recorded yet")
                    .font(.caption.monospaced())
                    .foregroundStyle(ThemeManager.shared.colors.secondaryText)
            }
        }
    }
    
    // MARK: - Section 2: Next Alarm Time
    private var nextAlarmTimeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Next Alarm Time")
                .font(.subheadline.weight(.semibold))
            
            if let next = coordinator.nextOccurrence,
               let alarm = coordinator.alarms.first(where: { $0.id == next.alarmID }) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Label: \(alarm.label.isEmpty ? "Alarm" : alarm.label)")
                    Text("ID: \(alarm.id.uuidString.prefix(8))")
                    Text("Sound: \(alarm.sound.appDisplayName)")
                    Text("Next Fire: \(next.effectiveDate.formatted(date: .complete, time: .standard))")
                    Text("Adjusted: \(next.isAdjusted ? "Yes" : "No")")
                    if next.isAdjusted {
                        let minutes = Int(next.effectiveDate.timeIntervalSince(next.baseDate) / 60)
                        Text("Adjustment: \(minutes > 0 ? "+" : "")\(minutes) min")
                    }
                }
                .font(.caption.monospaced())
            } else {
                Text("No upcoming alarm scheduled")
                    .font(.caption.monospaced())
                    .foregroundStyle(ThemeManager.shared.colors.secondaryText)
            }
        }
    }
    
    // MARK: - Section 3: Loop Alive/Dead
    private var loopStatusSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Smart Wake Loop Status")
                .font(.subheadline.weight(.semibold))
            
            let status = SmartWakeService.shared.isRunning ? "ALIVE — silent loop running" : "DEAD — no silent loop"
            let color = SmartWakeService.shared.isRunning ? Color.green : Color.red
            
            Text(status)
                .font(.caption.monospaced())
                .foregroundStyle(color)
            
            Text("Status tick: \(SmartWakeService.shared.statusTextPublished)")
                .font(.caption2)
                .foregroundStyle(ThemeManager.shared.colors.secondaryText)
        }
    }
    
    // MARK: - Section 4: AlarmKit alerting time proxy
    private var alarmKitAlertingTimeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("AlarmKit Alerting Time (proxy)")
                .font(.subheadline.weight(.semibold))
            
            // Today's total (including current session if active)
            let todayTotal = SmartWakeService.shared.getCurrentAlertingSeconds()
            let hours = Int(todayTotal) / 3600
            let minutes = (Int(todayTotal) % 3600) / 60
            let timeString = hours > 0 ? "\(hours)h \(minutes)m" : "\(minutes)m"
            
            Text("Today: \(timeString)")
                .font(.caption.monospaced())
                .foregroundStyle(ThemeManager.shared.colors.primaryText)
            
            Text("Time spent in AlarmKit alerting state (not battery). Derived from SCENE -> alerting transitions.")
                .font(.caption2)
                .foregroundStyle(ThemeManager.shared.colors.secondaryText)
        }
    }
    
    // MARK: - Section 5: Log Lines
    private var logSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Smart Wake Log (last 200 lines)")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if showUTCNotice {
                    Text("Times shown in UTC (device is local)")
                        .font(.caption2)
                        .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                }
            }
            
            if isLoading {
                ProgressView("Loading...")
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding()
            } else if logLines.isEmpty {
                Text("No log entries yet")
                    .font(.caption.monospaced())
                    .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding()
            } else {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(logLines, id: \.self) { line in
                        Text(line)
                            .font(.system(.caption2, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color(.systemGray6))
                .cornerRadius(8)
            }
        }
    }
    
    // MARK: - Helpers
    private var verboseLoggingSection: some View {
        Toggle("Verbose logging", isOn: $verboseLoggingEnabled)
    }

    private func loadLog() {
        isLoading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let text = SmartWakeDebugLog.read() ?? ""
            let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
                .map(String.init)
                // Filter out noise: SESSION DUMP, play() FALSE, STATE DUMP, BACKUP: skipping, lines starting with "  id="
                .filter { line in
                    !line.contains("SESSION DUMP") &&
                    !line.contains("play() FALSE") &&
                    !line.contains("STATE DUMP") &&
                    !line.contains("BACKUP: skipping") &&
                    !line.hasPrefix("  id=")
                }
                .suffix(200)
                .map { line in
                    // Extract timestamp and convert to local time if it's ISO8601
                    if let timestampEnd = line.firstIndex(of: "]") {
                        let timestampStr = String(line[line.startIndex...timestampEnd])
                        if let date = ISO8601DateFormatter().date(from: String(timestampStr.dropFirst().dropLast())) {
                            let localFormatter = DateFormatter()
                            localFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
                            localFormatter.timeZone = TimeZone.current
                            let localStr = localFormatter.string(from: date)
                            return line.replacingOccurrences(of: timestampStr, with: "[\(localStr) LOCAL]")
                        }
                    }
                    return line
                }
            
            DispatchQueue.main.async {
                self.logLines = Array(lines)
                self.isLoading = false
            }
        }
    }
    
    private func clearLog() {
        SmartWakeDebugLog.clear()
        logLines.removeAll()
        loadLog()      // show the marker so it is obvious the clear took effect
    }
    
    private func copyFilteredLog() {
        let text = SmartWakeDebugLog.read() ?? ""
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { line in
                !line.contains("SESSION DUMP") &&
                !line.contains("play() FALSE") &&
                !line.contains("STATE DUMP") &&
                !line.contains("BACKUP: skipping") &&
                !line.hasPrefix("  id=")
            }
        
        // Apply section filter
        switch copySection {
        case .everything:
            lines = Array(lines.suffix(SmartWakeDebugLog.copyMaxLines))
        case .last100:
            lines = Array(lines.suffix(100))
        case .alarms:
            lines = lines.filter { line in
                line.contains("ALARM") || line.contains("DESIRED ALARM") || line.contains("ARM RECORD") || line.contains("RECONCILE") || line.contains("DESIRED ITEM")
            }
        case .smartWake:
            lines = lines.filter { line in
                line.contains("SILENT LOOP") || line.contains("FOREGROUND") || line.contains("SCENE") || line.contains("START") || line.contains("PLAYLIST-FIRST") || line.contains("WAKE") || line.contains("SMART WAKE")
            }
        case .widget:
            lines = lines.filter { line in
                line.hasPrefix("[") && line.contains("WIDGET")
            }
        case .sounds:
            lines = lines.filter { line in
                line.contains("PRECOMPOSE") || line.contains("PRUNE") || line.contains("CAF TEST") || line.contains("SOUND") || line.contains("STITCH")
            }
        case .errors:
            lines = lines.filter { line in
                line.contains("ERROR") || line.contains("FAILED") || line.contains("WARNING") || line.contains("WARN")
            }
        }
        
        let verboseState = SmartWakeDebugLog.isVerboseLoggingEnabled ? "on" : "off"
        let result = "verbose=\(verboseState)\n" + lines.suffix(SmartWakeDebugLog.copyMaxLines).joined(separator: "\n")
        UIPasteboard.general.string = result
    }
    
    private func loadBuildFingerprint() {
        self.buildFingerprint = SmartWakeDebugLog.latestBuildLine()
    }
}

#Preview {
    DiagnosticsView(coordinator: AlarmCoordinator())
}
