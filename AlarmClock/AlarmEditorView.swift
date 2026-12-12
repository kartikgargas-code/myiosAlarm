import SwiftUI
import UIKit
import UniformTypeIdentifiers
import AlarmClockShared

struct AlarmEditorView: View {
    @Environment(\.dismiss) private var dismiss

    let existingAlarm: AlarmRecord?
    let alarms: [AlarmRecord]
    let coordinator: AlarmCoordinator
    let onSave: (AlarmRecord) async -> Void
    let onTestAlarm: ((AlarmRecord, TimeInterval) async -> Void)?

    @State private var label: String
    @State private var selectedTime: Date
    @State private var repeatRule: AlarmRepeatRule
    @State private var customDays: Set<Int>
    @State private var selectedSound: AlarmSound
    @State private var selectedLoudness: AlarmLoudness
    @State private var snoozeDurationMinutes: Int
    @State private var snoozeChoiceBannerEnabled: Bool
    // TASK 3: Alarm behaviour options
    @State private var vibrate: Bool = true
    @State private var fadeInEnabled: Bool = false
    @State private var fadeInSeconds: Int = 10
    @State private var silenceAfterMinutes: Int? = nil
    @State private var loopSound: Bool = true
    @State private var showingSoundPicker = false
    @State private var isSaving = false
    @State private var showingEmptyPlaylistAlert = false
    @State private var showingDiscardConfirmation = false
    @State private var draftID = UUID()
    // Capture the alarm ID at init so a nil existingAlarm at save time
    // can never silently create a second alarm.
    private let alarmID: UUID
    private let initialSelectedTime: Date
    
    // Simplified test alarm state
    private enum TestAlarmState: Equatable {
        case idle
        case starting
        case success
        case error(String)
    }
    
    @State private var testAlarmState: TestAlarmState = .idle
    @State private var testAlarmTask: Task<Void, Never>?
    private let testSchedulingDelay: TimeInterval = 10 // Internal minimal delay for reliable scheduling

    init(existingAlarm: AlarmRecord? = nil, alarms: [AlarmRecord], coordinator: AlarmCoordinator, onSave: @escaping (AlarmRecord) async -> Void, onTestAlarm: ((AlarmRecord, TimeInterval) async -> Void)? = nil) {
        self.existingAlarm = existingAlarm
        self.alarms = alarms
        self.coordinator = coordinator
        self.onSave = onSave
        self.onTestAlarm = onTestAlarm
        // Capture the alarm ID once at init
        self.alarmID = existingAlarm?.id ?? UUID()
        let calendar = Calendar.autoupdatingCurrent
        let now = Date.now
        let nowComponents = calendar.dateComponents([.hour, .minute], from: now)
        let time = existingAlarm?.time ?? AlarmTime(hour: nowComponents.hour ?? 7, minute: nowComponents.minute ?? 0)
        let selectedTime = calendar.date(bySettingHour: time.hour, minute: time.minute, second: time.second, of: now) ?? now
        self.initialSelectedTime = selectedTime
        _label = State(initialValue: existingAlarm?.label ?? "")
        _selectedTime = State(initialValue: selectedTime)
        _repeatRule = State(initialValue: existingAlarm?.repeatRule ?? .daily)
        if case .custom(let days) = existingAlarm?.repeatRule {
            _customDays = State(initialValue: days)
        } else {
            _customDays = State(initialValue: [])
        }
        _selectedSound = State(initialValue: existingAlarm?.sound ?? .systemDefault)
        _selectedLoudness = State(initialValue: existingAlarm?.loudness ?? .defaultValue)
        _snoozeDurationMinutes = State(initialValue: existingAlarm?.snoozeDurationMinutes ?? 10)
        _snoozeChoiceBannerEnabled = State(initialValue: existingAlarm?.snoozeChoiceBannerEnabled ?? true)
        // TASK 3: Initialize alarm behaviour options from existingAlarm
        _vibrate = State(initialValue: existingAlarm?.vibrate ?? true)
        _fadeInEnabled = State(initialValue: existingAlarm?.fadeInEnabled ?? false)
        _fadeInSeconds = State(initialValue: existingAlarm?.fadeInSeconds ?? 10)
        _silenceAfterMinutes = State(initialValue: existingAlarm?.silenceAfterMinutes)
        _loopSound = State(initialValue: existingAlarm?.loopSound ?? true)
    }

