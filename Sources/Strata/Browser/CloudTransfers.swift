import Foundation
import StrataArchives
import StrataModel
import StrataSupport

/// One sample of a file on its way to or from iCloud.
struct CloudTransfer: Equatable, Identifiable {
    let id: UUID
    let url: URL
    let isUpload: Bool
    let mayIncludeChildren: Bool
    let canStop: Bool
    let amount: Amount?

    struct Amount: Equatable {
        let completed: Int64
        let total: Int64
        var fraction: Double { Double(completed) / Double(total) }

        init?(completed: Int64, total: Int64) {
            guard total > 0, (0...total).contains(completed) else { return nil }
            self.completed = completed
            self.total = total
        }
    }

    init?(id: UUID, progress: Progress, folder: URL) {
        let info = progress.userInfo
        guard progress.kind == .file, !progress.isCancelled, !progress.isFinished,
              let url = info[.fileURLKey] as? URL, CloudFolders.isLocalFile(url),
              url.fileViewKey == folder.fileViewKey || url.deletingLastPathComponent().fileViewKey == folder.fileViewKey
        else { return nil }
        let operation = info[.fileOperationKindKey]
        switch (operation as? Progress.FileOperationKind)?.rawValue ?? operation as? String {
        case Progress.FileOperationKind.downloading.rawValue: isUpload = false
        case Progress.FileOperationKind.uploading.rawValue: isUpload = true
        default: return nil
        }
        // iCloud publishes uploads as not cancellable. Stopping one would also leave its only copy on this Mac.
        canStop = !isUpload && progress.isCancellable
        self.id = id
        self.url = url
        mayIncludeChildren = url.hasDirectoryPath || url.fileViewKey == folder.fileViewKey
            || (info[.fileTotalCountKey] != nil && info[.fileTotalCountKey] as? Int != 1)
        amount = Amount(completed: progress.completedUnitCount, total: progress.totalUnitCount)
    }
}

/// What iCloud is downloading and uploading, followed while a sidebar shows it. macOS publishes the total for all of
/// iCloud, which costs nothing to follow, and each file's progress only to those who ask about its folder. The folders
/// open in panes are always followed. Finding the others is slow work for iCloud, so it happens only while the files are
/// listed and some are missing.
@MainActor final class CloudTransfers {
    static let changed = Notification.Name("StrataCloudTransfersChanged")
    static let folderLimit = 64
    typealias FindFolders = @Sendable (_ drive: URL) async -> [URL]
    typealias Delay = @Sendable (Duration) async -> Void
    private static let firstPause: Duration = .seconds(10), longestPause: Duration = .seconds(160)

    /// The progress of everything iCloud moves in one direction.
    struct Total: Equatable {
        let isUpload: Bool
        let completed: Int64
        let total: Int64
        let filesLeft: Int64

        init(_ progress: Progress) {
            let info = progress.userInfo, operation = info[.fileOperationKindKey]
            isUpload = (operation as? Progress.FileOperationKind)?.rawValue ?? operation as? String
                == Progress.FileOperationKind.uploading.rawValue
            total = max(progress.totalUnitCount, 0)
            completed = min(max(progress.completedUnitCount, 0), total)
            let files = max(info[.fileTotalCountKey] as? Int ?? 0, 0), finished = max(info[.fileCompletedCountKey] as? Int ?? 0, 0)
            filesLeft = Int64(max(files - finished, 0))
        }

        /// One for each direction. Two parts of macOS can each publish the same uploads, slightly apart.
        static func inEachDirection(_ totals: [Total]) -> [Total] {
            [false, true].compactMap { isUpload in
                totals.filter { $0.isUpload == isUpload }.max { ($0.total, $0.completed) < ($1.total, $1.completed) }
            }
        }
    }

    struct Snapshot: Equatable {
        let files: [CloudTransfer]
        /// Files still to finish that aren't in `files`: queued ones, or in a folder not found yet.
        let waiting: Int
        let isSearching: Bool
        let isDownloading: Bool
        let isUploading: Bool
        let amount: CloudTransfer.Amount?
        var isActive: Bool { isDownloading || isUploading }

