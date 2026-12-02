import AppKit

/// A successful scan offers a choice; only the second button authorizes ejection.
@MainActor enum ImportEjectPrompt {
    static func make(hasMedia: Bool, deviceName: String, sourceName: String? = nil, storageSources: [String] = [],
                     pendingImports: [String] = [], quickShare: Bool = false, gyroflowFirst: Bool = false) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = hasMedia ? "Import complete. Eject now?" : "No media found. Eject now?"
        alert.informativeText = (hasMedia
            ? "The selected files from \(deviceName) have been imported and verified."
            : "No media on \(deviceName) matches your import options. Photos, skipped previews, or other files may still be on the card.")
            + "\n\nChoose Keep Connected to import photos in Lightroom or finish other imports. Eject Now safely ejects the device and all its partitions."
        if !storageSources.isEmpty {
            let source = sourceName ?? deviceName
            alert.messageText = "Eject camera?"
            let result = hasMedia ? "Import from \(source) is complete." : "No matching media on \(source)."
            alert.informativeText = "\(result)\n\nEjects \(ListFormatter.localizedString(byJoining: storageSources)) together. Other storage may still have files to import."
        }
        if !pendingImports.isEmpty {
            alert.messageText = "More imports are waiting"
            alert.informativeText = "Import from \(sourceName ?? deviceName) finished. Easy Eject is ready to import from \(ListFormatter.localizedString(byJoining: pendingImports)). Finish the remaining imports before ejecting this device."
        }
        alert.addButton(withTitle: "Keep Connected").keyEquivalent = "\r"
        let action = pendingImports.isEmpty ? (storageSources.isEmpty ? "Eject Now" : "Eject Camera") : "Finish Remaining Imports"
        alert.addButton(withTitle: action).keyEquivalent = ""
        if quickShare {
            alert.informativeText += gyroflowFirst
                ? "\n\nOpen the imported folder to batch the originals in Gyroflow. Export stabilized videos beside them, then use Quick Share for smaller sharing copies. Apply the LUT in Gyroflow or Quick Share."
                : "\n\nQuick Share makes smaller copies from the saved originals. Choose the size and the LUT for this device. You can also do this later in Device Media Imports."
            alert.addButton(withTitle: gyroflowFirst ? "Open Folder" : "Quick Share…").keyEquivalent = ""
        }
        return alert
    }
}
