import Foundation
import DiskArbitration
import IOKit
import os

#if EASY_EJECT_TEST_SEAMS
nonisolated enum ImportVolumeTestHooks {
    nonisolated(unsafe) static var backingDevices: (@Sendable (URL) -> Set<UInt64>?)?
}
#endif

nonisolated enum ImportVolumes {
    static func identity(_ url: URL) throws -> String {
        var current = URL(fileURLWithPath: url.path)
        current.removeAllCachedResourceValues()
        guard let id = try current.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString else {
            throw ImportFailure("This volume does not provide a stable identity.")
        }
        return id.uppercased()
    }
    static func root(_ url: URL) throws -> URL {
        var current = URL(fileURLWithPath: url.path)
        current.removeAllCachedResourceValues()
        guard let root = try current.resourceValues(forKeys: [.volumeURLKey]).volume else {
            throw ImportFailure("Volume is not mounted.")
        }
        return root
    }
    static func physicalID(_ url: URL) -> String? {
        guard let session = DASessionCreate(nil), let disk = DADiskCreateFromVolumePath(nil, session, url as CFURL),
              let whole = DADiskCopyWholeDisk(disk), let name = DADiskGetBSDName(whole) else { return nil }
        return String(cString: name)
    }

    /// Disk Arbitration's whole disk for an APFS volume is its synthesized container.
    /// Walk each I/O Registry parent branch to find the backing whole media instead.
    static func backingDevices(_ url: URL) -> Set<UInt64> {
        guard let volume = try? root(url) else { return [] }
        #if EASY_EJECT_TEST_SEAMS
        if let devices = ImportVolumeTestHooks.backingDevices?(volume) { return devices }
        #endif
        guard let session = DASessionCreate(nil),
              let disk = DADiskCreateFromVolumePath(nil, session, volume as CFURL),
              let description = DADiskCopyDescription(disk) as? [String: Any],
              let protocolName = description[kDADiskDescriptionDeviceProtocolKey as String] as? String,
              protocolName != "Virtual Interface",
              let devicePath = description[kDADiskDescriptionDevicePathKey as String] as? String,
              !devicePath.hasPrefix("IOService:/IOResources/") else { return [] }
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return [] }
        defer { IOObjectRelease(media) }
        func walk(_ entry: io_registry_entry_t, ancestors: Set<UInt64>) -> Set<UInt64>? {
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS,
                  !ancestors.contains(id) else { return nil }
            let wholeMedia = IOObjectConformsTo(entry, "IOMedia") != 0
                && IOObjectConformsTo(entry, "AppleAPFSMedia") == 0
                && (IORegistryEntryCreateCFProperty(entry, "Whole" as CFString, nil, 0)?.takeRetainedValue() as? Bool == true)
            if wholeMedia { return [id] }
            var parents: io_iterator_t = 0
            guard IORegistryEntryGetParentIterator(entry, kIOServicePlane, &parents) == KERN_SUCCESS else { return nil }
            defer { IOObjectRelease(parents) }
            var devices = Set<UInt64>()
            while true {
                let parent = IOIteratorNext(parents)
                guard parent != 0 else { break }
                let known = walk(parent, ancestors: ancestors.union([id]))
                IOObjectRelease(parent)
                guard let known else { return nil }
                devices.formUnion(known)
            }
            return devices.isEmpty ? nil : devices
        }
        return walk(media, ancestors: []) ?? []
    }

    static func requireIndependentDevices(source: URL, destination: URL) throws {
        let sourceDevices = backingDevices(source)
        let destinationDevices = backingDevices(destination)
        guard !sourceDevices.isEmpty, !destinationDevices.isEmpty else {
            throw ImportFailure("Easy Eject could not verify that these folders are on separate disks.")
        }
        guard sourceDevices.isDisjoint(with: destinationDevices) else {
            throw ImportFailure("Choose a destination on a different physical disk from the device.")
        }
    }

    static func reservationKeys(_ url: URL) -> Set<String> {
        Set([physicalID(url) ?? url.path] + backingDevices(url).map { "media:\($0)" })
    }

    static func mountedDiskMembers(matching keys: Set<String>, including paths: Set<URL> = []) throws -> [URL] {
        guard let all = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) else {
            throw ImportFailure("Could not enumerate the disk’s mounted volumes.")
        }
        return diskMembers(in: all, matching: keys, including: paths, keysFor: reservationKeys)
    }

    static func diskMembers(in urls: [URL], matching keys: Set<String>, including paths: Set<URL>,
                            keysFor: (URL) -> Set<String>) -> [URL] {
        urls.map(\.standardizedFileURL)
            .filter { paths.contains($0) || !keysFor($0).isDisjoint(with: keys) }
            .sorted { $0.path < $1.path }
    }

    static func mediaRegistryID(_ url: URL) -> UInt64? {
        guard let session = DASessionCreate(nil),
              let disk = DADiskCreateFromVolumePath(nil, session, url as CFURL) else { return nil }
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(media, &id) == KERN_SUCCESS ? id : nil
    }
    // A camera can expose separate whole disks for internal storage and an SD card.
    // Use the nearest USB device, never a shared hub, to recognize those siblings.
    static func usbDeviceID(_ url: URL) -> UInt64? {
        guard let session = DASessionCreate(nil),
              let disk = DADiskCreateFromVolumePath(nil, session, url as CFURL) else { return nil }
        var entry = DADiskCopyIOMedia(disk)
        while entry != 0 {
            if IOObjectConformsTo(entry, "IOUSBHostDevice") != 0 {
                var id: UInt64 = 0
                let status = IORegistryEntryGetRegistryEntryID(entry, &id)
                IOObjectRelease(entry)
                return status == KERN_SUCCESS ? id : nil
            }
            var parent: io_registry_entry_t = 0
            let status = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
            IOObjectRelease(entry)
            entry = status == KERN_SUCCESS ? parent : 0
        }
        return nil
    }

    static func usbDeviceIsConnected(_ id: UInt64) -> Bool {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
        guard entry != 0 else { return false }
        defer { IOObjectRelease(entry) }
        return IOObjectConformsTo(entry, "IOUSBHostDevice") != 0
    }

    static func mountedUSBVolumes(_ device: UInt64) -> [URL] {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeUUIDStringKey], options: []) ?? []
        return urls.filter { usbDeviceID($0) == device }.sorted { $0.path < $1.path }
    }

    static func otherStorageSources(_ source: URL) -> [URL] {
        guard let device = usbDeviceID(source), physicalID(source) != nil else { return [] }
        let diskKeys = reservationKeys(source)
        return mountedUSBVolumes(device).filter {
            $0.standardizedFileURL != source.standardizedFileURL &&
                reservationKeys($0).isDisjoint(with: diskKeys)
        }.sorted { $0.path < $1.path }
    }

    static func multiSourceEjectWarning(_ source: URL) -> String? {
        let others = otherStorageSources(source)
        guard !others.isEmpty else { return nil }
        return "\(source.lastPathComponent) shares its USB device with \(others.map(\.lastPathComponent).joined(separator: ", ")). Finish imports from every source, then eject all of this device’s volumes together in Finder. Easy Eject has left them connected."
    }

    static func mounted() -> [URL] {
        FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeUUIDStringKey], options: [.skipHiddenVolumes]) ?? []
    }
}

