import AppKit

nonisolated struct ImportReceipt: Codable, Identifiable, Sendable {
    enum Outcome: String, Codable { case running, completed, stopped }
    let id: UUID
    let date: Date
    let device: String
    var outcome: Outcome = .running
    var copied = 0
    var reused = 0
    var removed = 0
    var retained = 0
    var skipped: Int?
    var detail = ""
    let destinationPath: String
    let destinationBookmark: Data
    let destinationVolumeID: String
    let backupPath: String?
    var datedFolder: String?

    init(profile: DroneProfile) {
        id = UUID()
        date = Date()
        device = profile.name
        destinationPath = profile.destinationLabel
        destinationBookmark = profile.destinationBookmark
        destinationVolumeID = profile.destinationVolumeID
        backupPath = profile.backupFolder?.path
    }

    mutating func update(_ counts: MediaImportEngine.Counts) {
        copied = counts.newFiles
        reused = counts.reusedFiles
        removed = counts.removedFiles
        retained = counts.retainedFiles
        skipped = counts.skippedFiles
    }

    func write(in support: URL) throws {
        let dir = support.appendingPathComponent("Import Receipts", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: dir.appendingPathComponent(id.uuidString + ".json"), options: .atomic)
    }

    static func loadRecent(in support: URL) throws -> [Self] {
        let dir = support.appendingPathComponent("Import Receipts", isDirectory: true)
        guard FileManager.default.fileExists(atPath: dir.path) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])
            .filter { $0.pathExtension == "json" }
        let ordered = files.map { url in
            let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return (url, date ?? .distantPast)
        }.sorted { $0.1 > $1.1 }
        var recent: [Self] = []
        for (url, _) in ordered {
            if let record = try? JSONDecoder().decode(Self.self, from: Data(contentsOf: url)) {
                recent.append(record)
                if recent.count == 20 { break }
            }
        }
        return recent.sorted { $0.date > $1.date }
    }

    var status: String {
        switch outcome {
        case .running: "Interrupted"
        case .completed: "Complete"
        case .stopped: "Stopped"
        }
    }

    @MainActor func reveal() throws {
        let grant = try ScopedFolder(destinationBookmark)
        defer { grant.close() }
        guard try ImportVolumes.identity(grant.url) == destinationVolumeID else {
            throw ImportFailure("Reconnect the original destination drive to open this import.")
        }
        let folder = datedFolder.map { grant.url.appendingPathComponent($0) } ?? grant.url
        try MediaImportEngine.checkPath(folder)
        guard MediaImportEngine.isWithin(folder, grant.url), FileManager.default.fileExists(atPath: folder.path),
              NSWorkspace.shared.open(folder) else { throw ImportFailure("The saved folder is unavailable.") }
    }
}
