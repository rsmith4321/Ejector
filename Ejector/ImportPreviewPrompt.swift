import AppKit

@MainActor enum ImportPreviewPrompt {
    nonisolated enum Choice: Sendable { case cancel, copyOnly, profile }
    static func choose(_ preview: MediaImportEngine.Preview, profile: DroneProfile) -> Choice {
        let alert = NSAlert()
        alert.messageText = "Import from \(profile.name)?"
        func space(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        var lines = [
            "\(preview.newFiles) new · \(preview.reusedFiles) already saved · \(preview.skippedFiles) skipped",
            "Save to \(profile.destinationLabel)\nEstimated space needed: \(space(preview.requiredBytes))"
        ]
        if let backup = profile.backupFolder, let bytes = preview.secondaryRequiredBytes {
            lines.append("Verify a second copy in \(backup.path)\nEstimated space needed: \(space(bytes))")
        }
        if preview.eligibleForRemoval > 0 {
            lines.append("\(preview.eligibleForRemoval) eligible for removal after verification. Copy only this time keeps every original, including recovered Trash files.")
        } else {
            lines.append("All originals will stay on the device.")
        }
        alert.informativeText = lines.joined(separator: "\n\n")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        if preview.eligibleForRemoval > 0 {
            alert.addButton(withTitle: "Copy only this time")
            alert.addButton(withTitle: "Import and remove verified originals")
        } else {
            alert.addButton(withTitle: "Import files")
        }
        NSApp.activate()
        switch alert.runModal() {
        case .alertSecondButtonReturn: return preview.eligibleForRemoval > 0 ? .copyOnly : .profile
        case .alertThirdButtonReturn: return .profile
        default: return .cancel
        }
    }

    static func confirmRecovery(device: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Restore originals before reviewing this import?"
        alert.informativeText = "An earlier import left recoverable originals on \(device). Restore their original names before scanning this device again."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Restore originals")
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }
}
