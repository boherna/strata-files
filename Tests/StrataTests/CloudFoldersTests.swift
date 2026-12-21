import AppKit
import Testing
@testable import Strata
@testable import StrataAI
@testable import StrataConnections
@testable import StrataDev
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSearch

struct CloudFoldersTests {
    @Test func badgesTellWhetherAnItemIsInTheCloudHereOrBothAndClearAllHintsWhenReused() {
        let symbols: [(CloudStatus, String?)] = [
            (.cloudOnly, "icloud.and.arrow.down"), (.providerOnly, "icloud.and.arrow.down"), (.downloaded, "icloud"),
            (.uploading, "icloud.and.arrow.up"), (.waitingToUpload, "icloud.and.arrow.up"), (.downloading, "arrow.down.circle"),
            (.partlyDownloaded, "icloud.and.arrow.down"), (.outdated, "icloud.and.arrow.down"), (.syncIssue, "exclamationmark.icloud"),
            (.local, nil), (.folder, nil),
        ]
        for badge in [CloudBadge(), CloudStatusCellView().badge] {
            for (status, symbol) in symbols {
                badge.status = status
                #expect(status.symbolName == symbol && badge.isHidden == (symbol == nil))
                #expect((badge.image == nil) == badge.isHidden)
                #expect(badge.intrinsicContentSize.width == (badge.isHidden ? 0 : CloudBadge.visibleWidth))
                #expect(badge.toolTip == (badge.isHidden ? nil : status.label))
                #expect(badge.shownLabel == badge.toolTip)
                #expect(badge.isAccessibilityElement() == !badge.isHidden)
            }
            badge.status = .downloaded
            badge.status = nil
            #expect(badge.image == nil && badge.toolTip == nil && badge.isHidden && !badge.isAccessibilityElement())
        }
    }

    @Test func aFolderIsInBothPlacesOnlyWhenAllItHoldsIs() throws {
        let tree = try TestTree("here/a.mov", "here/deep/b.mov", "gone/cloud a.mov", "gone/cloud b.mov", "mixed/a.mov", "mixed/cloud b.mov",
                                "nested/deep/deeper/cloud a.mov", "unlisted/cloud folder/cloud a.mov", "empty/", "linked/link -> ../cloud target",
                                "cloud target/cloud a.mov")
        let before = tree.snapshot()
        var checked: [String] = []
        let isDataless = { (path: String, _: stat) -> Bool in
            checked.append(path)
            return (path as NSString).lastPathComponent.hasPrefix("cloud")
        }
        func status(_ folder: String, limit: Int = 10_000, coming: Bool = false) -> CloudStatus {
            CloudStatus.folderStatus(tree.url(folder).path, limit: limit, isDataless: isDataless, isComing: { _ in coming })
        }
        #expect(["here", "empty", "linked"].map { status($0) } == [.downloaded, .downloaded, .downloaded])
        #expect(["gone", "mixed", "nested", "unlisted"].map { status($0) } == Array(repeating: .partlyDownloaded, count: 4))
        // A folder that is itself only in the cloud would be fetched by listing it, and a link leads elsewhere.
        #expect(!checked.contains { $0.contains("cloud folder/") || $0.contains("link/") })
        #expect(status("gone", coming: true) == .downloading && status("here", coming: true) == .downloaded)
        #expect(status("nested", limit: 2) == .downloaded && status("nested", limit: 3) == .partlyDownloaded)
        #expect(tree.snapshot() == before)
    }

