import SwiftUI
import Combine
import DiskArbitration
import UserNotifications

@MainActor final class DroneImportManager: ObservableObject {
    static let shared = DroneImportManager()
    @Published var profiles: [DroneProfile] = []
    @Published private(set) var receipts: [ImportReceipt] = []
    @Published var progress = ImportProgress(phase: "Ready")
    @Published var busy = false
    @Published var message = "Connect a camera, memory card, or FPV device to set up automatic imports."
    @Published var activeName = ""
    @Published var lastFolder: URL?
    @Published var hasError = false {
        didSet { isIssueDismissed = false; ejectIssueTarget = nil }
    }
    @Published private(set) var isIssueDismissed = false
    private var ejectIssueTarget: EjectVolumeSnapshot?
    var needsAttention: Bool { hasError && !isIssueDismissed }
    @Published var volumes: [URL] = []
    @Published private(set) var pendingEjects: [ImportCompletion] = []
    #if !APP_STORE
    @Published private(set) var completedImports: [QuickShareImport] = []
    var quickShareImports: [QuickShareImport] {
        completedImports.filter { quickShareProfile(for: $0.id) != nil }
    }
    func quickShareProfile(for id: String) -> DroneProfile? {
        guard let batch = completedImports.first(where: { $0.id == id }) else { return nil }
        return profiles.first { $0.id == batch.profileID && $0.sharingPreset != nil }
    }
    #endif
    private var completions = ImportCompletionRegistry()
    private var connections: [URL: UUID] = [:]
    private var attempted = Set<String>()
    private var attemptedSources: [URL: String] = [:]
    private var waiting = Set<String>()
    private var mountedIDs = Set<String>()
    private var ejectedVolumeIDs = Set<String>()
    private var sourceRoot: URL?
    private var destinationRoot: URL?
    private var secondaryDestinationRoot: URL?
    private var protectedPhysicalIDs = Set<String>()
    private var manualOperations = Set<String>()
    var additionalEjectBlocker: ((URL) -> Bool)?
    private var cancellation: ImportCancellation?
    private var observations = Set<AnyCancellable>()
    private let queue = DispatchQueue(label: "com.ryansmithphotography.Ejector.import", qos: .utility)
    private let support: URL

    init(supportDirectory: URL? = nil) {
        let supportName = Bundle.main.bundleIdentifier?.hasSuffix(".preview") == true ? "Easy Eject Preview" : "Easy Eject"
        support = supportDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(supportName)
        do {
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            let file = support.appendingPathComponent("drone-profiles.json")
            if FileManager.default.fileExists(atPath: file.path) {
                profiles = try JSONDecoder().decode([DroneProfile].self, from: Data(contentsOf: file))
            }
        } catch { message = "Could not load import profiles: \(error.localizedDescription)"; hasError = true }
        #if !APP_STORE
        do { completedImports = try QuickShareImport.load(from: support.appendingPathComponent("completed-imports.json")) }
        catch { message = "Could not load completed imports: \(error.localizedDescription)"; hasError = true }
        #endif
        do { receipts = try ImportReceipt.loadRecent(in: support) }
        catch { message = "Could not load import receipts: \(error.localizedDescription)"; hasError = true }
        let center = NSWorkspace.shared.notificationCenter
        // Invalidate synchronously, before the debounced device-list refresh. BSD names and UUIDs
        // can both be reused when the same card is reconnected.
        center.publisher(for: NSWorkspace.didUnmountNotification)
            .merge(with: center.publisher(for: NSWorkspace.didMountNotification))
            .merge(with: center.publisher(for: NSWorkspace.didRenameVolumeNotification))
            .sink { [weak self] event in
                guard let self, let url = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                if event.name == NSWorkspace.didUnmountNotification {
                    if let id = self.attemptedSources.removeValue(forKey: url.standardizedFileURL) {
                        self.attempted.remove(id)
                        self.waiting.remove(id)
                    }
                    if [self.sourceRoot, self.destinationRoot, self.secondaryDestinationRoot].contains(where: { $0?.standardizedFileURL == url.standardizedFileURL }) {
                        self.cancellation?.cancel()
                    }
                } else if event.name == NSWorkspace.didRenameVolumeNotification,
                          let oldURL = event.userInfo?[NSWorkspace.oldVolumeURLUserInfoKey] as? URL {
                    if let id = self.attemptedSources.removeValue(forKey: oldURL.standardizedFileURL) {
                        self.attemptedSources[url.standardizedFileURL] = id
                    }
                    self.connections[oldURL] = UUID()
                    self.clearCompletions(for: oldURL)
                }
                self.connections[url] = UUID()
                self.clearCompletions(for: url)
                if event.name == NSWorkspace.didMountNotification { self.clearEjectedStatusIfReconnected(url) }
            }.store(in: &observations)
        center.publisher(for: NSWorkspace.didMountNotification)
            .merge(with: center.publisher(for: NSWorkspace.didUnmountNotification))
            .merge(with: center.publisher(for: NSWorkspace.didRenameVolumeNotification))
            .debounce(for: .milliseconds(700), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.attempted.subtract(self.waiting); self.waiting.removeAll(); self.refresh()
            }.store(in: &observations)
        // Monitoring exists from app launch, even when the menu has never been opened.
        DispatchQueue.main.async { self.refresh() }
    }

