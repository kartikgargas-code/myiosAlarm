import XCTest
@testable import AlarmClock

@MainActor
final class PlaylistBackupTests: XCTestCase {
    func testFolderScanFinds52NestedSongsInAlbumThenTrackOrder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let albums = [("House in the Woods", 10), ("Multiverse", 10), ("Night Train", 11),
                      ("Oasis", 11), ("Tranquil Trails", 10)]
        var expected: [URL] = []
        for (album, count) in albums {
            let folder = root.appendingPathComponent("Purrple Cat - \(album)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for track in 1...count {
                let url = folder.appendingPathComponent(String(format: "%02d. Purrple Cat - %@.mp3", track, album))
                try Data().write(to: url)
                expected.append(url)
            }
        }
        let scan = SoundLibrary.scanAudioFolder(root)
        XCTAssertEqual(scan.urls, expected)
        XCTAssertEqual(scan.audioFound, 52)
        XCTAssertEqual(scan.subfolders, 5)
        XCTAssertEqual(scan.maxDepth, 1)
        XCTAssertEqual(scan.skipped, 0)

        // All nested entries survive the same metadata round trip used for playlists.
        let songs = scan.urls.map { ImportedSound(name: $0.lastPathComponent, fileName: $0.lastPathComponent) }
        let playlist = Playlist(name: "02", soundIDs: songs.map(\.id), selectedSoundIDs: songs.map(\.id))
        let saved = try JSONDecoder().decode(Playlist.self, from: JSONEncoder().encode(playlist))
        let names = Dictionary(uniqueKeysWithValues: songs.map { ($0.id, $0.fileName) })
        let missing = SoundLibrary.restoredPlaylist(saved, existing: nil, names: names, available: [])
        XCTAssertEqual(missing.missingSongs.count, 52)
        let restored = SoundLibrary.restoredPlaylist(missing, existing: nil, names: names, available: songs)
        XCTAssertEqual(restored.soundIDs, playlist.soundIDs)
        XCTAssertEqual(restored.selectedSoundIDs, playlist.selectedSoundIDs)
        XCTAssertTrue(restored.missingSongs.isEmpty)
    }

    func testFolderScanHandlesFlatFilesDeepFoldersAndSkippedItems() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let deep = root.appendingPathComponent("Album/Disc/Extras")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        let flat = root.appendingPathComponent("Track.MP3")
        let nested = deep.appendingPathComponent("Deep.wav")
        for url in [flat, nested, root.appendingPathComponent("notes.txt"),
                    root.appendingPathComponent("playlist_cache.mp3"), root.appendingPathComponent(".hidden.mp3")] {
            try Data().write(to: url)
        }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("unreadable.mp3"),
                                                   withDestinationURL: root.appendingPathComponent("missing.mp3"))
        let scan = SoundLibrary.scanAudioFolder(root)
        XCTAssertEqual(scan.urls, [flat, nested])
        XCTAssertEqual(scan.subfolders, 3)
        XCTAssertEqual(scan.maxDepth, 3)
        XCTAssertEqual(scan.audioFound, 2)
        XCTAssertEqual(scan.skipped, 3)
        let absent = SoundLibrary.scanAudioFolder(root.appendingPathComponent("absent"))
        XCTAssertTrue(absent.urls.isEmpty)
        XCTAssertEqual(absent.skipped, 1)
        XCTAssertTrue(absent.emptyMessage().contains("found 0 audio files"))
        let error = SoundLibraryError.folderImportFailed(absent.emptyMessage()).localizedDescription
        XCTAssertEqual(error.components(separatedBy: "Folder import failed:").count, 2)
    }

    func testRestoreOverFirstFolderAndReconnectMissingSecondFolder() throws {
        let songs = (0..<143).map { ImportedSound(name: "Track \($0)", fileName: "\($0).mp3") }
        let ids = songs.map(\.id)
        let names = Dictionary(uniqueKeysWithValues: songs.map { ($0.id, $0.fileName) })
        let backedUp = Playlist(name: "Morning", soundIDs: ids, selectedSoundIDs: Array(ids.dropLast()))
        let local = Playlist(name: "Morning", soundIDs: Array(ids.prefix(123)))
        let partial = SoundLibrary.restoredPlaylist(backedUp, existing: local, names: names,
                                                   available: Array(songs.prefix(123)))
        XCTAssertEqual(partial.id, local.id)
        XCTAssertEqual(partial.soundIDs, local.soundIDs)
        XCTAssertEqual(partial.missingSongs.map(\.fileName), songs.suffix(20).map(\.fileName))
        XCTAssertEqual(partial.missingSongs.last?.wasSelected, false)

        let saved = try JSONDecoder().decode(Playlist.self, from: JSONEncoder().encode(partial))
        let full = SoundLibrary.restoredPlaylist(saved, existing: partial, names: names, available: songs)
        XCTAssertEqual(full.soundIDs, ids)
        XCTAssertEqual(full.selectedSoundIDs, backedUp.selectedSoundIDs)
        XCTAssertTrue(full.missingSongs.isEmpty)

        let fresh = SoundLibrary.restoredPlaylist(backedUp, existing: nil, names: names, available: [])
        XCTAssertEqual(fresh.missingSongs.map(\.fileName), songs.map(\.fileName))
        XCTAssertEqual(fresh.id, backedUp.id)
    }
}