/// Captures the mounted object a menu action or confirmation refers to, even if its path is reused.
nonisolated struct EjectVolumeSnapshot: Hashable, Sendable {
    let url: URL
    let volumeID: String?
    private let registryID: UInt64?

    init(_ url: URL) throws {
        let canonical = url.standardizedFileURL
        guard try ImportVolumes.root(canonical).standardizedFileURL == canonical else {
            throw ImportFailure("The selected volume is no longer mounted.")
        }
        let volumeID = try? ImportVolumes.identity(canonical)
        let registryID = ImportVolumes.mediaRegistryID(canonical)
        guard volumeID != nil || registryID != nil else {
            throw ImportFailure("Easy Eject could not identify the selected volume.")
        }
        self.url = canonical
        self.volumeID = volumeID
        self.registryID = registryID
    }

    func validate() throws {
        guard (try? Self(url)) == self else {
            throw ImportFailure("The selected volume disconnected or changed. Cleanup and eject stopped.")
        }
    }
}

/// Mount notifications invalidate actions before the debounced drive list refreshes.
/// Cleanup can check these tokens from its worker queue.
nonisolated final class EjectConnectionTokens: Sendable {
    private let connections = OSAllocatedUnfairLock(initialState: [URL: UUID]())

    func token(for url: URL) -> UUID {
        connections.withLock { tokens in
            let path = url.standardizedFileURL
            if let token = tokens[path] { return token }
            let token = UUID()
            tokens[path] = token
            return token
        }
    }

    func invalidate(_ url: URL) {
        _ = connections.withLock { $0.removeValue(forKey: url.standardizedFileURL) }
    }

    func validate(_ expected: [URL: UUID]) throws {
        guard connections.withLock({ tokens in expected.allSatisfy { tokens[$0.key] == $0.value } }) else {
            throw ImportFailure("A selected volume reconnected. Cleanup and eject stopped.")
        }
    }
}

