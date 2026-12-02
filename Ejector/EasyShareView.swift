#if !APP_STORE
import SwiftUI
import Combine
import UniformTypeIdentifiers

struct EasyShareProfileOptions: View {
    @Binding var profile: DroneProfile
    @State private var error: String?
    @State private var lutReady = false
    private var camera: EasyShareCamera { profile.sharingCamera ?? .luna }
    private var lutName: String { camera == .luna ? EasyShareTools.lutName : EasyShareTools.djiLUTName }
    private var color: EasyShareColor { camera.logColor }
    var body: some View {
        GroupBox("Quick Share") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Offer Quick Share for this camera", isOn: Binding(
                    get: { profile.sharingPreset != nil },
                    set: { profile.sharingPreset = $0 ? .hd : nil }
                ))
                Text("Make smaller sharing copies from completed imports. Your imported originals stay full quality.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if profile.sharingPreset != nil {
                    Picker("Camera", selection: Binding(get: { camera }, set: { selected in
                        profile.sharingCamera = selected
                        profile.sharingColor = selected.logColor
                        refreshLUT()
                    })) {
                        Text("Insta360 Luna").tag(EasyShareCamera.luna)
                        Text("DJI O4 Pro").tag(EasyShareCamera.djiO4Pro)
                    }
                    Picker("Preferred sharing size", selection: Binding(get: { profile.sharingPreset ?? .hd }, set: { profile.sharingPreset = $0 })) {
                        Text("1080p · smaller files").tag(EasySharePreset.hd)
                        Text("4K · more detail").tag(EasySharePreset.uhd)
                    }
                    Text("In Completed Imports, choose 1080p or 4K, select clips, and apply the \(camera == .luna ? "Luna I-Log" : "DJI O4 D-Log M") LUT only to log footage.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if camera == .djiO4Pro {
                        Text("The completion dialog opens the import folder for Gyroflow. Save stabilized exports beside the originals, then share the clips you want in Completed Imports.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("The completion dialog also offers a shortcut to share all supported clips in the Luna batch.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Text("Keeps audio, landscape or portrait framing, and up to 30 fps. Smaller clips keep their size. Targets about 60 MB per minute at 1080p, or 180 MB at 4K.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text(lutReady ? "Official \(camera.rawValue) Rec.709 LUT ready." : "Choose the official \(camera.rawValue) Rec.709 LUT once for this Mac.")
                        .font(.caption).foregroundStyle(lutReady ? Color.secondary : Color.orange)
                    Button("Choose \(camera.rawValue) LUT…", action: chooseLUT)
                    if (try? EasyShareTools.installed()) == nil {
                        Text("Requires FFmpeg on this Mac. This is currently an option in the Website edition.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    if let error { Text(error).font(.caption).foregroundStyle(.orange) }
                }
            }.padding(6)
        }
        .onAppear(perform: refreshLUT)
    }
    private func refreshLUT() {
        lutReady = (try? EasyShareTools.validateLUT(EasyShareTools.folder.appendingPathComponent(lutName), color: color)) != nil
    }
    private func chooseLUT() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data]
        panel.message = camera == .luna
            ? "Choose Luna_I-Log_to_Rec709_BT1886_s33_v2.cube from Insta360’s Luna LUT download."
            : "Choose the O4 Air Unit Series D-Log M to Rec.709 .cube from DJI’s O4 download page."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try EasyShareTools.installLUT(from: url, color: color); refreshLUT(); error = nil }
        catch { self.error = error.localizedDescription }
    }
}

private struct QuickShareReadiness {
    let ready: Int
    let waiting: Int
    let unavailable: Int

    init(_ clips: [QuickShareClip]) {
        ready = clips.filter { $0.readiness == .ready }.count
        waiting = clips.filter { $0.readiness == .stabilize || $0.readiness == .invalidStabilization }.count
        unavailable = clips.count - ready - waiting
    }

    var summary: String {
        var parts = ["\(ready) ready"]
        if waiting > 0 { parts.append("\(waiting) waiting on Gyroflow") }
        if unavailable > 0 { parts.append("\(unavailable) unavailable") }
        return parts.joined(separator: " · ")
    }
}

struct QuickShareCompletedImports: View {
    @ObservedObject var importer: DroneImportManager
    @State private var selectingBatch: QuickShareImport?
    @State private var readiness: [String: QuickShareReadiness] = [:]

    private var batches: [QuickShareImport] {
        importer.completedImports.filter { $0.originals.contains { $0.url.pathExtension.lowercased() == "mp4" } }
    }

