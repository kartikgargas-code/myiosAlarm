import SwiftUI
import UniformTypeIdentifiers
import AlarmClockShared

struct SoundPickerView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var showingDiscardConfirmation = false
    @EnvironmentObject private var soundsUIState: SoundsUIState
    @Binding var selectedSound: AlarmSound
    let alarms: [AlarmRecord]
    let coordinator: AlarmCoordinator

    @State private var showingDocumentPicker = false
    @State private var showingPlaylistPicker = false
    @State private var importError: String?
    @State private var importStatus: String?
    // pickerEventLog removed - diagnostics section deleted
    // Single fileImporter driven by enum — avoids SwiftUI conflict of two modifiers
    @State private var pickerMode: PickerMode = .files
    private enum PickerMode { case files, folder }


    // Local copy for Cancel/Save behavior
    @State private var initialSelection: AlarmSound
    
    init(selectedSound: Binding<AlarmSound>, alarms: [AlarmRecord], coordinator: AlarmCoordinator) {
        self._selectedSound = selectedSound
        self.alarms = alarms
        self.coordinator = coordinator
        self._initialSelection = State(initialValue: selectedSound.wrappedValue)
    }

    private let preview = SoundPreviewService.shared

    // Group imported sounds by folder (like SoundsView visibleGroups)
    private struct PickerSoundGroup: Identifiable {
        let id: String
        let title: String
        let sounds: [ImportedSound]
    }
    
    private var pickerVisibleGroups: [PickerSoundGroup] {
        let sounds = SoundLibrary.shared.importedSounds.filter { sound in
            guard let url = SoundLibrary.shared.resolvedURL(for: sound) else { return false }
            return FileManager.default.fileExists(atPath: url.path)
        }
        let dict = Dictionary(grouping: sounds) { $0.folder }
        return dict.keys.sorted { ($0 ?? "~") < ($1 ?? "~") }.map { key in
            let folderName = key ?? "__loose__"
            let id = folderName == "__loose__" ? "__loose__" : "folder:\(folderName)"
            return PickerSoundGroup(id: id, title: key ?? "Loose files", sounds: dict[key] ?? [])
        }
    }

        private func isSectionExpanded(_ id: String) -> Bool {
        // If search is active, show all sections expanded (no search in picker yet)
        // All sections (Single files, folder:, defaultSounds) use persisted state
        return soundsUIState.isExpanded(id)
    }
    
    private func toggleSection(_ id: String, parent: String? = nil) {
        soundsUIState.toggle(id, parent: parent)
    }
    
    // Seeds the persisted set with the sections the default logic auto-opens.
    // Without this, a child folder opened only by the default (e.g. the folder
    // holding the selected sound) has no entry in the set - the default branch
    // is dead as soon as anything is toggled - so collapsing and reopening the
    // parent re-derives the child from the set and it comes back closed.
    private func seedDefaultExpandedSectionsIfEmpty() {
        guard soundsUIState.expandedIds.isEmpty, !pickerVisibleGroups.isEmpty else { return }
        var seedIds: [String] = []
        if case .imported(let selectedId) = selectedSound,
           let group = pickerVisibleGroups.first(where: { $0.sounds.contains(where: { $0.id == selectedId }) }) {
            seedIds.append(group.id)
        } else if case .builtIn = selectedSound {
            seedIds.append("defaultSounds")
        } else if case .systemDefault = selectedSound {
            seedIds.append("defaultSounds")
        } else if let firstGroup = pickerVisibleGroups.first(where: { !$0.sounds.isEmpty }) {
            seedIds.append(firstGroup.id)
        }
        guard !seedIds.isEmpty else { return }
        soundsUIState.seedIfEmpty(ids: seedIds)
    }
    private var selectedSoundDisplayName: String {
        switch selectedSound {
        case .systemDefault: return "Default"
        case .builtIn(let name): return name
        case .imported(let id):
            if let sound = SoundLibrary.shared.importedSounds.first(where: { $0.id == id }) {
                return sound.name
            }
            return "Imported"
        case .random(let playlistID):
            if let playlist = try? SoundLibrary.shared.playlist(for: playlistID) {
                return "Random — \(playlist.name)"
            }
            return "Random"
        case .precomposedPlaylist(let playlistID, _):
            if let playlist = try? SoundLibrary.shared.playlist(for: playlistID) {
                return "Precomposed — \(playlist.name)"
            }
            return "Precomposed"
        }
    }
    
    private var selectedSoundDescription: String {
        switch selectedSound {
        case .systemDefault: return "System default alarm sound"
        case .builtIn: return "Bundled alarm sound"
        case .imported: return "Imported"
        case .random(let playlistID):
            if let playlist = try? SoundLibrary.shared.playlist(for: playlistID) {
                return "Random from \(playlist.selectedSoundIDs.count) songs in \(playlist.name)"
            }
            return "Random from playlist"
        case .precomposedPlaylist(let playlistID, _):
            if let playlist = try? SoundLibrary.shared.playlist(for: playlistID) {
                return "Precomposed playlist: \(playlist.name)"
            }
            return "Precomposed playlist"
        }
    }
    
    private var selectedSoundPreviewURL: URL? {
        switch selectedSound {
        case .systemDefault: return nil
        case .builtIn(let name):
            return SoundPreviewService.bundledSoundURL(for: BuiltInSound.fileName(for: name) ?? "")
        case .imported(let id):
            if let sound = SoundLibrary.shared.importedSounds.first(where: { $0.id == id }) {
                return SoundLibrary.shared.resolvedURL(for: sound)
            }
            return nil
        case .random(let playlistID):
            if let playlist = try? SoundLibrary.shared.playlist(for: playlistID),
               let firstSoundID = playlist.selectedSoundIDs.first,
               let sound = SoundLibrary.shared.importedSounds.first(where: { $0.id == firstSoundID }) {
                return SoundLibrary.shared.resolvedURL(for: sound)
            }
            return nil
        case .precomposedPlaylist(let playlistID, _):
            // Precomposed playlists don't have a single preview URL
            return nil
        }
    }

    // MARK: - Body sub-views (kept small for type-checker)

    @ViewBuilder
    private var selectedSoundSection: some View {
        if selectedSound != .systemDefault {
            Section("Selected") {
                soundRow(
                    sound: selectedSound,
                    label: selectedSoundDisplayName,
                    description: selectedSoundDescription,
                    previewURL: selectedSoundPreviewURL
                )
            }
        }
    }

    @ViewBuilder
    private var importSection: some View {
        Section("Import") {
            Button {
                pickerMode = .files
                showingDocumentPicker = true
            } label: {
                HStack {
                    Image(systemName: "plus.circle.fill")
                        .foregroundStyle(ThemeManager.shared.colors.accent)
                    Text("Import from file")
                        .foregroundStyle(ThemeManager.shared.colors.accent)
                }
            }

            Button {
                pickerMode = .folder
                showingDocumentPicker = true
            } label: {
                HStack {
                    Image(systemName: "folder.badge.plus")
                        .foregroundStyle(ThemeManager.shared.colors.accent)
                    Text("Import folder as playlist")
                        .foregroundStyle(ThemeManager.shared.colors.accent)
                }
            }
        }
    }

    @ViewBuilder
    private var singleFilesSection: some View {
        // Loose files (no folder) - renamed to "Single files"
        let looseGroup = pickerVisibleGroups.first(where: { $0.id == "__loose__" })
        if let looseGroup = looseGroup, !looseGroup.sounds.isEmpty {
            CollapsibleSection(
                id: looseGroup.id,
                title: "Single files (\(looseGroup.sounds.count))",
                isExpanded: isSectionExpanded(looseGroup.id),
                onToggle: { toggleSection(looseGroup.id, parent: nil) }
            ) {
                ForEach(looseGroup.sounds) { sound in
                    soundRow(
                        sound: .imported(sound.id),
                        label: sound.name,
                        description: "",
                        previewURL: SoundLibrary.shared.resolvedURL(for: sound)
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var importedSoundsSection: some View {
        // Folder groups (excluding loose files) - each folder is its own top-level row
        let folderGroups = pickerVisibleGroups.filter { $0.id != "__loose__" && !$0.sounds.isEmpty }
        if !folderGroups.isEmpty {
            ForEach(folderGroups) { group in
                CollapsibleSection(
                    id: group.id,
                    title: "\(group.title) (\(group.sounds.count))",
                    isExpanded: isSectionExpanded(group.id),
                    onToggle: { toggleSection(group.id, parent: nil) }
                ) {
                    ForEach(group.sounds) { sound in
                        soundRow(
                            sound: .imported(sound.id),
                            label: sound.name,
                            description: "",
                            previewURL: SoundLibrary.shared.resolvedURL(for: sound)
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var randomPlaylistSection: some View {
        Section("Random from Playlist") {
            if SoundLibrary.shared.playlists.isEmpty {
                Text("No playlists available. Import a folder to create one.")
                    .font(.caption)
                    .foregroundStyle(ThemeManager.shared.colors.secondaryText)
            } else {
                ForEach(SoundLibrary.shared.playlists) { playlist in
                    randomPlaylistRow(playlist: playlist)
                }
            }

            if !SoundLibrary.shared.playlists.isEmpty {
                Button {
                    showingPlaylistPicker = true
                } label: {
                    HStack {
                        Image(systemName: "music.note.list")
                            .foregroundStyle(ThemeManager.shared.colors.accent)
                        Text("Create New Playlist")
                            .foregroundStyle(ThemeManager.shared.colors.accent)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var defaultSoundsSection: some View {
        let defaultCount = 1 + BuiltInSound.allCases.count
        CollapsibleSection(
            id: "defaultSounds",
            title: "Default sounds (\(defaultCount))",
            isExpanded: isSectionExpanded("defaultSounds"),
            onToggle: { toggleSection("defaultSounds", parent: nil) }
        ) {
            VStack(alignment: .leading, spacing: 0) {
                // Default sound row
                soundRow(
                    sound: .systemDefault,
                    label: "Default",
                    description: "System default alarm sound",
                    previewURL: nil
                )
                
                // Built-in sounds
                ForEach(BuiltInSound.allCases, id: \.self) { builtIn in
                    soundRow(
                        sound: .builtIn(builtIn.rawValue),
                        label: builtIn.rawValue,
                        description: "Bundled alarm sound",
                        previewURL: builtInSoundURL(builtIn)
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var importErrorSection: some View {
        if let importError {
            Section("Import Error") {
                Text(importError)
                    .font(.footnote)
                    .foregroundStyle(ThemeManager.shared.colors.destructive)
            }
        }
    }

    private var bottomBar: some View {
        BottomActionsBar(
            leadingActions: [
                .icon("Cancel", systemImage: "xmark") { requestCancelSelection() }
            ],
            trailingActions: [
                .icon("Save", systemImage: "checkmark") { dismiss() }
            ]
        )
    }

    var body: some View {
        NavigationStack {
            List {
                randomPlaylistSection
                importSection
                singleFilesSection
                importedSoundsSection
                defaultSoundsSection
                importErrorSection
            }
            .scrollContentBackground(.hidden)
            .background(ThemeManager.shared.colors.background)
            .navigationTitle("Alarm Sound")
            .onAppear { seedDefaultExpandedSectionsIfEmpty() }
            .safeAreaInset(edge: .bottom) { bottomBar }
        }
        .dynamicTypeSize(ThemeManager.shared.interfaceTextSize)
        .fileImporter(
            isPresented: $showingDocumentPicker,
            allowedContentTypes: pickerMode == .files ? [.mp3, .audio, .movie] : [.folder],
            allowsMultipleSelection: pickerMode == .files
        ) { result in
            switch result {
            case .success(let urls):
                if pickerMode == .files {
                    guard !urls.isEmpty else {
                        return
                    }
                    let importGroup = DispatchGroup()
                    for url in urls {
                        importGroup.enter()
                        Task {
                            await importSound(from: url, logCompletion: false)
                            importGroup.leave()
                        }
                    }
                    importGroup.notify(queue: .main) {
                        SmartWakeDebugLog.log("IMPORT DONE kind=files songs=\(urls.count), rescheduling")
                    }
                } else {
                    // Folder mode
                    guard let url = urls.first else {
                        return
                    }
                    Task { await importFolder(from: url) }
                }
            case .failure(let error):
                importError = "Picker failed: \(error.localizedDescription)"
            }
        }
        .sheet(isPresented: $showingPlaylistPicker) {
            PlaylistCreatorView(onSave: { name, soundIDs in
                let _ = SoundLibrary.shared.createPlaylist(name: name, soundIDs: soundIDs)
            })
        }
        .sheet(item: $showingPlaylistEditor) { playlist in
            PlaylistEditorView(playlist: playlist, alarms: alarms, coordinator: coordinator)
        }
        .confirmationDialog("Discard sound choice?", isPresented: $showingDiscardConfirmation, titleVisibility: .visible) {
            Button("Keep Editing", role: .cancel) { }
            Button("Discard Changes", role: .destructive) { cancelSelection() }
        }
        .onDisappear {
            preview.stop()
        }
        .edgeSwipeToClose(perform: requestCancelSelection)
    }

    private func requestCancelSelection() {
        if selectedSound != initialSelection {
            showingDiscardConfirmation = true
        } else {
            cancelSelection()
        }
    }

    private func cancelSelection() {
        selectedSound = initialSelection
        dismiss()
    }

    

    private func soundRow(sound: AlarmSound, label: String, description: String, previewURL: URL?) -> some View {
        let isSelected = selectedSound.id == sound.id
        let isPlayingThis = preview.playingSoundID == sound.id
        
        return Button {
            // Selection updates immediately and independently of preview playback.
            selectedSound = sound
        } label: {
            HStack(spacing: 12) {
                // Play/Pause toggle on the left (like playlist editor)
                if let previewURL {
                    Button {
                        if preview.playingSoundID == sound.id {
                            preview.stop()
                        } else {
                            preview.play(url: previewURL, id: sound.id)
                        }
                    } label: {
                        Image(systemName: isPlayingThis ? "pause.circle.fill" : "play.circle")
                            .font(.title3)
                            .foregroundStyle(ThemeManager.shared.colors.accent)
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                } else {
                    // Placeholder for sounds without preview (e.g., system default)
                    Image(systemName: "speaker.slash")
                        .font(.title3)
                        .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                        .frame(width: 36, height: 36)
                }
                
                VStack(alignment: .leading, spacing: 1) {
                    Text(label)
                        .font(.body)
                        .foregroundStyle(ThemeManager.shared.colors.primaryText)
                    if !description.isEmpty {
                        Text(description)
                            .font(.caption)
                            .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                    }
                }
                Spacer()
                if isPlayingThis {
                    Image(systemName: "waveform.circle.fill")
                        .foregroundStyle(ThemeManager.shared.colors.accent)
                        .font(.title3)
                }
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(ThemeManager.shared.colors.accent)
                        .font(.title2)
                }
            }
            .padding(.vertical, 4)  // Compact vertical insets
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
        .accessibilityLabel("\(label), \(isSelected ? "selected" : description)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func randomPlaylistRow(playlist: Playlist) -> some View {
        let randomSound = AlarmSound.random(playlist.id)
        let isSelected = selectedSound.id == randomSound.id
        let selectedCount = playlist.selectedSoundIDs.count
        let totalCount = playlist.soundIDs.count + playlist.missingSongs.count
        let isPlayingThis = preview.playingSoundID == randomSound.id
        
        // Get first song preview URL for the play button
        let firstSoundID = playlist.selectedSoundIDs.first
        let firstPreviewURL = firstSoundID.flatMap { soundID in
            SoundLibrary.shared.importedSounds.first(where: { $0.id == soundID }).flatMap { SoundLibrary.shared.resolvedURL(for: $0) }
        }

        return Button {
            selectedSound = randomSound
            // Play first song as preview
            if let firstSoundID = playlist.selectedSoundIDs.first,
               let sound = SoundLibrary.shared.importedSounds.first(where: { $0.id == firstSoundID }),
               let previewURL = SoundLibrary.shared.resolvedURL(for: sound) {
                preview.play(url: previewURL, id: randomSound.id)
            }
        } label: {
            HStack {
                // Play/Pause toggle on the left (like playlist editor)
                if let firstPreviewURL {
                    Button {
                        if preview.playingSoundID == randomSound.id {
                            preview.stop()
                        } else {
                            preview.play(url: firstPreviewURL, id: randomSound.id)
                        }
                    } label: {
                        Image(systemName: isPlayingThis ? "pause.circle.fill" : "play.circle")
                            .font(.title3)
                            .foregroundStyle(ThemeManager.shared.colors.accent)
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                } else {
                    Image(systemName: "speaker.slash")
                        .font(.title3)
                        .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                        .frame(width: 36, height: 36)
                }
                
                VStack(alignment: .leading, spacing: 1) {
                    Text("Random — \(playlist.name)")
                        .font(.body)
                        .foregroundStyle(ThemeManager.shared.colors.primaryText)
                    Text("\(selectedCount) of \(totalCount) songs selected")
                        .font(.caption)
                        .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                }
                Spacer()
                if isPlayingThis {
                    Image(systemName: "waveform.circle.fill")
                        .foregroundStyle(ThemeManager.shared.colors.accent)
                        .font(.title3)
                }
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(ThemeManager.shared.colors.accent)
                        .font(.title2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
        .contextMenu {
            Button {
                showingPlaylistEditor = playlist
            } label: {
                Label("Edit Songs", systemImage: "music.note.list")
            }
        }
    }

    @State private var showingPlaylistEditor: Playlist? = nil

    private func builtInSoundURL(_ builtIn: BuiltInSound) -> URL? {
        let url = SoundPreviewService.bundledSoundURL(for: builtIn.fileName)
        if url == nil {
            return nil
        }
        return url
    }

    private func importSound(from url: URL, logCompletion: Bool = true) async {
        do {
            let sound = try await SoundLibrary.shared.importMP3(from: url)
            importError = nil
            selectedSound = .imported(sound.id)
            let (reconnected, stillMissing) = SoundLibrary.shared.reconnectMissingPlaylistEntries()
            if logCompletion {
                SmartWakeDebugLog.log("IMPORT DONE kind=files songs=1 reconnected=\(reconnected) stillMissing=\(stillMissing), rescheduling")
            }
            await coordinator.synchronize()
        } catch {
            SmartWakeDebugLog.log("IMPORT FAILED kind=files: \(error.localizedDescription)")
            importError = error.localizedDescription
        }
    }

    private func importFolder(from url: URL) async {
        do {
            let playlist = try await SoundLibrary.shared.importFolder(from: url)
            importError = nil
            selectedSound = .random(playlist.id)
            let (reconnected, stillMissing) = SoundLibrary.shared.reconnectMissingPlaylistEntries()
            SmartWakeDebugLog.log("IMPORT DONE kind=folder songs=\(playlist.soundIDs.count) reconnected=\(reconnected) stillMissing=\(stillMissing), rescheduling")
            await coordinator.synchronize()
        } catch {
            importError = error.localizedDescription
        }
    }

    private func timestamp() -> String {
        Date.now.formatted(date: .omitted, time: .standard)
    }
}

struct PlaylistCreatorView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var showingDiscardConfirmation = false
    let onSave: (String, [UUID]) -> Void

    @State private var playlistName = ""
    @State private var selectedSoundIDs: Set<UUID> = []

    var body: some View {
        NavigationStack {
            List {
                Section("Playlist Name") {
                    TextField("Name", text: $playlistName)
                }

                Section("Select Songs") {
                    ForEach(SoundLibrary.shared.importedSounds) { sound in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(sound.name)
                                    .font(.body)
                                    .foregroundStyle(ThemeManager.shared.colors.primaryText)
                                Text("Imported")
                                    .font(.caption)
                                    .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                            }
                            Spacer()
                            if selectedSoundIDs.contains(sound.id) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(ThemeManager.shared.colors.accent)
                                    .font(.title2)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if selectedSoundIDs.contains(sound.id) {
                                selectedSoundIDs.remove(sound.id)
                            } else {
                                selectedSoundIDs.insert(sound.id)
                            }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(ThemeManager.shared.colors.background)
            .navigationTitle("Create Playlist")
            .safeAreaInset(edge: .bottom) {
                BottomActionsBar(
                    leadingActions: [
                        .icon("Cancel", systemImage: "xmark") { requestClose() }
                    ],
                    trailingActions: [
                        .icon("Save", systemImage: "checkmark") {
                            let trimmed = playlistName.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty, !selectedSoundIDs.isEmpty else { return }
                            onSave(trimmed, Array(selectedSoundIDs))
                            dismiss()
                        }
                    ]
                )
            }
        }
        .dynamicTypeSize(ThemeManager.shared.interfaceTextSize)
        .confirmationDialog("Discard playlist changes?", isPresented: $showingDiscardConfirmation, titleVisibility: .visible) {
            Button("Keep Editing", role: .cancel) { }
            Button("Discard Changes", role: .destructive) { dismiss() }
        }
        .edgeSwipeToClose(perform: requestClose)
    }

    private func requestClose() {
        if !playlistName.isEmpty || !selectedSoundIDs.isEmpty {
            showingDiscardConfirmation = true
        } else {
            dismiss()
        }
    }
}

struct PlaylistEditorView: View {
    @Environment(\.dismiss) private var dismiss
    private let initialPlaylist: Playlist
    private var playlist: Playlist {
        SoundLibrary.shared.playlists.first(where: { $0.id == initialPlaylist.id }) ?? initialPlaylist
    }
    let alarms: [AlarmRecord]
    let coordinator: AlarmCoordinator
    @State private var selectedSoundIDs: Set<UUID>
    @State private var initialSelectedSoundIDs: Set<UUID>
    @State private var sortOption: PlaylistSortOption
    @State private var playOrder: PlaylistPlayOrder
    @State private var playlistName: String = ""
    @State private var isEditingName = false
    @FocusState private var isPlaylistNameFocused: Bool
    @State private var showingDeleteConfirmation = false
    @State private var showingDiscardConfirmation = false
    
    // For adding songs
    @State private var showingDocumentPicker = false
    @State private var showingMySoundsPicker = false
    @State private var pickerMode: PickerMode = .files
    private enum PickerMode { case files, folder }
    @State private var importError: String?
    private let previewService = SoundPreviewService.shared

    init(playlist: Playlist, alarms: [AlarmRecord], coordinator: AlarmCoordinator) {
        self.initialPlaylist = playlist
        self.alarms = alarms
        self.coordinator = coordinator
        let initial = Set(playlist.selectedSoundIDs)
        self._selectedSoundIDs = State(initialValue: initial)
        self._initialSelectedSoundIDs = State(initialValue: initial)
        self._sortOption = State(initialValue: playlist.sortOption)
        self._playOrder = State(initialValue: playlist.playOrder)
        let liveName = SoundLibrary.shared.playlists.first(where: { $0.id == playlist.id })?.name ?? playlist.name
        self._playlistName = State(initialValue: liveName)
    }

    private var trimmedPlaylistName: String {
        playlistName.trimmingCharacters(in: .whitespacesAndNewlines)
    }


    private func commitPlaylistName() {
        let trimmed = trimmedPlaylistName
        guard !trimmed.isEmpty else { return }
        playlistName = trimmed
        SoundLibrary.shared.updatePlaylist(playlist, newName: trimmed)
        SmartWakeDebugLog.log("PLAYLIST EDIT renamed saved")
        isEditingName = false
        isPlaylistNameFocused = false
    }
    
    private func handlePickedFiles(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            SmartWakeDebugLog.log("ADD SONGS importer returned count=\(urls.count)")
            guard !urls.isEmpty else { return }
            if pickerMode == .files {
                Task {
                    await addImportedFiles(urls)
                }
            } else {
                // Folder mode
                guard let url = urls.first else { return }
                Task {
                    await addImportedFolder(url)
                }
            }
        case .failure(let error):
            importError = error.localizedDescription
        }
    }

    /// Import picked audio files as LINKED sounds (bookmarks to the original
    /// files, not copies) and add them only to THIS playlist.
    private func existingSound(for url: URL) -> ImportedSound? {
        SoundLibrary.shared.importedSounds.first { sound in
            guard let existingURL = SoundLibrary.shared.resolvedURL(for: sound) else {
                return sound.fileName.caseInsensitiveCompare(url.lastPathComponent) == .orderedSame
            }
            return existingURL.standardizedFileURL == url.standardizedFileURL
                || sound.fileName.caseInsensitiveCompare(url.lastPathComponent) == .orderedSame
        }
    }

    @discardableResult
    private func addImportedFiles(_ urls: [URL]) async -> Int {
        var added: [UUID] = []
        var reusedCount = 0
        var newImportedCount = 0
        var skippedCount = 0
        for url in urls {
            do {
                let sound: ImportedSound
                if let existing = existingSound(for: url) {
                    sound = existing
                    reusedCount += 1
                } else {
                    sound = try await SoundLibrary.shared.importMP3(from: url, playlistOnly: true)
                    newImportedCount += 1
                }
                added.append(sound.id)
            } catch {
                skippedCount += 1
                SmartWakeDebugLog.log("ADD SONGS failed file=\(url.lastPathComponent): \(error.localizedDescription)")
                importError = error.localizedDescription
            }
        }
        guard !added.isEmpty else {
            SmartWakeDebugLog.log("ADD SONGS reused=\(reusedCount) newImported=\(newImportedCount)")
            return skippedCount
        }
        let currentPlaylist = SoundLibrary.shared.playlists.first(where: { $0.id == playlist.id })
        var updatedSoundIDs = currentPlaylist?.soundIDs ?? []
        var updatedSelected = currentPlaylist?.selectedSoundIDs ?? []
        for id in added {
            if !updatedSoundIDs.contains(id) {
                updatedSoundIDs.append(id)
            }
            if !updatedSelected.contains(id) {
                updatedSelected.append(id)
            }
        }
        SoundLibrary.shared.updatePlaylist(playlist, newSoundIDs: updatedSoundIDs)
        selectedSoundIDs = Set(updatedSelected)
        SoundLibrary.shared.reconnectMissingPlaylistEntries()
        SmartWakeDebugLog.log("ADD SONGS reused=\(reusedCount) newImported=\(newImportedCount)")
        SmartWakeDebugLog.log("PLAYLIST EDIT tracks added count=\(added.count) total=\(updatedSoundIDs.count)")
        await coordinator.synchronize()
        return skippedCount
    }

    /// Import every audio file in the picked folder as LINKED sounds and add
    /// them to THIS playlist. Unlike the Sounds screen's "Import folder as
    /// playlist", NO new playlist is created - the songs join this one.
    private func addImportedFolder(_ folderURL: URL) async {
        let didStartAccess = folderURL.startAccessingSecurityScopedResource()
        defer { if didStartAccess { folderURL.stopAccessingSecurityScopedResource() } }

        importError = nil
        let scan = SoundLibrary.scanAudioFolder(folderURL)
        let skipped = await addImportedFiles(scan.urls)
        scan.log(root: folderURL, additionalSkipped: skipped)
        if scan.urls.isEmpty || skipped == scan.urls.count {
            let message = scan.emptyMessage(additionalSkipped: skipped)
            SmartWakeDebugLog.log("IMPORT FOLDER failed: \(message)")
            importError = SoundLibraryError.folderImportFailed(message).localizedDescription
        }
    }
    
    private func handlePickedFromLibrary(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard !urls.isEmpty else { return }
            // URLs from library picker are bookmark URLs, need to resolve them
            Task {
                let currentPlaylist = SoundLibrary.shared.playlists.first(where: { $0.id == playlist.id })
                var updatedSoundIDs = currentPlaylist?.soundIDs ?? []
                var updatedSelected = currentPlaylist?.selectedSoundIDs ?? []
                var addedCount = 0
                var reusedCount = 0
                for url in urls {
                    // Try to find the sound by resolving the bookmark
                    if let sound = existingSound(for: url) {
                        if !updatedSoundIDs.contains(sound.id) {
                            updatedSoundIDs.append(sound.id)
                        }
                        if !updatedSelected.contains(sound.id) {
                            updatedSelected.append(sound.id)
                        }
                        addedCount += 1
                        reusedCount += 1
                    }
                }
                SoundLibrary.shared.updatePlaylist(playlist, newSoundIDs: updatedSoundIDs)
                selectedSoundIDs = Set(updatedSelected)
                SmartWakeDebugLog.log("ADD SONGS reused=\(reusedCount) newImported=0")
                SmartWakeDebugLog.log("PLAYLIST add playlist=\(playlist.name) added=\(addedCount) source=library")
                await coordinator.synchronize()
            }
        case .failure(let error):
            importError = error.localizedDescription
        }
    }

    private var sortedSounds: [ImportedSound] {
        let sounds = playlist.soundIDs.compactMap { soundID in
            SoundLibrary.shared.importedSounds.first(where: { $0.id == soundID })
        }
        switch sortOption {
        case .name:
            return sounds.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .fileSize:
            return sounds.sorted { ($0.duration ?? 0) > ($1.duration ?? 0) }
        case .dateAdded:
            return sounds.sorted { $0.dateAdded > $1.dateAdded }
        case .dateModified:
            return sounds.sorted { $0.fileName > $1.fileName } // fallback to filename for modified
        }
    }

    private var playlistNameSection: some View {
        Section("Playlist Name") {
            if isEditingName {
                HStack {
                    TextField("Name", text: $playlistName)
                        .focused($isPlaylistNameFocused)
                        .onChange(of: playlistName) { _, _ in
                            SmartWakeDebugLog.log("PLAYLIST EDIT rename typed")
                        }
                    Spacer()
                    Button {
                        commitPlaylistName()
                    } label: {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(ThemeManager.shared.colors.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(trimmedPlaylistName.isEmpty)
                }
            } else {
                HStack {
                    Text(playlistName)
                        .font(.headline)
                    Spacer()
                    Image(systemName: "pencil")
                        .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    isEditingName = true
                    isPlaylistNameFocused = true
                }
            }
        }
    }
    
    private var playOrderSection: some View {
        Section {
            Picker("Play Order", selection: $playOrder) {
                ForEach(PlaylistPlayOrder.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            
            Picker("Sort By", selection: $sortOption) {
                ForEach(PlaylistSortOption.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            }
            .pickerStyle(.menu)
        }
    }
    
    private var addSongsSection: some View {
        Section("Add Songs") {
            Button {
                SmartWakeDebugLog.log("ADD SONGS tapped mode=files")
                pickerMode = .files
                showingDocumentPicker = true
            } label: {
                HStack {
                    Image(systemName: "doc.badge.plus")
                        .foregroundStyle(ThemeManager.shared.colors.accent)
                    Text("Add files")
                        .foregroundStyle(ThemeManager.shared.colors.accent)
                }
            }
            Button {
                SmartWakeDebugLog.log("ADD SONGS tapped mode=folder")
                pickerMode = .folder
                showingDocumentPicker = true
            } label: {
                HStack {
                    Image(systemName: "folder.badge.plus")
                        .foregroundStyle(ThemeManager.shared.colors.accent)
                    Text("Add folder")
                        .foregroundStyle(ThemeManager.shared.colors.accent)
                }
            }
            Button {
                showingMySoundsPicker = true
            } label: {
                HStack {
                    Image(systemName: "music.note.list")
                        .foregroundStyle(ThemeManager.shared.colors.accent)
                    Text("Add from my sounds")
                        .foregroundStyle(ThemeManager.shared.colors.accent)
                }
            }
        }
    }
    
    private var songsSection: some View {
        Section("Songs (\(selectedSoundIDs.count) of \(playlist.soundIDs.count + playlist.missingSongs.count) selected)") {
            ForEach(playlist.missingSongs, id: \.self) { missing in
                VStack(alignment: .leading) {
                    Text(missing.fileName)
                    Text("Needs re-import").font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(sortedSounds, id: \.id) { sound in
                HStack {
                    // Preview: plays this song; only one at a time
                    Button {
                        if previewService.playingSoundID == sound.fileName {
                            previewService.stop()
                        } else if let url = SoundLibrary.shared.resolvedURL(for: sound) {
                            previewService.play(url: url, id: sound.fileName)
                        }
                    } label: {
                        Image(systemName: previewService.playingSoundID == sound.fileName
                              ? "pause.circle.fill" : "play.circle")
                            .font(.title3)
                            .foregroundStyle(ThemeManager.shared.colors.accent)
                    }
                    .buttonStyle(.plain)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(sound.name)
                            .font(.body)
                            .foregroundStyle(ThemeManager.shared.colors.primaryText)
                        Text(sound.duration.map { String(format: "%.1f seconds", $0) } ?? "Unknown duration")
                            .font(.caption)
                            .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                    }
                    Spacer()
                    if selectedSoundIDs.contains(sound.id) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(ThemeManager.shared.colors.accent)
                            .font(.title2)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    if selectedSoundIDs.contains(sound.id) {
                        selectedSoundIDs.remove(sound.id)
                    } else {
                        selectedSoundIDs.insert(sound.id)
                    }
                }
            }
        }
    }
    
    private var selectAllSection: some View {
        Section {
            HStack {
                Button("Select All") {
                    selectedSoundIDs = Set(playlist.soundIDs)
                }
                .disabled(selectedSoundIDs.count == playlist.soundIDs.count)
                
                Spacer()
                
                Button("Deselect All") {
                    selectedSoundIDs.removeAll()
                }
                .disabled(selectedSoundIDs.isEmpty)
            }
        }
    }
    
    var body: some View {
        NavigationStack {
            List {
                playlistNameSection
                playOrderSection
                addSongsSection
                songsSection
                selectAllSection
            }
            .scrollContentBackground(.hidden)
            .background(ThemeManager.shared.colors.background)
            .navigationTitle(playlist.name)
            .onDisappear { previewService.stop() }
            // "My sounds" gets its own sheet attached to the List (a different
            // view from the fileImporter) so the two never fight to present.
            .sheet(isPresented: $showingMySoundsPicker) {
                MySoundsPickerView(playlist: playlist, selectedSoundIDs: $selectedSoundIDs)
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    Button("Delete playlist", role: .destructive) {
                        SmartWakeDebugLog.log("PLAYLIST DELETE tapped source=editor")
                        showingDeleteConfirmation = true
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)

                    BottomActionsBar(
                        leadingActions: [
                            .icon("Cancel", systemImage: "xmark") { requestCancelEditing() }
                        ],
                        trailingActions: [
                            .icon("Save", systemImage: "checkmark") {
                                commitPlaylistName()
                                let currentPlaylist = SoundLibrary.shared.playlists.first(where: { $0.id == playlist.id }) ?? playlist
                                var updatedPlaylist = currentPlaylist
                                updatedPlaylist.selectedSoundIDs = currentPlaylist.soundIDs.filter(selectedSoundIDs.contains)
                                updatedPlaylist.sortOption = sortOption
                                updatedPlaylist.playOrder = playOrder
                                SoundLibrary.shared.updatePlaylist(updatedPlaylist)
                                dismiss()
                            }
                        ]
                    )
                }
            }
        }
        .confirmationDialog("Delete playlist \"\(playlist.name)\"?", isPresented: $showingDeleteConfirmation, titleVisibility: .visible) {
            Button("Delete Playlist", role: .destructive) {
                _ = SoundLibrary.shared.deletePlaylist(playlist, referencedBy: alarms)
                SmartWakeDebugLog.log("PLAYLIST DELETE done")
                dismiss()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Removes this playlist. Its songs and any alarms that use it stay unchanged.")
        }
        .alert("Discard playlist changes?", isPresented: $showingDiscardConfirmation) {
            Button("Keep Editing", role: .cancel) { }
            Button("Discard Changes", role: .destructive) { cancelEditing() }
        }
        .dynamicTypeSize(ThemeManager.shared.interfaceTextSize)
        // Exactly ONE fileImporter in this view, on the OUTERMOST view. It is
        // driven by pickerMode (files or folder) plus one isPresented bool.
        .fileImporter(
            isPresented: $showingDocumentPicker,
            allowedContentTypes: pickerMode == .files ? [.mp3, .audio, .movie] : [.folder],
            allowsMultipleSelection: pickerMode == .files
        ) { result in
            handlePickedFiles(result)
        }
        .edgeSwipeToClose(perform: requestCancelEditing)
    }

    private func requestCancelEditing() {
        if selectedSoundIDs != initialSelectedSoundIDs ||
            sortOption != initialPlaylist.sortOption ||
            playOrder != initialPlaylist.playOrder ||
            trimmedPlaylistName != initialPlaylist.name {
            showingDiscardConfirmation = true
        } else {
            cancelEditing()
        }
    }

    private func cancelEditing() {
        selectedSoundIDs = initialSelectedSoundIDs
        dismiss()
    }
}

struct MySoundsPickerView: View {
    @Environment(\.dismiss) private var dismiss
    let playlist: Playlist
    @Binding var selectedSoundIDs: Set<UUID>
    private let preview = SoundPreviewService.shared
    
    private var availableSounds: [ImportedSound] {
        // Get all imported sounds not already in this playlist
        let existingIDs = playlist.soundIDs
        return SoundLibrary.shared.importedSounds.filter { !existingIDs.contains($0.id) }
    }
    
    var body: some View {
        NavigationStack {
            List {
                if availableSounds.isEmpty {
                    Section {
                        Text("No additional sounds available to add.")
                            .font(.caption)
                            .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                    }
                } else {
                    Section("Available Sounds") {
                        ForEach(availableSounds) { sound in
                            HStack {
                                // Preview
                                if let url = SoundLibrary.shared.resolvedURL(for: sound) {
                                    Button {
                                        if preview.playingSoundID == sound.fileName {
                                            preview.stop()
                                        } else {
                                            preview.play(url: url, id: sound.fileName)
                                        }
                                    } label: {
                                        Image(systemName: preview.playingSoundID == sound.fileName
                                              ? "pause.circle.fill" : "play.circle")
                                            .font(.title3)
                                            .foregroundStyle(ThemeManager.shared.colors.accent)
                                    }
                                    .buttonStyle(.plain)
                                }
                                
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(sound.name)
                                        .font(.body)
                                        .foregroundStyle(ThemeManager.shared.colors.primaryText)
                                    Text(sound.duration.map { String(format: "%.1f seconds", $0) } ?? "Unknown duration")
                                        .font(.caption)
                                        .foregroundStyle(ThemeManager.shared.colors.secondaryText)
                                }
                                Spacer()
                                if selectedSoundIDs.contains(sound.id) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(ThemeManager.shared.colors.accent)
                                        .font(.title2)
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if selectedSoundIDs.contains(sound.id) {
                                    selectedSoundIDs.remove(sound.id)
                                } else {
                                    selectedSoundIDs.insert(sound.id)
                                }
                            }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(ThemeManager.shared.colors.background)
            .navigationTitle("Add from My Sounds")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                BottomActionsBar(
                    leadingActions: [
                        .icon("Cancel", systemImage: "xmark") { dismiss() }
                    ],
                    trailingActions: [
                        .icon("Done", systemImage: "checkmark") { dismiss() }
                    ]
                )
            }
            .dynamicTypeSize(ThemeManager.shared.interfaceTextSize)
            .onDisappear { preview.stop() }
        }
        .edgeSwipeToClose()
    }
}

extension AlarmSound {
    /// Same wording as `displayName`, but with the playlist's real name when it can be found.
    /// `displayName` sits in the shared module (the widget compiles it too) and has no SoundLibrary.
    /// SoundLibrary is @MainActor, so the whole helper is too — every call site is a view body.
    @MainActor var appDisplayName: String {
        switch self {
        case .random(let playlistID):
            guard let playlist = SoundLibrary.shared.playlists.first(where: { $0.id == playlistID }) else {
                return displayName
            }
            return playlist.name
        case .precomposedPlaylist(let playlistID, _):
            guard let playlist = SoundLibrary.shared.playlists.first(where: { $0.id == playlistID }) else {
                return displayName
            }
            return playlist.name
        case .imported(let id):
            guard let sound = SoundLibrary.shared.importedSounds.first(where: { $0.id == id }) else {
                return displayName
            }
            return sound.name
        case .systemDefault, .builtIn:
            return displayName
        }
    }

    var systemFileName: String? {
        switch self {
        case .systemDefault, .imported, .random, .precomposedPlaylist: nil
        case .builtIn(let name): BuiltInSound.fileName(for: name)
        }
    }
}