    var body: some View {
        NavigationStack {
            Form {
                scheduleFields
                soundSection
                loudnessSection
                snoozeSection
                alarmBehaviourSection
                if existingAlarm != nil {
                    testAlarmSection
                }
            }
            .scrollContentBackground(.hidden)
            .background(ThemeManager.shared.colors.background)
            .navigationTitle(existingAlarm == nil ? "Add Alarm" : "Edit Alarm")
            .safeAreaInset(edge: .bottom) {
                BottomActionsBar(
                    leadingActions: [
                        .icon("Cancel", systemImage: "xmark") { requestClose() }
                    ],
                    trailingActions: [
                        .icon("Save", systemImage: "checkmark", isEnabled: !(isSaving || (repeatSelection.wrappedValue == .custom && customDays.isEmpty))) { saveAlarm() }
                    ]
                )
            }
        }
        .dynamicTypeSize(ThemeManager.shared.interfaceTextSize)
        .background(ThemeManager.shared.colors.background)
        .sheet(isPresented: $showingSoundPicker) {
            SoundPickerView(selectedSound: $selectedSound, alarms: alarms, coordinator: coordinator)
        }
        .alert("This playlist has no songs", isPresented: $showingEmptyPlaylistAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Pick at least one song, or choose a different sound, before saving.")
        }
        .confirmationDialog("Discard alarm changes?", isPresented: $showingDiscardConfirmation, titleVisibility: .visible) {
            Button("Keep Editing", role: .cancel) { }
            Button("Discard Changes", role: .destructive) { dismiss() }
        }
        .onChange(of: selectedLoudness) { _, newValue in
            // Start preview when loudness changes via wheel picker
            startLoudnessPreview()
        }
        .onDisappear {
            testAlarmTask?.cancel()
            stopLoudnessPreview()
        }
        .edgeSwipeToClose(perform: requestClose)
    }

    private func requestClose() {
        guard !isSaving else { return }
        if hasUnsavedChanges {
            showingDiscardConfirmation = true
        } else {
            dismiss()
        }
    }

