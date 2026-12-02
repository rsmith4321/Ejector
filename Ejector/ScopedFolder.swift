import Foundation

/// Owns exactly one access claim, including across the worker queue and eject callback.
nonisolated final class ScopedFolder: @unchecked Sendable {
    let url: URL
    let refreshedBookmark: Data?
    private let lock = NSLock()
    private var active = false

    init(_ bookmark: Data) throws {
        var stale = false
        do {
            var options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
            #if APP_STORE
            options.insert(.withSecurityScope)
            #endif
            url = try URL(resolvingBookmarkData: bookmark,
                          options: options,
                          bookmarkDataIsStale: &stale)
        } catch {
            throw ImportFailure("Folder permission is unavailable. Connect the drive or authorize the folder again. \(error.localizedDescription)")
        }
        active = url.startAccessingSecurityScopedResource()
        #if APP_STORE
        guard active else {
            throw ImportFailure("Folder permission could not be opened. Authorize the folder again.")
        }
        #endif
        do {
            refreshedBookmark = stale ? try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) : nil
        } catch {
            if active { url.stopAccessingSecurityScopedResource(); active = false }
            throw ImportFailure("Folder permission could not be refreshed. Authorize the folder again.")
        }
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        if active { active = false; url.stopAccessingSecurityScopedResource() }
    }
    deinit { close() }
}
