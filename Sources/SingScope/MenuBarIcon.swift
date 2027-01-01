import AppKit
import Monitor

/// Native-style template menu bar icon: 5-bar waveform with optional mode badge (T/P)
/// and tight, right-aligned dual-line speed readout.
@MainActor enum MenuBarRenderer {
    static func image(
        running: Bool, tun: Bool, systemProxy: Bool, error: Bool, rate: Rate?
    ) -> NSImage {
        let badge: String? = running ? (tun ? "T" : (systemProxy ? "P" : nil)) : nil
        guard running, let rate else {
            return iconOnly(badge: badge, error: error)
        }

        let upText = Format.compactSpeed(rate.up)
        let downText = Format.compactSpeed(rate.down)
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .semibold)
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.black,
            .paragraphStyle: style,
        ]

        let upWidth = (upText as NSString).size(withAttributes: attrs).width
        let downWidth = (downText as NSString).size(withAttributes: attrs).width
        let textWidth = max(36, ceil(max(upWidth, downWidth)) + 1)

        let iconWidth: CGFloat = 18
        let gap: CGFloat = 4
        let rightPad: CGFloat = 1
        let height: CGFloat = 22
        let width = iconWidth + gap + textWidth + rightPad

        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            drawBarsMark(in: NSRect(x: 0.5, y: 3.5, width: 17, height: 15), badge: badge, active: true)

            if error {
                NSColor.black.setFill()
                NSBezierPath(ovalIn: NSRect(x: 13.5, y: 15.5, width: 4, height: 4)).fill()
            }

            let textX = iconWidth + gap
            (upText as NSString).draw(
                in: NSRect(x: textX, y: 10.5, width: textWidth, height: 10.5), withAttributes: attrs)
            (downText as NSString).draw(
                in: NSRect(x: textX, y: 1.0, width: textWidth, height: 10.5), withAttributes: attrs)
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func iconOnly(badge: String?, error: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 22), flipped: false) { _ in
            drawBarsMark(
                in: NSRect(x: 1.5, y: 3.5, width: 17, height: 15),
                badge: badge,
                active: badge != nil)
            if error {
                NSColor.black.setFill()
                NSBezierPath(ovalIn: NSRect(x: 14.5, y: 15.5, width: 4, height: 4)).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Crisp 5-bar waveform mark with optional rounded corner badge (T = TUN, P = Proxy).
    private static func drawBarsMark(in rect: NSRect, badge: String?, active: Bool) {
        let barSpecs: [(x: CGFloat, y: CGFloat, h: CGFloat)] = [
            (0.0, 4.2, 3.0),
            (2.8, 2.2, 6.8),
            (5.6, 0.8, 10.8),
            (8.4, 3.0, 9.2),
            (11.2, 5.2, 5.8),
        ]
        let barWidth: CGFloat = 1.9
        NSColor.black.withAlphaComponent(active ? 1.0 : 0.72).setFill()
        for spec in barSpecs {
            let barRect = NSRect(
                x: rect.minX + spec.x,
                y: rect.minY + spec.y,
                width: barWidth,
                height: spec.h)
            NSBezierPath(roundedRect: barRect, xRadius: barWidth / 2, yRadius: barWidth / 2).fill()
        }

        if let badge {
            let badgeRect = NSRect(x: rect.minX + 9.2, y: rect.minY + 0.0, width: 7.4, height: 7.4)
            NSGraphicsContext.current?.saveGraphicsState()
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(roundedRect: badgeRect.insetBy(dx: -0.9, dy: -0.9), xRadius: 2.3, yRadius: 2.3).fill()
            NSGraphicsContext.current?.restoreGraphicsState()

            NSColor.black.setFill()
            NSBezierPath(roundedRect: badgeRect, xRadius: 1.8, yRadius: 1.8).fill()

            NSGraphicsContext.current?.saveGraphicsState()
            NSGraphicsContext.current?.compositingOperation = .clear
            let letterAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 5.8, weight: .heavy),
                .foregroundColor: NSColor.black,
            ]
            let s = badge as NSString
            let size = s.size(withAttributes: letterAttrs)
            s.draw(
                at: NSPoint(x: badgeRect.midX - size.width / 2, y: badgeRect.midY - size.height / 2 + 0.1),
                withAttributes: letterAttrs)
            NSGraphicsContext.current?.restoreGraphicsState()
        }
    }
}