    private var hasUnsavedChanges: Bool {
        let original = existingAlarm
        let initialDays: Set<Int>
        if case .custom(let days) = original?.repeatRule {
            initialDays = days
        } else {
            initialDays = []
        }
        if label != (original?.label ?? "") || selectedTime != initialSelectedTime ||
            repeatRule != (original?.repeatRule ?? .daily) || customDays != initialDays {
            return true
        }
        if selectedSound != (original?.sound ?? .systemDefault) ||
            selectedLoudness != (original?.loudness ?? .defaultValue) ||
            snoozeDurationMinutes != (original?.snoozeDurationMinutes ?? 10) ||
            snoozeChoiceBannerEnabled != (original?.snoozeChoiceBannerEnabled ?? true) {
            return true
        }
        return vibrate != (original?.vibrate ?? true) ||
            fadeInEnabled != (original?.fadeInEnabled ?? false) ||
            fadeInSeconds != (original?.fadeInSeconds ?? 10) ||
            silenceAfterMinutes != original?.silenceAfterMinutes ||
            loopSound != (original?.loopSound ?? true)
    }
    @ViewBuilder
    private var scheduleFields: some View {
        Section("Time") {
            // Custom picker with hour, minute, second, and AM/PM
            TimePickerWithSeconds(selection: $selectedTime)
                .labelsHidden()
        }
        TextField("Label", text: $label)
        Picker("Repeat", selection: repeatSelection) {
            Text("Never").tag(RepeatSelection.never)
            Text("Every Day").tag(RepeatSelection.daily)
            Text("Weekdays").tag(RepeatSelection.weekdays)
            Text("Weekends").tag(RepeatSelection.weekends)
            Text("Custom").tag(RepeatSelection.custom)
        }
        if repeatSelection.wrappedValue == .never {
            if let next = AlarmScheduleCalculator().nextOneTimeDate(at: draftTime, after: .now) {
                LabeledContent("Date", value: next.formatted(date: .abbreviated, time: .omitted))
            }
        }
        if repeatSelection.wrappedValue == .custom {
            Section("Repeat Days") {
                ForEach(1...7, id: \.self) { weekday in
                    Toggle(Calendar.current.weekdaySymbols[weekday - 1], isOn: dayBinding(weekday))
                }
            }
        }
    }
    private var soundSection: some View {
        Section("Sound") {
            Button {
                showingSoundPicker = true
            } label: {
                HStack {
                    Text("Alarm Sound")
                    Spacer()
                    Text(selectedSound.appDisplayName)
                        .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                    Image(systemName: "chevron.right")
                        .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                }
            }
            .buttonStyle(.plain)
            RandomModeNextSongView(selectedSound: selectedSound)
            
            // Show warning if playlist is empty
            if selectedPlaylistIsEmpty {
                Text("Warning: This playlist has no songs. The alarm will not play any sound.")
                    .font(.caption)
                    .foregroundStyle(ThemeManager.shared.colors.destructive)
            }
        }
    }
    /// True when the selected sound is a playlist with no playable songs.
    /// Looks the playlist up directly (playlist(for:) throws for empty playlists)
    /// so an existing alarm pointing at an emptied playlist is still detected.
    private var selectedPlaylistIsEmpty: Bool {
        switch selectedSound {
        case .random(let playlistID):
            return SoundLibrary.shared.playlists.first(where: { $0.id == playlistID })?
                .selectedSoundIDs.isEmpty ?? false
        case .precomposedPlaylist(let playlistID, _):
            return SoundLibrary.shared.playlists.first(where: { $0.id == playlistID })?
                .selectedSoundIDs.isEmpty ?? false
        default:
            return false
        }
    }

    private var loudnessSection: some View {
        Section("Alarm Sound Loudness") {
            HStack {
                Text("Loudness")
                Spacer()
                Text("\(selectedLoudness.percentage)%")
                    .font(.body.monospacedDigit())
                    .foregroundStyle(ThemeManager.shared.colors.accent)
            }
            Slider(value: loudnessSlider, in: 0...100, step: 5)
                .tint(ThemeManager.shared.colors.accent)
        }
    }

    private var loudnessSlider: Binding<Double> {
        Binding(
            get: { Double(selectedLoudness.percentage) },
            set: { selectedLoudness = AlarmLoudness(Int($0.rounded())) }
        )
    }
    
    @State private var loudnessPreviewTask: Task<Void, Never>?
    @State private var loudnessPreviewURL: URL?
    @State private var loudnessPreviewSoundID: String?
    @State private var loudnessChangeDebounceTask: Task<Void, Never>?
    
