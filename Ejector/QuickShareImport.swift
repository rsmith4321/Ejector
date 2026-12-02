import Foundation

#if !APP_STORE
/// Destination copies survive source ejection. Eject permissions remain in the separate,
/// connection-bound ImportCompletionRegistry and are never restored from this history.
nonisolated struct QuickShareImport: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let profileID: String
    let deviceName: String
    let date: Date
    let folder: URL
    let destinationBookmark: Data
    let destinationVolumeID: String
    let originals: [MediaImportEngine.VerifiedMedia]
    // Optional for completed batches saved before destination-relative locations.
    var relativeFolderPath: String? = nil

    struct Location {
        let folder: URL
        let originals: [MediaImportEngine.VerifiedMedia]
    }

    enum FolderState: Equatable, Sendable {
        case available(sharingCopiesExist: Bool)
        case offline
    }

    static func relativePath(_ file: URL, within directory: URL) -> String? {
        let file = file.standardizedFileURL.path
        let directory = directory.standardizedFileURL.path
        if file == directory { return "" }
        let prefix = directory == "/" ? directory : directory + "/"
        guard file.hasPrefix(prefix) else { return nil }
        return String(file.dropFirst(prefix.count))
    }

    func resolveFolder(in destination: URL) throws -> URL {
        let resolved: URL
        if let relativeFolderPath {
            resolved = destination.appendingPathComponent(relativeFolderPath, isDirectory: true).standardizedFileURL
        } else {
            resolved = folder.standardizedFileURL
        }
        guard Self.relativePath(resolved, within: destination) != nil else {
            throw ImportFailure("The saved import folder moved. Relink the imported folder.")
        }
        return try Self.checkedFolder(resolved)
    }

    func location(in destination: URL) throws -> Location {
        try location(relinkedTo: resolveFolder(in: destination))
    }

    private static func checkedFolder(_ directory: URL) throws -> URL {
        let directory = directory.standardizedFileURL
        try MediaImportEngine.checkPath(directory)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ImportFailure("The saved import folder is unavailable. Connect the destination or relink the imported folder.")
        }
        return directory
    }

    func location(relinkedTo directory: URL) throws -> Location {
        let directory = try Self.checkedFolder(directory)
        let originals = try originals.map { item -> MediaImportEngine.VerifiedMedia in
            guard let path = Self.relativePath(item.url, within: folder), !path.isEmpty else {
                throw ImportFailure("A saved original is outside its import folder.")
            }
            return .init(url: directory.appendingPathComponent(path), sha256: item.sha256)
        }
        return Location(folder: directory, originals: originals)
    }

    func relinked(to location: Location, bookmark: Data, volumeID: String) -> Self {
        Self(id: id, profileID: profileID, deviceName: deviceName, date: date, folder: location.folder,
             destinationBookmark: bookmark, destinationVolumeID: volumeID, originals: location.originals, relativeFolderPath: "")
    }

    static func load(from url: URL) throws -> [Self] {
        try MediaImportEngine.checkPath(url)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return Array(try JSONDecoder().decode([Self].self, from: Data(contentsOf: url)).prefix(20))
    }

    static func save(_ imports: [Self], to url: URL) throws {
        try MediaImportEngine.checkPath(url)
        try JSONEncoder().encode(Array(imports.prefix(20))).write(to: url, options: .atomic)
    }
}
#endif
