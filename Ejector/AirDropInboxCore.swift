// AirDrop Inbox file handling, with no UI (Website edition only). Ported from the
// standalone Automatic HEIC to JPEG app (github.com/rsmith4321/automatic-heic-to-jpeg,
// Sources/Core.swift at aae0b8d). It finds AirDropped files (quarantine agent
// "sharingd") in a folder, waits until they stop changing, moves them to the
// destination without overwriting anything and turns HEIC photos into JPEGs.
// Originals only ever go to the Trash or are kept. Tests/AirDropInboxTests.swift
// exercises it against temporary folders.
#if !APP_STORE
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum AirDropInbox {
    /// What to do with a HEIC once its JPEG exists. Nothing is ever deleted
    /// permanently: "trash" uses the Trash, so Finder's Put Back still works.
    enum OriginalsMode: String, CaseIterable, Identifiable {
        case trash, keepBeside, keepInSubfolder
        var id: String { rawValue }
        var label: String {
            switch self {
            case .trash: return "Move the original to the Trash"
            case .keepBeside: return "Keep the original beside the JPEG"
            case .keepInSubfolder: return "Keep the original in an \u{201C}Originals\u{201D} folder"
            }
        }
    }

    struct Options: Sendable {
        /// The folder AirDrop saves into (~/Downloads).
        var watchFolder: URL
        /// Where AirDrops go; nil leaves them in the watch folder.
        var destination: URL?
        var convert = true
        var originals = OriginalsMode.trash
        var quality = 0.95
        /// Also convert HEIC files that reach the watch folder some other way (in place).
        var convertOtherHEIC = false
        /// Only items that arrived at or after this date; nil means every item.
        var since: Date?
        var destinationIdentity: DestinationIdentity? = nil
    }

    struct DestinationIdentity: Codable, Equatable {
        let volumeUUID: String
        let inode: UInt64

        static func read(_ directory: URL) -> Self? {
            let path = directory.resolvingSymlinksInPath()
            guard path.path == directory.standardizedFileURL.path,
                  path.pathComponents.starts(with: ["/", "Volumes"]),
                  let values = try? URL(fileURLWithPath: path.path).resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLKey]),
                  values.volume?.pathComponents.starts(with: ["/", "Volumes"]) == true,
                  let uuid = values.volumeUUIDString
            else { return nil }
            var info = stat()
            guard lstat(path.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
            return Self(volumeUUID: uuid, inode: UInt64(info.st_ino))
        }
    }

    // Serial processing snapshots an immutable configuration. The main actor can
    // invalidate it immediately while a scan is queued or ImageIO is working.
    final class ScanAuthorization: @unchecked Sendable {
        private let lock = NSLock()
        private var current = true

        func invalidate() { lock.lock(); current = false; lock.unlock() }
        var isCurrent: Bool { lock.lock(); defer { lock.unlock() }; return current }
    }

    struct Entry: Codable, Identifiable, Equatable, Sendable {
        enum Kind: String, Codable { case converted, moved, warning, failed }
        var id = UUID()
        var date = Date()
        var kind: Kind
        var title: String
        var detail: String
        /// The resulting file, for "Show in Finder".
        var path: String?
        /// Where the original went (the Trash, or wherever it was kept).
        var originalPath: String? = nil
    }

    enum ScanProblem: Equatable, Sendable {
        /// macOS refused to let us read the folder (Files and Folders privacy).
        case noAccess(URL)
        case missing(URL)
        case destinationChanged(URL)
    }

    struct ScanResult: Sendable {
        var entries: [Entry] = []
        /// Something may still be arriving; scan again shortly.
        var settling = false
        /// Items that arrived before `since` and are waiting for "Process earlier".
        var earlier = 0
        var watchProblem: ScanProblem?
        var destinationProblem: ScanProblem?
    }

    enum FileTags {
        static let quarantine = "com.apple.quarantine"
        /// Set on files we have dealt with but left in the watch folder, so they are not handled twice.
        /// Same name as the standalone app, so files it already handled are not handled again.
        static let handled = "io.github.rsmith4321.automatic-heic-to-jpeg.handled"

        static func get(_ name: String, _ url: URL) -> String? {
            let size = getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW)
            guard size >= 0 else { return nil }
            var buffer = [UInt8](repeating: 0, count: size)
            guard getxattr(url.path, name, &buffer, size, 0, XATTR_NOFOLLOW) == size else { return nil }
            return String(decoding: buffer, as: UTF8.self)
        }

        static func set(_ name: String, _ value: String, _ url: URL) {
            _ = value.withCString { setxattr(url.path, name, $0, strlen($0), 0, XATTR_NOFOLLOW) }
        }

        /// The quarantine tag is "flags;hex Unix time;agent;uuid". AirDrop's agent is
        /// "sharingd"; browsers and other apps write their own names.
        static func quarantine(_ url: URL) -> (agent: String, date: Date?)? {
            guard let value = get(quarantine, url) else { return nil }
            let fields = value.split(separator: ";", omittingEmptySubsequences: false)
            guard fields.count > 2 else { return nil }
            let date = UInt64(fields[1], radix: 16).map { Date(timeIntervalSince1970: TimeInterval($0)) }
            return (String(fields[2]), date)
        }

        static func isAirDrop(_ url: URL) -> Bool { quarantine(url)?.agent == "sharingd" }
    }

    static func sameFolder(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.resolvingSymlinksInPath().path == b.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func isHEIC(_ url: URL) -> Bool { ["heic", "heif", "hif"].contains(url.pathExtension.lowercased()) }

    final class Processor: @unchecked Sendable {   // used from one serial queue
        private let fm = FileManager.default
        /// Size and modification date at the previous scan, to tell when a file has stopped growing.
        private struct Observation: Equatable {
            let stamp: SourceStamp
            let size: Int
        }

        private var lastSeen: [String: Observation] = [:]

        func scan(_ o: Options, processEarlier: Bool = false, probe: Bool = false,
                  authorization: ScanAuthorization? = nil, beginActivity: () -> Bool = { true }) -> ScanResult {
            var result = ScanResult()
            guard authorization?.isCurrent != false else { return result }
            if let dest = o.destination {
                result.destinationProblem = Self.checkDestination(dest, expected: o.destinationIdentity)
                if probe, result.destinationProblem == nil { result.destinationProblem = probeDestination(o) }
            }
            let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isPackageKey,
                                          .fileSizeKey, .contentModificationDateKey, .addedToDirectoryDateKey, .creationDateKey]
            let items: [URL]
            do {
                items = try fm.contentsOfDirectory(at: o.watchFolder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
            } catch {
                result.watchProblem = Self.problem(for: error, at: o.watchFolder)
                return result
            }

            var ready: [(url: URL, stamp: SourceStamp)] = []
            var seenNow: [String: Observation] = [:]
            for url in items {
                guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isSymbolicLink != true else { continue }
                let ext = url.pathExtension.lowercased()
                if ["download", "crdownload", "part", "partial"].contains(ext) { continue }
                guard needsAction(url, o) else { continue }

                let arrived = v.addedToDirectoryDate ?? FileTags.quarantine(url)?.date ?? v.creationDate ?? .distantPast
                let isEarlier = o.since.map { arrived < $0.addingTimeInterval(-1) } ?? false
                if processEarlier {
                    guard isEarlier, FileTags.isAirDrop(url) else { continue }
                } else if isEarlier {
                    if FileTags.isAirDrop(url) { result.earlier += 1 }
                    continue
                }
                // Wait until the item has stopped changing: same size and date as
                // the last scan, and untouched for two seconds.
                guard let stamp = SourceStamp(url) else { continue }
                let modified = Date(timeIntervalSince1970: Double(stamp.seconds) + Double(stamp.nanos) / 1_000_000_000)
                let observation = Observation(stamp: stamp, size: v.fileSize ?? Self.folderSize(url))
                seenNow[url.path] = observation
                let oldEnough = Date().timeIntervalSince(modified) > 2
                if oldEnough && (lastSeen[url.path] == observation || processEarlier) {
                    ready.append((url, stamp))
                } else {
                    result.settling = true
                }
            }
            lastSeen = seenNow
            guard !ready.isEmpty, result.destinationProblem == nil, authorization?.isCurrent != false else { return result }

            if let dest = o.destination {
                if let problem = Self.checkDestination(dest, expected: o.destinationIdentity) {
                    result.destinationProblem = problem
                    return result
                }
                do {
                    try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                    guard fm.isWritableFile(atPath: dest.path) else { throw CocoaError(.fileWriteNoPermission) }
                } catch {
                    // Leave everything where it is until the destination works again.
                    result.destinationProblem = Self.problem(for: error, at: dest)
                    return result
                }
            }
            for (url, stamp) in ready.sorted(by: { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }) {
                guard authorization?.isCurrent != false else { break }
                if let dest = o.destination, let problem = Self.checkDestination(dest, expected: o.destinationIdentity) {
                    result.destinationProblem = problem
                    break
                }
                guard beginActivity() else { break }
                if let entry = handle(url, o, source: stamp, authorization: authorization) { result.entries.append(entry) }
                lastSeen[url.path] = nil
            }
            return result
        }

        static func canRetry(_ url: URL, _ o: Options) -> Bool {
            o.convert && sameFolder(url.deletingLastPathComponent(), o.watchFolder)
                && isHEIC(url) && SourceStamp(url)?.type == S_IFREG
                && FileTags.get(FileTags.handled, url) == "convert-failed"
                && (FileTags.isAirDrop(url) || o.convertOtherHEIC)
        }

        func retry(_ url: URL, _ o: Options, authorization: ScanAuthorization,
                   beginActivity: () -> Bool = { true }) -> ScanResult {
            var result = ScanResult()
            guard authorization.isCurrent, Self.canRetry(url, o), let source = SourceStamp(url) else { return result }
            if let dest = o.destination, FileTags.isAirDrop(url) {
                if let problem = probeDestination(o) {
                    result.destinationProblem = problem
                    return result
                }
                if !fm.isWritableFile(atPath: dest.path) {
                    result.destinationProblem = .noAccess(dest)
                    return result
                }
            }
            guard beginActivity() else { return result }
            if let entry = handle(url, o, source: source, authorization: authorization, retrying: true) {
                result.entries.append(entry)
            }
            return result
        }

        /// Creates and reads the destination up front, so macOS asks for access
        /// at setup rather than in the middle of the first AirDrop.
        func probeDestination(_ o: Options) -> ScanProblem? {
            guard let dest = o.destination else { return nil }
            if let problem = Self.checkDestination(dest, expected: o.destinationIdentity) { return problem }
            do {
                try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                _ = try fm.contentsOfDirectory(atPath: dest.path)
                return nil
            } catch {
                return Self.problem(for: error, at: dest)
            }
        }

        static func checkDestination(_ url: URL, expected: DestinationIdentity?) -> ScanProblem? {
            let external = url.resolvingSymlinksInPath().pathComponents.starts(with: ["/", "Volumes"])
            guard external || expected != nil else { return nil }
            let parts = url.standardizedFileURL.pathComponents
            if parts.count >= 3, parts[1] == "Volumes",
               !FileManager.default.fileExists(atPath: "/Volumes/" + parts[2]) { return .missing(url) }
            guard let expected, DestinationIdentity.read(url) == expected else { return .destinationChanged(url) }
            return nil
        }

        private struct SourceStamp: Equatable {
            let device: dev_t
            let inode: ino_t
            let type: mode_t
            let size: off_t
            let seconds: Int
            let nanos: Int
            let changeSeconds: Int
            let changeNanos: Int

            init?(_ url: URL) {
                var info = stat()
                guard lstat(url.path, &info) == 0 else { return nil }
                let type = info.st_mode & S_IFMT
                guard type == S_IFREG || type == S_IFDIR else { return nil }
                device = info.st_dev
                inode = info.st_ino
                self.type = type
                size = info.st_size
                seconds = info.st_mtimespec.tv_sec
                nanos = info.st_mtimespec.tv_nsec
                changeSeconds = info.st_ctimespec.tv_sec
                changeNanos = info.st_ctimespec.tv_nsec
            }
        }

        /// Whether this item is ours to deal with under the current settings.
        func needsAction(_ url: URL, _ o: Options) -> Bool {
            if FileTags.get(FileTags.handled, url) != nil { return false }
            if FileTags.isAirDrop(url) {
                return o.destination != nil || (o.convert && isHEIC(url))
            }
            return o.convertOtherHEIC && o.convert && isHEIC(url) && Self.isRegularFile(url)
        }

        private func handle(_ url: URL, _ o: Options, source: SourceStamp, authorization: ScanAuthorization?,
                            retrying: Bool = false) -> Entry? {
            guard authorization?.isCurrent != false, SourceStamp(url) == source,
                  retrying ? Self.canRetry(url, o) : needsAction(url, o) else { return nil }
            let airDrop = FileTags.isAirDrop(url)
            let name = url.lastPathComponent
            let targetDir = airDrop ? (o.destination ?? o.watchFolder) : o.watchFolder
            let place = sameFolder(targetDir, o.watchFolder) ? "Downloads" : targetDir.lastPathComponent

            let authorized: () -> Bool = {
                authorization?.isCurrent != false && SourceStamp(url) == source
                    && (o.destination.map { Self.checkDestination($0, expected: o.destinationIdentity) == nil } ?? true)
            }
            if o.convert && isHEIC(url) && source.type == S_IFREG {
                let base = url.deletingPathExtension().lastPathComponent
                let jpeg = freeURL(in: targetDir, base: base, ext: "jpg")
                switch convert(url, to: jpeg, quality: o.quality, validate: authorized) {
                case .cancelled:
                    return nil
                case .failure(let reason):
                    guard authorized() else { return nil }
                    if airDrop && !sameFolder(targetDir, o.watchFolder), let moved = try? moveAside(url, to: targetDir) {
                        return Entry(kind: .failed, title: name, detail: "Couldn't convert (\(reason)); moved as is to \(place)", path: moved.path)
                    }
                    FileTags.set(FileTags.handled, "convert-failed", url)
                    return Entry(kind: .failed, title: name, detail: "Couldn't convert (\(reason)); left as is", path: url.path)
                case .success:
                    break
                }
                let jpegNote = "\(name) \u{2192} \(jpeg.lastPathComponent)"
                guard authorized() else {
                    return Entry(kind: .warning, title: jpegNote, detail: "Converted. The original was left in Downloads because the file or Inbox settings changed.", path: jpeg.path, originalPath: url.path)
                }
                switch o.originals {
                case .trash:
                    do {
                        var trashed: NSURL?
                        try fm.trashItem(at: url, resultingItemURL: &trashed)
                        return Entry(kind: .converted, title: jpegNote, detail: "Converted \u{00B7} original in the Trash",
                                             path: jpeg.path, originalPath: trashed?.path)
                    } catch {
                        if SourceStamp(url) == source { FileTags.set(FileTags.handled, "kept", url) }
                        return Entry(kind: .warning, title: jpegNote, detail: "Converted, but the original couldn't go to the Trash: \(error.localizedDescription)", path: jpeg.path)
                    }
                case .keepBeside, .keepInSubfolder:
                    let keepDir = o.originals == .keepInSubfolder ? targetDir.appendingPathComponent("Originals") : targetDir
                    let where_ = o.originals == .keepInSubfolder ? "in Originals" : "beside it"
                    if sameFolder(keepDir, url.deletingLastPathComponent()) {
                        FileTags.set(FileTags.handled, "kept", url)
                        return Entry(kind: .converted, title: jpegNote, detail: "Converted \u{00B7} original kept \(where_)",
                                             path: jpeg.path, originalPath: url.path)
                    }
                    do {
                        try fm.createDirectory(at: keepDir, withIntermediateDirectories: true)
                        guard authorized() else {
                            return Entry(kind: .warning, title: jpegNote, detail: "Converted. The original was left in Downloads because the file or Inbox settings changed.", path: jpeg.path, originalPath: url.path)
                        }
                        let kept = try moveAside(url, to: keepDir)
                        return Entry(kind: .converted, title: jpegNote, detail: "Converted \u{00B7} original kept \(where_)",
                                             path: jpeg.path, originalPath: kept.path)
                    } catch {
                        if SourceStamp(url) == source { FileTags.set(FileTags.handled, "kept", url) }
                        return Entry(kind: .warning, title: jpegNote, detail: "Converted; the original stayed in Downloads (\(error.localizedDescription))", path: jpeg.path)
                    }
                }
            }

            // Not converting: an AirDrop that only needs to move.
            guard authorized(), airDrop else { return nil }
            do {
                let moved = try moveAside(url, to: targetDir)
                return Entry(kind: .moved, title: name, detail: "Moved to \(place)", path: moved.path)
            } catch {
                return Entry(kind: .failed, title: name, detail: "Couldn't move: \(error.localizedDescription)", path: url.path)
            }
        }

        enum ConvertResult { case success, cancelled, failure(String) }

        /// Writes the JPEG under a hidden temporary name first and only renames it
        /// into place once ImageIO reads it back, so a failure never leaves a half file.
        func convert(_ source: URL, to target: URL, quality: Double, validate: () -> Bool = { true }) -> ConvertResult {
            guard validate() else { return .cancelled }
            guard let src = CGImageSourceCreateWithURL(source as CFURL, nil), CGImageSourceGetCount(src) > 0 else {
                return .failure("not a readable image")
            }
            let index = CGImageSourceGetPrimaryImageIndex(src)
            let temp = target.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).jpg")
            defer { try? fm.removeItem(at: temp) }
            guard let dest = CGImageDestinationCreateWithURL(temp as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                return .failure("can't write to \(target.deletingLastPathComponent().lastPathComponent)")
            }
            var props = (CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any]) ?? [:]
            props[kCGImageDestinationLossyCompressionQuality] = quality
            props[kCGImageDestinationPreserveGainMap] = true   // keeps iPhone HDR photos HDR
            CGImageDestinationAddImageFromSource(dest, src, index, props as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return .failure("ImageIO couldn't encode it") }
            guard let check = CGImageSourceCreateWithURL(temp as CFURL, nil),
                  CGImageSourceGetType(check) as String? == UTType.jpeg.identifier,
                  CGImageSourceCreateImageAtIndex(check, 0, nil) != nil
            else { return .failure("the JPEG didn't read back") }
            copyDates(from: source, to: temp)
            guard validate() else { return .cancelled }
            do {
                try fm.moveItem(at: temp, to: target)
            } catch {
                return .failure(error.localizedDescription)
            }
            return .success
        }

        @discardableResult
        func moveAside(_ url: URL, to dir: URL) throws -> URL {
            let ext = url.pathExtension
            let target = freeURL(in: dir, base: url.deletingPathExtension().lastPathComponent, ext: ext)
            try fm.moveItem(at: url, to: target)
            return target
        }

        /// A name in `dir` that is not taken: "IMG_1.jpg", "IMG_1 2.jpg", "IMG_1 3.jpg"...
        func freeURL(in dir: URL, base: String, ext: String) -> URL {
            func make(_ name: String) -> URL {
                let u = dir.appendingPathComponent(name)
                return ext.isEmpty ? u : u.appendingPathExtension(ext)
            }
            var candidate = make(base)
            var n = 2
            while fm.fileExists(atPath: candidate.path) {
                candidate = make("\(base) \(n)")
                n += 1
            }
            return candidate
        }

        func copyDates(from source: URL, to target: URL) {
            guard let attrs = try? fm.attributesOfItem(atPath: source.path) else { return }
            var dates: [FileAttributeKey: Any] = [:]
            if let created = attrs[.creationDate] { dates[.creationDate] = created }
            if let modified = attrs[.modificationDate] { dates[.modificationDate] = modified }
            try? fm.setAttributes(dates, ofItemAtPath: target.path)
        }

        static func isRegularFile(_ url: URL) -> Bool {
            (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        }

        static func folderSize(_ url: URL) -> Int {
            guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
            var total = 0
            for case let f as URL in e { total += (try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0 }
            return total
        }

        static func problem(for error: Error, at url: URL) -> ScanProblem {
            let ns = error as NSError
            let posix = (ns.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { $0.domain == NSPOSIXErrorDomain ? $0.code : nil }
            if ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError || posix == Int(ENOENT) { return .missing(url) }
            // A folder on a drive that is not connected fails with a permission error, because nothing
            // may create /Volumes/<name>. That is a missing destination, not a privacy setting.
            let parts = url.standardizedFileURL.pathComponents
            if parts.count >= 3, parts[1] == "Volumes", !FileManager.default.fileExists(atPath: "/Volumes/" + parts[2]) { return .missing(url) }
            return .noAccess(url)
        }
    }
}
#endif