    private func startLoudnessPreview() {
        guard let url = getSoundURLForPreview() else { return }
        let soundID = getSoundIDForPreview() ?? "loudness-preview"


        if SoundPreviewService.shared.playingSoundID == soundID,
           let player = SoundPreviewService.shared.player {
            player.volume = Float(selectedLoudness.gainFactor)
        } else {
            loudnessPreviewURL = url
            loudnessPreviewSoundID = soundID
            SoundPreviewService.shared.play(url: url, id: soundID,
                                            volume: Float(selectedLoudness.gainFactor))
            updatePreviewVolume()
        }


        loudnessChangeDebounceTask?.cancel()
        loudnessChangeDebounceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled { stopLoudnessPreview() }
        }
    }
    
    private func stopLoudnessPreview() {
        loudnessPreviewTask?.cancel()
        loudnessPreviewTask = nil
        loudnessChangeDebounceTask?.cancel()
        loudnessChangeDebounceTask = nil
        SoundPreviewService.shared.stop()
        loudnessPreviewURL = nil
        loudnessPreviewSoundID = nil
    }
    
    private func updatePreviewVolume() {
        if let player = SoundPreviewService.shared.player,
           SoundPreviewService.shared.playingSoundID == (loudnessPreviewSoundID ?? "loudness-preview") {
            let volume = selectedLoudness.gainFactor
            player.volume = Float(volume)
        }
    }
    
    private func getSoundURLForPreview() -> URL? {
        switch selectedSound {
        case .systemDefault:
            return SoundPreviewService.bundledSoundURL(for: "bright.wav")
        case .builtIn(let name):
            return SoundPreviewService.bundledSoundURL(for: name)
        case .imported(let id):
            if let sound = SoundLibrary.shared.importedSounds.first(where: { $0.id == id }) {
                return SoundLibrary.shared.resolvedURL(for: sound)
            }
            return nil
        case .random(let playlistID):
            // For random playlists, pick the first sound
            if let playlist = try? SoundLibrary.shared.playlist(for: playlistID),
               let firstSoundID = playlist.soundIDs.first,
               let sound = SoundLibrary.shared.importedSounds.first(where: { $0.id == firstSoundID }) {
                return SoundLibrary.shared.resolvedURL(for: sound)
            }
            return nil
        case .precomposedPlaylist(let playlistID, _):
            // For precomposed playlists, we can't easily get a single sound
            // Fall back to first sound in the playlist
            if let playlist = try? SoundLibrary.shared.playlist(for: playlistID),
               let firstSoundID = playlist.soundIDs.first,
               let sound = SoundLibrary.shared.importedSounds.first(where: { $0.id == firstSoundID }) {
                return SoundLibrary.shared.resolvedURL(for: sound)
            }
            return nil
        }
    }
    
    private func getSoundIDForPreview() -> String? {
        switch selectedSound {
        case .systemDefault:
            return "system_default"
        case .builtIn(let name):
            return name
        case .imported(let id):
            return id.uuidString
        case .random(let pid):
            return "random-\(pid.uuidString)"
        case .precomposedPlaylist(let pid, _):
            return "precomposed-\(pid.uuidString)"
        }
    }
    
    private var snoozeSection: some View {
        Section("Snooze Duration") {
            HStack(spacing: 8) {
                ForEach([5, 10, 15], id: \.self) { minutes in
                    Button {
                        snoozeDurationMinutes = minutes
                    } label: {
                        Text("\(minutes) min")
                            .font(.callout)
                            .foregroundStyle(snoozeDurationMinutes == minutes ? .white : ThemeManager.shared.colors.secondaryText)
                            .underline(false)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderless)
                    .background(
                        snoozeDurationMinutes == minutes
                            ? ThemeManager.shared.colors.accent
                            : ThemeManager.shared.colors.accent.opacity(0.15)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(ThemeManager.shared.colors.accent.opacity(0.5), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
            trailingToggle("Snooze banner", isOn: $snoozeChoiceBannerEnabled, colors: ThemeManager.shared.colors)
        }
    }
    
    private var alarmBehaviourSection: some View {
        let colors = ThemeManager.shared.colors
        return Section("Alarm Behaviour") {
            trailingToggle("Vibrate", isOn: $vibrate, colors: colors)
            
            trailingToggle("Fade In", isOn: $fadeInEnabled, colors: colors)
            if fadeInEnabled {
                Picker("Fade In Duration", selection: $fadeInSeconds) {
                    Text("5 s").tag(5)
                    Text("10 s").tag(10)
                    Text("15 s").tag(15)
                    Text("30 s").tag(30)
                    Text("60 s").tag(60)
                }
                .pickerStyle(.menu)
            }
            
            Picker("Silence After", selection: Binding(
                get: { silenceAfterMinutes ?? -1 },
                set: { silenceAfterMinutes = $0 == -1 ? nil : $0 }
            )) {
                Text("Never").tag(-1)
                Text("1 min").tag(1)
                Text("2 min").tag(2)
                Text("5 min").tag(5)
                Text("10 min").tag(10)
                Text("15 min").tag(15)
                Text("30 min").tag(30)
            }
            .pickerStyle(.menu)
            
            trailingToggle("Loop Sound", isOn: $loopSound, colors: colors)
        }
    }

    private func trailingToggle(_ title: String, isOn: Binding<Bool>, colors: ThemeColors) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(colors.primaryText)
            Spacer(minLength: 8)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(ThemedToggleStyle(colors: colors))
                .accessibilityLabel(title)
        }
    }
    
    private var testAlarmSection: some View {
        Section("Test Alarm") {
            if testAlarmState != .idle {
                activeTestAlarmView
            } else {
                testAlarmButton
            }
        }
    }
    
    private var testAlarmButton: some View {
        Button {
            Task { await scheduleTestAlarm() }
        } label: {
            HStack {
                Image(systemName: "speaker.wave.3.fill")
                Text(testButtonLabel)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(testButtonTint)
        .disabled(testAlarmState != .idle)
        .animation(.easeInOut(duration: 0.15), value: testAlarmState)
    }
    
    private var testButtonLabel: String {
        switch testAlarmState {
        case .idle: return "Test"
        case .starting: return "Starting…"
        case .success: return "Test Scheduled"
        case .error: return "Test"
        }
    }
    
    private var testButtonTint: Color {
        switch testAlarmState {
        case .idle: return ThemeManager.shared.colors.accent
        case .starting: return ThemeManager.shared.colors.accent.opacity(0.6)
        case .success: return .green
        case .error: return ThemeManager.shared.colors.destructive
        }
    }
    
    private var activeTestAlarmView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if testAlarmState == .starting {
                    ProgressView()
                        .scaleEffect(0.8)
                    Text("Scheduling test alarm…")
                        .foregroundStyle(ThemeManager.shared.colors.primaryText)
                } else if case .error(let message) = testAlarmState {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(ThemeManager.shared.colors.destructive)
                    Text(message)
                        .foregroundStyle(ThemeManager.shared.colors.destructive)
                        .font(.caption)
                } else if testAlarmState == .success {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("Test alarm scheduled successfully")
                        .foregroundStyle(.green)
                        .font(.caption)
                }
                Spacer()
            }
        }
        .padding(.vertical, 4)
    }
    private func saveAlarm() {
        guard !isSaving else { return }

        // Check if selected sound is an empty playlist and block saving
        if selectedPlaylistIsEmpty {
            SmartWakeDebugLog.log("EDITOR SAVE BLOCKED: empty playlist selected")
            showingEmptyPlaylistAlert = true
            return
        }

        isSaving = true
        // Stable draft ID: a stray second tap updates the same draft
        // instead of inserting a second alarm.
        let alarm = makeAlarm()
        Task {
            await onSave(alarm)
            isSaving = false
            dismiss()
        }
    }
    private var draftTime: AlarmTime {
        let components = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute, .second], from: selectedTime)
        return AlarmTime(hour: components.hour ?? 0, minute: components.minute ?? 0, second: components.second ?? 0)
    }

    private func makeAlarm() -> AlarmRecord {
        let time = draftTime
        let date = resolvedRepeatRule == .never ? AlarmScheduleCalculator().nextOneTimeDate(at: time, after: .now) : nil

        // Diagnostic line to track what's happening
        let existingID = existingAlarm?.id.uuidString ?? "nil"
        SmartWakeDebugLog.log("EDITOR SAVE: existingAlarm=\(existingID) using=\(alarmID.uuidString)")
        
        let alarm: AlarmRecord = AlarmRecord(
            id: alarmID,
            label: label,
            time: time,
            repeatRule: resolvedRepeatRule,
            oneTimeDate: date,
            isEnabled: true,
            adjustmentStepMinutes: 10,
            overrides: resolvedRepeatRule == .never ? [:] : (existingAlarm?.overrides ?? [:]),
            sound: selectedSound,
            loudness: selectedLoudness,
            snoozeDurationMinutes: snoozeDurationMinutes,
            snoozeChoiceBannerEnabled: snoozeChoiceBannerEnabled,
            vibrate: vibrate,
            fadeInEnabled: fadeInEnabled,
            fadeInSeconds: fadeInSeconds,
            silenceAfterMinutes: silenceAfterMinutes,
            loopSound: loopSound
        )
        return alarm
    }
    private var repeatSelection: Binding<RepeatSelection> {
        Binding(
            get: { RepeatSelection(rule: repeatRule) },
            set: { selection in repeatRule = selection.rule(customDays: customDays) }
        )
    }

    private var resolvedRepeatRule: AlarmRepeatRule {
        repeatSelection.wrappedValue.rule(customDays: customDays)
    }

    private func dayBinding(_ weekday: Int) -> Binding<Bool> {
        Binding(
            get: { customDays.contains(weekday) },
            set: { enabled in
                if enabled { customDays.insert(weekday) } else { customDays.remove(weekday) }
                repeatRule = .custom(customDays)
            }
        )
    }

    private func getNextRandomSound(for playlist: Playlist) -> UUID? {
        // For display purposes, just return the first sound
        // The actual random selection happens at scheduling time
        return playlist.soundIDs.first
    }

    private func scheduleTestAlarm() async {
        guard let onTestAlarm else { return }
        
        // Cancel any existing test alarm task
        testAlarmTask?.cancel()
        
        // Immediate pressed feedback
        testAlarmState = .starting
        
        let alarm = makeAlarm()
        
        testAlarmTask = Task {
            await onTestAlarm(alarm, testSchedulingDelay)
            
            // Check if task was cancelled
            if !Task.isCancelled {
                await MainActor.run {
                    testAlarmState = .success
                    
                    // Auto-reset to idle after showing success briefly
                    Task {
                        try? await Task.sleep(nanoseconds: 2_000_000_000) // 2 seconds
                        if !Task.isCancelled {
                            await MainActor.run {
                                testAlarmState = .idle
                            }
                        }
                    }
                }
            }
        }
    }
    
    private func soundDisplayName(for sound: AlarmSound) -> String {
        switch sound {
        case .systemDefault:
            return "System Default"
        case .builtIn(let name):
            return name
        case .imported(let id):
            if let sound = SoundLibrary.shared.importedSounds.first(where: { $0.id == id }) {
                return sound.name
            }
            // Restored before its song was re-imported - the stored pick is kept
            return "song not imported yet"
        case .random(let playlistID):
            if let playlist = SoundLibrary.shared.playlists.first(where: { $0.id == playlistID }),
               let firstSoundID = playlist.soundIDs.first,
               let sound = SoundLibrary.shared.importedSounds.first(where: { $0.id == firstSoundID }) {
                return "\(sound.name) (from \(playlist.name))"
            }
            return "Random"
        case .precomposedPlaylist(let playlistID, _):
            if let playlist = SoundLibrary.shared.playlists.first(where: { $0.id == playlistID }),
               let firstSoundID = playlist.soundIDs.first,
               let sound = SoundLibrary.shared.importedSounds.first(where: { $0.id == firstSoundID }) {
                return "\(sound.name) (from \(playlist.name) — precomposed)"
            }
            return "Precomposed Playlist"
        }
    }

    private func cancelTestAlarm() {
        testAlarmTask?.cancel()
        testAlarmTask = nil
        testAlarmState = .idle
    }
}