nonisolated struct DiskEjectSnapshot: Sendable {
    let source: EjectVolumeSnapshot
    let members: [EjectVolumeSnapshot]
    private let diskKeys: Set<String>

    init(source: EjectVolumeSnapshot) throws {
        try source.validate()
        self.source = source
        diskKeys = ImportVolumes.reservationKeys(source.url)
        members = try ImportVolumes.mountedDiskMembers(matching: diskKeys).map(EjectVolumeSnapshot.init)
        guard members.contains(source) else { throw ImportFailure("The selected volume is no longer mounted.") }
        guard !members.contains(where: { $0.url.path == "/" }) else {
            throw ImportFailure("This disk contains the startup volume and cannot be ejected.")
        }
    }

    func validate() throws {
        guard try ImportVolumes.mountedDiskMembers(matching: diskKeys) == members.map(\.url) else {
            throw ImportFailure("The disk’s mounted volumes changed. Cleanup and eject stopped.")
        }
        try validateMembers()
    }

    func validateMembers() throws {
        try members.forEach { try $0.validate() }
    }

    func confirmUnmounted() throws {
        let remaining = try ImportVolumes.mountedDiskMembers(matching: diskKeys, including: Set(members.map(\.url)))
        guard remaining.isEmpty else {
            let names = remaining.map(\.lastPathComponent)
            throw ImportFailure("Still mounted: \(ListFormatter.localizedString(byJoining: names)).")
        }
    }
}

/// Snapshot exactly the storage named in the confirmation. Never add a newly mounted volume.
nonisolated struct USBStorageUnmountPlan {
    struct Member {
        let url: URL
        let volumeID: String
        let diskID: String
    }
    let deviceID: UInt64
    let members: [Member]

    init(source: URL) throws {
        guard let device = ImportVolumes.usbDeviceID(source) else {
            throw ImportFailure("The camera connection could not be identified. Reconnect it and try again.")
        }
        deviceID = device
        members = try ImportVolumes.mountedUSBVolumes(device).map { url in
            guard let disk = ImportVolumes.physicalID(url) else {
                throw ImportFailure("A camera storage disk could not be identified. Nothing was ejected.")
            }
            return Member(url: url, volumeID: try ImportVolumes.identity(url), diskID: disk)
        }
        guard members.contains(where: { $0.url == source }), members.count > 1 else {
            throw ImportFailure("The camera storage changed. Check the connected sources and try again.")
        }
        guard !members.contains(where: { $0.url.path == "/" }) else {
            throw ImportFailure("This device contains the startup volume and cannot be ejected.")
        }
    }

    func validate(remaining: [URL]) throws {
        let expected = Set(remaining)
        guard ImportVolumes.usbDeviceIsConnected(deviceID),
              let allMounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []),
              Set(allMounted.filter { ImportVolumes.usbDeviceID($0) == deviceID }) == expected,
              Set(allMounted).intersection(Set(members.map(\.url))) == expected else {
            throw ImportFailure("Camera storage disconnected, reconnected, or changed. Ejection stopped; check all sources before unplugging.")
        }
        for member in members where expected.contains(member.url) {
            guard try ImportVolumes.identity(member.url) == member.volumeID,
                  try ImportVolumes.root(member.url).standardizedFileURL == member.url.standardizedFileURL,
                  ImportVolumes.physicalID(member.url) == member.diskID else {
                throw ImportFailure("Camera storage changed. Ejection stopped; check all sources before unplugging.")
            }
        }
    }
}

/// Flush/unmount each volume without a hardware-eject command that could disconnect another LUN.
/// Report success only when validation confirms every approved volume is unmounted.
@MainActor enum SequentialVolumeUnmount {
    typealias Unmount = @MainActor (URL, @escaping @MainActor (Error?) -> Void) -> Void

    static func run(volumes: [URL], validate: @escaping ([URL]) throws -> Void,
                    unmount: @escaping Unmount = unmountVolume,
                    completion: @escaping (Error?) -> Void) {
        func next(_ index: Int) {
            do { try validate(Array(volumes.dropFirst(index))) }
            catch { completion(error); return }
            guard index < volumes.count else { completion(nil); return }
            unmount(volumes[index]) { error in
                if let error { completion(error); return }
                next(index + 1)
            }
        }
        next(0)
    }

    static func unmountVolume(_ url: URL, completion: @escaping @MainActor (Error?) -> Void) {
        FileManager.default.unmountVolume(at: url, options: [.withoutUI]) { error in
            Task { @MainActor in completion(error) }
        }
    }
}