    var menuTitle: String {
        if busy {
            if progress.phase == "Creating sharing copies" { return "Sharing \(Int(progress.fraction * 100))%" }
            if ["Importing", "Checking", "Verifying copy", "Verifying", "Imported"].contains(progress.phase) {
                return "Importing \(Int(progress.fraction * 100))%"
            }
            return progress.phase
        }
        return ""
    }

    /// Acknowledging a notice never retries an import or changes its saved options.
    /// Keep the explanation visible until the next operation replaces it.
    func dismissIssue() {
        guard !busy, hasError else { return }
        isIssueDismissed = true
    }

    func dismissDisconnectedEjectIssue(for url: URL) {
        if ejectIssueTarget?.url == url {
            dismissIssue()
            ejectIssueTarget = nil
        }
    }

    func ejectConnectionID(for url: URL) -> UUID {
        let key = url.standardizedFileURL
        if let token = connections[key] { return token }
        let token = UUID()
        connections[key] = token
        return token
    }

    /// Records each new warning in imports.log so it can be read after it is dismissed.
    func logIssue() { logEjectEvent("Needs attention | \(message)") }

    func saveProfile(_ profile: DroneProfile) throws {
        guard !busy else { throw ImportFailure("An operation is running. Your changes are still here. Save after it finishes.") }
        var updated = profiles
        if let i = updated.firstIndex(where: { $0.id == profile.id }) { updated[i] = profile }
        else { updated.append(profile) }
        try persist(updated)
    }
    func save(_ profile: DroneProfile) {
        do { try saveProfile(profile) }
        catch { recordOperationFailure(error) }
    }
    func remove(_ id: String) {
        guard !busy else { return }
        do { try persist(profiles.filter { $0.id != id }) }
        catch { recordOperationFailure(error) }
    }
    private func persist(_ updated: [DroneProfile]) throws {
        do {
            try JSONEncoder().encode(updated).write(to: support.appendingPathComponent("drone-profiles.json"), options: .atomic)
        } catch { throw ImportFailure("Cannot save settings: \(error.localizedDescription)") }
        profiles = updated
    }
    private func reloadReceipts() {
        do { receipts = try ImportReceipt.loadRecent(in: support) }
        catch { LogManager.shared.log("Could not read import receipts: \(error.localizedDescription)") }
    }
    func cancel() { cancellation?.cancel(); message = "Stopping safely. Completed files are already saved." }
    private var lastFolderReceipt: ImportReceipt?
    func openFolder() {
        do { try lastFolderReceipt?.reveal() }
        catch { recordOperationFailure(error) }
    }
    func openLog() { NSWorkspace.shared.open(support.appendingPathComponent("imports.log")) }

    func blocksEject(_ url: URL) -> Bool {
        if additionalEjectBlocker?(url) == true { return true }
        if busy {
            if url == sourceRoot || url == destinationRoot || url == secondaryDestinationRoot { return true }
            if let device = ImportVolumes.usbDeviceID(url),
               [sourceRoot, destinationRoot, secondaryDestinationRoot].compactMap({ $0 }).contains(where: { ImportVolumes.usbDeviceID($0) == device }) { return true }
            if !protectedPhysicalIDs.isDisjoint(with: ImportVolumes.reservationKeys(url)) { return true }
        }
        return false
    }
    func reserveManualEject(_ urls: [URL]) -> Set<String>? {
        let keys = Set(urls.flatMap(ImportVolumes.reservationKeys))
        guard !urls.contains(where: blocksEject), manualOperations.isDisjoint(with: keys) else { return nil }
        manualOperations.formUnion(keys)
        return keys
    }

    func isReservedForEject(_ keys: Set<String>) -> Bool {
        !manualOperations.isDisjoint(with: keys)
    }
    func recordOperationFailure(_ error: Error, target: EjectVolumeSnapshot? = nil) {
        guard !busy else { LogManager.shared.log(error.localizedDescription); return }
        hasError = true; message = error.localizedDescription
        ejectIssueTarget = target
        progress = ImportProgress(phase: "Needs attention")
    }
    func recordManualEject(_ volume: URL, volumeIDs: Set<String>) {
        guard !busy, !needsAttention else { return }
        ejectedVolumeIDs = volumeIDs
        hasError = false
        message = "\(volume.lastPathComponent): safe to unplug."
        progress = ImportProgress(phase: "Ejected")
    }

    private func clearEjectedStatusIfReconnected(_ volume: URL) {
        // A stale volume list, unrelated mount, or delayed unmount must not replace a successful eject message.
        guard !busy, progress.phase == "Ejected", !ejectedVolumeIDs.isEmpty,
              let id = try? ImportVolumes.identity(volume), ejectedVolumeIDs.contains(id),
              (try? ImportVolumes.root(volume).standardizedFileURL) == volume.standardizedFileURL else { return }
        ejectedVolumeIDs.removeAll()
        message = "Device connected again. Eject it before unplugging."
        progress = ImportProgress(phase: "Ready")
    }
    func finishManualEject(_ keys: Set<String>) { manualOperations.subtract(keys); refresh() }

