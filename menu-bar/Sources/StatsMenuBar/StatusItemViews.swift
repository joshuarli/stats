import AppKit
import StatsMenuBarCore

final class PressureStatusItemView: NSView {
    private let labelString = NSAttributedString(string: "MEM", attributes: [
        .font: NSFont.systemFont(ofSize: 7, weight: .light),
        .foregroundColor: NSColor.labelColor,
    ])

    private var value = "..."

    func update(freshness: PressureHealth, ageMs: UInt64?, paused: Bool) {
        let age = ageMs.map { Format.ageMs($0) } ?? "--"
        let text = paused ? "PAUSED" : "\(freshness.label) \(age)"
        if text != value {
            value = text
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let width = bounds.width
        labelString.draw(with: CGRect(x: 0, y: 12, width: width, height: 7))
        let color: NSColor
        switch value.split(separator: " ").first.map(String.init) ?? "" {
        case "CRIT", "OFF", "STALE": color = .systemRed
        case "WARN", "?": color = .systemOrange
        case "PAUSED": color = .secondaryLabelColor
        default: color = .labelColor
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: color,
        ]
        NSAttributedString(string: value, attributes: attributes)
            .draw(with: CGRect(x: 0, y: 1, width: width, height: 13))
    }
}

final class HistoryChartView: NSView {
    var points: [HistoryPoint] = [] {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.lightGray.withAlphaComponent(0.1).setFill()
        bounds.fill()
        guard !points.isEmpty else { return }
        let width = bounds.width - 8
        let height = bounds.height - 8
        let step = points.count > 1 ? width / CGFloat(points.count - 1) : 0
        let maxObserved = max(1, points.map { Double($0.observedProcesses) }.max() ?? 1)

        for (index, point) in points.enumerated() {
            let x = 4 + CGFloat(index) * step
            if point.stale {
                NSColor.systemOrange.withAlphaComponent(0.35).setFill()
                NSRect(x: x - 1, y: 4, width: max(2, step), height: height).fill()
            }
            let warningHeight = min(height, CGFloat(point.activeWarnings) * 12)
            if warningHeight > 0 {
                NSColor.systemRed.withAlphaComponent(0.7).setFill()
                NSRect(x: x - 1, y: bounds.height - 4 - warningHeight, width: max(2, step), height: warningHeight).fill()
            }
        }

        let path = NSBezierPath()
        for (index, point) in points.enumerated() {
            let x = 4 + CGFloat(index) * step
            let y = 4 + CGFloat(Double(point.observedProcesses) / maxObserved) * height
            if index == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.line(to: CGPoint(x: x, y: y)) }
        }
        path.lineWidth = 1.5
        NSColor.controlAccentColor.setStroke()
        path.stroke()
    }
}
