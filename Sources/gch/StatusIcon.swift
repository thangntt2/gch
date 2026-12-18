import AppKit

/// Draws the menu bar icon: a progress ring, attention dots (orange waiting, red failure, blue unread inbox),
/// and the active count.
enum StatusIcon {
    static func image(for summary: Summary) -> NSImage {
        let count = summary.active > 0 ? "\(summary.active)" : nil
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let textWidth = count.map { ($0 as NSString).size(withAttributes: [.font: font]).width } ?? 0
        let size = NSSize(width: 18 + (count == nil ? 0 : textWidth + 3), height: 18)

        // Drawn lazily so `labelColor` resolves against the menu bar's current appearance.
        let image = NSImage(size: size, flipped: false) { _ in
            let foreground = NSColor.labelColor
            let ring = NSRect(x: 2.5, y: 2.5, width: 13, height: 13)
            let center = NSPoint(x: ring.midX, y: ring.midY)

            let track = NSBezierPath(ovalIn: ring)
            track.lineWidth = 2
            foreground.withAlphaComponent(summary.active > 0 ? 0.3 : 0.55).setStroke()
            track.stroke()

            if summary.active > 0 {
                let arc = NSBezierPath()
                // Unknown progress: a fixed quarter arc reads as "busy".
                let fraction = max(summary.progress ?? 0.25, 0.04)
                arc.appendArc(withCenter: center, radius: ring.width / 2, startAngle: 90,
                              endAngle: 90 - 360 * fraction, clockwise: true)
                arc.lineWidth = 2
                arc.lineCapStyle = .round
                foreground.setStroke()
                arc.stroke()
            }

            if summary.waiting > 0 {
                NSColor.systemOrange.setFill()
                NSBezierPath(ovalIn: NSRect(x: center.x - 2.5, y: center.y - 2.5, width: 5, height: 5)).fill()
            }

            if summary.unseenFailures > 0 || summary.sourceErrors > 0 {
                let badge = NSRect(x: 11, y: 11, width: 6.5, height: 6.5)
                NSColor.systemRed.setFill()
                NSBezierPath(ovalIn: badge).fill()
            }

            if summary.unread > 0 {
                let dot = NSRect(x: 11, y: 0.5, width: 6.5, height: 6.5)
                NSColor.systemBlue.setFill()
                NSBezierPath(ovalIn: dot).fill()
            }

            if let count {
                (count as NSString).draw(
                    at: NSPoint(x: 21, y: (18 - font.capHeight) / 2 - 1.5),
                    withAttributes: [.font: font, .foregroundColor: foreground])
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}
