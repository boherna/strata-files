import AppKit
import Testing
@testable import Strata
@testable import StrataModel

@MainActor struct CloudTransfersTests {
    private final class Publisher {
        var handlers: [URL: ProgressFeed.Handler] = [:]
        var followed: Set<URL> { Set(handlers.keys) }

        func subscribe(_ url: URL, _ handler: @escaping ProgressFeed.Handler) -> @MainActor () -> Void {
            #expect(handlers[url] == nil)
            handlers[url] = handler
            return { self.handlers.removeValue(forKey: url) }
        }

        @discardableResult
        func publish(_ progress: Progress, at url: URL) throws -> ProgressFeed.End {
            let handler = try #require(handlers[url])
            return handler(progress)
        }
    }

    private let home = URL(filePath: "/strata-cloud-fixture", directoryHint: .isDirectory)
    private var drive: URL { CloudFolders.iCloudDrive(in: home) }
    /// Where macOS publishes the total for all of iCloud.
    private var container: URL { drive.deletingLastPathComponent() }
    private var movies: URL { drive.appending(path: "Movies", directoryHint: .isDirectory) }
    private var photos: URL { drive.appending(path: "Photos", directoryHint: .isDirectory) }

    private actor Searches {
        private(set) var count = 0
        private let folders: [URL]
        init(_ folders: [URL]) { self.folders = folders }
        func find() -> [URL] { count += 1; return folders }
    }

    private func total(_ completed: Int64, of size: Int64, files: Int, finished: Int = 0, kind: Progress.FileOperationKind = .downloading) -> Progress {
        let progress = Progress(parent: nil, userInfo: [.fileTotalCountKey: files, .fileCompletedCountKey: finished, .fileOperationKindKey: kind])
        progress.totalUnitCount = size
        progress.completedUnitCount = completed
        return progress
    }

