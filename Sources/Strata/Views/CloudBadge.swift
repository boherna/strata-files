import AppKit

extension CloudStatus {
    /// The arrow says which way an item still has to go, and a plain cloud that all of it is in both places. None for local
    /// File Provider content, which may not have been uploaded.
    var symbolName: String? {
        switch self {
        case .cloudOnly, .providerOnly, .partlyDownloaded, .outdated: "icloud.and.arrow.down"
        case .downloading: "arrow.down.circle"
        case .uploading, .waitingToUpload: "icloud.and.arrow.up"
        case .syncIssue: "exclamationmark.icloud"
        case .downloaded: "icloud"
        case .local, .folder: nil
        }
    }

    var label: String? {
        switch self {
        case .cloudOnly, .providerOnly: String(localized: "Only in the cloud", comment: "Cloud status of an item")
        case .downloading: String(localized: "Downloading", comment: "Cloud status of an item")
        case .uploading: String(localized: "Uploading", comment: "Cloud status of an item")
        case .waitingToUpload: String(localized: "Waiting to upload", comment: "Cloud status of an item")
        case .downloaded: String(localized: "Downloaded", comment: "Cloud status of an item: here and in the cloud")
        case .partlyDownloaded: String(localized: "Not fully downloaded", comment: "Cloud status of a folder with cloud-only items")
        case .outdated: String(localized: "A newer version is in iCloud")
        case .syncIssue: String(localized: "iCloud sync issue")
        case .local, .folder: nil
        }
    }
}

final class CloudBadge: NSImageView, ColorThemeUpdating {
    private(set) var shownLabel: String?
    var status: CloudStatus? {
        didSet {
            guard status != oldValue else { return }
            let symbol = status?.symbolName
            shownLabel = symbol == nil ? nil : status?.label
            image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: shownLabel) }
            isHidden = image == nil
            toolTip = shownLabel
            setAccessibilityElement(!isHidden)
            setAccessibilityLabel(shownLabel)
            invalidateIntrinsicContentSize()
        }
    }

    /// Set from the cell's, so the badge turns white on a selected row.
    var backgroundStyle: NSView.BackgroundStyle = .normal {
        didSet { updateColorTheme() }
    }

    func updateColorTheme() {
        contentTintColor = backgroundStyle == .emphasized ? ThemeStyle.selectedText : .secondaryLabelColor
    }

    /// Over an icon (Icons view) the badge sits on a small plate in the window's background color, so it reads on any
    /// image (like the git badge).
    var drawsBacking = false {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        if drawsBacking, image != nil {
            NSColor.controlBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
        }
        super.draw(dirtyRect)
    }

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(false)
        isHidden = true
        imageScaling = .scaleProportionallyDown
        symbolConfiguration = .init(pointSize: 12, weight: .regular)
        contentTintColor = .secondaryLabelColor
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Clicks and drags go to the row or icon underneath (an image view would otherwise take them).
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static let visibleWidth: CGFloat = 18

    override var intrinsicContentSize: NSSize {
        isHidden ? NSSize(width: 0, height: 14) : NSSize(width: Self.visibleWidth, height: 14)
    }
}

/// The list's iCloud Status column.
final class CloudStatusCellView: NSTableCellView, ColorThemeUpdating {
    let badge = CloudBadge()

    init() {
        super.init(frame: .zero)
        badge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(badge)
        NSLayoutConstraint.activate([badge.centerXAnchor.constraint(equalTo: centerXAnchor), badge.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { badge.backgroundStyle = backgroundStyle }
    }

    func updateColorTheme() { badge.updateColorTheme() }
}
