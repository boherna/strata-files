import Foundation
import StrataSupport

/// iCloud Drive and File Provider (Dropbox, OneDrive, Google Drive…) state of an item: in the cloud only, on its way
/// down or up, or here. Read only for items in such folders, so ordinary folders pay nothing.
package nonisolated enum CloudStatus: Sendable, Equatable {
    /// Only in the cloud (Download Now brings it here).
    case cloudOnly
    /// A File Provider placeholder. Its provider owns upload state and eviction.
    case providerOnly
    /// There is no confirmation that this item is current in both places.
    case local
    case outdated
    case syncIssue
    case downloading
    case uploading
    /// Here, not uploaded yet (its download can't be removed until it is).
    case waitingToUpload
    /// Here, and in the cloud (Remove Download frees the space).
    case downloaded
    /// The folder's own metadata says nothing about the availability of its children. `read` looks through them.
    case folder
    /// A folder that is here and in the cloud, with items in it that are only in the cloud.
    case partlyDownloaded

    package static let keys: Set<URLResourceKey> = [
        .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
        .ubiquitousItemIsUploadingKey, .ubiquitousItemIsUploadedKey, .ubiquitousItemHasUnresolvedConflictsKey,
        .ubiquitousItemDownloadingErrorKey, .ubiquitousItemUploadingErrorKey,
    ]

    /// The item's state, or nil when it isn't a cloud item.
    package static func read(_ url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> CloudStatus? {
        var info = stat()
        guard CloudFolders.isLocalFile(url), lstat(url.path, &info) == 0, [S_IFREG, S_IFDIR].contains(info.st_mode & S_IFMT) else { return nil }
        // A fresh URL: resource values are cached per URL object, and these change while you watch.
        let fresh = URL(fileURLWithPath: url.path)
        guard let values = try? fresh.resourceValues(forKeys: keys) else { return nil }
        guard values.isUbiquitousItem == true else {
            guard CloudFolders.providerRoot(for: url, home: home) != nil else { return nil }
            return providerStatus(flags: info.st_flags)
        }
        let unresolved = values.ubiquitousItemHasUnresolvedConflicts == true || values.ubiquitousItemDownloadingError != nil
            || values.ubiquitousItemUploadingError != nil
        let own = ubiquitousStatus(downloading: values.ubiquitousItemIsDownloading, uploading: values.ubiquitousItemIsUploading,
                                downloadStatus: values.ubiquitousItemDownloadingStatus, uploaded: values.ubiquitousItemIsUploaded,
                                isDirectory: info.st_mode & S_IFMT == S_IFDIR, dataless: DatalessFile.isDataless(info), unresolved: unresolved)
        return own == .folder ? folderStatus(url.path) : own
    }

    /// The state of a folder that is here and in the cloud. iCloud reports only the folder itself, so what it holds
    /// decides: anything in it only in the cloud, at any depth, and it isn't all here. Past `limit` items it counts as
    /// here, since folders are read again while they're shown.
    package static func folderStatus(_ folder: String, limit: Int = 10_000, isDataless: (String, stat) -> Bool = { DatalessFile.isDataless($1) },
                                     isComing: (String) -> Bool = isComing) -> CloudStatus {
        var missing: String?
        visitCloudOnly(in: folder, limit: limit, isDataless: isDataless) { missing = $0; return false }
        guard let missing else { return .downloaded }
        return isComing(missing) ? .downloading : .partlyDownloaded
    }

    /// Whether iCloud is downloading the item, or was asked to.
    package static func isComing(_ path: String) -> Bool {
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.ubiquitousItemIsDownloadingKey, .ubiquitousItemDownloadRequestedKey])
        return values?.ubiquitousItemIsDownloading == true || values?.ubiquitousItemDownloadRequested == true
    }

    /// Visits what is only in the cloud inside `folder`, nearest first, until `visit` returns false. It fetches nothing:
    /// a folder that is itself only in the cloud is visited but not entered, and links aren't followed.
    package static func visitCloudOnly(in folder: String, limit: Int = .max, isDataless: (String, stat) -> Bool = { DatalessFile.isDataless($1) },
                                       cancelled: () -> Bool = { Task.isCancelled }, visit: (String) -> Bool) {
        DatalessFile.withoutMaterializing {
            var folders = [folder], next = 0, left = limit
            while next < folders.count {
                let parent = folders[next]
                next += 1
                for name in (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? [] {
                    guard left > 0, !cancelled() else { return }
                    left -= 1
                    let path = parent + "/" + name
                    var info = stat()
                    guard lstat(path, &info) == 0 else { continue }
                    if isDataless(path, info) {
                        guard visit(path) else { return }
                    } else if info.st_mode & S_IFMT == S_IFDIR {
                        folders.append(path)
                    }
                }
            }
        }
    }

    package static func ubiquitousStatus(downloading: Bool?, uploading: Bool?, downloadStatus: URLUbiquitousItemDownloadingStatus?,
                                         uploaded: Bool?, isDirectory: Bool = false, dataless: Bool = false, unresolved: Bool = false) -> CloudStatus {
        if downloading == true { return .downloading }
        if uploading == true { return .uploading }
        if dataless || downloadStatus == .notDownloaded { return .cloudOnly }
        if unresolved { return .syncIssue }
        if uploaded == false { return .waitingToUpload }
        // Foundation's .downloaded means a newer version is available.
        if downloadStatus == .downloaded { return .outdated }
        guard uploaded == true, downloadStatus == .current else { return .local }
        return isDirectory ? .folder : .downloaded
    }

    package static func providerStatus(flags: UInt32) -> CloudStatus {
        flags & UInt32(SF_DATALESS) != 0 ? .providerOnly : .local
    }

    /// Whether `folder` holds cloud items: iCloud Drive, a File Provider folder (`~/Library/CloudStorage`), or anything
    /// the system reports as ubiquitous.
    package static func isCloudFolder(_ folder: URL) -> Bool {
        let path = folder.lexicallyStandardized.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if CloudFolders.contains(folder, in: URL(fileURLWithPath: home + "/Library/Mobile Documents"))
            || CloudFolders.contains(folder, in: URL(fileURLWithPath: home + "/Library/CloudStorage")) { return true }
        return (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
    }

    /// Whether it's mid-transfer (worth checking again soon).
    package var isActive: Bool { self == .downloading || self == .uploading || self == .waitingToUpload }
    package var isPlaceholder: Bool { self == .cloudOnly || self == .providerOnly }
    package var isPendingDownload: Bool { isPlaceholder || self == .downloading }
    /// Whether Remove Download can free its space: it's in the cloud, and here at least in part.
    package var isRemovable: Bool { self == .downloaded || self == .partlyDownloaded }
    /// Whether the state is of a folder iCloud has here, so that what it holds decides between them.
    package var followsContents: Bool { self == .folder || self == .downloaded || self == .partlyDownloaded }
    package var canDownload: Bool {
        switch self {
        case .cloudOnly, .providerOnly, .outdated, .folder, .partlyDownloaded: true
        default: false
        }
    }
}
