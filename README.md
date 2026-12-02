# Easy Eject

A native macOS menu bar utility for ejecting camera cards, optional hidden-file cleaning and verified media imports. **One shared codebase, two distribution builds:**

| | Website download | Mac App Store |
| --- | --- | --- |
| Target / bundle | `Ejector` / `com.ryansmithphotography.Ejector` | `EjectorStore` / `com.ryansmithphotography.EasyEject.store` |
| Source version | Website 1.8.0 | Store 1.2 (build 11), distributed after Apple review |
| Distribution | Developer ID signed and notarized | App Sandbox and App Store review |
| Folder detection and cleaning | No Easy Eject per-card authorization; macOS Files and Folders permissions still apply | Select the whole card with Authorize a Card; repeat if formatting invalidates access |
| Updates | Sparkle automatic checks; signed GitHub updates installed with approval | App Store |

Both use the same native menu, classifier, settings, metadata cleaner, import engine, shortcuts and eject policies. Keep differences limited to permissions, distribution and the direct build's welcome screen. The September 22 decision to restore the website build supersedes earlier Store-only retirement notes.

## Eject your card

Finish transfers in Lightroom or your usual photo app. Open Easy Eject's menu and choose the card. Plain Eject needs no import profile or folder authorization in either build. Unplug only after success. Ejection is not forced; ejecting a physical disk also unmounts its partitions.

The menu groups Camera Cards, Emulator Cards and Other External Volumes. Hardware that identifies SD/CFexpress/XQD can be recognized without folder access. Readers presenting generic PCI/NVMe storage may need camera folders to identify CFexpress. The Store build can lose that folder-based classification after camera formatting until authorized again; the disk is still available under Other External Volumes. The website build can inspect those folders without per-card grants, subject to normal macOS permissions. Classification is a heuristic, not a guarantee for every reader or an empty card.

The count deduplicates physical card disks. Review the list before Eject All Cards. The optional Control-Option-Command plus selected letter shortcut starts off and needs no Accessibility permission. Issues show a compact warning icon; View Issue opens the explanation, and Dismiss acknowledges it without retrying. Later failures restore attention.

## Optional cleaning

Cleaning removes validated AppleDouble sidecars, `.DS_Store`, `.apdisk` files and empty `__MACOSX` folders. It preserves ordinary media, ignores symbolic links and skips protected system folders and device Trash.

For the Store build, choose Authorize a Card and select the **whole card** under Locations, not DCIM. Authorize again if formatting invalidates access; Forget removes the saved grant. Granting access never starts importing or enables deletion. Full Disk Access is not a sandbox bypass.

For the website build, there is no Authorize a Card step. macOS can still request removable/network-volume access; review Privacy & Security → Files and Folders if denied. Enable Clean Cards Before Ejecting only if desired. Other volumes have a separate Clean & Eject action.

## Optional imports

In Device Media Imports, select the device, its media folder (such as DCIM, or a complete camera package/whole card) and a destination on another physical disk. The Store build saves scoped source/destination permissions. Profiles match the volume UUID, not its name or DJI folder alone. Formatting can change the UUID and require setup again **in either build**.

Copies go into dated folders and are verified with SHA-256 and durability checks. Originals are kept by default. Shared import defaults initially select Videos only; saved media preferences are retained. Automatic import and the post-import eject prompt start off unless changed in import defaults. Original deletion and device Trash recovery start off in shared defaults and can be enabled there with explicit confirmation. New profiles inherit those choices. Saving does not start an import. Permanent original deletion requires explicit confirmation and saved-copy verification; keep it off for important media. Device Trash recovery verifies recovered copies before removal, and in Store also needs whole-card access.

Website 1.8.0 and Store 1.2 add **Review import…**, **Copy only this time**, and recent receipts showing how many files were new, already verified, skipped, retained and removed. **Require a second verified copy…** in a device profile adds a backup folder on a third physical disk. Reconnect both destinations to use that profile. Unverified disk topology and folders that cross mount boundaries stop the import. Removal stages originals on the device and checks the saved copies again before committing. After an interruption, reconnect the original volumes and retry. Manual import asks before restoring staged originals. On exFAT, an interrupted destination file can remain visible until retry verifies ownership and moves the partial aside.

Website 1.6.0 adds **Videos only**, **Include camera previews**, and **Clean folder layout**. Media selection and preview selection are independent. New profiles follow the user’s import defaults unless Use custom settings is enabled; older profiles retain their saved choices as custom settings. Previews remain included unless disabled. Skipped previews, unknown files and device indexes are never deleted by the importer. Required camera-package files remain included even when optional previews are off.