private enum RepeatSelection: Hashable {
    case never
    case daily
    case weekdays
    case weekends
    case custom

    init(rule: AlarmRepeatRule) {
        switch rule {
        case .never: self = .never
        case .daily: self = .daily
        case .weekdays: self = .weekdays
        case .weekends: self = .weekends
        case .custom: self = .custom
        }
    }

    func rule(customDays: Set<Int>) -> AlarmRepeatRule {
        switch self {
        case .never: .never
        case .daily: .daily
        case .weekdays: .weekdays
        case .weekends: .weekends
        case .custom: .custom(customDays)
        }
    }
}

struct RandomModeNextSongView: View {
    let selectedSound: AlarmSound

    var body: some View {
        if case .random(let playlistID) = selectedSound {
            let playlist = SoundLibrary.shared.playlists.first(where: { $0.id == playlistID })
            if let playlist {
                let nextSoundID = getNextRandomSound(for: playlist)
                if let nextSoundID {
                    let nextSound = SoundLibrary.shared.importedSounds.first(where: { $0.id == nextSoundID })
                    if let nextSound {
                        HStack {
                            Image(systemName: "shuffle")
                                .foregroundStyle(ThemeManager.shared.colors.accent)
                                .font(.caption)
                            Text("Next alarm song: \(nextSound.name)")
                                .font(.caption)
                                .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                        }
                        .padding(.leading, 4)
                    }
                }
            }
        }
    }