    @Test func aFolderOffersTheCommandsThatHaveSomethingToDoInIt() throws {
        let tree = try TestTree("folder/file.txt")
        let folder = try #require(FileEntry(url: tree.url("folder")))
        let own = CloudStatus.ubiquitousStatus(downloading: false, uploading: false, downloadStatus: .current, uploaded: true, isDirectory: true)
        #expect(own == .folder)
        func offered(_ status: CloudStatus) -> [Bool] {
            [CloudAction.download, .removeDownload].map { $0.target(folder, status: status) != nil }
        }
        #expect(offered(.partlyDownloaded) == [true, true] && offered(.downloaded) == [false, true] && offered(.cloudOnly) == [true, false])
        // What iCloud says of the folder itself doesn't tell whether what it holds is in the cloud.
        #expect(offered(own) == [true, false] && offered(.waitingToUpload) == [false, false])
        for status in [own, .partlyDownloaded] { #expect(!status.isPlaceholder && !status.isActive) }
        #expect(tree.snapshot() == ["folder/", "folder/file.txt"])
    }

    @Test func downloadingAFolderAsksForEachThingInItThatIsOnlyInTheCloud() throws {
        let tree = try TestTree("folder/a", "folder/cloud b", "folder/deep/cloud c", "folder/cloud deep/cloud d", "folder/link -> ../cloud other",
                                "cloud other", "folder2/cloud c")
        let before = tree.snapshot()
        // Chosen along with something in it, the folder is asked for once.
        let targets = try ["folder/cloud b", "folder"].map { name in
            let entry = try #require(FileEntry(url: tree.url(name)))
            return try #require(CloudAction.download.target(entry, status: entry.isDirectory ? .partlyDownloaded : .cloudOnly))
        }
        var asked: [String] = []
        func run(refusing refused: String, stopAfter: Int = .max) -> [CloudAction.Failure] {
            asked = []
            return CloudAction.download.run(targets, cancelled: { asked.count >= stopAfter }, status: { _ in .partlyDownloaded }, download: { url in
                asked.append(String(url.path.dropFirst(tree.root.path.count + 1)))
                if url.lastPathComponent == refused { throw POSIXError(.EBUSY) }
            }, isDataless: { path, _ in (path as NSString).lastPathComponent.hasPrefix("cloud") })
        }
        for refused in ["cloud b", "folder"] {
            let failures = run(refusing: refused)
            #expect(failures.map(\.url) == [tree.url("folder")] && failures.first?.error as? POSIXError == POSIXError(.EBUSY))
            #expect(asked.first == "folder" && asked.last == "folder/deep/cloud c")
            #expect(asked.sorted() == ["folder", "folder/cloud b", "folder/cloud deep", "folder/deep/cloud c"])
        }
        #expect(run(refusing: "", stopAfter: 2).isEmpty && asked.count == 2)
        #expect(tree.snapshot() == before)
    }

    @Test func downloadingAFolderAsksForNothingInOneThatTookItsPlace() throws {
        // Replaced as the folder itself is asked for, then as the first thing in it is.
        for replacedAt in [1, 2] {
            let tree = try TestTree("folder/cloud a", "folder/cloud b", "folder2/c")
            let targets = try ["folder", "folder2/c"].map { name in
                let entry = try #require(FileEntry(url: tree.url(name)))
                return try #require(CloudAction.download.target(entry, status: entry.isDirectory ? .partlyDownloaded : .cloudOnly))
            }
            var asked: [URL] = []
            let failures = CloudAction.download.run(targets, status: { $0.lastPathComponent == "folder" ? .partlyDownloaded : .cloudOnly },
                                                    download: { url in
                asked.append(url)
                guard asked.count == replacedAt else { return }
                try FileManager.default.moveItem(at: tree.url("folder"), to: tree.url("parked"))
                try FileManager.default.createDirectory(at: tree.url("folder"), withIntermediateDirectories: false)
                for name in ["cloud a", "cloud b"] { try Data("stay".utf8).write(to: tree.url("folder/" + name)) }
            }, isDataless: { path, _ in (path as NSString).lastPathComponent.hasPrefix("cloud") })
            #expect(asked.count == replacedAt + 1 && asked.first == tree.url("folder") && asked.last == tree.url("folder2/c"))
            #expect(failures.map(\.url) == [tree.url("folder")])
            #expect(tree.text("folder/cloud a") == "stay" && tree.text("folder/cloud b") == "stay")
        }
    }

    @Test func transfersAreFollowedInExpandedFoldersAndEveryColumn() async throws {
        let tree = try TestTree("folder/movie.mov", "folder/inner/note.txt", "other.txt")
        let before = tree.snapshot()
        let owner = try await ActionBrowser(tree.root)
        defer { owner.close() }
        let browser = owner.browser
        func shown() -> [String] { browser.foldersShown.map(\.lexicallyStandardized.path) }
        let root = tree.root.lexicallyStandardized.path, folder = tree.url("folder").lexicallyStandardized.path
        #expect(shown() == [root])
        let node = try #require(browser.node(for: tree.url("folder")))
        browser.outlineView.expandItem(node)
        for _ in 0..<200 where browser.node(for: tree.url("folder/movie.mov")) == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(shown() == [root, folder])
        #expect(BrowserWindowController.foldersShown().isSuperset(of: [root, folder]))
        browser.outlineView.collapseItem(node)
        #expect(shown() == [root])
        browser.setMode(.columns, remember: false)
        browser.columns.select([tree.url("folder")], scroll: false)
        for _ in 0..<200 where shown().count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(shown() == [root, root, folder])
        #expect(tree.snapshot() == before)
    }

    @Test func theStatusColumnTakesOverTheNamesBadgesAndSortsByState() async throws {
        let tree = try TestTree("a.mov", "b.mov", "c.mov", "d.txt"), state = try TestTree()
        let environment = try PreviewEnvironment(state)
        let states: [String: CloudStatus] = ["a.mov": .cloudOnly, "b.mov": .downloaded, "c.mov": .uploading]
        let store = CloudStore(reader: { paths, _ in
            (paths, Dictionary(uniqueKeysWithValues: paths.compactMap { path in states[URL(filePath: path).lastPathComponent].map { (path, $0) } }))
        })
        let owner = environment.services
        let services = BrowserServices.configured(transfers: owner.transfers, visits: owner.visits, windows: .headless, remote: owner.remote,
                                                  containers: owner.containers, containerStore: owner.containerStore, clipboard: owner.clipboard,
                                                  cloud: store)
        let browser = BrowserViewController(services: services)
        defer { browser.stopBackgroundWork() }
        browser.view.frame = NSRect(x: 0, y: 0, width: 900, height: 500)
        browser.setMode(.list, remember: false)
        let entries = try ["a.mov", "b.mov", "c.mov", "d.txt"].map { try #require(FileEntry(url: tree.url($0))) }
        browser.showResults(entries, total: entries.count)
        await store.load(paths: entries.map(\.locationKey), in: tree.root)?.value
        browser.select([tree.url("a.mov"), tree.url("b.mov"), tree.url("c.mov")])
        let menu = browser.makeContextMenu()
        func selection(_ action: Selector) throws -> CloudMenuSelection {
            try #require(menu.items.first { $0.action == action }?.representedObject as? CloudMenuSelection)
        }
        let downloads = try selection(#selector(BrowserViewController.downloadNow(_:)))
        let removals = try selection(#selector(BrowserViewController.removeDownload(_:)))
        #expect(downloads.targets.map(\.url) == [tree.url("a.mov")] && downloads.origin.matches(browser))
        #expect(removals.targets.map(\.url) == [tree.url("b.mov")] && removals.origin.matches(browser))
        browser.select([tree.url("d.txt")])
        #expect(!downloads.origin.matches(browser) && !removals.origin.matches(browser))
        let column = try #require(browser.outlineView.tableColumn(withIdentifier: .cloud))
        let name = try #require(browser.outlineView.tableColumn(withIdentifier: .name))
        func cell(_ column: NSTableColumn, _ file: String) throws -> NSView {
            let node = try #require(browser.node(for: tree.url(file)))
            return try #require(browser.outlineView(browser.outlineView, viewFor: column, item: node))
        }
        func nameBadge(_ file: String) throws -> Bool {
            try cell(name, file).subviews.compactMap { $0 as? CloudBadge }.contains { !$0.isHidden }
        }
        #expect(try column.isHidden && nameBadge("a.mov"))
        #expect(try nameBadge("b.mov") && !nameBadge("d.txt"))
        let item = try #require(browser.outlineView.headerView?.menu?.items.first { $0.representedObject as? String == "cloud" })
        #expect(item.title == ListColumn.cloud.title && column.headerToolTip == item.title)
        browser.perform(item.action, with: item)
        #expect(try !column.isHidden && item.state == .on && !nameBadge("a.mov"))
        let shown = try ["a.mov", "b.mov", "c.mov", "d.txt"].map { try #require(cell(column, $0) as? CloudStatusCellView).badge.status }
        #expect(shown == [.cloudOnly, .downloaded, .uploading, nil])
        browser.applySort(.cloud, ascending: true)
        #expect(browser.topLevelEntries.map(\.name) == ["c.mov", "b.mov", "a.mov", "d.txt"])
        browser.applySort(.cloud, ascending: false)
        #expect(browser.topLevelEntries.map(\.name) == ["d.txt", "a.mov", "b.mov", "c.mov"])
        #expect(tree.snapshot() == ["a.mov", "b.mov", "c.mov", "d.txt"])
        withExtendedLifetime((environment, state)) {}
    }

    @Test func discoveryIncludesOnlyPresentPhysicalAccounts() throws {
        let tree = try TestTree("Library/Mobile Documents/com~apple~CloudDocs/", "Library/CloudStorage/Dropbox/",
                                "Library/CloudStorage/GoogleDrive-first/", "Library/CloudStorage/GoogleDrive-second/",
                                "Library/CloudStorage/OneDrive/", "Library/CloudStorage/.hidden/",
                                "Library/CloudStorage/file", "Library/CloudStorage/link -> ../../outside", "outside/")
        let found = CloudFolders.discover(in: tree.root)
        #expect(Set(found.map(\.url.path)) == Set([
            "Library/Mobile Documents/com~apple~CloudDocs", "Library/CloudStorage/Dropbox",
            "Library/CloudStorage/GoogleDrive-first", "Library/CloudStorage/GoogleDrive-second", "Library/CloudStorage/OneDrive"
        ].map { tree.url($0).path }))
        #expect(found.allSatisfy { !$0.title.isEmpty })
        #expect(tree.snapshot().count == 12)
    }

    @Test func discoveryNeverFollowsAReplacedCloudStorageRoot() throws {
        let tree = try TestTree("Library/", "outside/Dropbox/", "Library/CloudStorage -> ../outside")
        #expect(CloudFolders.discover(in: tree.root).isEmpty)
        #expect(tree.snapshot() == ["Library/", "Library/CloudStorage -> ../outside", "outside/", "outside/Dropbox/"])
    }

    @Test func providerPathsRespectFolderBoundariesAndAccountNames() throws {
        let tree = try TestTree("Library/CloudStorage/Drive/", "Library/CloudStorage-old/Drive/")
        #expect(CloudFolders.providerRoot(for: tree.url("Library/CloudStorage/Drive/a/b"), home: tree.root)?.path == tree.url("Library/CloudStorage/Drive").path)
        #expect(CloudFolders.providerRoot(for: tree.url("Library/CloudStorage-old/Drive/a"), home: tree.root) == nil)
        #expect(CloudFolders.providerRoot(for: tree.url("Library/CloudStorage"), home: tree.root) == nil)
        #expect(!CloudFolders.contains(tree.url("Library/CloudStorage-old"), in: tree.url("Library/CloudStorage")))
        #expect(tree.snapshot() == ["Library/", "Library/CloudStorage-old/", "Library/CloudStorage-old/Drive/", "Library/CloudStorage/", "Library/CloudStorage/Drive/"])
    }

    @Test func remoteURLsCannotBeTreatedAsLocalCloudAccounts() throws {
        let tree = try TestTree("Library/CloudStorage/Drive/a")
        var components = try #require(URLComponents(url: tree.url("Library/CloudStorage/Drive/a"), resolvingAgainstBaseURL: false))
        components.scheme = "https"; components.host = "example.invalid"
        let remote = try #require(components.url)
        #expect(CloudFolders.providerRoot(for: remote, home: tree.root) == nil)
        #expect(!CloudFolders.contains(remote, in: tree.root))
        components.path = tree.root.path
        #expect(CloudFolders.discover(in: try #require(components.url)).isEmpty)
        let facts = try tree.url("Library/CloudStorage/Drive/a").resourceValues(forKeys: Set(FileEntry.resourceKeys))
        let entry = FileEntry(url: remote, values: facts)
        #expect(CloudAction.download.target(entry, status: .providerOnly) == nil)
        #expect(CloudAction.removeDownload.target(entry, status: .downloaded) == nil)
        components.scheme = "file"
        components.path = tree.url("Library/CloudStorage/Drive/a").path
        let otherHost = try #require(components.url)
        let foreign = FileEntry(url: otherHost, values: facts)
        #expect(CloudFolders.providerRoot(for: otherHost, home: tree.root) == nil)
        #expect(CloudStatus.read(otherHost, home: tree.root) == nil)
        #expect(CloudAction.download.target(foreign, status: .cloudOnly) == nil)
        #expect(CloudAction.removeDownload.target(foreign, status: .downloaded) == nil)
        #expect(tree.snapshot() == ["Library/", "Library/CloudStorage/", "Library/CloudStorage/Drive/", "Library/CloudStorage/Drive/a"])
    }

    @Test func providerLocalStateNeverClaimsTheUploadIsComplete() throws {
        let tree = try TestTree("Library/CloudStorage/Drive/a", "Library/CloudStorage/Drive/link -> a", "ordinary")
        #expect(CloudStatus.read(tree.url("Library/CloudStorage/Drive/a"), home: tree.root) == .local)
        #expect(CloudStatus.read(tree.url("Library/CloudStorage/Drive/link"), home: tree.root) == nil)
        #expect(CloudStatus.read(tree.url("ordinary"), home: tree.root) == nil)
        #expect(CloudStatus.providerStatus(flags: UInt32(SF_DATALESS)) == .providerOnly)
        #expect(CloudStatus.providerStatus(flags: 0) == .local)
        #expect(CloudStatus.providerOnly.isPlaceholder && CloudStatus.cloudOnly.isPlaceholder)
        #expect(!CloudStatus.local.isPlaceholder)
        let entry = try #require(FileEntry(url: tree.url("Library/CloudStorage/Drive/a")))
        #expect(CloudAction.removeDownload.target(entry, status: .local) == nil)
        #expect(tree.text("ordinary") == "ordinary")
    }

    @Test func missingUploadMetadataNeverOffersEviction() {
        #expect(CloudStatus.ubiquitousStatus(downloading: nil, uploading: nil, downloadStatus: nil, uploaded: true) == .local)
        #expect(CloudStatus.ubiquitousStatus(downloading: false, uploading: false, downloadStatus: .downloaded, uploaded: true) == .outdated)
        #expect(CloudStatus.ubiquitousStatus(downloading: false, uploading: false, downloadStatus: .current, uploaded: true, dataless: true) == .cloudOnly)
        #expect(CloudStatus.ubiquitousStatus(downloading: false, uploading: false, downloadStatus: .current, uploaded: true, unresolved: true) == .syncIssue)
        #expect(CloudStatus.ubiquitousStatus(downloading: nil, uploading: nil, downloadStatus: .current, uploaded: nil) == .local)
        #expect(CloudStatus.ubiquitousStatus(downloading: nil, uploading: nil, downloadStatus: .current, uploaded: false) == .waitingToUpload)
        #expect(CloudStatus.ubiquitousStatus(downloading: nil, uploading: nil, downloadStatus: .current, uploaded: true) == .downloaded)
        #expect(CloudStatus.ubiquitousStatus(downloading: nil, uploading: true, downloadStatus: .current, uploaded: true) == .uploading)
        #expect(CloudStatus.ubiquitousStatus(downloading: true, uploading: nil, downloadStatus: .notDownloaded, uploaded: true) == .downloading)
    }

    @Test func aDownloadKeepsItsChosenFileAcrossDelayedWork() throws {
        let tree = try TestTree("a", "ab", "folder/a")
        let entry = try #require(FileEntry(url: tree.url("a")))
        let target = try #require(CloudAction.download.target(entry, status: .cloudOnly))
        var asked: [URL] = []
        let failures = CloudAction.download.run([target], status: { _ in .cloudOnly }, download: { asked.append($0) })
        #expect(failures.isEmpty && asked == [entry.url])
        try FileManager.default.moveItem(at: entry.url, to: tree.url("parked"))
        try Data("replacement".utf8).write(to: entry.url)
        let late = CloudAction.download.run([target], status: { _ in .cloudOnly }, download: { asked.append($0) })
        #expect(late.map(\.url) == [entry.url] && asked == [entry.url])
        #expect(tree.snapshot() == ["a", "ab", "folder/", "folder/a", "parked"])
        #expect(tree.text("a") == "replacement")
    }

    @Test func downloadsRefuseLinksLocalItemsAndRedirectedParents() throws {
        let tree = try TestTree("folder/a", "other/a", "link -> folder/a")
        for (path, status) in [("link", CloudStatus.providerOnly), ("folder/a", .local), ("folder", .providerOnly)] {
            let entry = try #require(FileEntry(url: tree.url(path)))
            #expect(CloudAction.download.target(entry, status: status) == nil)
        }
        let entry = try #require(FileEntry(url: tree.url("folder/a")))
        let choice = try #require(CloudAction.download.target(entry, status: .cloudOnly))
        var asked = false
        let late = CloudAction.download.run([choice], status: { _ in
            do {
                try FileManager.default.moveItem(at: tree.url("folder"), to: tree.url("parked"))
                try FileManager.default.createSymbolicLink(atPath: tree.url("folder").path, withDestinationPath: "other")
            } catch { Issue.record(error) }
            return .cloudOnly
        }, download: { _ in asked = true })
        #expect(!asked && late.map(\.url) == [entry.url])
        #expect(tree.snapshot() == ["folder -> other", "link -> folder/a", "other/", "other/a", "parked/", "parked/a"])
    }

    @Test func coordinatedDownloadReadsOnlyTheChosenRegularFile() async throws {
        let tree = try TestTree("a", "ab")
        let entry = try #require(FileEntry(url: tree.url("a")))
        let target = try #require(CloudAction.download.target(entry, status: .providerOnly))
        let failures = try await TestWork.run {
            CloudAction.download.run([target], status: { _ in .providerOnly }, download: { _ in Issue.record("Wrong provider") })
        }
        #expect(failures.isEmpty)
        #expect(tree.text("a") == "a" && tree.text("ab") == "ab")
        #expect(tree.snapshot() == ["a", "ab"])
    }

    @Test func aCloudBatchWithAStaleItemRefusesBeforeCallingTheProvider() throws {
        let tree = try TestTree("a", "ab", "folder/a")
        for action in [CloudAction.download, .removeDownload] {
            let eligible: CloudStatus = action == .download ? .cloudOnly : .downloaded
            let targets = try ["a", "folder/a"].map { try #require(FileEntry(url: tree.url($0))) }
                .compactMap { action.target($0, status: eligible) }
            try #require(targets.count == 2)
            var asked: [URL] = []
            let failures = action.run(targets, status: { $0 == tree.url("a") ? eligible : .syncIssue },
                                      download: { asked.append($0) }, evict: { asked.append($0) })
            #expect(asked.isEmpty && failures.map(\.url) == targets.map(\.url))
        }
        #expect(tree.snapshot() == ["a", "ab", "folder/", "folder/a"])
    }

    @Test func aCloudBatchDoesNotKeepOneFolderDescriptorPerSelectedFile() throws {
        let names = (0..<64).map { "folder/file-\($0)" }
        let tree = try TestTree(names + ["folder/other"])
        let folder = try #require(FileIdentity.read(tree.url("folder").path))
        let targets = try names.map { try #require(FileEntry(url: tree.url($0))) }
            .compactMap { CloudAction.removeDownload.target($0, status: .downloaded) }
        try #require(targets.count == names.count)
        var asked: [URL] = []
        let failures = CloudAction.removeDownload.run(targets, status: { _ in .downloaded }, evict: { url in
            if asked.isEmpty {
                // Inspect only this process's descriptors for the test folder. Never change its resource limit.
                let handles = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").compactMap(Int32.init)
                let held = handles.filter { (try? FileIdentity.read(descriptor: $0)) == folder }
                #expect(held.count <= 1)
            }
            asked.append(url)
        })
        #expect(asked == names.map(tree.url) && failures.isEmpty)
        #expect(tree.snapshot() == (["folder/", "folder/other"] + names).sorted())
    }

    @Test func evictionRechecksUploadStateAndTheWholeChosenBatch() throws {
        let tree = try TestTree("a", "b", "waiting", "link -> a")
        let targets = try ["a", "b", "waiting", "link"].map { try #require(FileEntry(url: tree.url($0))) }
            .compactMap { CloudAction.removeDownload.target($0, status: .downloaded) }
        var asked: [URL] = []
        let failures = CloudAction.removeDownload.run(targets, status: {
            !asked.isEmpty && $0.lastPathComponent == "waiting" ? .waitingToUpload : .downloaded
        }, evict: { url in
            asked.append(url)
            if url.lastPathComponent == "a" {
                try FileManager.default.moveItem(at: tree.url("b"), to: tree.url("parked"))
                try Data("replacement".utf8).write(to: tree.url("b"))
            }
        })
        #expect(asked == [tree.url("a")])
        #expect(failures.map(\.url) == [tree.url("b"), tree.url("waiting")])
        #expect(tree.snapshot() == ["a", "b", "link -> a", "parked", "waiting"])
        #expect(tree.text("b") == "replacement")
    }

    @Test func evictionKeepsTheOriginalParentEvenWhenItsReplacementContainsTheSameFile() throws {
        let tree = try TestTree("a", "folder/b")
        let targets = try ["a", "folder/b"].map { try #require(FileEntry(url: tree.url($0))) }
            .compactMap { CloudAction.removeDownload.target($0, status: .downloaded) }
        var asked: [URL] = []
        let failures = CloudAction.removeDownload.run(targets, status: { _ in .downloaded }, evict: { url in
            asked.append(url)
            if url.lastPathComponent == "a" {
                try FileManager.default.moveItem(at: tree.url("folder"), to: tree.url("parked"))
                try FileManager.default.createDirectory(at: tree.url("folder"), withIntermediateDirectories: false)
                try FileManager.default.linkItem(at: tree.url("parked/b"), to: tree.url("folder/b"))
            }
        })
        #expect(asked == [tree.url("a")])
        #expect(failures.map(\.url) == [tree.url("folder/b")])
        #expect(tree.text("folder/b") == "folder/b" && tree.text("parked/b") == "folder/b")
    }

    @Test func aCloudActionCannotChangeDirectionOrProviderDuringTheRequest() throws {
        let tree = try TestTree("file")
        let entry = try #require(FileEntry(url: tree.url("file")))
        let download = try #require(CloudAction.download.target(entry, status: .cloudOnly))
        var asked = false
        let reversed = CloudAction.removeDownload.run([download], status: { _ in .downloaded }, evict: { _ in asked = true })
        let changed = CloudAction.download.run([download], status: { _ in .providerOnly }, download: { _ in asked = true })
        #expect(!asked && reversed.map(\.url) == [entry.url] && changed.map(\.url) == [entry.url])
    }

    @Test func cancellationDuringAStatusReadStopsBeforeCallingTheProvider() throws {
        let tree = try TestTree("a", "b")
        let targets = try ["a", "b"].map { try #require(FileEntry(url: tree.url($0))) }
            .compactMap { CloudAction.download.target($0, status: .cloudOnly) }
        // The only read of a single selection, a preflight read, and a final read after a batch passed preflight.
        for (count, stopAt) in [(1, 1), (2, 1), (2, 3)] {
            var checks = 0, asked: [URL] = []
            _ = CloudAction.download.run(Array(targets.prefix(count)), cancelled: { checks >= stopAt }, status: { _ in
                checks += 1
                return .cloudOnly
            }, download: { asked.append($0) })
            #expect(checks == stopAt && asked.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1))) func closingOneCommandOwnerDropsItsLateFailureAndLeavesTheOtherAlone() async throws {
        let tree = try TestTree("a")
        let entry = try #require(FileEntry(url: tree.url("a")))
        let target = try #require(CloudAction.download.target(entry, status: .cloudOnly))
        let first = PreviewReadGate<Void>(), second = PreviewReadGate<Void>()
        let home = tree.root
        let worker: CloudCommands.Perform = { action, targets, folder in
            #expect(action == .download && targets.map(\.url) == [entry.url])
            do { try await (folder == home ? first : second).read() }
            catch { Issue.record(error) }
            return [(entry.url, POSIXError(.EPERM))]
        }
        let store = CloudStore { _, _ in nil }
        var a: CloudCommands? = CloudCommands(cloud: store, home: home, perform: worker)
        let b = CloudCommands(cloud: store, home: tree.url("other"), perform: worker)
        var reports: [String] = []
        let one = try #require(a?.start(.download, targets: [target]) { _ in reports.append("a") })
        let two = b.start(.download, targets: [target]) { _ in reports.append("b") }
        await first.waitUntilStarted()
        await second.waitUntilStarted()
        weak let released = a
        a = nil
        #expect(released == nil && one.isCancelled && !two.isCancelled)
        first.finish(.success(()))
        second.finish(.success(()))
        await one.value
        await two.value
        #expect(reports == ["b"])
        withExtendedLifetime(b) {}
    }

    @Test func sidebarDiscoversAccountsWithoutDuplicatingPinnedFolders() async throws {
        let tree = try TestTree("Library/CloudStorage/Drive-first/", "Library/CloudStorage/Drive-second/")
        let home = tree.root
        let environment = try PreviewEnvironment(tree, cloudFolders: { CloudFolders.discover(in: home) })
        environment.preferences.favoritePaths = [tree.url("Library/CloudStorage/Drive-first").path]
        let sidebar = SidebarViewController(services: environment.services)
        sidebar.loadViewIfNeeded()
        NotificationCenter.default.removeObserver(sidebar)
        await sidebar.cloudRead?.value
        let urls = try Self.folderRows(sidebar).compactMap(\.url?.path)
        #expect(urls.filter { $0 == tree.url("Library/CloudStorage/Drive-first").standardizedFileURL.path }.count == 1)
        #expect(urls.filter { $0 == tree.url("Library/CloudStorage/Drive-second").standardizedFileURL.path }.count == 1)
        let folderTree = try #require(sidebar.children.compactMap { $0 as? FolderTreeController }.first)
        let roots = folderTree.currentRoots().map(\.url.fileViewKey)
        #expect(roots.contains(tree.url("Library/CloudStorage/Drive-first").fileViewKey))
        #expect(roots.contains(tree.url("Library/CloudStorage/Drive-second").fileViewKey))
        #expect(environment.services.preferences === environment.preferences)
        #expect(tree.snapshot().contains("Library/CloudStorage/Drive-second/"))
    }

    @Test func aLateDiscoveryCannotRestoreAnAccountThatDisappeared() async throws {
        let tree = try TestTree("old/", "current/")
        let first = PreviewReadGate<[CloudFolder]>(), second = PreviewReadGate<[CloudFolder]>()
        let reader = CloudFolderReads(first, second)
        let environment = try PreviewEnvironment(tree, cloudFolders: { await reader.read() })
        environment.preferences.favoritePaths = []
        let sidebar = SidebarViewController(services: environment.services)
        sidebar.loadViewIfNeeded()
        // Other suites can post real application and tag notifications. This reader is controlled only by
        // the two explicit refreshes below, so those unrelated notifications must not replace its held requests.
        NotificationCenter.default.removeObserver(sidebar)
        let previous = try #require(sidebar.cloudRead)
        await first.waitUntilStarted()
        sidebar.refreshCloudFolders()
        await second.waitUntilStarted()
        second.finish(.success([CloudFolder(url: tree.url("current"), title: "Current")]))
        await sidebar.cloudRead?.value
        first.finish(.success([CloudFolder(url: tree.url("old"), title: "Old")]))
        await previous.value
        let urls = try Self.folderRows(sidebar).compactMap(\.url?.path)
        #expect(urls.contains(tree.url("current").standardizedFileURL.path))
        #expect(!urls.contains(tree.url("old").standardizedFileURL.path))
        #expect(environment.services.preferences === environment.preferences)
        #expect(tree.snapshot().contains("old/") && tree.snapshot().contains("current/"))
    }

    private static func folderRows(_ sidebar: SidebarViewController) throws -> [SidebarItem] {
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let outline = try #require(descendants(sidebar.view).compactMap { $0 as? NSOutlineView }.first)
        return (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? SidebarItem }
    }
}

private actor CloudFolderReads {
    let first: PreviewReadGate<[CloudFolder]>
    let second: PreviewReadGate<[CloudFolder]>
    var calls = 0
    init(_ first: PreviewReadGate<[CloudFolder]>, _ second: PreviewReadGate<[CloudFolder]>) {
        self.first = first; self.second = second
    }
    func read() async -> [CloudFolder] {
        calls += 1
        return (try? await (calls == 1 ? first : second).read()) ?? []
    }
}
