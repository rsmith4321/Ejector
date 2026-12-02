import Foundation
import Darwin

// Invoked only by run-exfat-import-integration.sh with a freshly created disk image.
@main struct ExFATImportIntegrationTests {
    private static let name = "generated-camera-clip.mp4"
    private static let media = Data(repeating: 73, count: 9_000_000)
    private static let stopStatus: Int32 = 77

    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 4 else { throw ImportFailure("Pass the fixture root, mounted fixture folder, and test case.") }
        let mode = args[3]
        let fixture = URL(fileURLWithPath: args[1], isDirectory: true)
        let mounted = URL(fileURLWithPath: args[2], isDirectory: true)
        guard fixture.lastPathComponent.hasPrefix("easy-eject-exfat-fixture."),
              MediaImportEngine.isWithin(mounted, fixture) else {
            throw ImportFailure("Refusing to use a location outside the generated fixture.")
        }

        let files = FileManager.default
        let source = fixture.appendingPathComponent("source", isDirectory: true)
        let destination = fixture.appendingPathComponent("destination", isDirectory: true)
        try files.createDirectory(at: source, withIntermediateDirectories: true)
        try files.createDirectory(at: destination, withIntermediateDirectories: true)
        let original = source.appendingPathComponent(name)
        let importer = MediaImportEngine(
            source: source,
            mediaFolder: mode == "nested-source" ? mounted : source,
            destination: mode.hasPrefix("nested-") ? destination : mounted,
            deleteOriginals: true,
            recoverTrash: false,
            cancellation: ImportCancellation(),
            validate: {},
            report: { _ in },
            audit: { print($0) }
        )

        switch mode {
        case "stop":
            try media.write(to: original)
            DeletionRaceHooks.afterFallbackPublishChunk = { _exit(stopStatus) }
            _ = try importer.run()
            throw ImportFailure("Stop seam did not run on the mounted ExFAT destination.")

        case "retry":
            try expect(Data(contentsOf: original) == media, "The interrupted copy must keep the original.")
            let result = try importer.run()
            let saved = result.folder.appendingPathComponent(name)
            try expect(result.newFiles == 1 && result.removedFiles == 1, "Retry must verify one new copy before source removal.")
            try expect(Data(contentsOf: saved) == media, "The intended camera filename must contain the verified clip.")
            let quarantines = try files.contentsOfDirectory(at: result.folder, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(".easy-eject-interrupted-") }
            try expect(quarantines.count == 1, "Retry must retain the unfinished file in a hidden recovery folder.")
            let partial = quarantines[0].appendingPathComponent(name)
            try expect(MediaImportEngine.stamp(partial).size == 4 * 1024 * 1024, "Recovered partial must be the first generated chunk.")
            try expect(!files.fileExists(atPath: original.path), "Verified removal must release source space.")
            print("PASS ExFAT retry after interruption and remount verifies the intended filename and quarantines the owned partial.")

        case "replace":
            try expect(Data(contentsOf: original) == media, "The interrupted copy must keep the original.")
            let candidates = try MediaImportEngine.files(mounted, includeHidden: false)
            guard let partial = candidates.first(where: { $0.lastPathComponent == name }) else {
                throw ImportFailure("Could not find the generated partial.")
            }
            try files.removeItem(at: partial)
            let unrelated = Data("Unrelated fixture".utf8)
            try unrelated.write(to: partial)
            let error = failed { _ = try importer.run() }
            try expect(error?.contains("Could not safely identify") == true, "Retry must refuse an unrelated replacement at the partial name.")
            try expect(Data(contentsOf: partial) == unrelated, "Retry must keep the unrelated replacement.")
            try expect(Data(contentsOf: original) == media, "Failed retry must keep the original.")
            print("PASS ExFAT retry refuses an unrelated replacement and preserves both files.")

        case "nested-source", "nested-destination":
            try media.write(to: original)
            let error = failed { _ = try importer.run() }
            try expect(error?.contains("mounted volume") == true, "Import must reject the nested mounted fixture.")
            try expect(Data(contentsOf: original) == media, "Rejecting the nested volume must preserve the source.")
            print("PASS \(mode) rejects the mounted image and retains the original.")

        default:
            throw ImportFailure("Unknown generated fixture case: \(mode)")
        }
    }

    private static func expect(_ result: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try result() else { throw ImportFailure(message) }
    }

    private static func failed(_ run: () throws -> Void) -> String? {
        do { try run(); return nil }
        catch { return error.localizedDescription }
    }
}