    private func getNextRandomSound(for playlist: Playlist) -> UUID? {
        // For display purposes, just return the first sound
        // The actual random selection happens at scheduling time
        return playlist.soundIDs.first
    }
}

/// Custom time picker with hour, minute, second, and AM/PM wheels
struct TimePickerWithSeconds: View {
    @Binding var selection: Date
    var showsSeconds = true
    private let calendar = Calendar.autoupdatingCurrent
    
    var body: some View {
        GeometryReader { geometry in
            let wheelWidth = geometry.size.width / CGFloat(showsSeconds ? 4 : 3)
            HStack(spacing: 0) {
                hourPicker.frame(width: wheelWidth, height: 150).clipped()
                minutePicker.frame(width: wheelWidth, height: 150).clipped()
                if showsSeconds { secondPicker.frame(width: wheelWidth, height: 150).clipped() }
                amPmPicker.frame(width: wheelWidth, height: 150).clipped()
            }
        }
        .frame(height: 150)
    }
    
    private var hourPicker: some View {
        Picker("Hour", selection: hour12Binding) {
            ForEach(1..<13) { hour in
                Text(String(format: "%02d", hour)).tag(hour)
            }
        }
        .pickerStyle(.wheel)
    }
    
    private var minutePicker: some View {
        LoopingMinutePicker(selection: minuteBinding)
    }
    