    var body: some View {
        if !batches.isEmpty {
            GroupBox("Completed imports") {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(batches) { batch in
                        QuickShareHistoryRow(importer: importer, batch: batch,
                                             readiness: Binding(get: { readiness[batch.id] }, set: { readiness[batch.id] = $0 })) {
                            selectingBatch = batch
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }
            .sheet(item: $selectingBatch) { batch in
                if let profile = importer.quickShareProfile(for: batch.id) {
                    QuickShareClipPicker(importer: importer, batch: batch, profile: profile) {
                        readiness[batch.id] = QuickShareReadiness($0.clips)
                    }
                }
            }
        }
    }
}

private struct QuickShareHistoryRow: View {
    @ObservedObject var importer: DroneImportManager
    let batch: QuickShareImport
    @Binding var readiness: QuickShareReadiness?
    let select: () -> Void
    @State private var folderState: QuickShareImport.FolderState?
    @State private var refreshID = UUID()
    @State private var checkID: UUID?
    @State private var checking = false
    @State private var checkError: String?

    private var workspaceChanges: some Publisher<Notification, Never> {
        let center = NSWorkspace.shared.notificationCenter
        return center.publisher(for: NSWorkspace.didMountNotification)
            .merge(with: center.publisher(for: NSWorkspace.didUnmountNotification),
                   center.publisher(for: NSWorkspace.didRenameVolumeNotification))
    }

    private var copiesAvailable: Bool {
        if case .available(let exists) = folderState { return exists }
        return false
    }

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text(batch.deviceName).font(.headline)
                let count = batch.originals.filter { $0.url.pathExtension.lowercased() == "mp4" }.count
                Text("\(batch.date, format: .dateTime.month().day().hour().minute()) · \(count) MP4 \(count == 1 ? "clip" : "clips")")
                    .font(.caption)
                if folderState == .offline {
                    Label("Import folder unavailable", systemImage: "externaldrive.badge.exclamationmark")
                        .font(.caption)
                } else if importer.quickShareProfile(for: batch.id) != nil {
                    HStack(spacing: 8) {
                        if checking {
                            ProgressView().controlSize(.mini)
                            Text("Checking clips…")
                        } else {
                            if let readiness { Text(readiness.summary) }
                            if let checkError { Text("Readiness unavailable").help(checkError) }
                            Button(readiness == nil && checkError == nil ? "Check readiness" : "Check again") { checkID = UUID() }
                                .buttonStyle(.link)
                        }
                    }.font(.caption)
                }
            }
            Spacer()
            Menu("Folders") {
                Button("Open Import Folder") { importer.openImportedFolder(batch.id) }
                    .disabled(folderState == .offline)
                Button("Open Sharing Copies") { importer.openImportedFolder(batch.id, sharing: true) }
                    .disabled(!copiesAvailable)
                Divider()
                Button("Relink Import Folder…") { importer.relinkQuickShare(batch.id) }
            }.fixedSize()
            if folderState == .offline {
                Button("Relink Folder…") { importer.relinkQuickShare(batch.id) }
            } else if importer.quickShareProfile(for: batch.id) != nil {
                Button("Quick Share…", action: select)
            }
        }
        .disabled(importer.busy)
        .task(id: refreshID) {
            let state = await importer.quickShareFolderState(batch)
            if !Task.isCancelled { folderState = state }
        }
        .task(id: checkID) {
            guard checkID != nil else { return }
            checking = true
            checkError = nil
            do {
                let result = try await importer.inspectQuickShare(batch, includeLUT: false)
                if !Task.isCancelled { readiness = QuickShareReadiness(result.clips) }
            } catch {
                if !Task.isCancelled { checkError = error.localizedDescription }
            }
            if !Task.isCancelled { checking = false }
        }
        .onReceive(workspaceChanges) { _ in invalidateReadiness() }
        .onChange(of: batch) { invalidateReadiness() }
        .onChange(of: importer.quickShareProfile(for: batch.id)?.sharingCamera) { invalidateReadiness() }
        .onChange(of: importer.busy) { if !importer.busy { refreshID = UUID() } }
    }

    private func invalidateReadiness() {
        refreshID = UUID()
        checkID = nil
        readiness = nil
        checking = false
        checkError = nil
    }
}

