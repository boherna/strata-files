import AppKit

nonisolated enum DiskFillLevel: Equatable {
    case normal, warning, critical

    static let warningThreshold = 0.8
    static let criticalThreshold = 0.9

    init(fraction: Double) {
        self = if fraction >= Self.criticalThreshold { .critical }
            else if fraction >= Self.warningThreshold { .warning }
            else { .normal }
    }

    var color: NSColor {
        switch self {
        case .normal: .systemBlue
        case .warning: .systemYellow
        case .critical: .systemRed
        }
    }
}

/// The row provides the same information as text for VoiceOver and the tooltip.
final class DiskUsageBar: NSView {
    static let height: CGFloat = 3

    var fraction: Double = 0 {
        didSet { needsDisplay = true }
    }

    override func isAccessibilityElement() -> Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let contrast = ThemeStyle.highContrast || effectiveAppearance.isHighContrast
        let track = ThemeStyle.panelLabel.withAlphaComponent(contrast ? 0.22 : 0.15)
        fill(width: bounds.width, with: track)
        guard fraction.isFinite, fraction > 0 else { return }
        fill(width: bounds.width * min(fraction, 1), with: DiskFillLevel(fraction: fraction).color)
    }

    private func fill(width: CGFloat, with color: NSColor) {
        guard width > 0, bounds.height > 0 else { return }
        let rect = NSRect(x: bounds.minX, y: bounds.minY, width: width, height: bounds.height)
        let radius = min(rect.width, rect.height) / 2
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }
}