    private var secondPicker: some View {
        Picker("Second", selection: secondBinding) {
            ForEach(0..<60) { second in
                Text(String(format: "%02d", second)).tag(second)
            }
        }
        .pickerStyle(.wheel)
    }
    
    private var amPmPicker: some View {
        Picker("AM/PM", selection: amPmBinding) {
            Text("AM").tag(false)
            Text("PM").tag(true)
        }
        .pickerStyle(.wheel)
    }
    
    // Convert 24-hour to 12-hour for display
    private var hour12Binding: Binding<Int> {
        Binding(
            get: {
                let hour24 = calendar.component(.hour, from: selection)
                return hour24 == 0 ? 12 : (hour24 > 12 ? hour24 - 12 : hour24)
            },
            set: { newHour12 in
                var components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: selection)
                let isPM = calendar.component(.hour, from: selection) >= 12
                let hour24 = (isPM ? 12 : 0) + (newHour12 % 12)
                components.hour = hour24
                if let newDate = calendar.date(from: components) {
                    selection = newDate
                }
            }
        )
    }
    
    private var minuteBinding: Binding<Int> {
        Binding(
            get: { calendar.component(.minute, from: selection) },
            set: { newMinute in
                var components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: selection)
                components.minute = newMinute
                if let newDate = calendar.date(from: components) {
                    selection = newDate
                }
            }
        )
    }
    
    private var secondBinding: Binding<Int> {
        Binding(
            get: { calendar.component(.second, from: selection) },
            set: { newSecond in
                var components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: selection)
                components.second = newSecond
                if let newDate = calendar.date(from: components) {
                    selection = newDate
                }
            }
        )
    }
    
    private var amPmBinding: Binding<Bool> {
        Binding(
            get: { calendar.component(.hour, from: selection) >= 12 },
            set: { newIsPM in
                var components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: selection)
                let currentHour24 = components.hour ?? 0
                let currentIsPM = currentHour24 >= 12
                if newIsPM != currentIsPM {
                    // Toggle AM/PM: add/subtract 12 hours
                    components.hour = (currentHour24 + 12) % 24
                }
                if let newDate = calendar.date(from: components) {
                    selection = newDate
                }
            }
        )
    }
}

