import Foundation

/// Holds all folder grants for one frozen import. Each grant is released on failure or completion.
nonisolated struct ImportLocations: Sendable {
    let source: URL
    let media: URL
    let working: ScopedFolder
    let backup: ScopedFolder?
    let workingVolume: URL
    let backupVolume: URL?
    let refreshedProfile: DroneProfile
    #if APP_STORE
    let recordings: ScopedFolder
    let trash: ScopedFolder?
    #endif

    @MainActor init(source: URL, profile: DroneProfile, recoverTrash: Bool) throws {
        self.source = source
        var updated = profile
        #if APP_STORE
        guard let bookmark = profile.sourceBookmark else { throw ImportFailure("Choose the media folder again to grant access.") }
        recordings = try ScopedFolder(bookmark)
        trash = recoverTrash ? try CardAccess.shared.open(source) : nil
        media = recordings.url
        if let fresh = recordings.refreshedBookmark { updated.sourceBookmark = fresh }
        #else
        guard !profile.mediaPath.hasPrefix("/"), !profile.mediaPath.split(separator: "/").contains("..") else {
            throw ImportFailure("Choose a recording folder inside the enrolled device.")
        }
        media = source.appendingPathComponent(profile.mediaPath).standardizedFileURL
        #endif
        guard MediaImportEngine.isWithin(media, source), try ImportVolumes.identity(source) == profile.id else {
            throw ImportFailure("The recording folder no longer belongs to the enrolled device.")
        }
        #if APP_STORE
        guard try ImportVolumes.identity(media) == profile.id, try ImportVolumes.root(media).standardizedFileURL == source.standardizedFileURL else {
            throw ImportFailure("Choose the recording folder again on the original device.")
        }
        updated.mediaPath = String(media.path.dropFirst(source.path.count + 1))
        #endif
        working = try ScopedFolder(profile.destinationBookmark)
        workingVolume = try ImportVolumes.root(working.url)
        try ImportVolumes.requireIndependentDevices(source: source, destination: workingVolume)
        if let fresh = working.refreshedBookmark { updated.destinationBookmark = fresh }
        updated.destinationLabel = working.url.path
        if var selection = profile.backupFolder {
            let grant = try ScopedFolder(selection.bookmark)
            let volume = try ImportVolumes.root(grant.url)
            try ImportVolumes.requireIndependentDevices(source: source, destination: volume)
            try ImportVolumes.requireIndependentDevices(source: workingVolume, destination: volume)
            if let fresh = grant.refreshedBookmark { selection.bookmark = fresh }
            selection.path = grant.url.path
            updated.backupFolder = selection
            backup = grant
            backupVolume = volume
        } else {
            backup = nil
            backupVolume = nil
        }
        refreshedProfile = updated
        try validate()
    }

    var volumes: [URL] { [source, workingVolume] + [backupVolume].compactMap { $0 } }

    func validate() throws {
        try validate(source, volume: source, id: refreshedProfile.id)
        try validate(working.url, volume: workingVolume, id: refreshedProfile.destinationVolumeID)
        if let backup, let backupVolume, let selection = refreshedProfile.backupFolder {
            try validate(backup.url, volume: backupVolume, id: selection.volumeID)
        }
    }

    private func validate(_ url: URL, volume: URL, id: String) throws {
        guard try ImportVolumes.identity(url) == id, try ImportVolumes.root(url).standardizedFileURL == volume.standardizedFileURL else {
            throw ImportFailure("A source or destination volume disconnected or changed. Import stopped.")
        }
    }

    func close() {
        working.close()
        backup?.close()
        #if APP_STORE
        recordings.close()
        trash?.close()
        #endif
    }
}