        init(files: [CloudTransfer], totals: [Total] = [], isSearching: Bool = false) {
            self.files = files
            self.isSearching = isSearching
            waiting = max(0, Int(clamping: totals.map(\.filesLeft).saturatingSum) - files.count)
            isDownloading = files.contains { !$0.isUpload } || totals.contains { !$0.isUpload }
            isUploading = files.contains { $0.isUpload } || totals.contains { $0.isUpload }
            amount = totals.isEmpty ? Self.combinedAmount(files)
                : CloudTransfer.Amount(completed: totals.map(\.completed).saturatingSum, total: totals.map(\.total).saturatingSum)
        }

        /// A folder total can include a child transfer. Don't add overlapping or unknown amounts.
        private static func combinedAmount(_ files: [CloudTransfer]) -> CloudTransfer.Amount? {
            guard files.count > 1 else { return files.first?.amount }
            var completed: Int64 = 0, total: Int64 = 0
            var paths: Set<FilePathKey> = []
            for file in files {
                guard let amount = file.amount, !file.mayIncludeChildren,
                      paths.insert(file.url.fileViewKey).inserted,
                      total <= Int64.max - amount.total else { return nil }
                total += amount.total
                completed += amount.completed
            }
            return CloudTransfer.Amount(completed: completed, total: total)
        }
    }

    @MainActor final class Observation {
        private weak var owner: CloudTransfers?
        private let id = UUID()

        fileprivate init(_ owner: CloudTransfers) { self.owner = owner }
        isolated deinit { owner?.remove(id) }

        func display(_ folders: [URL]) { owner?.display(folders, for: id) }
    }

    let drive: URL
    private let subscribe: ProgressFeed.Subscribe
    private var scopes: [UUID: [URL]] = [:]
    private var feeds: [URL: ProgressFeed] = [:]
    private var overall: ProgressFeed?
    private let findFolders: FindFolders
    private let delay: Delay
    private var listings = 0
    private var found: Set<URL> = []
    private var pause = CloudTransfers.firstPause
    private var isSearching = false
    private(set) var search: Task<Void, Never>?
    private let schedule: LatestUpdate<Void>.Schedule
    private lazy var updates = LatestUpdate<Void>(schedule: schedule) { [weak self] _ in self?.publish() }
    private(set) var snapshot = Snapshot(files: [])

    init(drive: URL, subscribe: @escaping ProgressFeed.Subscribe, findFolders: @escaping FindFolders = { _ in [] },
         delay: @escaping Delay = { try? await Task.sleep(for: $0) },
         schedule: @escaping LatestUpdate<Void>.Schedule = LatestUpdate<Void>.onMain) {
        self.drive = CloudFolders.isLocalFile(drive)
            ? URL(filePath: PathSpelling.short(drive), directoryHint: .isDirectory) : drive
        self.subscribe = subscribe
        self.findFolders = findFolders
        self.delay = delay
        self.schedule = schedule
    }

    isolated deinit {
        updates.cancel()
        search?.cancel()
    }

    func observe() -> Observation { Observation(self) }

    private func display(_ folders: [URL], for id: UUID) {
        guard CloudFolders.isLocalFile(drive) else { return }
        var scope = [drive]
        for folder in folders where CloudFolders.isLocalFile(folder) && drive.fileViewKey.contains(folder.fileViewKey) {
            let url = URL(filePath: PathSpelling.short(folder), directoryHint: .isDirectory)
            if !scope.contains(url) { scope.append(url) }
            if scope.count == Self.folderLimit { break }
        }
        guard scopes[id] != scope else { return }
        scopes[id] = scope
        reconcile()
    }

    private func remove(_ id: UUID) {
        guard scopes.removeValue(forKey: id) != nil else { return }
        reconcile()
    }

    private func reconcile() {
        var wanted: Set<URL> = []
        // Give each sidebar's first visible folder priority over the deeper folders in another window.
        for index in 0..<(scopes.values.map(\.count).max() ?? 0) {
            for scope in scopes.values where scope.indices.contains(index) {
                wanted.insert(scope[index])
                if wanted.count == Self.folderLimit { break }
            }
            if wanted.count == Self.folderLimit { break }
        }
        if wanted.isEmpty { overall = nil } else {
            wanted.formUnion(found)
            overall = overall ?? ProgressFeed(drive.deletingLastPathComponent(), subscribe: subscribe, updates: updates)
        }
        for url in feeds.keys where !wanted.contains(url) { feeds.removeValue(forKey: url) }
        for url in wanted where feeds[url] == nil {
            feeds[url] = ProgressFeed(url, subscribe: subscribe, updates: updates)
        }
        if feeds.isEmpty { snapshot = Snapshot(files: []) }
        else { updates.send(()) }
    }