/// A minute wheel with enough repeated rows to scroll continuously in either direction.
struct LoopingMinutePicker: UIViewRepresentable {
    @Binding var selection: Int

    private static let rowCount = 60_000
    private static let middleRow = rowCount / 2

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIPickerView {
        let picker = UIPickerView()
        picker.dataSource = context.coordinator
        picker.delegate = context.coordinator
        picker.selectRow(Self.middleRow + selection, inComponent: 0, animated: false)
        return picker
    }

    func updateUIView(_ picker: UIPickerView, context: Context) {
        context.coordinator.parent = self
        let current = picker.selectedRow(inComponent: 0)
        if current % 60 != selection {
            picker.selectRow(current - current % 60 + selection, inComponent: 0, animated: false)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIPickerView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 80, height: proposal.height ?? 150)
    }

    final class Coordinator: NSObject, UIPickerViewDataSource, UIPickerViewDelegate {
        var parent: LoopingMinutePicker

        init(_ parent: LoopingMinutePicker) { self.parent = parent }

        func numberOfComponents(in pickerView: UIPickerView) -> Int { 1 }
        func pickerView(_ pickerView: UIPickerView, numberOfRowsInComponent component: Int) -> Int {
            LoopingMinutePicker.rowCount
        }
        func pickerView(_ pickerView: UIPickerView, attributedTitleForRow row: Int, forComponent component: Int) -> NSAttributedString? {
            NSAttributedString(
                string: String(format: "%02d", row % 60),
                attributes: [.foregroundColor: UIColor.label, .font: UIFont.systemFont(ofSize: 22)]
            )
        }
        func pickerView(_ pickerView: UIPickerView, didSelectRow row: Int, inComponent component: Int) {
            parent.selection = row % 60
            if row < 600 || row >= LoopingMinutePicker.rowCount - 600 {
                pickerView.selectRow(LoopingMinutePicker.middleRow + row % 60, inComponent: 0, animated: false)
            }
        }
    }
}

struct LoopingCustomTimePicker: View {
    @Binding var selection: Date

    var body: some View {
        VStack(alignment: .leading) {
            DatePicker("Date", selection: $selection, in: Calendar.autoupdatingCurrent.startOfDay(for: .now)..., displayedComponents: .date)
                .datePickerStyle(.compact)
            TimePickerWithSeconds(selection: $selection, showsSeconds: false)
        }
    }
}

private struct EdgeSwipeCloseModifier: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    let close: (() -> Void)?

    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 25, coordinateSpace: .global)
                .onEnded { gesture in
                    guard gesture.startLocation.x <= 32,
                          gesture.translation.width >= 80,
                          abs(gesture.translation.height) < gesture.translation.width * 0.6 else { return }
                    if let close { close() } else { dismiss() }
                }
        )
    }
}

extension View {
    func edgeSwipeToClose(perform close: (() -> Void)? = nil) -> some View {
        modifier(EdgeSwipeCloseModifier(close: close))
    }
}