Ordinary media can be saved directly in the dated folder with unchanged names. Conflicting groups go in Additional media; known structured or unfamiliar media retains its tree under Camera originals. Complete Sony/P2/RED and other recognized packages include supporting audio/metadata; partial CLIP/STREAM selections stop with guidance. This is a verified file copier, not a codec converter, stitching engine, clip joiner, camera database editor or universal device certification. Same-name still/movie pairs are conservatively kept for photo workflows; renamed Live Photo pairs and unfamiliar video sequences need manual review.

For Lightroom: select Videos only, optionally exclude previews, and choose whether to keep or permanently delete verified imported videos. Enable Ask to eject after import for a native dialog with Keep Connected as the default. A camera exposing multiple mounted storage sources gets one explicit grouped confirmation. Eject actions validate the exact source topology and identities before sequential unmounts. No matching media describes the configured selection, not the whole camera. Source media is kept unless permanent deletion was explicitly enabled in that device’s custom settings or the shared defaults it follows.

[Import and Lightroom guide](https://easyeject.com/help/video-imports-with-lightroom) · [Camera compatibility and official sources](https://easyeject.com/help/camera-media-compatibility)

Public Store 1.0 (8) has the earlier importer. Store 1.1 (10) includes shared import defaults and the latest dialog improvements. Check Store/RELEASE-10.md for upload and review status; public Store 1.0 does not include them.

Source/destination disks are protected during imports. Completion dialogs explain what will be unmounted. Import reservations are released before waiting for the eject choice. Eject actions check the source volume, original physical disk and connection; a changed or unknown disk is not ejected. Disconnect/reconnect, a new import on the device, and app restart invalidate old actions. Keep independent backups. Devices must appear as mounted storage in Finder; PTP/MTP-only devices are unsupported.

## Install and develop

Requires macOS 14+. Universal arm64/x86_64 builds; Intel and older macOS runtime coverage is limited. Quit the other edition before switching, and do not run two automatic importers for the same device. Each bundle keeps its own preferences/profiles; they are not migrated automatically. A returning website installation retains its existing settings.

Archive `Ejector` or `EjectorStore` with the preserved release toolchain. Direct releases require Developer ID signing, notarization, stapling, signature/Gatekeeper verification and a tested download. Store releases require current App Store Connect checks and one reviewed submission. Build/upload/submission are not approval or live availability. See `Store/RELEASE-8.md`, `Store/README.md` and `RELEASE-1.6.0.md` for evidence and limits.

[Download and comparison](https://easyeject.com/editions/) · [Support](https://easyeject.com/support/) · [Privacy](https://easyeject.com/privacy/)


## New-device defaults and website updates

Settings and Device Media Imports → Import defaults include media selection, camera previews, clean layout, automatic import, the post-import eject prompt, permanent original deletion and device Trash recovery. New cards visibly use defaults, with their option controls disabled until Use custom settings is selected. A native Use defaults / Use custom settings radio group sits above the card’s options. Edit shared defaults from Settings or the main Device Media Imports window. Cards using defaults follow changes on their next import; each running import freezes its options. Older profiles retain saved settings as custom profiles. Removal options start off and require explicit confirmation before enabling in shared defaults or a custom profile. Shared-default confirmation covers all cards using defaults, including future cards; changing Videos only to All media resets both removal options for review. Switching a card to defaults inherits all current choices. Store Trash recovery still requires whole-card authorization for each device.

Website 1.7.0 uses Sparkle 2.10.0, linked only into the Ejector target. Checks are automatic by default and can be disabled in Settings. Users approve installation. Silent downloading/installing and system-profile reporting are disabled. Both the appcast and update archive require Ed25519 signatures; the app and DMG also use Developer ID signing and notarization. Updates wait for imports, ejection and open dialogs. Final termination refuses to interrupt active work. See [update publishing](Updates/README.md).

Settings and import-default sheets keep Done visible below their scrolling content. Profile editors keep Cancel and Save profile visible, with Escape to cancel and Return to save. Folder selectors start at 960 × 680 points where the screen permits, with a usable minimum size and native resizing.

## Manual Quick Share · preview

Each device profile has an **Instant LUT · Quick Share** option, independent of shared import defaults and off for existing/new profiles. Enabling it offers **Quick Share…** in the completed-import eject dialog and on Device Media Imports. **Importing never starts Quick Share automatically.** Each manual action asks for **1080p** or **4K** and whether to apply the official Insta360 Luna I-Log LUT. Turn the LUT off for normal-color clips. Quick Share leaves the device connected; successful exports return to the eject choice when started there.

The last 20 completed batches retain exact verified original paths and SHA-256 values, destination permission and volume identity, separately from connection-bound eject permissions. Their Quick Share actions remain available after source ejection or app restart, including when the device option is enabled after completion. Only supported Luna Ultra/Pro master MP4s from the chosen batch are read; earlier destination folders are never rescanned. Destination changes and changed original hashes stop the export. The full-quality imported originals remain intact. Existing source-device retention/deletion choices still apply to the original import.

Quick Share uses FFmpeg/FFprobe already installed on the Mac, hardware H.264 encoding with VideoToolbox and software fallback, and the official `Luna_I-Log_to_Rec709_BT1886_s33_v2.cube` installed once in Application Support. Neither tools nor LUT are bundled. File BT.709 tags cannot identify I-Log; Website 1.8.0 lets you select clips and override the profile’s color choice for each one in Completed Imports. HDR/Dolby Vision clips are rejected.

1080p targets 8 Mb/s and 4K targets 24 Mb/s, with stereo AAC at 160 kb/s and frame rate capped at 30 fps. Dimensions fit the selected landscape/portrait bounds without stretching, cropping or enlarging smaller footage. Each sharing copy is checked for dimensions, duration, audio and SDR color tags, then fully decoded before publication. Exclusive finalization keeps existing files. Hidden receipts record the original hash, LUT hash, recipe and export hash, allowing verified reuse and safe conflict names. Cancellation removes the current private work folder while keeping completed copies. Quick Share failures leave the completed import available for retry and explicitly report that imported originals are unchanged.

Quick Share is a preview in the public Website download from 1.7.14 and is absent from the Store UI/runtime. A real card import and visual acceptance of a confirmed I-Log clip remain separate checks.

### DJI O4 Pro D-Log M and Gyroflow

The Website edition also offers **DJI O4 Pro** in the per-device Quick Share settings. After a verified import, choose **Open Folder** in the eject dialog or completed-import row. Add the imported camera originals to Gyroflow for batch stabilization. Export stabilized MP4s beside those originals using Gyroflow’s default `_stabilized.mp4` suffix, then choose **Quick Share…** to make 1080p or 4K sharing copies. Apply DJI’s official O4 Air Unit Series D-Log M to Rec.709 LUT in Gyroflow or Quick Share. Exports from the Gyroflow LUT preview carry an explicit `Gyroflow export LUT applied: <filename>` comment; Quick Share preserves those colors and skips a second LUT, even when the DJI LUT checkbox is selected. Unmarked exports retain the manual LUT choice. In Completed Imports, select any ready clips while the rest finish in Gyroflow. Matching uses the original’s exact location within the batch, including when separate folders contain identically named recordings. Turn the LUT off for normal-color recordings or if color was already applied elsewhere. The full-quality originals and their gyro data remain intact. The app does not perform Gyroflow’s stabilization or make a Quick Share copy automatically.

Get the v1.0 `.cube` from [DJI’s O4 Air Unit Series download page](https://www.dji.com/downloads/softwares/o4-air-unit-dlog-to-rec709) and select it once in the O4 Pro profile. The app accepts only the verified official LUT bytes and stores this LUT separately from the Luna LUT. O4 Pro source matching checks the exact camera filename and `DJI O4P` encoder identity. Stabilized exports must have the matching name in the same imported folder, and the saved original hash and export duration are checked before conversion. Real O4 Pro clips have been imported and exported locally. The Gyroflow marker bridge passed a real export/Quick Share test, including full output decode, receipt reuse, and unchanged input hashes. Other platforms and public distribution remain separate checks.

## AirDrop Inbox · Website edition

Off by default. When turned on in Settings, Easy Eject watches Downloads for files that arrived by AirDrop (quarantine agent `sharingd`), waits until each file stops changing, and moves it to the chosen folder without overwriting anything. HEIC photos can be converted to JPEG; the JPEG is written under a temporary name and read back before it is renamed, and the HEIC original goes to the Trash or is kept. Files from browsers and other apps are left alone. An offline destination leaves arrivals in Downloads. Open Downloads or choose a folder in Settings. The sorter checks the chosen folder and source identity when processing files. Quitting and installing an update wait for active transfers. Not in the App Store edition.

### Gyroflow LUT bridge test

Compile `Tests/GyroflowLUTBridgeTests.swift` with `Ejector/MediaImportEngine.swift` and `Ejector/EasyShare.swift`. Run the resulting test executable with a disposable fixture folder and original DJI filename. The folder must contain the verified original and a matching `_stabilized.mp4` from the Gyroflow LUT preview. It creates a sharing copy inside that fixture only. The test checks exact/nonempty marker recognition, skips a second LUT with deliberately absent LUT files, verifies output and receipt reuse, and checks both input hashes.