    private func publish() {
        var seen: Set<ObjectIdentifier> = []
        var rows: [Row: CloudTransfer] = [:]
        for (folder, feed) in feeds {
            feed.forEach { id, progress in
                guard let file = CloudTransfer(id: id, progress: progress, folder: folder),
                      seen.insert(ObjectIdentifier(progress)).inserted else { return }
                let row = Row(path: file.url.fileViewKey, isUpload: file.isUpload)
                if let other = rows[row], other.amount?.completed ?? 0 >= file.amount?.completed ?? 0 { return }
                rows[row] = file
            }
        }
        let files = rows.values.sorted {
            let order = $0.url.path.localizedStandardCompare($1.url.path)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
        var totals: [Total] = []
        overall?.forEach { _, progress in totals.append(Total(progress)) }
        totals = Total.inEachDirection(totals)
        searchIfNeeded(waiting: Snapshot(files: files, totals: totals).waiting)
        let next = Snapshot(files: files, totals: totals, isSearching: isSearching)
        guard next != snapshot else { return }
        snapshot = next
        NotificationCenter.default.post(name: Self.changed, object: self)
    }

    /// The same file published twice, as macOS does with uploads, is one row.
    private struct Row: Hashable {
        let path: FilePathKey
        let isUpload: Bool
    }

    /// The file stays in iCloud, and opening or downloading it starts again.
    func stopDownload(of url: URL) {
        var stopped: [Progress] = []
        for (folder, feed) in feeds {
            feed.forEach { id, progress in
                guard let file = CloudTransfer(id: id, progress: progress, folder: folder), file.canStop,
                      file.url.fileViewKey == url.fileViewKey else { return }
                stopped.append(progress)
            }
        }
        for progress in stopped { progress.cancel() }
        publish()
    }

    func beginListing() {
        listings += 1
        guard listings == 1 else { return }
        pause = Self.firstPause
        publish()
    }

    func endListing() {
        listings -= 1
        guard listings == 0 else { return }
        search?.cancel()
        search = nil
        isSearching = false
        found = []
        reconcile()
    }

    private func searchIfNeeded(waiting: Int) {
        guard listings > 0, search == nil, waiting > 0 else { return }
        isSearching = true
        let pause = pause
        self.pause = min(pause * 2, Self.longestPause)
        search = Task { [weak self, findFolders, delay, drive] in
            let folders = await findFolders(drive)
            guard !Task.isCancelled else { return }
            self?.finishSearch(folders)
            await delay(pause)
            guard !Task.isCancelled, let self else { return }
            search = nil
            publish()
        }
    }

    private func finishSearch(_ folders: [URL]) {
        isSearching = false
        found.formUnion(folders.filter(CloudFolders.isLocalFile).map { URL(filePath: PathSpelling.short($0), directoryHint: .isDirectory) })
        reconcile()
    }
}

extension CloudTransfers {
    private nonisolated static let foundFolderLimit = 200

    /// The folders iCloud Drive has unfinished files in, as its own tool lists them. Desktop and Documents are links there.
    @concurrent nonisolated static func foldersInUse(drive: URL) async -> [URL] {
        guard let result = try? await ProcessRunner.run("/usr/bin/brctl", ["status", "com.apple.CloudDocs"], timeout: 60,
                                                        options: .init(outputLimit: 4 << 20)) else { return [] }
        return folders(in: String(decoding: result.output, as: UTF8.self), drive: drive).map { $0.resolvingSymlinksInPath() }
    }

    nonisolated static func folders(in status: String, drive: URL) -> [URL] {
        var found: [URL] = []
        for line in status.split(whereSeparator: \.isNewline) {
            let text = line.replacing(/\u{1b}\[[0-9;]*m/, with: "").trimmingPrefix(while: \.isWhitespace)
            guard text.hasPrefix("Under /") else { continue }
            let names = text.dropFirst("Under /".count).split(separator: "/")
            guard !names.contains("."), !names.contains("..") else { continue }
            let folder = names.reduce(drive) { $0.appending(path: String($1), directoryHint: .isDirectory) }
            if !found.contains(folder) { found.append(folder) }
            if found.count == foundFolderLimit { break }
        }
        return found
    }
}