    private func wait(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<250 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private func file(_ url: URL, _ completed: Int64 = 1, of total: Int64 = 4,
                      kind: Progress.FileOperationKind = .downloading) -> Progress {
        let progress = Progress(parent: nil, userInfo: [.fileURLKey: url, .fileOperationKindKey: kind])
        progress.kind = .file
        progress.totalUnitCount = total
        progress.completedUnitCount = completed
        return progress
    }

    @Test func visibleSidebarsShareSubscriptionsUntilTheLastWindowLeaves() async throws {
        let publisher = Publisher(), drive = drive
        let environment = try IndependentEnvironment(cloudFolders: { [CloudFolder(url: drive, title: "iCloud Drive")] },
                                                     cloudProgress: publisher.subscribe, homeFolder: home)
        defer { withExtendedLifetime(environment) {} }
        let other = try IndependentEnvironment(homeFolder: home.appending(path: "Other"))
        defer { withExtendedLifetime(other) {} }
        #expect(environment.services.cloudTransfers.drive == drive)
        #expect(other.services.cloudTransfers.drive != drive)
        let first = SidebarViewController(services: environment.services)
        let second = SidebarViewController(services: environment.services)
        first.visibleFolders = { [movies] in [movies] }
        second.visibleFolders = { [movies, photos] in [movies, photos] }
        for sidebar in [first, second] {
            _ = sidebar.view
            await sidebar.cloudRead?.value
        }
        #expect(publisher.followed.isEmpty)
        first.viewDidAppear()
        first.viewDidAppear()
        #expect(publisher.followed == [container, drive, movies])
        second.viewDidAppear()
        #expect(publisher.followed == [container, drive, movies, photos])
        second.viewDidDisappear()
        #expect(publisher.followed == [container, drive, movies])
        first.visibleFolders = { [photos] in [photos] }
        first.updateCloudActivity()
        #expect(publisher.followed == [container, drive, photos])
        first.stopBackgroundWork()
        first.viewDidAppear()
        #expect(publisher.followed.isEmpty)
        second.stopBackgroundWork()
    }

    @Test func expandingAndCollapsingAListFolderImmediatelyChangesTheTrackedLocations() async throws {
        let tree = try TestTree("Library/Mobile Documents/com~apple~CloudDocs/Studio/Print/Plan.txt")
        let home = tree.root.lexicallyStandardized, publisher = Publisher()
        let drive = CloudFolders.iCloudDrive(in: home)
        let container = drive.deletingLastPathComponent()
        let studio = drive.appending(path: "Studio", directoryHint: .isDirectory)
        let printFolder = studio.appending(path: "Print", directoryHint: .isDirectory)
        let environment = try IndependentEnvironment(cloudFolders: { [CloudFolder(url: drive, title: "iCloud Drive")] },
                                                     cloudProgress: publisher.subscribe, homeFolder: home)
        let window = BrowserWindowController(location: studio, services: environment.services)
        defer { window.window?.close(); withExtendedLifetime(environment) {} }
        let sidebar = window.split.sidebar, browser = window.browser
        _ = sidebar.view
        await sidebar.cloudRead?.value
        sidebar.viewDidAppear()
        await browser.directoryReads.task?.value
        #expect(publisher.followed == [container, drive, studio])
        let node = try #require(browser.node(for: printFolder))
        browser.outlineView.expandItem(node)
        #expect(publisher.followed == [container, drive, studio, printFolder])
        browser.outlineView.collapseItem(node)
        #expect(publisher.followed == [container, drive, studio])
        browser.setMode(.columns, remember: false)
        browser.columns.select([printFolder], scroll: false)
        #expect(publisher.followed == [container, drive, studio, printFolder])
        window.navigate(to: home)
        await browser.directoryReads.task?.value
        #expect(publisher.followed == [container, drive])
    }

    @Test func subscriptionLimitAppliesAcrossWindowsAndReleasesEvenWithoutDisappearance() throws {
        let publisher = Publisher()
        let transfers = CloudTransfers(drive: drive, subscribe: publisher.subscribe)
        var first: CloudTransfers.Observation? = transfers.observe()
        var second: CloudTransfers.Observation? = transfers.observe()
        first?.display([home, movies, drive, movies, drive.appending(path: "../Outside"),
                        URL(filePath: drive.path + "-Other"), try #require(URL(string: "https://example.com/"))])
        #expect(publisher.followed == [container, drive, movies])
        second?.display((0...CloudTransfers.folderLimit).map { photos.appending(path: String($0), directoryHint: .isDirectory) })
        #expect(publisher.followed.count == CloudTransfers.folderLimit + 1)
        second = nil
        #expect(publisher.followed == [container, drive, movies])
        first = nil
        #expect(publisher.followed.isEmpty)
    }

    @Test func aReplacedFolderCannotReceiveLatePublicationsOrUpdates() throws {
        let publisher = Publisher(), schedule = ControlledUpdates()
        var owner: CloudTransfers? = CloudTransfers(drive: drive, subscribe: publisher.subscribe, schedule: schedule.schedule)
        let retainedOwner = { [weak owner] in owner }
        let view = try #require(owner?.observe())
        view.display([movies])
        let oldHandler = try #require(publisher.handlers[movies])
        let progress = file(movies.appending(path: "Clip.mov"))
        let oldEnd = oldHandler(progress)
        view.display([photos])
        view.display([movies])
        _ = oldHandler(progress)
        schedule.deliverAll()
        #expect(owner?.snapshot.isActive == false)
        try publisher.publish(progress, at: movies)
        oldEnd()
        schedule.deliverAll()
        #expect(owner?.snapshot.files.count == 1)
        progress.completedUnitCount = 2
        owner = nil
        schedule.deliverAll()
        #expect(retainedOwner() == nil && publisher.followed.isEmpty && !progress.isCancelled)
    }

    @Test func invalidKindsScopesAndFinishedWorkNeverBecomeDownloads() throws {
        let publisher = Publisher(), schedule = ControlledUpdates()
        let transfers = CloudTransfers(drive: drive, subscribe: publisher.subscribe, schedule: schedule.schedule)
        let view = transfers.observe()
        defer { withExtendedLifetime(view) {} }
        view.display([movies])
        let url = movies.appending(path: "Trip.m4v")
        let missingKind = Progress(parent: nil, userInfo: [.fileURLKey: url])
        missingKind.kind = .file
        let cancelled = file(url)
        cancelled.cancel()
        let noUnit = file(url)
        noUnit.kind = nil
        let noURL = file(url)
        noURL.setUserInfoObject("other", forKey: .fileURLKey)
        let outside = drive.deletingLastPathComponent().appending(path: "Other/File")
        let network = try #require(URL(string: "file://elsewhere" + url.path(percentEncoded: true)))
        let invalid = [file(url, kind: .copying), missingKind, noURL, cancelled, noUnit, file(url, 4), file(outside),
                       file(network), file(movies.appending(path: "child/Trip.m4v")), file(photos.appending(path: "Trip.m4v"))]
        for progress in invalid { try publisher.publish(progress, at: movies) }
        schedule.deliverAll()
        #expect(!transfers.snapshot.isActive)
        let valid = file(url)
        valid.setUserInfoObject(Progress.FileOperationKind.uploading.rawValue, forKey: .fileOperationKindKey)
        try publisher.publish(valid, at: movies)
        schedule.deliverAll()
        #expect(transfers.snapshot.files.map(\.isUpload) == [true])
        valid.setUserInfoObject(outside, forKey: .fileURLKey)
        schedule.deliverAll()
        #expect(!transfers.snapshot.isActive)
    }

    @Test func eachFileAndDirectionIsOneRowAndClosingTheListChangesNoTransfer() throws {
        let publisher = Publisher(), schedule = ControlledUpdates()
        let transfers = CloudTransfers(drive: drive, subscribe: publisher.subscribe, schedule: schedule.schedule)
        let view = transfers.observe()
        defer { withExtendedLifetime(view) {} }
        view.display([movies])
        let list = CloudTransfersList(transfers: transfers)
        _ = list.view
        list.viewWillAppear()
        let url = movies.appending(path: "Trip.m4v")
        let trip = file(url), replacement = file(url, 2), upload = file(url, 3, kind: .uploading)
        let key = try publisher.publish(trip, at: movies)
        let duplicate = try publisher.publish(trip, at: movies)
        try publisher.publish(upload, at: movies)
        schedule.deliverAll()
        #expect(list.files.count == 2 && transfers.snapshot.amount == nil)
        #expect(transfers.snapshot.isDownloading && transfers.snapshot.isUploading)
        #expect(list.heading.stringValue.contains(String(localized: "Uploading")))
        let cell = try #require(list.tableView(list.table, viewFor: nil, row: 0) as? CloudTransferCell)
        #expect(cell.name.stringValue == "Trip.m4v" && cell.detail.stringValue.contains("Movies"))
        key()
        schedule.deliverAll()
        #expect(list.files.count == 2)
        duplicate()
        try publisher.publish(replacement, at: movies)
        key()
        schedule.deliverAll()
        #expect(list.files.compactMap(\.amount?.fraction).sorted() == [0.5, 0.75])
        #expect(!trip.isCancelled && !replacement.isCancelled && !upload.isCancelled)
        list.viewDidDisappear()
        upload.cancel()
        schedule.deliverAll()
        #expect(list.files.count == 2 && transfers.snapshot.files.count == 1)
        list.viewWillAppear()
        #expect(list.files.count == 1)
        replacement.completedUnitCount = 4
        schedule.deliverAll()
        #expect(list.files.isEmpty && !transfers.snapshot.isActive)
        list.viewDidDisappear()
    }

    @Test func backgroundBurstsDeliverOneCurrentSnapshotWithCombinedByteTotals() async throws {
        let publisher = Publisher(), schedule = ControlledUpdates()
        let transfers = CloudTransfers(drive: drive, subscribe: publisher.subscribe, schedule: schedule.schedule)
        let view = transfers.observe()
        defer { withExtendedLifetime(view) {} }
        view.display([movies])
        let progress = file(movies.appending(path: "Trip.mov"), 0, of: 1_000)
        try publisher.publish(progress, at: movies)
        try publisher.publish(file(movies.appending(path: "Home.mov"), 250, of: 1_000, kind: .uploading), at: movies)
        schedule.deliverAll()
        await Task.detached {
            for i in 1...500 { progress.completedUnitCount = Int64(i) }
        }.value
        #expect(schedule.count == 1)
        schedule.deliverAll()
        #expect(transfers.snapshot.files.map(\.url.lastPathComponent) == ["Home.mov", "Trip.mov"])
        #expect(transfers.snapshot.amount == CloudTransfer.Amount(completed: 750, total: 2_000))
        let end = try publisher.publish(file(movies), at: drive)
        schedule.deliverAll()
        #expect(transfers.snapshot.files.count == 3 && transfers.snapshot.amount == nil)
        end()
        schedule.deliverAll()
        #expect(transfers.snapshot.amount?.fraction == 0.375)
    }

    @Test func unknownAndOverflowingTotalsNeverProduceAFalseFraction() throws {
        let publisher = Publisher(), schedule = ControlledUpdates()
        let transfers = CloudTransfers(drive: drive, subscribe: publisher.subscribe, schedule: schedule.schedule)
        let view = transfers.observe()
        defer { withExtendedLifetime(view) {} }
        view.display([movies])
        #expect(CloudTransfer.Amount(completed: .min, total: .max) == nil)
        #expect(CloudTransfer.Amount(completed: .max, total: 1) == nil)
        #expect(CloudTransfer.Amount(completed: 0, total: -1) == nil)
        let huge = file(movies.appending(path: "Huge.mov"), 10, of: .max)
        huge.setUserInfoObject(Int.max, forKey: .fileTotalCountKey)
        let small = file(movies.appending(path: "Small.mov"))
        try publisher.publish(huge, at: movies)
        try publisher.publish(small, at: movies)
        schedule.deliverAll()
        #expect(transfers.snapshot.files.count == 2 && transfers.snapshot.amount == nil)
        huge.setUserInfoObject(1, forKey: .fileTotalCountKey)
        schedule.deliverAll()
        #expect(transfers.snapshot.amount == nil)
        let unknown = file(movies.appending(path: "Unknown.mov"), 0, of: -1)
        try publisher.publish(unknown, at: movies)
        schedule.deliverAll()
        let row = try #require(transfers.snapshot.files.first { $0.url == unknown.fileURL })
        let cell = CloudTransferCell()
        cell.show(row, drive: drive)
        #expect(row.amount == nil && cell.bar.isHidden)
    }

    @Test func theToolsListGivesFoldersInsideTheDriveOnly() {
        let status = """
        1 containers matching 'com.apple.CloudDocs'
            \u{1b}[4mClient Truth Unclean Items:\u{1b}[0m
            Under \u{1b}[1m/Work/Videos\u{1b}[0m
                r:1 n:"T{2}p.m4v" Under /not/a/folder
            Under /Work/Videos
            Under /Desktop
            Under /../../etc
            Under /
        """
        #expect(CloudTransfers.folders(in: status, drive: drive).map(\.path)
            == [drive.path + "/Work/Videos", drive.path + "/Desktop", drive.path])
        #expect(CloudTransfers.folders(in: "", drive: drive).isEmpty)
    }

    @Test func theTotalForAllOfICloudShowsWithoutLookingForItsFiles() async throws {
        let publisher = Publisher(), schedule = ControlledUpdates(), searches = Searches([movies])
        let transfers = CloudTransfers(drive: drive, subscribe: publisher.subscribe, findFolders: { _ in await searches.find() },
                                       schedule: schedule.schedule)
        #expect(publisher.followed.isEmpty)
        let view = transfers.observe()
        defer { withExtendedLifetime(view) {} }
        view.display([])
        #expect(publisher.followed == [container, drive])
        let end = try publisher.publish(total(25, of: 100, files: 2), at: container)
        schedule.deliverAll()
        #expect(transfers.snapshot.isActive && transfers.snapshot.isDownloading && !transfers.snapshot.isUploading)
        #expect(transfers.snapshot.amount?.fraction == 0.25 && transfers.snapshot.waiting == 2 && transfers.snapshot.files.isEmpty)
        #expect(transfers.search == nil)
        #expect(await searches.count == 0)
        end()
        schedule.deliverAll()
        #expect(!transfers.snapshot.isActive)
    }

    @Test func theOpenListFindsFilesInClosedFoldersAndLetsThemGoWhenItCloses() async throws {
        let publisher = Publisher(), schedule = ControlledUpdates(), searches = Searches([movies])
        let transfers = CloudTransfers(drive: drive, subscribe: publisher.subscribe, findFolders: { _ in await searches.find() },
                                       delay: { _ in try? await Task.sleep(for: .seconds(3600)) }, schedule: schedule.schedule)
        let view = transfers.observe()
        defer { withExtendedLifetime(view) {} }
        view.display([])
        try publisher.publish(total(10, of: 100, files: 3, finished: 1), at: container)
        try publisher.publish(total(5, of: 100, files: 2, kind: .uploading), at: container)
        schedule.deliverAll()
        let list = CloudTransfersList(transfers: transfers)
        _ = list.view
        list.viewWillAppear()
        #expect(transfers.snapshot.isSearching && !list.note.isHidden && list.note.stringValue == String(localized: "Searching…"))
        #expect(try await wait { publisher.followed.contains(movies) })
        try publisher.publish(file(movies.appending(path: "Trip.m4v")), at: movies)
        try publisher.publish(file(movies.appending(path: "Home Video.mov"), 3, kind: .uploading), at: movies)
        schedule.deliverAll()
        #expect(list.files.map(\.url.lastPathComponent) == ["Home Video.mov", "Trip.m4v"] && list.files.map(\.isUpload) == [true, false])
        // The totals cover the files too, so they alone are the amount.
        #expect(transfers.snapshot.amount == CloudTransfer.Amount(completed: 15, total: 200))
        let waiting = 2
        #expect(transfers.snapshot.waiting == waiting && list.note.stringValue == String(localized: "\(waiting) more waiting", comment: "plural"))
        #expect(await searches.count == 1)
        list.viewDidDisappear()
        #expect(publisher.followed == [container, drive] && transfers.search == nil)
        schedule.deliverAll()
        #expect(transfers.snapshot.files.isEmpty && transfers.snapshot.isActive)
    }

    @Test func stopCancelsOnlyTheDownloadItIsOn() throws {
        let publisher = Publisher(), schedule = ControlledUpdates()
        let transfers = CloudTransfers(drive: drive, subscribe: publisher.subscribe, schedule: schedule.schedule)
        let view = transfers.observe()
        defer { withExtendedLifetime(view) {} }
        view.display([movies])
        let first = file(movies.appending(path: "1.mov")), second = file(movies.appending(path: "2.mov"))
        let fixed = file(movies.appending(path: "3.mov")), upload = file(movies.appending(path: "4.mov"), kind: .uploading)
        fixed.isCancellable = false
        for progress in [first, second, fixed, upload] { try publisher.publish(progress, at: movies) }
        schedule.deliverAll()
        let list = CloudTransfersList(transfers: transfers)
        _ = list.view
        list.viewWillAppear()
        try #require(list.files.count == 4)
        func cell(_ row: Int) throws -> CloudTransferCell {
            let cell = try #require(list.tableView(list.table, viewFor: nil, row: row) as? CloudTransferCell)
            cell.frame = NSRect(x: 0, y: 0, width: 340, height: 46)
            cell.layoutSubtreeIfNeeded()
            return cell
        }
        #expect(try (0..<4).map { try cell($0).stopButton.isHidden } == [false, false, true, true])
        for row in 0..<4 {
            let cell = try cell(row), icon = try #require(cell.subviews.compactMap { $0 as? NSImageView }.first)
            func middle(_ view: NSView) -> CGFloat { view.alignmentRect(forFrame: view.frame).midY }
            #expect(abs(middle(icon) - middle(cell.bar)) <= 0.5 && abs(middle(cell.stopButton) - middle(cell.bar)) <= 0.5)
        }
        #expect(try cell(1).bar.frame.maxX < cell(1).stopButton.frame.minX && cell(3).bar.frame.maxX > cell(1).bar.frame.maxX)
        try cell(1).stopButton.performClick(nil)
        #expect([first, second, fixed, upload].map(\.isCancelled) == [false, true, false, false])
        #expect(list.files.map(\.url.lastPathComponent) == ["1.mov", "3.mov", "4.mov"])
        for name in ["3.mov", "4.mov", "gone.mov"] { transfers.stopDownload(of: movies.appending(path: name)) }
        #expect(!fixed.isCancelled && !upload.isCancelled && !first.isCancelled)
        list.viewDidDisappear()
    }

    @Test func aTotalPublishedTwiceCountsOnce() throws {
        let publisher = Publisher(), schedule = ControlledUpdates()
        let transfers = CloudTransfers(drive: drive, subscribe: publisher.subscribe, schedule: schedule.schedule)
        let view = transfers.observe()
        defer { withExtendedLifetime(view) {} }
        view.display([])
        let end = try publisher.publish(total(40, of: 100, files: 3, kind: .uploading), at: container)
        try publisher.publish(total(41, of: 100, files: 3, kind: .uploading), at: container)
        try publisher.publish(total(10, of: 50, files: 1), at: container)
        schedule.deliverAll()
        #expect(transfers.snapshot.amount == CloudTransfer.Amount(completed: 51, total: 150))
        #expect(transfers.snapshot.waiting == 4 && transfers.snapshot.isUploading && transfers.snapshot.isDownloading)
        end()
        schedule.deliverAll()
        #expect(transfers.snapshot.amount == CloudTransfer.Amount(completed: 51, total: 150) && transfers.snapshot.waiting == 4)
    }

    @Test func searchesGrowFurtherApartAndStopOnceEveryFileIsKnown() async throws {
        let publisher = Publisher(), schedule = ControlledUpdates(), searches = Searches([movies])
        let (waits, delays) = AsyncStream<(Duration, CheckedContinuation<Void, Never>)>.makeStream()
        let transfers = CloudTransfers(drive: drive, subscribe: publisher.subscribe, findFolders: { _ in await searches.find() },
                                       delay: { duration in await withCheckedContinuation { delays.yield((duration, $0)) } }, schedule: schedule.schedule)
        let view = transfers.observe()
        defer { withExtendedLifetime(view) {} }
        view.display([])
        try publisher.publish(total(0, of: 4, files: 1), at: container)
        transfers.beginListing()
        var pending = waits.makeAsyncIterator()
        let first = try #require(await pending.next())
        first.1.resume()
        let second = try #require(await pending.next())
        #expect(second.0 == first.0 * 2)
        try publisher.publish(file(movies.appending(path: "Trip.m4v")), at: movies)
        schedule.deliverAll()
        #expect(transfers.snapshot.waiting == 0)
        second.1.resume()
        #expect(try await wait { transfers.search == nil })
        #expect(await searches.count == 2)
        transfers.endListing()
    }

    @Test func thePieIsOneFaintShade() throws {
        func shades(_ name: NSAppearance.Name) throws -> Set<Int> {
            let button = CloudProgressButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
            button.appearance = NSAppearance(named: name)
            button.fraction = 0.25
            let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40, bitsPerSample: 8, samplesPerPixel: 4,
                                                      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            image.size = button.bounds.size
            button.cacheDisplay(in: button.bounds, to: image)
            // Inside the pie, out towards the ring, and where they overlap.
            return Set([(24, 14), (30, 14), (24, 6)].map { Int(((image.colorAt(x: $0.0, y: $0.1)?.alphaComponent ?? 0) * 100).rounded()) })
        }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let found = try shades(name)
            #expect(found.count == 1 && found.allSatisfy { (44...48).contains($0) })
        }
    }

    @Test func theSidebarsPieTakesTheEjectButtonsPlaceOnlyWhileFilesMove() throws {
        let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 180, height: 26))
        var clicks = 0
        cell.configure(title: String(repeating: "iCloud ", count: 15), symbol: "icloud")
        cell.layoutSubtreeIfNeeded()
        let name = try #require(cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("iCloud") })
        let full = name.frame.maxX
        #expect(cell.cloudButton.isHidden)
        cell.showCloudProgress(.init(fraction: 0.25, help: "Downloading", showFiles: { _ in clicks += 1 }))
        cell.layoutSubtreeIfNeeded()
        #expect(!cell.cloudButton.isHidden && cell.cloudButton.fraction == 0.25 && cell.cloudButton.toolTip == "Downloading")
        #expect(name.frame.maxX < cell.cloudButton.frame.minX && cell.cloudButton.frame.width >= 20)
        cell.cloudButton.performClick(nil)
        #expect(clicks == 1)
        cell.showCloudProgress(nil)
        cell.layoutSubtreeIfNeeded()
        #expect(cell.cloudButton.isHidden && name.frame.maxX == full)
    }
}
