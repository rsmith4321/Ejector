import Foundation
import Darwin

nonisolated enum MetadataCleaner {
    private static func isAppleDouble(_ name: String, in folder: Int32, expected: stat) -> Bool {
        let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return false }
        defer { close(file) }
        var opened = stat()
        guard fstat(file, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG,
              opened.st_dev == expected.st_dev, opened.st_ino == expected.st_ino else { return false }
        var header = [UInt8](repeating: 0, count: 26)
        guard header.withUnsafeMutableBytes({ pread(file, $0.baseAddress, $0.count, 0) }) == header.count,
              header[0..<4].elementsEqual([0x00, 0x05, 0x16, 0x07]),
              header[4..<8].elementsEqual([0x00, 0x02, 0x00, 0x00]) ||
                header[4..<8].elementsEqual([0x00, 0x01, 0x00, 0x00]) else { return false }
        let entries = Int(header[24]) * 256 + Int(header[25])
        return entries > 0 && opened.st_size >= 26 + entries * 12
    }

    static func clean(_ root: URL, validate: () throws -> Void) throws -> Int {
        // System-owned folders macOS keeps on its own volumes. They hold no card metadata, and
        // several of them (.DocumentRevisions-V100 on every Mac-formatted drive) cannot be opened.
        let skipped: Set<String> = [".Spotlight-V100", ".Trashes", ".fseventsd", ".TemporaryItems",
                                    ".DocumentRevisions-V100", ".PKInstallSandboxManager",
                                    ".PKInstallSandboxManager-SystemSoftware", ".MobileBackups", ".vol"]
        var count = 0
        try validate(); try MediaImportEngine.checkPath(root)
        // Every step below is relative to a descriptor opened from the checked root,
        // so swapping a checked folder for a link cannot redirect cleanup off the card.
        let rootFD: Int32
        do { rootFD = try MediaImportEngine.openPinnedDirectory(root) } catch { throw ImportFailure("Cannot access the drive for cleanup.") }
        defer { close(rootFD) }
        var rootStat = stat()
        guard fstat(rootFD, &rootStat) == 0 else { throw ImportFailure("Cannot access the drive for cleanup.") }
        func walk(_ folder: Int32, _ path: String) throws {
            try validate()
            var s = stat()
            guard fstat(folder, &s) == 0, s.st_dev == rootStat.st_dev,
                  (s.st_mode & S_IFMT) == S_IFDIR else { throw ImportFailure("Drive changed during cleanup. Ejection stopped.") }
            let listing = dup(folder)
            guard listing >= 0, let dir = fdopendir(listing) else {
                if listing >= 0 { close(listing) }
                throw ImportFailure("Cannot scan \(path). Authorize this card or check its file permissions.")
            }
            var names: [String] = []
            while true {
                errno = 0
                guard let entry = readdir(dir) else {
                    let failure = errno; closedir(dir)
                    if failure != 0 { throw ImportFailure("Cannot finish scanning \(path). Ejection stopped.") }
                    break
                }
                let name = withUnsafePointer(to: entry.pointee.d_name) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
                if name != ".", name != ".." { names.append(name) }
            }
            for name in names where !skipped.contains(name) && !MediaImportEngine.isPendingRemovalName(name) {
                let item = path + "/" + name
                var entry = stat()
                guard fstatat(folder, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else { throw ImportFailure("Cannot inspect \(item). Ejection stopped.") }
                if (entry.st_mode & S_IFMT) == S_IFLNK { continue }
                if (entry.st_mode & S_IFMT) == S_IFDIR {
                    let child = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard child >= 0 else {
                        // A folder this user may not read cannot be cleaned either. Leave it as it is
                        // instead of refusing to eject; nothing inside it is touched.
                        if errno == EACCES || errno == EPERM { continue }
                        throw ImportFailure("Cannot scan \(item). Authorize this card or check its file permissions.")
                    }
                    defer { close(child) }
                    var opened = stat()
                    guard fstat(child, &opened) == 0, opened.st_dev == entry.st_dev,
                          opened.st_ino == entry.st_ino else { throw ImportFailure("Drive changed during cleanup. Ejection stopped.") }
                    try walk(child, item)
                    // Never recursively remove arbitrary contents of a __MACOSX directory.
                    if name == "__MACOSX" { _ = unlinkat(folder, name, AT_REMOVEDIR) }
                } else if (entry.st_mode & S_IFMT) == S_IFREG,
                          name.hasPrefix("._") || name == ".DS_Store" || name == ".apdisk" {
                    if name.hasPrefix("._"), !isAppleDouble(name, in: folder, expected: entry) { continue }
                    try validate()
                    #if EASY_EJECT_TEST_SEAMS
                    DeletionRaceHooks.beforeMetadataUnlink?()
                    #endif
                    var current = stat()
                    guard fstatat(folder, name, &current, AT_SYMLINK_NOFOLLOW) == 0, (current.st_mode & S_IFMT) == S_IFREG,
                          current.st_dev == entry.st_dev, current.st_ino == entry.st_ino else {
                        throw ImportFailure("\(name) changed during cleanup. Ejection stopped.")
                    }
                    if name.hasPrefix("._"), !isAppleDouble(name, in: folder, expected: current) {
                        throw ImportFailure("\(name) changed during cleanup. Ejection stopped.")
                    }
                    guard unlinkat(folder, name, 0) == 0 else { throw ImportFailure("Cannot clean \(name). Ejection stopped; check permissions.") }
                    count += 1
                }
            }
        }
        try walk(rootFD, root.standardizedFileURL.path)
        return count
    }
}