    func refresh() {
        volumes = ImportVolumes.mounted().filter {
            guard $0.path.hasPrefix("/Volumes/"), let v = try? $0.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsEjectableKey]) else { return false }
            return v.volumeIsInternal != true || v.volumeIsRemovable == true || v.volumeIsEjectable == true
        }
        let ids = Set(volumes.compactMap { try? ImportVolumes.identity($0) })
        attempted.subtract(mountedIDs.subtracting(ids)); mountedIDs = ids
        guard !busy else { return }
        for profile in profiles where profile.resolved(using: ImportDefaults()).enabled && !attempted.contains(profile.id) {
            if let source = volumes.first(where: { (try? ImportVolumes.identity($0)) == profile.id }) {
                start(profile, source: source)
                if busy { break }
            }
        }
    }

    func importNow(_ profile: DroneProfile) {
        guard !busy else { return }
        guard let source = volumes.first(where: { (try? ImportVolumes.identity($0)) == profile.id }) else {
            message = "Connect \(profile.name) first."; hasError = true
            progress = ImportProgress(phase: "Needs attention"); return
        }
        start(profile, source: source, previewRequested: true)
    }

    private func recordAttempt(_ id: String, on source: URL) {
        attempted.insert(id)
        attemptedSources[source.standardizedFileURL] = id
    }

    private func start(_ storedProfile: DroneProfile, source: URL, previewRequested: Bool = false) {
        // Freeze defaults for the whole operation, including its final eject choice.
        let profile = storedProfile.resolved(using: ImportDefaults())
        let connection = connections[source] ?? UUID()
        connections[source] = connection
        if !previewRequested { recordAttempt(profile.id, on: source) }
        #if !APP_STORE
        let legacy = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/O4 Media Importer/enabled")
        if FileManager.default.fileExists(atPath: legacy.path) {
            message = "The standalone O4 importer is still enabled. Pause it before starting imports in Easy Eject."; hasError = true
            progress = ImportProgress(phase: "Needs attention"); return
        }
        #endif
        do {
            let locations = try ImportLocations(source: source, profile: storedProfile, recoverTrash: profile.recoverTrash)
            let current = locations.refreshedProfile
            if current != storedProfile { try saveProfile(current) }
            let destination = locations.working.url
            let media = locations.media
            let destinationBookmark = current.destinationBookmark
            let originalSourceDisk = ImportVolumes.physicalID(source)
            let diskKeys = Set(locations.volumes.flatMap(ImportVolumes.reservationKeys))
            guard manualOperations.isDisjoint(with: diskKeys) else {
                throw ImportFailure("A disk is being ejected. Reconnect it before importing.")
            }
            sourceRoot = source
            destinationRoot = locations.workingVolume
            secondaryDestinationRoot = locations.backupVolume
            protectedPhysicalIDs = diskKeys
            busy = true; hasError = false; activeName = profile.name; message = "Preparing import"; progress = ImportProgress(phase: "Scanning")
            let token = ImportCancellation(); cancellation = token
            let logURL = support.appendingPathComponent("imports.log")
            queue.async {
                let validate: () throws -> Void = {
                    try token.check()
                    try locations.validate()
                }
                let audit: (String) throws -> Void = { line in
                    let text = "\(ISO8601DateFormatter().string(from: Date())) \(line)\n"
                    if !FileManager.default.fileExists(atPath: logURL.path) { FileManager.default.createFile(atPath: logURL.path, contents: nil) }
                    let h = try FileHandle(forWritingTo: logURL); defer { try? h.close() }
                    try h.seekToEnd(); try h.write(contentsOf: Data(text.utf8)); try h.synchronize()
                }
                var lastReport = Date.distantPast
                var lastPhase = ""
                var engine = MediaImportEngine(source: source, mediaFolder: media, destination: destination,
                    deleteOriginals: profile.deleteOriginals, recoverTrash: profile.recoverTrash, cancellation: token,
                    validate: validate, report: { value in
                        // A native UI update at most ten times per second keeps large transfers lightweight.
                        if value.phase != lastPhase || Date().timeIntervalSince(lastReport) >= 0.1 || value.completed == value.total {
                            lastReport = Date(); lastPhase = value.phase
                            DispatchQueue.main.async { self.progress = value }
                        }
                    }, audit: audit, videosOnly: profile.videosOnly ?? false, cleanLayout: profile.cleanLayout ?? false, sourceIdentifier: profile.id, includePreviews: profile.includePreviews ?? true)
                engine.secondaryDestination = locations.backup?.url
                var receipt = ImportReceipt(profile: current)
                var receiptStarted = false
                do {
                    var approved: MediaImportEngine.Preview?
                    if previewRequested {
                        if try engine.hasInterruptedRemovals() {
                            guard DispatchQueue.main.sync(execute: { ImportPreviewPrompt.confirmRecovery(device: profile.name) }) else {
                                DispatchQueue.main.async {
                                    locations.close()
                                    if profile.enabled, self.connections[source] == connection { self.recordAttempt(profile.id, on: source) }
                                    self.finish(error: nil, message: "Import cancelled before restoring originals.", notify: false)
                                }
                                return
                            }
                            try engine.restoreInterruptedRemovals()
                        }
                        let preview = try engine.preview()
                        try validate()
                        let choice = DispatchQueue.main.sync { ImportPreviewPrompt.choose(preview, profile: current) }
                        guard choice != .cancel else {
                            DispatchQueue.main.async {
                                locations.close()
                                if profile.enabled, self.connections[source] == connection { self.recordAttempt(profile.id, on: source) }
                                self.finish(error: nil, message: "Import cancelled at preview.", notify: false)
                            }
                            return
                        }
                        engine.keepAllSources = choice == .copyOnly
                        approved = preview
                    }
                    try validate()
                    try DispatchQueue.main.sync {
                        guard self.connections[source] == connection else { throw ImportFailure("The device connection changed. Review this import again.") }
                        self.clearCompletions(for: source)
                        self.recordAttempt(profile.id, on: source)
                    }
                    try receipt.write(in: self.support)
                    receiptStarted = true
                    engine.reportCounts = { counts in
                        receipt.update(counts)
                        try receipt.write(in: self.support)
                    }
                    let result = try engine.run(approvedPreview: approved)
                    try validate()
                    receipt.outcome = .completed
                    if result.files > 0 { receipt.datedFolder = result.folder.lastPathComponent }
                    receipt.detail = result.note
                    try receipt.write(in: self.support)
                    try audit("Completed \(result.files) files, \(result.bytes) bytes")
                    let completedReceipt = receipt
                    DispatchQueue.main.async {
                        self.reloadReceipts()
                        self.lastFolderReceipt = completedReceipt
                        self.lastFolder = result.files > 0 ? result.folder : destination
                        let importNote = (result.note.isEmpty ? "" : " " + result.note)
                        let completion = result.hasSelectedMedia
                            ? "\(profile.name): \(result.newFiles) new, \(result.reusedFiles) already saved and verified. \(result.removedFiles) originals removed."
                            : "\(profile.name): no media found matching your import options."
                        let completionID = UUID().uuidString
                        let entry = ImportCompletion(id: completionID, source: source, volumeID: profile.id,
                            physicalID: originalSourceDisk, connection: connection, deviceName: profile.name,
                            hasMedia: result.hasSelectedMedia, folder: self.lastFolder!,
                            destinationBookmark: destinationBookmark, destinationVolumeID: profile.destinationVolumeID)
                        #if !APP_STORE
                        if !result.verifiedMedia.isEmpty {
                            let batch = QuickShareImport(id: completionID, profileID: profile.id, deviceName: profile.name,
                                date: Date(), folder: result.folder, destinationBookmark: destinationBookmark,
                                destinationVolumeID: profile.destinationVolumeID, originals: result.verifiedMedia,
                                relativeFolderPath: QuickShareImport.relativePath(result.folder, within: destination))
                            self.completedImports.insert(batch, at: 0)
                            self.completedImports = Array(self.completedImports.prefix(20))
                            do { try QuickShareImport.save(self.completedImports, to: self.support.appendingPathComponent("completed-imports.json")) }
                            catch { self.logEjectEvent("Import verified; could not save Quick Share history: \(error.localizedDescription)") }
                        }
                        #endif
                        locations.close()
                        guard profile.autoEject, self.connections[source] == connection else {
                            self.finish(error: nil, message: completion + " Device remains connected." + importNote)
                            return
                        }
                        self.removeNotifications(self.completions.insert(entry))
                        self.updatePendingEjects()
                        // Release import reservations before presenting the eject choice.
                        self.finish(error: nil, message: completion + " Device remains connected." + importNote,
                                    notify: false, refreshDevices: false)
                        self.showEjectPrompt(entry)
                        self.refresh()

                    }
                } catch {
                    var failure = error.localizedDescription
                    if receiptStarted {
                        receipt.outcome = .stopped
                        receipt.detail = failure
                        do { try receipt.write(in: self.support) }
                        catch { failure += " The receipt could not be updated: \(error.localizedDescription)" }
                    }
                    let failureMessage = failure
                    try? audit("Stopped: \(error.localizedDescription)")
                    DispatchQueue.main.async {
                        locations.close()
                        self.reloadReceipts()
                        self.finish(error: error, message: failureMessage)
                    }
                }
            }
        } catch {
            waiting.insert(profile.id); hasError = true; activeName = profile.name
            progress = ImportProgress(phase: "Waiting"); message = error.localizedDescription
        }
    }

    private func updatePendingEjects() {
        pendingEjects = completions.entries.values.sorted { $0.deviceName.localizedStandardCompare($1.deviceName) == .orderedAscending }
    }

    private func removeNotifications(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    private func clearCompletions(for source: URL) {
        removeNotifications(completions.invalidate(source: source))
        updatePendingEjects()
    }

    func pendingEjectImports(in urls: [URL], excluding source: URL) -> [String] {
        pendingEjectProfiles(in: urls, excluding: source).map { $0.profile.name }
    }

    private func pendingEjectProfiles(in urls: [URL], excluding source: URL) -> [(profile: DroneProfile, url: URL)] {
        let members = urls.filter { $0.standardizedFileURL != source.standardizedFileURL }
            .compactMap { url in (try? ImportVolumes.identity(url)).map { (id: $0, url: url) } }
        let defaults = ImportDefaults()
        return profiles.compactMap { profile in
            guard !attempted.contains(profile.id), profile.resolved(using: defaults).enabled,
                  let member = members.first(where: { $0.id == profile.id }) else { return nil }
            return (profile, member.url)
        }
    }

    private func showEjectPrompt(_ entry: ImportCompletion) {
        guard completions.entries[entry.id] != nil else { return }
        #if !APP_STORE
        let shareProfile = quickShareProfile(for: entry.id)
        let offersQuickShare = shareProfile != nil
        let gyroflowFirst = shareProfile?.sharingCamera == .djiO4Pro
        #else
        let offersQuickShare = false
        let gyroflowFirst = false
        #endif
        do {
            let snapshot = try EjectVolumeSnapshot(entry.source)
            let disk = try DiskEjectSnapshot(source: snapshot)
            let usb = ImportVolumes.otherStorageSources(entry.source).isEmpty
                ? nil : try USBStorageUnmountPlan(source: entry.source)
            let urls = usb?.members.map(\.url) ?? disk.members.map(\.url)
            let expected = Dictionary(uniqueKeysWithValues: urls.map { ($0.standardizedFileURL, ejectConnectionID(for: $0)) })
            let pending = pendingEjectImports(in: urls, excluding: entry.source)
            let names = urls.count > 1 ? urls.map(\.lastPathComponent) : []
            let alert = ImportEjectPrompt.make(hasMedia: entry.hasMedia, deviceName: entry.deviceName,
                sourceName: entry.source.lastPathComponent, storageSources: names, pendingImports: pending,
                quickShare: offersQuickShare, gyroflowFirst: gyroflowFirst)
            NSApp.activate()
            let choice = alert.runModal()
            if choice == .alertSecondButtonReturn {
                guard expected.allSatisfy({ ejectConnectionID(for: $0.key) == $0.value }) else {
                    throw ImportFailure("A storage volume reconnected. Check the connected volumes before ejecting.")
                }
                if !pending.isEmpty {
                    if let usb { try usb.validate(remaining: urls) }
                    else { try disk.validate() }
                    guard !busy else { return }
                    for next in pendingEjectProfiles(in: urls, excluding: entry.source) {
                        start(next.profile, source: next.url)
                        if busy { break }
                    }
                } else if let usb {
                    ejectCameraStorage(entry, plan: usb, expectedConnections: expected)
                } else {
                    try disk.validate()
                    performCompletedEject(entry, disk: disk)
                }
            }
            #if !APP_STORE
            if choice == .alertThirdButtonReturn {
                if gyroflowFirst { openImportedFolder(entry.id) }
                else { quickShareCompletedImport(entry.id, returnToEject: true) }
            }
            #endif
        } catch { recordOperationFailure(error, target: try? EjectVolumeSnapshot(entry.source)) }
    }

    #if !APP_STORE
    nonisolated private static func quickShareFolder(_ batch: QuickShareImport) throws -> (destination: URL, folder: URL, accessed: Bool) {
        var stale = false
        let destination = try URL(resolvingBookmarkData: batch.destinationBookmark,
            options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &stale)
        let accessed = destination.startAccessingSecurityScopedResource()
        do {
            let folder = try batch.resolveFolder(in: destination)
            guard try ImportVolumes.identity(destination) == batch.destinationVolumeID,
                  try ImportVolumes.identity(folder) == batch.destinationVolumeID else {
                throw ImportFailure("The saved import destination changed. Reconnect the original drive or relink the imported folder.")
            }
            return (destination, folder, accessed)
        } catch {
            if accessed { destination.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    private func quickShareLocation(_ batch: QuickShareImport) throws -> (destination: URL, location: QuickShareImport.Location, accessed: Bool) {
        let (destination, folder, accessed) = try Self.quickShareFolder(batch)
        do {
            return (destination, try batch.location(relinkedTo: folder), accessed)
        } catch {
            if accessed { destination.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    func quickShareFolderState(_ batch: QuickShareImport) async -> QuickShareImport.FolderState {
        await withCheckedContinuation { continuation in
            queue.async {
                do {
                    let (destination, folder, accessed) = try Self.quickShareFolder(batch)
                    defer { if accessed { destination.stopAccessingSecurityScopedResource() } }
                    let copies = folder.appendingPathComponent("Sharing Copies", isDirectory: true)
                    var directory: ObjCBool = false
                    let available = (try? MediaImportEngine.checkPath(copies)) != nil
                        && FileManager.default.fileExists(atPath: copies.path, isDirectory: &directory) && directory.boolValue
                    continuation.resume(returning: .available(sharingCopiesExist: available))
                } catch {
                    continuation.resume(returning: .offline)
                }
            }
        }
    }

    func openImportedFolder(_ id: String, sharing: Bool = false) {
        guard !busy, let batch = completedImports.first(where: { $0.id == id }) else { return }
        do {
            let (destination, importedFolder, accessed) = try Self.quickShareFolder(batch)
            defer { if accessed { destination.stopAccessingSecurityScopedResource() } }
            let folder = sharing ? importedFolder.appendingPathComponent("Sharing Copies", isDirectory: true) : importedFolder
            try MediaImportEngine.checkPath(folder)
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &directory), directory.boolValue else {
                throw ImportFailure("Sharing Copies will appear after the first successful Quick Share.")
            }
            guard NSWorkspace.shared.open(folder) else { throw ImportFailure("Could not open the imported folder.") }
        } catch {
            recordOperationFailure(error)
        }
    }

    func inspectQuickShare(_ batch: QuickShareImport, includeLUT: Bool = true) async throws -> QuickShareInspection {
        guard let profile = quickShareProfile(for: batch.id), completedImports.contains(batch) else {
            throw ImportFailure("This completed import is no longer available.")
        }
        let (destination, location, accessed) = try quickShareLocation(batch)
        defer { if accessed { destination.stopAccessingSecurityScopedResource() } }
        let camera = profile.sharingCamera ?? .luna
        let tools = try EasyShareTools.installed()
        let volumeID = batch.destinationVolumeID
        let token = ImportCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        let engine = EasyShareEngine(tools: tools, preset: .hd, color: .standard,
                            camera: camera, cancellation: token, validate: {
                                guard try ImportVolumes.identity(location.folder) == volumeID else {
                                    throw ImportFailure("The saved import destination disconnected while checking clips.")
                                }
                            }, report: { _ in }, audit: { _ in })
                        let clips = try engine.availableClips(originals: location.originals, folder: location.folder)
                        let lutReady = includeLUT && (try? EasyShareTools.validateLUT(tools.lutURL(for: camera.logColor), color: camera.logColor)) != nil
                        continuation.resume(returning: QuickShareInspection(clips: clips, lutReady: lutReady))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            token.cancel()
        }
    }

    func relinkQuickShare(_ id: String) {
        guard !busy, let batch = completedImports.first(where: { $0.id == id }) else { return }
        let panel = FolderSelectionPanel.make()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Relink Import"
        panel.message = "Choose the folder containing this import's original files."
        guard panel.runModal() == .OK, let selected = panel.url, !busy else { return }
        do {
            let folder = selected.resolvingSymlinksInPath()
            let accessed = folder.startAccessingSecurityScopedResource()
            do {
                let location = try batch.location(relinkedTo: folder)
                let root = try ImportVolumes.root(folder)
                let volumeID = try ImportVolumes.identity(folder)
                let keys = ImportVolumes.reservationKeys(root)
                guard manualOperations.isDisjoint(with: keys) else {
                    throw ImportFailure("The selected destination is being ejected. Reconnect it and try again.")
                }
                let bookmark = try folder.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
                let token = ImportCancellation()
                busy = true; hasError = false; activeName = batch.deviceName; cancellation = token
                destinationRoot = root; sourceRoot = nil; protectedPhysicalIDs = keys
                progress = ImportProgress(phase: "Relinking Quick Share")
                message = "Checking verified originals in the selected folder."
                queue.async {
                    let result = Result {
                        for item in location.originals {
                            try token.check()
                            try MediaImportEngine.checkPath(item.url)
                            guard try ImportVolumes.identity(item.url) == volumeID,
                                  try MediaImportEngine.hash(item.url, cancellation: token) == item.sha256 else {
                                throw ImportFailure("The selected folder does not contain the verified original \(item.url.lastPathComponent).")
                            }
                        }
                        try token.check()
                        guard try ImportVolumes.identity(folder) == volumeID, ImportVolumes.reservationKeys(root) == keys else {
                            throw ImportFailure("The selected destination disconnected while relinking.")
                        }
                        return batch.relinked(to: location, bookmark: bookmark, volumeID: volumeID)
                    }
                    DispatchQueue.main.async {
                        if accessed { folder.stopAccessingSecurityScopedResource() }
                        do {
                            let updated = try result.get()
                            guard let index = self.completedImports.firstIndex(of: batch) else {
                                throw ImportFailure("The completed import is no longer available.")
                            }
                            var imports = self.completedImports
                            imports[index] = updated
                            try QuickShareImport.save(imports, to: self.support.appendingPathComponent("completed-imports.json"))
                            self.completedImports = imports
                            self.finish(error: nil, message: "Quick Share relinked to the verified import folder.")
                        } catch {
                            self.finish(error: error, message: "Could not relink Quick Share: \(error.localizedDescription)")
                        }
                    }
                }
            } catch {
                if accessed { folder.stopAccessingSecurityScopedResource() }
                throw error
            }
        } catch {
            recordOperationFailure(error)
        }
    }

    func quickShareCompletedImport(_ id: String, returnToEject: Bool = false) {
        guard !busy, let batch = completedImports.first(where: { $0.id == id }),
              let profile = quickShareProfile(for: id) else { return }
        NSApp.activate()
        let camera = profile.sharingCamera ?? .luna
        guard let choice = QuickSharePrompt.choose(deviceName: batch.deviceName,
            preset: profile.sharingPreset ?? .hd, color: profile.sharingColor ?? camera.logColor, camera: camera) else { return }
        createQuickShare(batch, preset: choice.preset, color: choice.color, returnToEject: returnToEject)
    }

    /// Called only after a manual Quick Share choice. Never invoked by start/refresh/importNow.
    func createQuickShare(_ batch: QuickShareImport, preset: EasySharePreset, color: EasyShareColor,
                          returnToEject: Bool = false, selections: [URL: EasyShareColor]? = nil) {
        guard !busy, completedImports.contains(batch), let profile = quickShareProfile(for: batch.id),
              selections?.isEmpty != true else { return }
        let camera = profile.sharingCamera ?? .luna
        do {
            let (destination, location, accessed) = try quickShareLocation(batch)
            do {
                let volume = try ImportVolumes.root(destination)
                let keys = ImportVolumes.reservationKeys(volume)
                let mediaRegistryID = ImportVolumes.mediaRegistryID(volume)
                let physicalID = ImportVolumes.physicalID(volume)
                guard manualOperations.isDisjoint(with: keys) else { throw ImportFailure("The import destination is being ejected. Reconnect it before making Quick Share copies.") }
                let tools = try EasyShareTools.installed()
                let token = ImportCancellation()
                busy = true; hasError = false; activeName = batch.deviceName; cancellation = token
                destinationRoot = volume; sourceRoot = nil; protectedPhysicalIDs = keys
                message = "Creating Quick Share copies from saved originals."
                progress = ImportProgress(phase: "Creating sharing copies")
                let logURL = support.appendingPathComponent("imports.log")
                queue.async {
                    let validate: () throws -> Void = {
                        guard try ImportVolumes.identity(destination) == batch.destinationVolumeID,
                              try ImportVolumes.identity(location.folder) == batch.destinationVolumeID,
                              try ImportVolumes.root(destination).standardizedFileURL == volume.standardizedFileURL,
                              ImportVolumes.mediaRegistryID(volume) == mediaRegistryID,
                              ImportVolumes.physicalID(volume) == physicalID else {
                            throw ImportFailure("The import destination disconnected or changed. Quick Share stopped.")
                        }
                    }
                    let audit: (String) throws -> Void = { line in
                        if !FileManager.default.fileExists(atPath: logURL.path) { FileManager.default.createFile(atPath: logURL.path, contents: nil) }
                        let handle = try FileHandle(forWritingTo: logURL); defer { try? handle.close() }
                        try handle.seekToEnd()
                        try handle.write(contentsOf: Data("\(ISO8601DateFormatter().string(from: Date())) \(line)\n".utf8))
                        try handle.synchronize()
                    }
                    do {
                        try audit("User requested Quick Share | \(batch.deviceName) | \(preset.rawValue) | \(selections.map { "\($0.count) selected clips" } ?? color.rawValue)")
                        let engine = EasyShareEngine(tools: tools, preset: preset, color: color,
                            camera: camera, cancellation: token, validate: validate,
                            report: { value in DispatchQueue.main.async { self.progress = value } }, audit: audit)
                        let result = try engine.run(originals: location.originals, folder: location.folder, selections: selections)
                        let total = result.created + result.reused
                        let note = total > 0 ? "\(batch.deviceName): \(total) \(preset.rawValue) Quick Share copies ready in Sharing Copies. Imported originals are unchanged."
                            : "\(batch.deviceName): no supported \(camera.rawValue) master videos in this completed import."
                        DispatchQueue.main.async {
                            if accessed { destination.stopAccessingSecurityScopedResource() }
                            self.finish(error: nil, message: note, refreshDevices: false)
                            if returnToEject, let entry = self.completions.entries[batch.id] { self.showEjectPrompt(entry) }
                            self.refresh()
                        }
                    } catch {
                        try? audit("Quick Share stopped; imported originals kept: \(error.localizedDescription)")
                        DispatchQueue.main.async {
                            if accessed { destination.stopAccessingSecurityScopedResource() }
                            self.finish(error: error, message: "Quick Share stopped: \(error.localizedDescription) Imported originals are unchanged.")
                        }
                    }
                }
            } catch {
                if accessed { destination.stopAccessingSecurityScopedResource() }
                throw error
            }
        } catch { recordOperationFailure(error) }
    }
    #endif

    private func ejectCameraStorage(_ entry: ImportCompletion, plan: USBStorageUnmountPlan,
                                    expectedConnections: [URL: UUID]) {
        let urls = plan.members.map(\.url)
        guard completions.matches(entry.id, volumeID: try? ImportVolumes.identity(entry.source),
                  physicalID: ImportVolumes.physicalID(entry.source),
                  connection: connections[entry.source] ?? UUID(), root: try? ImportVolumes.root(entry.source)),
              !busy else {
            recordOperationFailure(ImportFailure("The camera is busy or the import choice expired. Try again after it finishes."))
            return
        }
        let validate: ([URL]) throws -> Void = { remaining in
            try plan.validate(remaining: remaining)
            guard remaining.allSatisfy({
                expectedConnections[$0.standardizedFileURL] == self.ejectConnectionID(for: $0)
            }) else {
                throw ImportFailure("A camera source reconnected. Ejection stopped; check all sources before unplugging.")
            }
        }
        do { try validate(urls) }
        catch { recordOperationFailure(error); return }
        guard pendingEjectImports(in: urls, excluding: entry.source).isEmpty else {
            showEjectPrompt(entry); return
        }
        guard let keys = reserveManualEject(urls) else {
            recordOperationFailure(ImportFailure("Camera storage is already being ejected."))
            return
        }
        for url in urls { clearCompletions(for: url) }
        busy = true; activeName = entry.deviceName; sourceRoot = entry.source
        protectedPhysicalIDs = keys; progress.phase = "Ejecting"
        logEjectEvent("User confirmed unmount of all camera storage | \(urls.map(\.lastPathComponent).joined(separator: ", "))")
        SequentialVolumeUnmount.run(volumes: urls, validate: validate) { error in
            self.manualOperations.subtract(keys)
            let result = error.map { "Camera eject stopped: \($0.localizedDescription) Some sources may already be unmounted. Check all camera storage before unplugging." }
                ?? "\(entry.deviceName): all camera storage unmounted. Safe to unplug."
            self.logEjectEvent(result)
            self.finish(error: error, message: result, notificationTitle: "Easy Eject",
                        ejectedVolumes: Set(plan.members.map(\.volumeID)))
        }
    }

    func handleImportNotification(id: String, action: String) {
        if action == UNNotificationDismissActionIdentifier { return }
        guard let entry = completions.entries[id] else {
            recordOperationFailure(ImportFailure("This import notification has expired. Check the connected device in the eject menu."))
            NotificationCenter.default.post(name: ImportCompletionNotification.showImports, object: nil)
            return
        }
        switch action {
        case ImportCompletionNotification.eject: showEjectPrompt(entry)
        case ImportCompletionNotification.openFolder:
            do {
                #if APP_STORE
                let access = try ScopedFolder(entry.destinationBookmark)
                defer { access.close() }
                #endif
                guard try ImportVolumes.identity(entry.folder) == entry.destinationVolumeID else {
                    throw ImportFailure("The import destination is disconnected or changed.")
                }
                NSWorkspace.shared.open(entry.folder)
            } catch {
                recordOperationFailure(error)
                NotificationCenter.default.post(name: ImportCompletionNotification.showImports, object: nil)
            }
        case UNNotificationDefaultActionIdentifier:
            NotificationCenter.default.post(name: ImportCompletionNotification.showImports, object: nil)
        default: break
        }
    }

    private func logEjectEvent(_ message: String) {
        let logURL = support.appendingPathComponent("imports.log")
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        queue.async {
            do {
                let handle = try FileHandle(forWritingTo: logURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(line.utf8))
                try handle.synchronize()
            } catch {
                DispatchQueue.main.async { LogManager.shared.log("Could not record eject event: \(error.localizedDescription)") }
            }
        }
    }

    func ejectCompletedImport(_ id: String) {
        guard let entry = completions.entries[id] else { return }
        // No stored payload path is trusted. All state comes from the completed import in this process.
        guard completions.matches(id, volumeID: try? ImportVolumes.identity(entry.source),
                physicalID: ImportVolumes.physicalID(entry.source), connection: connections[entry.source] ?? UUID(),
                root: try? ImportVolumes.root(entry.source)) else {
            clearCompletions(for: entry.source)
            recordOperationFailure(ImportFailure("The device disconnected or changed. Check it in the eject menu."))
            NotificationCenter.default.post(name: ImportCompletionNotification.showImports, object: nil)
            return
        }
        do {
            let disk = try DiskEjectSnapshot(source: EjectVolumeSnapshot(entry.source))
            if disk.members.count > 1 || !ImportVolumes.otherStorageSources(entry.source).isEmpty {
                showEjectPrompt(entry)
            } else {
                performCompletedEject(entry, disk: disk)
            }
        } catch { recordOperationFailure(error, target: try? EjectVolumeSnapshot(entry.source)) }
    }

    private func performCompletedEject(_ entry: ImportCompletion, disk: DiskEjectSnapshot) {
        let urls = disk.members.map(\.url)
        guard completions.matches(entry.id, volumeID: try? ImportVolumes.identity(entry.source),
                physicalID: ImportVolumes.physicalID(entry.source), connection: connections[entry.source] ?? UUID(),
                root: try? ImportVolumes.root(entry.source)) else { return }
        if !pendingEjectImports(in: urls, excluding: entry.source).isEmpty || !ImportVolumes.otherStorageSources(entry.source).isEmpty {
            showEjectPrompt(entry); return
        }
        guard !busy, let keys = reserveManualEject(urls) else {
            LogManager.shared.log("Eject postponed: a disk is busy importing or ejecting. Use Eject Now after it finishes.")
            NotificationCenter.default.post(name: ImportCompletionNotification.showImports, object: nil)
            return
        }
        // Consume the action once, before unmounting. Repeat clicks cannot request another eject.
        for url in urls { clearCompletions(for: url) }
        busy = true; activeName = entry.deviceName; sourceRoot = entry.source
        protectedPhysicalIDs = keys; progress.phase = "Ejecting"
        logEjectEvent("User requested post-import eject | \(entry.deviceName) | \(entry.source.path)")
        FileManager.default.unmountVolume(at: entry.source, options: [.allPartitionsAndEjectDisk, .withoutUI]) { error in
            DispatchQueue.main.async {
                let failure: Error?
                do {
                    if let error { throw error }
                    try disk.confirmUnmounted()
                    failure = nil
                } catch { failure = error }
                self.logEjectEvent(failure.map { "Post-import eject failed | \(entry.deviceName) | \($0.localizedDescription)" }
                    ?? "Post-import eject succeeded | \(entry.deviceName)")
                self.manualOperations.subtract(keys)
                self.finish(error: failure, message: failure.map { "Could not eject \(entry.deviceName): \($0.localizedDescription)" }
                    ?? "\(entry.deviceName): safe to unplug.", notificationTitle: "Easy Eject",
                    ejectedVolumes: Set(disk.members.compactMap(\.volumeID)))
                if failure != nil { self.ejectIssueTarget = disk.source }
            }
        }
    }

    private func finish(error: Error?, message: String, notify: Bool = true, refreshDevices: Bool = true,
                        notificationTitle: String? = nil, ejectedVolumes: Set<String> = []) {
        busy = false; cancellation = nil; sourceRoot = nil; destinationRoot = nil; secondaryDestinationRoot = nil; protectedPhysicalIDs.removeAll()
        ejectedVolumeIDs = error == nil ? ejectedVolumes : []
        hasError = error != nil
        self.message = message
        progress.phase = error != nil ? "Needs attention" : (ejectedVolumes.isEmpty ? "Complete" : "Ejected")
        LogManager.shared.log(message)
        if notify && UserDefaults.standard.bool(forKey: "showEjectNotifications") {
            let content = UNMutableNotificationContent(); content.title = notificationTitle ?? (error == nil ? "Easy Eject import complete" : "Easy Eject import needs attention")
            content.body = message
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
        if refreshDevices { refresh() }
    }
}
