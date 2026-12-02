import Foundation

@main struct QuickShareSelectionTests {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let fm = FileManager.default
        let oldDestination = root.appendingPathComponent("old-name", isDirectory: true)
        let newDestination = root.appendingPathComponent("new-name", isDirectory: true)
        let oldBatchFolder = oldDestination.appendingPathComponent("2026-12-02", isDirectory: true)
        let newBatchFolder = newDestination.appendingPathComponent("2026-12-02", isDirectory: true)
        let cameraName = "DJI_20250101000000_0001_D.MP4"
        let oldOriginal = oldBatchFolder.appendingPathComponent("Camera B").appendingPathComponent(cameraName)
        let cameraA = newBatchFolder.appendingPathComponent("Camera A")
        let cameraB = newBatchFolder.appendingPathComponent("Camera B")
        try fm.createDirectory(at: cameraA, withIntermediateDirectories: true)
        try fm.createDirectory(at: cameraB, withIntermediateDirectories: false)
        let a = cameraA.appendingPathComponent(cameraName)
        let b = cameraB.appendingPathComponent(cameraName)
        try Data("Camera A".utf8).write(to: a)
        try Data("Camera B".utf8).write(to: b)
        let stabilizedB = EasyShareEngine.stabilizedSibling(b)
        try Data("Camera B export".utf8).write(to: stabilizedB)
        let token = ImportCancellation()
        let originalA = MediaImportEngine.VerifiedMedia(url: a, sha256: try MediaImportEngine.hash(a, cancellation: token))
        let originalB = MediaImportEngine.VerifiedMedia(url: b, sha256: try MediaImportEngine.hash(b, cancellation: token))
        let batch = QuickShareImport(id: "history", profileID: "id", deviceName: "DJI O4", date: Date(),
                                     folder: oldBatchFolder, destinationBookmark: Data(), destinationVolumeID: "fixture",
                                     originals: [.init(url: oldOriginal, sha256: originalB.sha256)],
                                     relativeFolderPath: "2026-12-02")
        let path = root.appendingPathComponent("history.json")
        try QuickShareImport.save([batch], to: path)
        let restored = try QuickShareImport.load(from: path)[0]
        let resolved = try restored.location(in: newDestination)
        precondition(resolved.folder == newBatchFolder && resolved.originals == [originalB])

        var legacy = restored
        legacy.relativeFolderPath = nil
        try QuickShareImport.save([legacy], to: path)
        let oldEntry = try QuickShareImport.load(from: path)[0]
        precondition(oldEntry.relativeFolderPath == nil)
        let relocated = try legacy.location(relinkedTo: newBatchFolder)
        let reconnected = legacy.relinked(to: relocated, bookmark: Data(), volumeID: "replacement")
        precondition(reconnected.relativeFolderPath == "" && reconnected.originals == [originalB])
        let reconnectedLocation = try reconnected.location(in: newBatchFolder)
        precondition(reconnectedLocation.originals == [originalB])
        print("PASS saved relative locations relocate under a renamed destination, and legacy entries can be relinked")

        let probe = root.appendingPathComponent("probe")
        try Data("""
            #!/bin/sh
            for clip do :; done
            case "$clip" in *"Camera A"*) duration=3 ;; *) duration=1 ;; esac
            printf '{"streams":[{"codec_type":"video","width":160,"height":120}],"format":{"duration":"%s","tags":{"encoder":"DJI O4P"}}}\\n' "$duration"
            """.utf8).write(to: probe)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: probe.path)
        let tools = EasyShareTools(ffmpeg: URL(fileURLWithPath: "/usr/bin/false"), ffprobe: probe, lut: probe)
        let engine = EasyShareEngine(tools: tools, preset: .hd, color: .standard, camera: .djiO4Pro,
                                     cancellation: token, validate: {}, report: { _ in }, audit: { _ in })
        let clips = try engine.availableClips(originals: [originalA, originalB], folder: newBatchFolder)
        precondition(clips.map(\.readiness) == [.stabilize, .ready])
        precondition(clips[1].input == stabilizedB)
        do {
            _ = try engine.run(originals: [originalA, originalB], folder: newBatchFolder, selections: [a: .standard])
            fatalError("A clip without its own stabilized export was selected")
        } catch let failure as ImportFailure {
            precondition(failure.message.contains("selected clip is unavailable"))
        }
        do {
            _ = try engine.run(originals: [originalA, originalB], folder: newBatchFolder, selections: [b: .standard])
            fatalError("The encoding stub should fail")
        } catch let failure as ImportFailure {
            precondition(failure.message.contains("encoder exited with 1"),
                         "Expected Camera B to proceed to encoding with its own verified master: \(failure.message)")
        }
        print("PASS same-name O4 originals in different folders keep independent readiness and pair with exact siblings")
    }
}
