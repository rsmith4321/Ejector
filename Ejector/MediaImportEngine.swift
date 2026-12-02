import Foundation
import CryptoKit
import Darwin

nonisolated struct ImportFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

nonisolated struct ImportProgress: Sendable {
    var phase: String
    var file: String = ""
    var completed: Int = 0
    var total: Int = 0
    var fraction: Double = 0
}

nonisolated final class ImportCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func check() throws {
        lock.lock(); let value = cancelled; lock.unlock()
        if value { throw ImportFailure("Import stopped. Unverified originals remain on the device.") }
    }
}

nonisolated struct MediaImportEngine {
    let source: URL
    let mediaFolder: URL
    let destination: URL
    let deleteOriginals: Bool
    let recoverTrash: Bool
    let cancellation: ImportCancellation
    let validate: () throws -> Void
    let report: (ImportProgress) -> Void
    let audit: (String) throws -> Void
    var videosOnly = false
    var cleanLayout = false
    var sourceIdentifier = ""
    var includePreviews = true
    var secondaryDestination: URL? = nil
    var reportCounts: (Counts) throws -> Void = { _ in }
    var keepAllSources = false

    struct VerifiedMedia: Codable, Equatable, Sendable { let url: URL; let sha256: String }
    struct Result {
        let files: Int
        let bytes: Int64
        let folder: URL
        var note = ""
        var hasSelectedMedia = false
        var verifiedMedia: [VerifiedMedia] = []
        var newFiles = 0
        var reusedFiles = 0
        var removedFiles = 0
        var retainedFiles = 0
        var secondaryFolder: URL?
    }

    struct Counts {
        var newFiles = 0
        var reusedFiles = 0
        var removedFiles = 0
        var retainedFiles = 0
        var skippedFiles = 0
    }

    struct Preview {
        let files: Int
        let newFiles: Int
        let reusedFiles: Int
        let bytes: Int64
        let requiredBytes: Int64
        let secondaryRequiredBytes: Int64?
        let eligibleForRemoval: Int
        let skippedFiles: Int
        fileprivate let fingerprint: Data
        fileprivate let keepsAllSources: Bool
    }

    private struct Selection {
        let media: [URL]
        let trashFiles: [URL]
        let indexes: [URL]
        let deletable: Set<URL>
        let preserveStructure: Bool
        let stamps: [URL: Stamp]
        let bytes: Int64
        let skippedFiles: Int

        var items: [URL] { media + trashFiles + indexes }
    }

    private struct DestinationPlan {
        let root: URL
        let device: dev_t
        let dated: URL
        let targets: [URL: URL]
    }
    struct Stamp: Codable, Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanos: Int
        let changeSeconds: Int
        let changeNanos: Int
    }

    static func stamp(_ url: URL) throws -> Stamp {
        var s = stat()
        guard lstat(url.path, &s) == 0, (s.st_mode & S_IFMT) == S_IFREG else {
            throw ImportFailure("Cannot read a regular file: \(url.lastPathComponent)")
        }
        return stamp(s)
    }

    static func stamp(_ s: stat) -> Stamp {
        Stamp(device: s.st_dev, inode: s.st_ino, size: s.st_size,
              seconds: s.st_mtimespec.tv_sec, nanos: s.st_mtimespec.tv_nsec,
              changeSeconds: s.st_ctimespec.tv_sec, changeNanos: s.st_ctimespec.tv_nsec)
    }

    // Opens a checked folder and confirms the kernel resolved exactly that path.
    // Later work through the descriptor stays in this folder even if an ancestor
    // is swapped for a link; O_NOFOLLOW alone only covers the final component.
    static func openPinnedDirectory(_ url: URL) throws -> Int32 {
        let path = url.standardizedFileURL.path
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ImportFailure("Cannot open \(path): \(String(cString: strerror(errno)))") }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0, String(cString: buffer) == path else {
            close(fd); throw ImportFailure("A folder changed while it was in use: \(path)")
        }
        return fd
    }

    private static let pendingRemovalPrefix = ".easy-eject-pending-removal-"
    private static let pendingRemovalMarker = ".easy-eject-recovery-v1"

    static func isPendingRemovalName(_ name: String) -> Bool {
        name.hasPrefix(pendingRemovalPrefix) &&
            UUID(uuidString: String(name.dropFirst(pendingRemovalPrefix.count))) != nil
    }

    private final class RecoveryFolder {
        let url: URL
        let parent: Int32
        let directory: Int32
        let lock: Int32

        init(_ url: URL, parent: Int32, directory: Int32, lock: Int32) {
            self.url = url
            self.parent = parent
            self.directory = directory
            self.lock = lock
        }

        deinit { close(lock); close(directory); close(parent) }

        static func open(_ url: URL, create: Bool, device: dev_t) throws -> RecoveryFolder {
            let parent = try openPinnedDirectory(url.deletingLastPathComponent())
            var directory: Int32 = -1
            var marker: Int32 = -1
            do {
                var parentEntry = stat(), recoveryEntry = stat()
                guard fstat(parent, &parentEntry) == 0, parentEntry.st_dev == device else {
                    throw ImportFailure("The original recovery path changed volumes. Originals kept.")
                }
                let name = url.lastPathComponent
                if create && mkdirat(parent, name, 0o700) != 0 {
                    throw ImportFailure("Could not prepare a recovery folder. Originals kept.")
                }
                directory = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard directory >= 0, fstat(directory, &recoveryEntry) == 0, recoveryEntry.st_dev == device else {
                    throw ImportFailure("Could not open the recovery folder: \(url.path)")
                }
                marker = openat(directory, pendingRemovalMarker, (create ? O_CREAT | O_EXCL | O_RDWR : O_RDONLY) | O_NOFOLLOW | O_CLOEXEC, 0o600)
                var metadata = stat()
                guard marker >= 0, fstat(marker, &metadata) == 0,
                      (metadata.st_mode & S_IFMT) == S_IFREG,
                      flock(marker, LOCK_EX | LOCK_NB) == 0 else {
                    throw ImportFailure("A pending original recovery is busy or could not be opened: \(url.path)")
                }
                if create && (fsync(directory) != 0 || fsync(parent) != 0) {
                    throw ImportFailure("Could not flush the recovery folder. Originals kept.")
                }
                return RecoveryFolder(url, parent: parent, directory: directory, lock: marker)
            } catch {
                if marker >= 0 { close(marker) }
                if directory >= 0 { close(directory) }
                close(parent)
                throw error
            }
        }

        func sync() throws {
            guard fsync(directory) == 0, fsync(parent) == 0 else {
                throw ImportFailure("Cannot flush the original recovery folders. Remaining originals are recoverable on the source device.")
            }
        }

        func stage(_ name: String) -> Bool {
            if renameatx_np(parent, name, directory, name, UInt32(RENAME_EXCL)) == 0 { return true }
            guard errno == ENOTSUP else { return false }
            // ExFAT cannot do an exclusive rename. This target is in the randomly named,
            // newly created recovery directory locked by this operation.
            var unexpected = stat()
            guard fstatat(directory, name, &unexpected, AT_SYMLINK_NOFOLLOW) != 0,
                  errno == ENOENT else { return false }
            return renameat(parent, name, directory, name) == 0
        }

        func restore(_ name: String, expected: Stamp? = nil) throws {
            var entry = stat()
            guard fstatat(directory, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
                  (entry.st_mode & S_IFMT) == S_IFREG,
                  expected == nil || stamp(entry) == expected else {
                throw ImportFailure("Could not locate \(name) in the recovery folder: \(url.path).")
            }
            if renameatx_np(directory, name, parent, name, UInt32(RENAME_EXCL)) != 0 {
                guard errno == ENOTSUP else {
                    throw ImportFailure("Could not put \(name) back without replacing another item. The original is recoverable from \(url.path).")
                }
                try restoreByCopying(name, expected: entry)
            }
            try sync()
        }

        private func restoreByCopying(_ name: String, expected: stat) throws {
            // Restoring to the visible folder must never overwrite a new recording.
            let source = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard source >= 0 else { throw ImportFailure("The original is recoverable from \(url.path).") }
            defer { close(source) }
            var original = stat()
            guard fstat(source, &original) == 0, stamp(original) == stamp(expected) else {
                throw ImportFailure("The original changed in recovery: \(url.path).")
            }
            let output = openat(parent, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard output >= 0 else {
                throw ImportFailure("Could not restore \(name) without overwriting another item. The original is recoverable from \(url.path).")
            }
            defer { close(output) }
            var outputStamp = stat()
            var complete = false
            defer {
                var current = stat()
                if !complete, fstat(output, &outputStamp) == 0,
                   fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                   current.st_dev == outputStamp.st_dev, current.st_ino == outputStamp.st_ino {
                    _ = unlinkat(parent, name, 0)
                }
            }
            guard fcopyfile(source, output, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_STAT)) == 0,
                  fsync(output) == 0,
                  fstat(source, &original) == 0, stamp(original) == stamp(expected),
                  fstat(output, &outputStamp) == 0, outputStamp.st_size == original.st_size else {
                throw ImportFailure("Could not finish restoring \(name). The original is recoverable from \(url.path).")
            }
            var visible = stat()
            guard fstatat(parent, name, &visible, AT_SYMLINK_NOFOLLOW) == 0, stamp(visible) == stamp(outputStamp),
                  fsync(parent) == 0 else {
                throw ImportFailure("The restored filename changed or could not be flushed. The original is recoverable from \(url.path).")
            }
            complete = true
            guard fstatat(directory, name, &original, AT_SYMLINK_NOFOLLOW) == 0, stamp(original) == stamp(expected),
                  unlinkat(directory, name, 0) == 0 else {
                throw ImportFailure("The restored file is visible, with another copy at \(url.path).")
            }
        }

        func closeIfEmpty() {
            // List the pinned folder itself. An unrelated name replacement must not clear its recovery marker.
            let listing = dup(directory)
            guard listing >= 0 else { return }
            guard let entries = fdopendir(listing) else { close(listing); return }
            defer { closedir(entries) }
            rewinddir(entries)
            while true {
                errno = 0
                guard let entry = readdir(entries) else {
                    if errno != 0 { return }
                    break
                }
                let name = withUnsafePointer(to: entry.pointee.d_name) {
                    String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
                }
                if name != ".", name != "..", name != pendingRemovalMarker { return }
            }
            var opened = stat(), current = stat()
            guard fstat(directory, &opened) == 0,
                  fstatat(parent, url.lastPathComponent, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  opened.st_dev == current.st_dev, opened.st_ino == current.st_ino,
                  unlinkat(directory, pendingRemovalMarker, 0) == 0 else { return }
            _ = unlinkat(parent, url.lastPathComponent, AT_REMOVEDIR)
            _ = fsync(parent)
        }
    }

    private final class PendingOriginals {
        private var folders: [URL: RecoveryFolder] = [:]
        private var files: [URL: (folder: RecoveryFolder, stamp: Stamp)] = [:]

        func add(_ source: URL, expected: Stamp) throws -> URL {
            let parent = source.deletingLastPathComponent()
            let name = source.lastPathComponent
            let folder: RecoveryFolder
            if let existing = folders[parent] { folder = existing }
            else {
                let recovery = parent.appendingPathComponent(pendingRemovalPrefix + UUID().uuidString, isDirectory: true)
                do { folder = try RecoveryFolder.open(recovery, create: true, device: expected.device) }
                catch { throw ImportFailure("A folder changed before deletion. Original kept: \(name)") }
                folders[parent] = folder
            }
            #if EASY_EJECT_TEST_SEAMS
            DeletionRaceHooks.afterParentPinned?()
            #endif
            var entry = stat(), staged = stat()
            guard fstatat(folder.parent, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
                  (entry.st_mode & S_IFMT) == S_IFREG, stamp(entry) == expected,
                  folder.stage(name) else {
                throw ImportFailure("A file changed before deletion. Original kept: \(name)")
            }
            guard fstatat(folder.directory, name, &staged, AT_SYMLINK_NOFOLLOW) == 0,
                  (staged.st_mode & S_IFMT) == S_IFREG,
                  staged.st_ino == entry.st_ino, staged.st_dev == entry.st_dev else {
                throw ImportFailure("The original changed while preparing removal. Check the recovery folder: \(folder.url.path)")
            }
            files[source] = (folder, stamp(staged))
            try folder.sync()
            return folder.url.appendingPathComponent(name)
        }

        func commit(_ source: URL) throws {
            guard let (folder, expected) = files[source] else {
                throw ImportFailure("Could not find the staged original. Removal stopped.")
            }
            let name = source.lastPathComponent
            var entry = stat()
            guard fstatat(folder.directory, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
                  (entry.st_mode & S_IFMT) == S_IFREG, stamp(entry) == expected,
                  unlinkat(folder.directory, name, 0) == 0 else {
                throw ImportFailure("The recovered original changed or could not be removed. Check \(folder.url.path).")
            }
            files.removeValue(forKey: source)
            try folder.sync()
        }

        func restore() throws {
            var failures: [String] = []
            for (source, entry) in files {
                do { try entry.folder.restore(source.lastPathComponent, expected: entry.stamp) }
                catch { failures.append(error.localizedDescription) }
            }
            if !failures.isEmpty { throw ImportFailure(failures.joined(separator: " ")) }
        }

        deinit { for folder in folders.values { folder.closeIfEmpty() } }
    }

    private func pendingRecoveryFolders() throws -> [URL] {
        let sourceDevice = try Self.directoryDevice(source)
        func find(in folder: URL, includeHidden: Bool) throws -> [URL] {
            try cancellation.check()
            try Self.checkPath(folder)
            guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
            guard try Self.directoryDevice(folder) == sourceDevice else {
                throw ImportFailure("The recording path crosses another mounted volume: \(folder.path). Originals kept.")
            }
            var found: [URL] = []
            for entry in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
                let name = entry.lastPathComponent
                if Self.isPendingRemovalName(name), try entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory == true {
                    guard try Self.directoryDevice(entry) == sourceDevice else {
                        throw ImportFailure("The recovery folder is on another volume: \(entry.path). Originals kept.")
                    }
                    found.append(entry)
                } else if includeHidden || !name.hasPrefix(".") {
                    let values = try entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    if values.isDirectory == true && values.isSymbolicLink != true {
                        found += try find(in: entry, includeHidden: includeHidden)
                    }
                }
            }
            return found
        }
        var folders = try find(in: mediaFolder, includeHidden: false)
        if recoverTrash { folders += try find(in: trash, includeHidden: true) }
        return Array(Set(folders)).sorted { $0.path < $1.path }
    }

    private static func hasPendingOriginals(in folder: URL) throws -> Bool {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0 != pendingRemovalMarker }
    }

    func hasInterruptedRemovals() throws -> Bool {
        try validateRoots()
        return try pendingRecoveryFolders().contains(where: Self.hasPendingOriginals)
    }

    func restoreInterruptedRemovals() throws {
        try validateRoots()
        let sourceDevice = try Self.directoryDevice(source)
        for url in try pendingRecoveryFolders() {
            try validate(); try cancellation.check()
            let entries = try FileManager.default.contentsOfDirectory(atPath: url.path)
            // A process can stop after creating the directory but before writing the marker.
            if entries.isEmpty { continue }
            let folder = try RecoveryFolder.open(url, create: false, device: sourceDevice)
            for name in entries.sorted() where name != Self.pendingRemovalMarker {
                try validate(); try cancellation.check()
                try folder.restore(name)
                try audit("Restored original after interrupted import | \(url.deletingLastPathComponent().appendingPathComponent(name).path)")
            }
            folder.closeIfEmpty()
        }
    }

    static func checkPath(_ url: URL) throws {
        var p = url.standardizedFileURL
        while p.path != "/" {
            var s = stat()
            if lstat(p.path, &s) == 0 {
                guard (s.st_mode & S_IFMT) != S_IFLNK else {
                    throw ImportFailure("A symbolic link is not allowed in an import path: \(p.path)")
                }
            } else if errno != ENOENT {
                throw ImportFailure("Cannot access \(p.path): \(String(cString: strerror(errno)))")
            }
            p.deleteLastPathComponent()
        }
    }

    static func isWithin(_ child: URL, _ root: URL) -> Bool {
        let p = child.standardizedFileURL.path, r = root.standardizedFileURL.path
        return p == r || p.hasPrefix(r == "/" ? "/" : r + "/")
    }

    private static func directoryDevice(_ folder: URL) throws -> dev_t {
        try checkPath(folder)
        var entry = stat()
        guard lstat(folder.path, &entry) == 0, (entry.st_mode & S_IFMT) == S_IFDIR else {
            throw ImportFailure("Folder unavailable: \(folder.path)")
        }
        return entry.st_dev
    }

    private static func checkDestinationPath(_ url: URL, device: dev_t) throws {
        try checkPath(url)
        var path = url
        while true {
            var entry = stat()
            if lstat(path.path, &entry) == 0 {
                guard entry.st_dev == device else {
                    throw ImportFailure("The copy path is on a different mounted volume: \(url.path). Originals kept.")
                }
                return
            }
            guard errno == ENOENT, path.path != "/" else {
                throw ImportFailure("Cannot check the destination volume for \(url.path). Originals kept.")
            }
            path.deleteLastPathComponent()
        }
    }

    static func files(_ root: URL, includeHidden: Bool, pending: ((URL) throws -> Void)? = nil,
                      device: dev_t? = nil) throws -> [URL] {
        try checkPath(root)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) else {
            throw ImportFailure("Folder unavailable: \(root.path)")
        }
        guard isDirectory.boolValue else { throw ImportFailure("Not a folder: \(root.path)") }
        if let device, try directoryDevice(root) != device {
            throw ImportFailure("The recording path crosses another mounted volume: \(root.path). Originals kept.")
        }
        var result: [URL] = []
        // Copy every regular file in the selected media folder, including RAW and sidecars.
        // Explicit recursion surfaces permission errors instead of silently returning an empty scan.
        for item in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
            let v = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard v.isSymbolicLink != true else { throw ImportFailure("Symbolic link found on device: \(item.lastPathComponent)") }
            if v.isDirectory == true && isPendingRemovalName(item.lastPathComponent) {
                if let device, try directoryDevice(item) != device {
                    throw ImportFailure("The recovery folder is on another volume: \(item.path). Originals kept.")
                }
                try pending?(item)
                continue
            }
            if !includeHidden && item.lastPathComponent.hasPrefix(".") { continue }
            if v.isDirectory == true { result += try files(item, includeHidden: includeHidden, pending: pending, device: device) }
            else {
                let entry = try stamp(item)
                guard device == nil || device == entry.device else {
                    throw ImportFailure("The recording path crosses another mounted volume: \(item.path). Originals kept.")
                }
                result.append(item)
            }
        }
        return result.sorted { $0.path < $1.path }
    }

    // Unknown files are preserved in a camera-folder backup, never discarded or
    // made eligible for source deletion by an extension we do not understand.
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "insv", "lrv", "avi", "mkv", "mts", "m2ts", "m2t", "mpg", "mpeg", "mxf", "360", "braw", "r3d", "crm"]
    static let photoExtensions: Set<String> = ["jpg", "jpeg", "gif", "bmp", "webp", "avif", "jxl", "gpr", "heic", "heif", "hif", "png", "tif", "tiff", "dng", "insp", "arw", "srf", "sr2", "cr2", "cr3", "crw", "nef", "nrw", "orf", "rw2", "raw", "raf", "pef", "srw", "x3f", "3fr", "fff", "iiq", "rwl", "mos", "mrw", "kdc", "dcr", "erf", "mef", "mdc", "mpo"]
    static let videoSidecarExtensions: Set<String> = ["srt", "thm", "lrf", "xmp", "xml", "rmd", "bim", "sidecar", "gyro", "bbl", "bfl", "gcsv"]
    static let structuredFolders: Set<String> = ["AVCHD", "BDMV", "BPAV", "XDROOT", "M4ROOT", "PXROOT", "CINEROOT", "CRM", "XFVC", "CONTENTS", "VIDEO_TS", "AUDIO_TS", "PROXY", "PROXIES"]
    static let structuredExtensions: Set<String> = ["mts", "m2ts", "m2t", "mxf", "r3d", "crm", "ari", "arx", "cif", "sif", "mpl", "cpi"]

    static func isDeviceIndex(_ file: URL) -> Bool { file.lastPathComponent.lowercased() == "fileinfo_list.list" }
    static func normalized(_ text: String) -> String { text.precomposedStringWithCanonicalMapping.lowercased() }
    static func stem(_ file: URL) -> String { normalized(file.deletingPathExtension().path) }

    static func selectedFiles(_ files: [URL], videosOnly: Bool) -> [URL] {
        let candidates = files.filter { !isDeviceIndex($0) }
        guard videosOnly else { return candidates }
        let photoStems = Set(candidates.filter { photoExtensions.contains($0.pathExtension.lowercased()) }.map(stem))
        // A same-name still/MOV pair may be a Live Photo. Preserve both for the photo app.
        let masters = candidates.filter { videoExtensions.contains($0.pathExtension.lowercased()) && $0.pathExtension.lowercased() != "lrv" && !photoStems.contains(stem($0)) }
        let masterKeys = Set(masters.map { normalized($0.deletingLastPathComponent().path) + "/" + association($0) })
        let videos = masters + candidates.filter {
            $0.pathExtension.lowercased() == "lrv" && masterKeys.contains(normalized($0.deletingLastPathComponent().path) + "/" + association($0))
        }
        let videoStems = Set(videos.map(stem))
        let videoPaths = Set(videos.map { normalized($0.path) })
        let otherStems = Set(candidates.filter {
            !videoExtensions.contains($0.pathExtension.lowercased()) && !videoSidecarExtensions.contains($0.pathExtension.lowercased())
        }.map(stem))
        let videoSet = Set(videos)
        return candidates.filter { file in
            if videoSet.contains(file) { return true }
            guard videoSidecarExtensions.contains(file.pathExtension.lowercased()) else { return false }
            let key = stem(file)
            return videoPaths.contains(key) || (videoStems.contains(key) && !otherStems.contains(key))
        }
    }

    static func knownMedia(_ file: URL) -> Bool {
        let ext = file.pathExtension.lowercased()
        return videoExtensions.contains(ext) || photoExtensions.contains(ext) || ["wav", "mp3", "aac", "m4a"].contains(ext)
    }

    static func recognizedFiles(_ files: [URL]) -> Set<URL> {
        let masters = files.filter { knownMedia($0) && $0.pathExtension.lowercased() != "lrv" }
        let masterKeys = Set(masters.filter { videoExtensions.contains($0.pathExtension.lowercased()) }.map { normalized($0.deletingLastPathComponent().path) + "/" + association($0) })
        let media = masters + files.filter { $0.pathExtension.lowercased() == "lrv" && masterKeys.contains(normalized($0.deletingLastPathComponent().path) + "/" + association($0)) }
        let mediaSet = Set(media)
        let keys = Set(media.map(stem)).union(media.map { normalized($0.path) })
        return Set(files.filter { mediaSet.contains($0) || (videoSidecarExtensions.contains($0.pathExtension.lowercased()) && keys.contains(stem($0))) })
    }

    static func isStructuredComponent(_ name: String) -> Bool {
        structuredFolders.contains(name.uppercased()) || ["rdc", "rdm"].contains(URL(fileURLWithPath: name).pathExtension.lowercased())
    }

    static func isOptionalPreview(_ file: URL, root: URL) -> Bool {
        let directories = [root.lastPathComponent] + Array(file.pathComponents.dropFirst(root.pathComponents.count).dropLast())
        // Metadata/proxies inside a required recording package are a unit, not optional clutter.
        let required = directories.contains { isStructuredComponent($0) && !["PROXY", "PROXIES"].contains($0.uppercased()) }
        guard !required else { return false }
        return ["lrv", "lrf", "thm"].contains(file.pathExtension.lowercased()) || directories.contains { ["PROXY", "PROXIES"].contains($0.uppercased()) }
    }

    // Include the complete support tree for a recognized recording package; these
    // may contain thumbnail JPGs/audio/XML that are not standalone photo imports.
    // Only actual selected video/companions are eligible for deletion in video-only.
    func selectedMedia(_ files: [URL], root: URL) -> [URL] {
        let candidates = includePreviews ? files : files.filter { !Self.isOptionalPreview($0, root: root) }
        let ordinary = Set(Self.selectedFiles(candidates, videosOnly: videosOnly))
        guard videosOnly else { return candidates.filter { !Self.isDeviceIndex($0) } }
        let rootPackage = Self.isStructuredComponent(root.lastPathComponent) || root.lastPathComponent.uppercased() == "PRIVATE"
        let packageFiles = candidates.filter { file in
            rootPackage || file.pathComponents.dropFirst(root.pathComponents.count).dropLast().contains(where: Self.isStructuredComponent)
        }
        let hasP2 = packageFiles.contains { $0.pathComponents.contains(where: { $0.uppercased() == "CONTENTS" }) }
        let included = ordinary.union(packageFiles)
        return candidates.filter { !Self.isDeviceIndex($0) && (included.contains($0) || (hasP2 && $0.lastPathComponent.uppercased() == "LASTCLIP.TXT")) }
    }

    func completePackageSelected(_ files: [URL]) -> Bool {
        // Optional GoPro Proxy folders can be preserved from an ordinary DCIM selection.
        let hardMarker: (String) -> Bool = { Self.isStructuredComponent($0) && !["PROXY", "PROXIES"].contains($0.uppercased()) }
        let required = mediaFolder.pathComponents.dropFirst(source.pathComponents.count).contains(where: hardMarker) || files.contains { file in
            file.pathComponents.dropFirst(mediaFolder.pathComponents.count).contains(where: hardMarker) || Self.structuredExtensions.contains(file.pathExtension.lowercased()) || ["pro.prj", "lastclip.txt", "index.bdm"].contains(file.lastPathComponent.lowercased())
        }
        if !required { return true }
        if mediaFolder.standardizedFileURL == source.standardizedFileURL { return true }
        // P2's sibling LASTCLIP.TXT and RED reel parents require the full card.
        return ["PRIVATE", "AVCHD", "BPAV", "M4ROOT", "XDROOT", "PXROOT", "CINEROOT", "CRM", "XFVC"].contains(mediaFolder.lastPathComponent.uppercased())
    }

    func supportsVideoPackages(_ files: [URL], root: URL) -> Bool {
        let rootPackage = Self.isStructuredComponent(root.lastPathComponent) || root.lastPathComponent.uppercased() == "PRIVATE"
        return !files.contains { file in
            if file.lastPathComponent.lowercased() == "pro.prj" { return true }
            guard Self.structuredExtensions.contains(file.pathExtension.lowercased()) else { return false }
            return !rootPackage && !file.pathComponents.dropFirst(root.pathComponents.count).dropLast().contains(where: Self.isStructuredComponent)
        }
    }

    func needsCameraStructure(_ files: [URL]) -> Bool {
        if mediaFolder.pathComponents.dropFirst(source.pathComponents.count).contains(where: Self.isStructuredComponent) { return true }
        return files.contains { file in
            let relative = file.pathComponents.dropFirst(mediaFolder.pathComponents.count)
            return relative.contains(where: Self.isStructuredComponent) || Self.structuredExtensions.contains(file.pathExtension.lowercased()) ||
                ["pro.prj", "lastclip.txt", "index.bdm"].contains(file.lastPathComponent.lowercased())
        }
    }

    // A semantic stem collision also matters: clip.MOV from one folder must not
    // acquire another folder's clip.XMP merely because the full filenames differ.
    static func association(_ file: URL) -> String {
        var key = normalized(file.deletingPathExtension().lastPathComponent)
        if videoSidecarExtensions.contains(file.pathExtension.lowercased()), videoExtensions.contains(URL(fileURLWithPath: key).pathExtension) {
            key = URL(fileURLWithPath: key).deletingPathExtension().lastPathComponent
        }
        if let range = key.range(of: "^(?:pro_vid|vid|lrv|img)_([0-9]{8}_[0-9]{6})_(?:[0-9]{2}_)?([0-9]+)$", options: .regularExpression) {
            let value = String(key[range]).split(separator: "_")
            let date = value.firstIndex(where: { $0.count == 8 && $0.allSatisfy(\.isNumber) })!
            return "insta-" + value[date] + "-" + value[date + 1] + "-" + value.last!
        }
        if key.range(of: "^g[hxl][0-9]{6}$", options: .regularExpression) != nil { return "gopro-" + key.dropFirst(2) }
        return key
    }

    private func fingerprint(_ files: [URL], root: URL) throws -> String {
        var hash = SHA256()
        hash.update(data: Data((sourceIdentifier.isEmpty ? source.path : sourceIdentifier).utf8))
        for file in files.sorted(by: { $0.path < $1.path }) {
            try validate(); try cancellation.check()
            let relative = String(file.path.dropFirst(root.path.count + 1))
            hash.update(data: Data(("\n" + relative + ":" + (try Self.hash(file, cancellation: cancellation))).utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined().prefix(24).description
    }

    private func targetConflicts(_ file: URL, _ target: URL, device: dev_t) throws -> Bool {
        try Self.checkDestinationPath(target, device: device)
        guard FileManager.default.fileExists(atPath: target.path) else { return false }
        let savedHash = try Self.hash(target, cancellation: cancellation)
        let conflicts = try savedHash != Self.hash(file, cancellation: cancellation)
        return try conflicts && !hasOwnedPartial(at: target, savedHash: savedHash)
    }

    private func preservedTargets(_ files: [URL], root: URL, folder: URL, device: dev_t, snapshot: Bool = false) throws -> [URL: URL] {
        var targetRoot = folder
        let keys = files.map { Self.normalized(String($0.path.dropFirst(root.path.count + 1))) }
        guard Set(keys).count == keys.count else { throw ImportFailure("Names differ only by case or Unicode form. Keep originals and use a case-sensitive destination with a camera-specific transfer tool.") }
        var conflict = snapshot
        if !conflict {
            for file in files where try targetConflicts(file, folder.appendingPathComponent(String(file.path.dropFirst(root.path.count + 1))), device: device) { conflict = true }
        }
        if conflict { targetRoot = folder.appendingPathComponent("Additional media").appendingPathComponent(try fingerprint(files, root: root)) }
        return Dictionary(uniqueKeysWithValues: files.map { ($0, targetRoot.appendingPathComponent(String($0.path.dropFirst(root.path.count + 1)))) })
    }

    // Camera filenames remain unchanged in every layout, including collision and
    // Trash paths. A conflicting group gets its own folder, never individual suffixes.
    private func cleanTargets(_ files: [URL], dated: URL, device: dev_t) throws -> [URL: URL] {
        let groups = Dictionary(grouping: files, by: { $0.deletingLastPathComponent() })
        let associations = Dictionary(grouping: files, by: Self.association)
        let existing = FileManager.default.fileExists(atPath: dated.path) ? try FileManager.default.contentsOfDirectory(at: dated, includingPropertiesForKeys: nil).filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true } : []
        var result: [URL: URL] = [:]
        for parent in groups.keys.sorted(by: { $0.path < $1.path }) {
            let group = groups[parent]!.sorted { $0.path < $1.path }
            let names = Set(group.map { Self.normalized($0.lastPathComponent) })
            guard names.count == group.count else { throw ImportFailure("Names differ only by case or Unicode form. Originals kept; use a camera-specific transfer tool.") }
            let keys = Set(group.map(Self.association))
            var conflict = group.contains { Set((associations[Self.association($0)] ?? []).map { $0.deletingLastPathComponent() }).count > 1 }
            if existing.contains(where: { keys.contains(Self.association($0)) && !names.contains(Self.normalized($0.lastPathComponent)) }) { conflict = true }
            for file in group where try targetConflicts(file, dated.appendingPathComponent(file.lastPathComponent), device: device) { conflict = true }
            var folder = dated
            if conflict { folder = dated.appendingPathComponent("Additional media").appendingPathComponent(try fingerprint(group, root: mediaFolder)) }
            for file in group { result[file] = folder.appendingPathComponent(file.lastPathComponent) }
        }
        return result
    }

    static func hash(_ url: URL, cancellation: ImportCancellation, progress: (Double) -> Void = { _ in }) throws -> String {
        let total = try stamp(url).size
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw ImportFailure("Cannot open \(url.lastPathComponent): \(String(cString: strerror(errno)))") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var hash = SHA256(), done: Int64 = 0
        var more = true
        while more {
            try cancellation.check()
            // FileHandle returns autoreleased chunks. Without a pool per chunk a whole import,
            // which runs as one block on the import queue, keeps every chunk it read in memory.
            try autoreleasepool {
                guard let data = try handle.read(upToCount: 4 * 1024 * 1024), !data.isEmpty else { more = false; return }
                hash.update(data: data); done += Int64(data.count)
                progress(total == 0 ? 1 : Double(done) / Double(total))
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func flushSavedCopy(_ url: URL) throws {
        // Reused copies need the same durability gate as a newly written file.
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw ImportFailure("Cannot open the saved copy for a storage flush. Original kept.") }
        defer { close(fd) }
        guard fcntl(fd, F_FULLFSYNC) == 0 else { throw ImportFailure("Could not flush the saved copy to storage. Original kept.") }
        let parent = open(url.deletingLastPathComponent().path, O_RDONLY)
        guard parent >= 0 else { throw ImportFailure("Cannot open the destination directory. Original kept.") }
        defer { close(parent) }
        guard fsync(parent) == 0 else { throw ImportFailure("Could not flush the destination directory. Original kept.") }
    }

    private func mediaFiles(pending: ((URL) throws -> Void)? = nil, device: dev_t) throws -> [URL] {
        try Self.checkPath(mediaFolder)
        var info = stat()
        if lstat(mediaFolder.path, &info) != 0 && errno == ENOENT {
            // Do not mislabel an unavailable folder or unreadable card as empty.
            // Full-card access may be unavailable in the Store edition; that remains an error.
            let cardFiles = try Self.files(source, includeHidden: false, pending: pending, device: device)
            if cardFiles.allSatisfy(Self.isDeviceIndex) { return [] }
        }
        return try Self.files(mediaFolder, includeHidden: false, pending: pending, device: device)
    }

    private var trash: URL {
        source.appendingPathComponent(".Trashes/\(getuid())", isDirectory: true)
    }

    private func validateRoots() throws {
        try validate(); try cancellation.check()
        try Self.checkPath(source); try Self.checkPath(mediaFolder)
        guard Self.isWithin(mediaFolder, source) else { throw ImportFailure("Choose a recording folder on the source device.") }
        if recoverTrash && Self.isWithin(mediaFolder, source.appendingPathComponent(".Trashes")) {
            throw ImportFailure("Choose a recording folder outside Device Trash before enabling Trash recovery.")
        }
        for folder in [destination] + [secondaryDestination].compactMap({ $0 }) {
            try Self.checkPath(folder)
            guard !Self.isWithin(folder, source), !Self.isWithin(source, folder) else {
                throw ImportFailure("Source and destination must be separate folders on different volumes.")
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw ImportFailure("A chosen import destination is unavailable: \(folder.lastPathComponent)")
            }
        }
        if let secondaryDestination,
           Self.isWithin(destination, secondaryDestination) || Self.isWithin(secondaryDestination, destination) {
            throw ImportFailure("Choose a separate folder for the second destination.")
        }
    }

    private func selectFiles(checkingPending: Bool = false, device: dev_t) throws -> Selection {
        let pending: ((URL) throws -> Void)? = checkingPending ? { url in
            if try Self.hasPendingOriginals(in: url) {
                throw ImportFailure("Restore the interrupted import’s originals before previewing or importing this card.")
            }
        } : nil
        report(ImportProgress(phase: "Scanning"))
        let scanned = try mediaFiles(pending: pending, device: device)
        let structured = needsCameraStructure(includePreviews ? scanned : scanned.filter { !Self.isOptionalPreview($0, root: mediaFolder) })
        if structured && (!completePackageSelected(scanned) || (videosOnly && !supportsVideoPackages(scanned, root: mediaFolder))) {
            throw ImportFailure("This selection is part of a camera recording package. Select the complete camera folder or whole card so audio, metadata and clips stay together. For unrecognized or multi-camera packages, use All media and sidecars. No files were removed.")
        }
        let media = selectedMedia(scanned, root: mediaFolder)
        let indexes = scanned.filter(Self.isDeviceIndex)
        let recognized = Self.recognizedFiles(media)
        let preserveStructure = structured || (!videosOnly && media.contains { !recognized.contains($0) })
        var trashFiles: [URL] = []
        var scannedTrashCount = 0
        if recoverTrash {
            // Probe the parent with a throwing directory read. fileExists alone can hide permission denial.
            let parent = source.appendingPathComponent(".Trashes")
            if try FileManager.default.contentsOfDirectory(atPath: source.path).contains(".Trashes") {
                let names = try FileManager.default.contentsOfDirectory(atPath: parent.path)
                if names.contains(String(getuid())) {
                    let scannedTrash = try Self.files(trash, includeHidden: true, pending: pending, device: device)
                    scannedTrashCount = scannedTrash.count
                    if videosOnly && needsCameraStructure(scannedTrash) && !supportsVideoPackages(scannedTrash, root: trash) { throw ImportFailure("Device Trash contains a structured camera recording. Turn off Trash recovery or use All media and sidecars; no files were removed.") }
                    trashFiles = selectedMedia(scannedTrash, root: trash)
                }
            }
        }
        let items = media + trashFiles + indexes
        var stamps: [URL: Stamp] = [:]
        var bytes: Int64 = 0
        for file in items {
            try cancellation.check()
            let before = try Self.stamp(file)
            guard before.device == device else { throw ImportFailure("The recording volume changed. Originals kept.") }
            guard stamps.updateValue(before, forKey: file) == nil else {
                throw ImportFailure("The recording and Device Trash selections overlap. Choose separate folders.")
            }
            bytes += before.size
        }
        let deletable = videosOnly ? Set(Self.selectedFiles(media + trashFiles, videosOnly: true)) : recognized.union(Self.recognizedFiles(trashFiles))
        return Selection(media: media, trashFiles: trashFiles, indexes: indexes, deletable: deletable,
                         preserveStructure: preserveStructure, stamps: stamps, bytes: bytes,
                         skippedFiles: scanned.count + scannedTrashCount - items.count)
    }

    private func destinationPlans(for selection: Selection) throws -> [DestinationPlan] {
        report(ImportProgress(phase: "Preparing import"))
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let day = formatter.string(from: Date())
        return try ([destination] + [secondaryDestination].compactMap { $0 }).map { root in
            try planDestination(root, day: day, selection: selection)
        }
    }

    private func planDestination(_ root: URL, day: String, selection: Selection) throws -> DestinationPlan {
        let device = try Self.directoryDevice(root)
        let dated = root.appendingPathComponent(day, isDirectory: true)
        try Self.checkDestinationPath(dated, device: device)
        let media = selection.media
        let mediaTargets: [URL: URL]
        if selection.preserveStructure {
            let snapshot = dated.appendingPathComponent("Camera originals").appendingPathComponent(try fingerprint(media, root: mediaFolder))
            mediaTargets = try preservedTargets(media, root: mediaFolder, folder: mediaFolder == source ? snapshot : snapshot.appendingPathComponent(mediaFolder.lastPathComponent), device: device)
        } else {
            mediaTargets = cleanLayout ? try cleanTargets(media, dated: dated, device: device) : try preservedTargets(media, root: mediaFolder, folder: dated, device: device)
        }
        var targets = mediaTargets
        targets.merge(try preservedTargets(selection.trashFiles, root: trash, folder: dated.appendingPathComponent("Recovered Device Trash"), device: device)) { current, _ in current }
        for file in selection.indexes {
            let relative = String(file.path.dropFirst(mediaFolder.path.count + 1))
            targets[file] = dated.appendingPathComponent(".easy-eject-metadata").appendingPathComponent(try fingerprint([file], root: mediaFolder)).appendingPathComponent(relative)
        }
        for target in targets.values { try Self.checkDestinationPath(target, device: device) }
        return DestinationPlan(root: root, device: device, dated: dated, targets: targets)
    }

    private func willRemove(_ file: URL, selection: Selection, trashFiles: Set<URL>) -> Bool {
        !keepAllSources && selection.deletable.contains(file) && (deleteOriginals || trashFiles.contains(file))
    }

    private struct ApprovalItem: Encodable {
        let source: String
        let stamp: Stamp
        let sha256: String
        let destinations: [String]
    }

    private func approvalFingerprint(selection: Selection, plans: [DestinationPlan], hashes: [URL: String]) throws -> Data {
        let items = try selection.items.map { file in
            guard let stamp = selection.stamps[file], let sha = hashes[file] else {
                throw ImportFailure("Import plan is incomplete. Originals kept.")
            }
            return ApprovalItem(source: file.path, stamp: stamp, sha256: sha, destinations: plans.compactMap { $0.targets[file]?.path })
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let settings = [deleteOriginals, recoverTrash, videosOnly, cleanLayout, includePreviews]
        let identity = [source.path, mediaFolder.path, sourceIdentifier] + plans.flatMap { [$0.dated.path, String($0.device)] }
        var hash = SHA256()
        hash.update(data: try encoder.encode(identity))
        hash.update(data: try encoder.encode(settings))
        hash.update(data: try encoder.encode(items))
        return Data(hash.finalize())
    }

    func preview() throws -> Preview {
        try validateRoots()
        let sourceDevice = try Self.directoryDevice(source)
        let selection = try selectFiles(checkingPending: true, device: sourceDevice)
        let plans = try destinationPlans(for: selection)
        let trashFiles = Set(selection.trashFiles)
        var reused = 0
        var required = Array(repeating: Int64(0), count: plans.count)
        var hashes: [URL: String] = [:]
        var removal = 0
        for file in selection.items {
            try validate(); try cancellation.check()
            let targets = plans.compactMap { $0.targets[file] }
            guard targets.count == plans.count else { throw ImportFailure("Import plan is incomplete. Originals kept.") }
            guard let before = selection.stamps[file] else { throw ImportFailure("Import plan is incomplete. Originals kept.") }
            let sha = try Self.hash(file, cancellation: cancellation)
            hashes[file] = sha
            var allReused = true
            for (index, target) in targets.enumerated() {
                try Self.checkDestinationPath(target, device: plans[index].device)
                if FileManager.default.fileExists(atPath: target.path) {
                    if try Self.hash(target, cancellation: cancellation) == sha { continue }
                }
                required[index] += before.size
                allReused = false
            }
            if allReused { reused += 1 }
            guard try Self.stamp(file) == before else { throw ImportFailure("A recording changed during preview. Try again.") }
            if willRemove(file, selection: selection, trashFiles: trashFiles) { removal += 1 }
        }
        let fingerprint = try approvalFingerprint(selection: selection, plans: plans, hashes: hashes)
        return Preview(files: selection.items.count, newFiles: selection.items.count - reused, reusedFiles: reused,
                       bytes: selection.bytes, requiredBytes: required[0], secondaryRequiredBytes: required.dropFirst().first,
                       eligibleForRemoval: removal, skippedFiles: selection.skippedFiles, fingerprint: fingerprint, keepsAllSources: keepAllSources)
    }

    func run(approvedPreview: Preview? = nil) throws -> Result {
        try validateRoots()
        if approvedPreview == nil { try restoreInterruptedRemovals() }
        let sourceDevice = try Self.directoryDevice(source)
        let selection = try selectFiles(checkingPending: true, device: sourceDevice)
        let plans = try destinationPlans(for: selection)
        var approvedHashes: [URL: String] = [:]
        if let approvedPreview {
            for file in selection.items {
                try validate(); try cancellation.check()
                guard try Self.stamp(file) == selection.stamps[file] else {
                    throw ImportFailure("The import changed since preview. Preview it again. Originals kept.")
                }
                approvedHashes[file] = try Self.hash(file, cancellation: cancellation)
                guard try Self.stamp(file) == selection.stamps[file] else {
                    throw ImportFailure("The import changed since preview. Preview it again. Originals kept.")
                }
            }
            guard !approvedPreview.keepsAllSources || keepAllSources,
                  try approvalFingerprint(selection: selection, plans: plans, hashes: approvedHashes) == approvedPreview.fingerprint else {
                throw ImportFailure("The import changed since preview. Preview it again. Originals kept.")
            }
        }
        let media = selection.media, trashFiles = selection.trashFiles, indexes = selection.indexes
        let items = selection.items, totalBytes = selection.bytes
        let trashSet = Set(trashFiles), indexSet = Set(indexes)
        var counts = Counts(retainedFiles: items.count, skippedFiles: selection.skippedFiles)
        try reportCounts(counts)
        var completedBytes: Int64 = 0
        var retainedStamps: [URL: Stamp] = [:]
        var savedStamps: [URL: Stamp] = [:]
        var removals: [(source: URL, before: Stamp, sha256: String, copies: [URL: Stamp])] = []
        var verifiedMedia: [VerifiedMedia] = []
        for (index, file) in items.enumerated() {
            try cancellation.check(); try validate()
            guard let before = selection.stamps[file], try Self.stamp(file) == before else {
                throw ImportFailure("A recording changed during planning. Original kept: \(file.lastPathComponent)")
            }
            func progress(_ phase: String, _ overall: Double) {
                report(ImportProgress(phase: phase, file: file.lastPathComponent, completed: index,
                                      total: items.count, fraction: totalBytes == 0 ? 0 : (Double(completedBytes) + Double(before.size) * overall) / Double(totalBytes)))
            }
            progress("Checking", 0)
            let sha = try approvedHashes[file] ?? Self.hash(file, cancellation: cancellation) { progress("Checking", 0.20 * $0) }
            guard try Self.stamp(file) == before else { throw ImportFailure("Source changed while reading. Original kept: \(file.lastPathComponent)") }
            var copies: [URL: Stamp] = [:]
            var allReused = true
            for (destinationIndex, plan) in plans.enumerated() {
                guard let target = plan.targets[file] else { throw ImportFailure("Import plan is incomplete. Originals kept.") }
                let stageStart = 0.20 + 0.80 * Double(destinationIndex) / Double(plans.count)
                let stageDuration = 0.80 / Double(plans.count)
                let copy = try save(file, to: target, within: plan, sha: sha, before: before) { phase, fraction in
                    let bounded = min(1, max(0, fraction))
                    let withinCopy = phase == "Importing" ? 0.60 * bounded : 0.60 + 0.20 * bounded
                    progress(phase, stageStart + stageDuration * withinCopy)
                }
                let saved = copy.url
                try validate(); try Self.checkPath(file); try Self.checkDestinationPath(saved, device: plan.device)
                let savedBefore = try Self.stamp(saved)
                guard savedBefore.device == plan.device else {
                    throw ImportFailure("A saved file is on another volume. Original kept: \(file.lastPathComponent)")
                }
                let savedHash = try Self.hash(saved, cancellation: cancellation) {
                    progress("Verifying", stageStart + stageDuration * (0.80 + 0.20 * min(1, max(0, $0))))
                }
                guard savedHash == sha, try Self.stamp(saved) == savedBefore,
                      try Self.stamp(file) == before else { throw ImportFailure("Verification failed. Original kept: \(file.lastPathComponent)") }
                try Self.flushSavedCopy(saved)
                savedStamps[saved] = savedBefore
                copies[saved] = savedBefore
                allReused = allReused && copy.reused
                try audit("Verified SHA256 \(sha) | \(file.path) -> \(saved.path)")
                if destinationIndex == 0 && !indexSet.contains(file) {
                    verifiedMedia.append(VerifiedMedia(url: saved, sha256: sha))
                }
            }
            if allReused { counts.reusedFiles += 1 }
            else { counts.newFiles += 1 }
            try reportCounts(counts)
            try cancellation.check(); try validate()
            if willRemove(file, selection: selection, trashFiles: trashSet) {
                removals.append((file, before, sha, copies))
            }
            if !indexSet.contains(file) { retainedStamps[file] = before }
            completedBytes += before.size
            report(ImportProgress(phase: "Imported", file: file.lastPathComponent, completed: index + 1,
                                  total: items.count, fraction: totalBytes == 0 ? 1 : Double(completedBytes) / Double(totalBytes)))
        }
        // Recheck the selected manifest before deletion as well as before eject.
        // In video-only mode, unrelated photos and their edits do not block completion.
        func checkManifest(_ root: URL, expected: [URL], hidden: Bool) throws {
            let current = selectedMedia(try root == mediaFolder && !hidden ? mediaFiles(device: sourceDevice) : Self.files(root, includeHidden: hidden, device: sourceDevice), root: root)
            guard Set(current) == Set(expected) else { throw ImportFailure("Device contents changed. Import again before deleting or ejecting; originals kept.") }
            for file in expected {
                guard try Self.stamp(file) == selection.stamps[file] else { throw ImportFailure("A recording changed during import. Originals kept.") }
            }
        }
        try checkManifest(mediaFolder, expected: media, hidden: false)
        if recoverTrash && FileManager.default.fileExists(atPath: trash.path) { try checkManifest(trash, expected: trashFiles, hidden: true) }
        func checkCopies(_ copies: [URL: Stamp]) throws {
            try validate()
            for (saved, expected) in copies {
                try cancellation.check(); try Self.checkPath(saved)
                guard (try? Self.stamp(saved)) == expected else {
                    throw ImportFailure("A saved file disappeared or changed. Remaining originals were kept. Import again.")
                }
            }
        }
        let staged = PendingOriginals()
        let removed = Set(removals.map(\.source))
        do {
            for (index, entry) in removals.enumerated() {
                try cancellation.check()
                try Self.checkPath(entry.source); try checkCopies(entry.copies)
                guard try Self.stamp(entry.source) == entry.before else {
                    throw ImportFailure("A file changed before deletion. Remaining originals kept.")
                }
                #if EASY_EJECT_TEST_SEAMS
                DeletionRaceHooks.afterFinalStamp?()
                #endif
                let pendingFile = try staged.add(entry.source, expected: entry.before)
                report(ImportProgress(phase: "Checking originals before removal", file: entry.source.lastPathComponent,
                                      completed: index, total: removals.count, fraction: Double(index) / Double(removals.count)))
                guard try Self.hash(pendingFile, cancellation: cancellation) == entry.sha256 else {
                    throw ImportFailure("A recording changed before removal. Originals kept.")
                }
            }

            let remaining = selectedMedia(try mediaFiles(device: sourceDevice), root: mediaFolder)
            guard Set(remaining) == Set(media).subtracting(removed) else {
                throw ImportFailure("Device contents changed. Import again before ejecting.")
            }
            for (file, stamp) in retainedStamps where !removed.contains(file) {
                guard try Self.stamp(file) == stamp else {
                    throw ImportFailure("A recording changed after copying. Import again before ejecting.")
                }
            }
            if recoverTrash, FileManager.default.fileExists(atPath: trash.path) {
                let remainingTrash = selectedMedia(try Self.files(trash, includeHidden: true, device: sourceDevice), root: trash)
                guard Set(remainingTrash) == Set(trashFiles).subtracting(removed) else {
                    throw ImportFailure("Device Trash changed. Import again before ejecting.")
                }
            }

            // Originals remain recoverable until every saved copy still matches after staging.
            #if EASY_EJECT_TEST_SEAMS
            DeletionRaceHooks.afterStaging?()
            #endif
            try checkCopies(savedStamps)
            for entry in removals {
                try checkCopies(entry.copies)
                try staged.commit(entry.source)
                counts.removedFiles += 1; counts.retainedFiles -= 1
                try reportCounts(counts)
                try audit("Removed verified source | \(entry.source.path)")
            }
            try checkCopies(savedStamps)
            try validate(); try cancellation.check()
        } catch {
            do { try staged.restore() }
            catch let recoveryError {
                throw ImportFailure("\(error.localizedDescription) \(recoveryError.localizedDescription)")
            }
            if counts.removedFiles > 0 {
                throw ImportFailure("\(error.localizedDescription) \(counts.removedFiles) verified originals had already been permanently removed.")
            }
            throw error
        }
        var notes: [String] = []
        if selection.preserveStructure { notes.append("Camera folders preserved for compatibility.") }
        if !indexes.isEmpty { notes.append("Device index backed up in .easy-eject-metadata and retained on device.") }
        if !includePreviews { notes.append("Optional previews left on device; required package files preserved.") }
        if videosOnly { notes.append("Photos and unrecognized files left on device.") }
        else if deleteOriginals && media.contains(where: { !selection.deletable.contains($0) }) { notes.append("Unrecognized files kept on device.") }
        return Result(files: items.count, bytes: totalBytes, folder: plans[0].dated, note: notes.joined(separator: " "), hasSelectedMedia: !media.isEmpty || !trashFiles.isEmpty,
                      verifiedMedia: verifiedMedia, newFiles: counts.newFiles, reusedFiles: counts.reusedFiles,
                      removedFiles: counts.removedFiles, retainedFiles: counts.retainedFiles, secondaryFolder: plans.dropFirst().first?.dated)
    }

    private static let publishingAttribute = "com.easyeject.pending-publish"

    private struct PublishingCopy: Codable {
        struct Birth: Codable, Equatable {
            let seconds: Int
            let nanos: Int

            init(_ entry: stat) {
                seconds = entry.st_birthtimespec.tv_sec
                nanos = entry.st_birthtimespec.tv_nsec
            }
        }

        let file: String
        let sha256: String
        let token: UUID
        var birth: Birth?
    }

    private static func publishingMarker(for target: URL) -> String {
        let digest = SHA256.hash(data: Data(normalized(target.lastPathComponent).utf8))
        return ".easy-eject-publishing-" + digest.map { String(format: "%02x", $0) }.joined() + ".partial"
    }

    private static func readPublishingMarker(_ fd: Int32, target: URL) throws -> PublishingCopy {
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try input.read(upToCount: 4096),
              let record = try? JSONDecoder().decode(PublishingCopy.self, from: data),
              normalized(record.file) == normalized(target.lastPathComponent) else {
            throw ImportFailure("Could not identify an interrupted destination copy at \(target.path). Check the file before importing again.")
        }
        return record
    }

    private static func ownsPublishedFile(_ fd: Int32, entry: stat, record: PublishingCopy) -> Bool {
        let token = Array(record.token.uuidString.utf8)
        var persisted = Array(repeating: UInt8(0), count: token.count)
        let count = persisted.withUnsafeMutableBytes {
            fgetxattr(fd, publishingAttribute, $0.baseAddress, $0.count, 0, 0)
        }
        return count == token.count && persisted == token && record.birth == PublishingCopy.Birth(entry)
    }

    private func hasOwnedPartial(at target: URL, savedHash: String) throws -> Bool {
        let parent = try Self.openPinnedDirectory(target.deletingLastPathComponent())
        defer { close(parent) }
        let marker = openat(parent, Self.publishingMarker(for: target), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if marker < 0 {
            if errno == ENOENT { return false }
            throw ImportFailure("Could not check the interrupted copy at \(target.path).")
        }
        defer { close(marker) }
        guard flock(marker, LOCK_SH | LOCK_NB) == 0 else {
            throw ImportFailure("A destination copy is still in progress: \(target.path).")
        }
        let record = try Self.readPublishingMarker(marker, target: target)
        if savedHash == record.sha256 { return false }
        let partial = openat(parent, target.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard partial >= 0 else { throw ImportFailure("Could not read the interrupted copy at \(target.path).") }
        defer { close(partial) }
        var entry = stat()
        guard fstat(partial, &entry) == 0, (entry.st_mode & S_IFMT) == S_IFREG,
              Self.ownsPublishedFile(partial, entry: entry, record: record) else {
            throw ImportFailure("Could not safely identify the interrupted copy at \(target.path). Move it elsewhere only after checking whether you need it.")
        }
        return true
    }

    private func inspectInterruptedPublish(at target: URL, expectedSHA: String) throws {
        let folder = target.deletingLastPathComponent()
        let markerName = Self.publishingMarker(for: target)
        var markerEntry = stat()
        if lstat(folder.appendingPathComponent(markerName).path, &markerEntry) != 0, errno == ENOENT { return }
        let parent = try Self.openPinnedDirectory(folder)
        defer { close(parent) }
        let marker = openat(parent, markerName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if marker < 0 {
            if errno == ENOENT { return }
            throw ImportFailure("Could not check the interrupted copy at \(target.path).")
        }
        defer { close(marker) }
        guard flock(marker, LOCK_EX | LOCK_NB) == 0 else {
            throw ImportFailure("A destination copy is still in progress: \(target.path).")
        }
        let record = try Self.readPublishingMarker(marker, target: target)
        let name = target.lastPathComponent
        let partial = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if partial >= 0 {
            defer { close(partial) }
            var entry = stat()
            guard fstat(partial, &entry) == 0, (entry.st_mode & S_IFMT) == S_IFREG else {
                throw ImportFailure("Could not read the interrupted copy at \(target.path).")
            }
            let savedHash = try Self.hash(target, cancellation: cancellation)
            if savedHash == expectedSHA || savedHash == record.sha256 {
                // A complete older copy still belongs at this name even if the next clip differs.
                if Self.ownsPublishedFile(partial, entry: entry, record: record) { _ = fremovexattr(partial, Self.publishingAttribute, 0) }
            } else {
                guard Self.ownsPublishedFile(partial, entry: entry, record: record) else {
                    throw ImportFailure("Could not safely identify the interrupted copy at \(target.path). Move it elsewhere only after checking whether you need it.")
                }
                try quarantinePartial(target, parent: parent, expected: entry)
            }
        } else if errno != ENOENT {
            throw ImportFailure("Could not check the interrupted copy at \(target.path).")
        }
        var opened = stat(), current = stat()
        guard fstat(marker, &opened) == 0,
              fstatat(parent, markerName, &current, AT_SYMLINK_NOFOLLOW) == 0,
              Self.stamp(opened) == Self.stamp(current), unlinkat(parent, markerName, 0) == 0,
              fsync(parent) == 0 else { throw ImportFailure("Could not clear the interrupted-copy marker at \(target.path).") }
    }

    private func quarantinePartial(_ target: URL, parent: Int32, expected: stat) throws {
        let folder = ".easy-eject-interrupted-\(UUID().uuidString)"
        let name = target.lastPathComponent
        guard mkdirat(parent, folder, 0o700) == 0 else {
            throw ImportFailure("Could not prepare a location for the interrupted copy: \(target.path).")
        }
        let quarantine = openat(parent, folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard quarantine >= 0 else { throw ImportFailure("Could not open temporary quarantine for \(target.path).") }
        defer { close(quarantine) }
        var moved = false
        defer { if !moved { _ = unlinkat(parent, folder, AT_REMOVEDIR) } }
        var visible = stat(), unexpected = stat()
        guard fstatat(parent, name, &visible, AT_SYMLINK_NOFOLLOW) == 0, Self.stamp(visible) == Self.stamp(expected),
              fstatat(quarantine, name, &unexpected, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
            throw ImportFailure("The target changed before recovery: \(target.path).")
        }
        // The only portable rename on ExFAT targets an exclusively created empty directory.
        // Retain the moved file and confirm its identity before allowing any new publish.
        guard renameat(parent, name, quarantine, name) == 0 else {
            throw ImportFailure("Could not put the interrupted copy aside: \(target.path).")
        }
        moved = true
        let savedAt = target.deletingLastPathComponent().appendingPathComponent(folder).appendingPathComponent(name)
        var parked = stat()
        guard fstatat(quarantine, name, &parked, AT_SYMLINK_NOFOLLOW) == 0,
              parked.st_dev == expected.st_dev, parked.st_ino == expected.st_ino,
              fsync(quarantine) == 0, fsync(parent) == 0 else {
            throw ImportFailure("The interrupted copy could not be confirmed. Check \(savedAt.path) before retrying.")
        }
        try audit("Quarantined incomplete copy | \(target.path) -> \(savedAt.path)")
    }

    // Filesystems without exclusive rename cannot atomically publish a complete file.
    // Keep a durable marker during the exclusive copy. On interruption, an unmatched
    // visible file is preserved as a collision and can never qualify as a saved copy.
    private func publishWithoutExclusiveRename(_ temporary: URL, as target: URL, sha: String, parent: Int32) throws {
        let input = openat(parent, temporary.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw ImportFailure("The verified temporary copy is unavailable. Original kept.") }
        let source = FileHandle(fileDescriptor: input, closeOnDealloc: true)
        defer { try? source.close() }

        let markerName = Self.publishingMarker(for: target)
        let marker = openat(parent, markerName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard marker >= 0 else { throw ImportFailure("Could not record the destination copy in progress. Original kept.") }
        let journal = FileHandle(fileDescriptor: marker, closeOnDealloc: true)
        defer { try? journal.close() }

        var keepMarker = false
        defer {
            if !keepMarker { _ = unlinkat(parent, markerName, 0); _ = fsync(parent) }
        }
        guard flock(marker, LOCK_EX | LOCK_NB) == 0 else { throw ImportFailure("Could not reserve the destination copy. Original kept.") }
        var record = PublishingCopy(file: target.lastPathComponent, sha256: sha, token: UUID())
        try journal.write(contentsOf: JSONEncoder().encode(record))
        guard fsync(marker) == 0, fsync(parent) == 0 else { throw ImportFailure("Could not flush the in-progress destination marker. Original kept.") }

        let name = target.lastPathComponent
        let outputFD = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard outputFD >= 0 else { throw ImportFailure("The destination filename is occupied or cannot be written. Original kept.") }
        let output = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
        defer { try? output.close() }
        var committed = false
        defer {
            if !committed {
                var current = stat(), written = stat()
                if fstat(outputFD, &written) == 0,
                   fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                   written.st_dev == current.st_dev, written.st_ino == current.st_ino {
                    keepMarker = unlinkat(parent, name, 0) != 0
                } else {
                    keepMarker = true
                }
            }
        }
        let token = Array(record.token.uuidString.utf8)
        var birth = stat()
        guard fstat(outputFD, &birth) == 0,
              token.withUnsafeBytes({ fsetxattr(outputFD, Self.publishingAttribute, $0.baseAddress, $0.count, 0, XATTR_CREATE) }) == 0 else {
            throw ImportFailure("Could not record ownership of the destination copy in progress. Original kept.")
        }
        record.birth = PublishingCopy.Birth(birth)
        try journal.truncate(atOffset: 0)
        try journal.seek(toOffset: 0)
        try journal.write(contentsOf: JSONEncoder().encode(record))
        guard fsync(marker) == 0, fsync(outputFD) == 0, fsync(parent) == 0 else {
            throw ImportFailure("Could not flush the destination ownership record. Original kept.")
        }
        try transfer(source, to: output) { _ in
            #if EASY_EJECT_TEST_SEAMS
            DeletionRaceHooks.afterFallbackPublishChunk?()
            #endif
        }
        try output.synchronize()
        guard fcntl(outputFD, F_FULLFSYNC) == 0 else { throw ImportFailure("Could not flush the saved copy to storage. Original kept.") }
        try validate(); try cancellation.check(); try Self.checkPath(target)
        var written = stat()
        guard fstat(outputFD, &written) == 0,
              try Self.stamp(target) == Self.stamp(written),
              try Self.hash(target, cancellation: cancellation) == sha,
              try Self.stamp(target) == Self.stamp(written),
              fsync(parent) == 0 else {
            throw ImportFailure("Could not verify the published copy. Original kept.")
        }
        committed = true
        _ = fremovexattr(outputFD, Self.publishingAttribute, 0)
    }

    private func transfer(_ input: FileHandle, to output: FileHandle, reportBytes: (Int64) -> Void) throws {
        var copied: Int64 = 0
        while true {
            try cancellation.check()
            // Release this chunk immediately so large clips use bounded memory.
            let count = try autoreleasepool {
                guard let data = try input.read(upToCount: 4 * 1024 * 1024), !data.isEmpty else { return 0 }
                try output.write(contentsOf: data)
                return data.count
            }
            if count == 0 { return }
            copied += Int64(count)
            reportBytes(copied)
        }
    }

    private struct SavedCopy { let url: URL; let reused: Bool }

    private func save(_ sourceFile: URL, to originalTarget: URL, within plan: DestinationPlan, sha: String, before: Stamp,
                      progress: (String, Double) -> Void) throws -> SavedCopy {
        let target = originalTarget
        try Self.checkDestinationPath(target, device: plan.device)
        if FileManager.default.fileExists(atPath: target.deletingLastPathComponent().path) {
            try inspectInterruptedPublish(at: target, expectedSHA: sha)
        }
        if FileManager.default.fileExists(atPath: target.path) {
            if try Self.hash(target, cancellation: cancellation) == sha { return SavedCopy(url: target, reused: true) }
            throw ImportFailure("Destination changed during import. Original filenames and remaining sources kept; import again.")
        }
        let capacity = try FileManager.default.attributesOfFileSystem(forPath: plan.root.path)[.systemFreeSize] as? NSNumber
        guard let capacity, capacity.int64Value > before.size + 1_073_741_824 else { throw ImportFailure("Not enough free space in the destination. Original kept.") }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.checkDestinationPath(target, device: plan.device)
        let parent = try Self.openPinnedDirectory(target.deletingLastPathComponent())
        defer { close(parent) }
        var parentEntry = stat()
        guard fstat(parent, &parentEntry) == 0, parentEntry.st_dev == plan.device else {
            throw ImportFailure("The destination path changed volumes. Original kept.")
        }
        let temporary = target.deletingLastPathComponent().appendingPathComponent(".easy-eject-\(UUID().uuidString).partial")
        let fd = openat(parent, temporary.lastPathComponent, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ImportFailure("Cannot create a destination file.") }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close(); _ = unlinkat(parent, temporary.lastPathComponent, 0) }
        let inputFD = open(sourceFile.path, O_RDONLY | O_NOFOLLOW)
        guard inputFD >= 0 else { throw ImportFailure("Cannot open source for copying.") }
        let input = FileHandle(fileDescriptor: inputFD, closeOnDealloc: true)
        defer { try? input.close() }
        try transfer(input, to: output) { copied in
            progress("Importing", before.size == 0 ? 1 : Double(copied) / Double(before.size))
        }
        try output.synchronize()
        guard fcntl(fd, F_FULLFSYNC) == 0 else { throw ImportFailure("Could not flush the saved copy to storage. Original kept.") }
        try output.close()
        guard try Self.hash(temporary, cancellation: cancellation, progress: { progress("Verifying copy", $0) }) == sha,
              try Self.stamp(sourceFile) == before else { throw ImportFailure("Copy verification failed. Original kept.") }
        try validate(); try Self.checkDestinationPath(target, device: plan.device)
        if renameatx_np(parent, temporary.lastPathComponent, parent, target.lastPathComponent, UInt32(RENAME_EXCL)) != 0 {
            guard errno == ENOTSUP else { throw ImportFailure("Could not commit the saved copy without overwriting a file. Original kept.") }
            try publishWithoutExclusiveRename(temporary, as: target, sha: sha, parent: parent)
        }
        try Self.checkDestinationPath(target, device: plan.device)
        guard fsync(parent) == 0 else { throw ImportFailure("Could not flush the destination directory. Original kept.") }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(before.seconds))], ofItemAtPath: target.path)
        return SavedCopy(url: target, reused: false)
    }
}

#if EASY_EJECT_TEST_SEAMS
// Scheduling points for the concurrent-replacement regression tests only.
// Release builds never define EASY_EJECT_TEST_SEAMS.
nonisolated enum DeletionRaceHooks {
    nonisolated(unsafe) static var afterFinalStamp: (() -> Void)?
    nonisolated(unsafe) static var afterStaging: (() -> Void)?
    nonisolated(unsafe) static var afterFallbackPublishChunk: (() -> Void)?
    nonisolated(unsafe) static var afterParentPinned: (() -> Void)?
    nonisolated(unsafe) static var beforeMetadataUnlink: (() -> Void)?
}
#endif