private struct QuickShareClipPicker: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var importer: DroneImportManager
    let batch: QuickShareImport
    let profile: DroneProfile
    var onInspection: (QuickShareInspection) -> Void = { _ in }
    @State private var preset: EasySharePreset = .hd
    @State private var clips: [QuickShareClip] = []
    @State private var selection: [URL: EasyShareColor] = [:]
    @State private var checking = true
    @State private var loaded = false
    @State private var lutReady = false
    @State private var checkID = UUID()
    @State private var failure: String?

    private var camera: EasyShareCamera { profile.sharingCamera ?? .luna }
    private func defaultColor(for clip: QuickShareClip) -> EasyShareColor {
        guard lutReady, !clip.hasAppliedLUT else { return .standard }
        return profile.sharingColor ?? camera.logColor
    }
    private var ready: [QuickShareClip] { clips.filter { $0.readiness == .ready } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Quick Share · \(batch.deviceName)").font(.title2.bold())
            if checking {
                ProgressView("Checking imported clips…")
            } else if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                Button("Try Again") { checkID = UUID() }
            } else if clips.isEmpty {
                Text("This import contains no MP4 clips.").foregroundStyle(.secondary)
            } else {
                HStack {
                    Picker("Sharing size", selection: $preset) {
                        Text("1080p").tag(EasySharePreset.hd)
                        Text("4K").tag(EasySharePreset.uhd)
                    }
                    .fixedSize()
                    Spacer()
                    Button("Select Ready") {
                        for clip in ready where selection[clip.id] == nil { selection[clip.id] = defaultColor(for: clip) }
                    }.disabled(ready.isEmpty || ready.count == selection.count)
                    Button("Clear Selection") { selection.removeAll() }.disabled(selection.isEmpty)
                }
                Text("\(ready.count) of \(clips.count) clips ready. Choose a LUT only for log footage.")
                    .font(.callout)
                if camera == .djiO4Pro {
                    Text("Export beside the original with Gyroflow’s default _stabilized.mp4 suffix.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !lutReady {
                    Text("To apply a LUT, choose the official camera LUT in this device’s profile.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(clips) { clip in clipRow(clip) }
                    }
                }.frame(minHeight: 150, maxHeight: 340)
                Button("Refresh Clips") { checkID = UUID() }
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Share \(selection.count) \(selection.count == 1 ? "Clip" : "Clips")") {
                    importer.createQuickShare(batch, preset: preset, color: .standard, selections: selection)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(checking || importer.busy || selection.isEmpty)
            }
        }
        .padding(22)
        .frame(width: 560)
        .onAppear { preset = profile.sharingPreset ?? .hd }
        .task(id: checkID) {
            checking = true
            failure = nil
            let previous = selection
            selection.removeAll()
            do {
                let inspected = try await importer.inspectQuickShare(batch)
                guard !Task.isCancelled else { return }
                clips = inspected.clips
                onInspection(inspected)
                lutReady = inspected.lutReady
                for clip in ready {
                    if loaded {
                        selection[clip.id] = previous[clip.id].map { lutReady && !clip.hasAppliedLUT ? $0 : .standard }
                    } else {
                        selection[clip.id] = defaultColor(for: clip)
                    }
                }
                loaded = true
            } catch {
                guard !Task.isCancelled else { return }
                clips = []
                failure = error.localizedDescription
            }
            checking = false
        }
    }

    private func clipRow(_ clip: QuickShareClip) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                if clip.readiness == .ready {
                    Toggle(clip.original.url.lastPathComponent, isOn: Binding(
                        get: { selection[clip.id] != nil },
                        set: { selection[clip.id] = $0 ? defaultColor(for: clip) : nil }
                    ))
                } else {
                    Label {
                        Text(clip.original.url.lastPathComponent)
                    } icon: {
                        Image(systemName: "square").foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if clip.hasAppliedLUT {
                    Text("LUT applied in Gyroflow").font(.caption).foregroundStyle(.secondary)
                } else if lutReady, clip.readiness == .ready, selection[clip.id] != nil {
                    Picker("Color for \(clip.original.url.lastPathComponent)", selection: Binding(
                        get: { selection[clip.id] ?? defaultColor(for: clip) },
                        set: { selection[clip.id] = $0 }
                    )) {
                        Text("No LUT").tag(EasyShareColor.standard)
                        Text(camera == .luna ? "Luna I-Log LUT" : "DJI D-Log M LUT").tag(camera.logColor)
                    }.labelsHidden().fixedSize()
                }
            }
            Text("\(clip.readiness.rawValue) · \(clip.original.url.deletingLastPathComponent().path)")
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
        }
    }
}
#endif
