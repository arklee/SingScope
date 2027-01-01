import AppKit
import Monitor

enum MenuBarStyle: String, CaseIterable {
    case both = "图标和网速"
    case speeds = "仅网速"
    case icon = "仅图标"
}

@MainActor enum MenuBarRenderer {
    static func image(style: MenuBarStyle = .both, running: Bool, error: Bool, rate: Rate?) -> NSImage {
        let speeds = running && style != .icon
        let icon = !speeds || style != .speeds
        let offset: CGFloat = icon ? 20 : 0
        let image = NSImage(size: NSSize(width: offset + (speeds ? 54 : 0), height: 22), flipped: false) { _ in
            if icon {
                let heights: [CGFloat] = running ? [5, 11, 16, 9, 5] : [3, 5, 7, 5, 3]
                NSColor.black.withAlphaComponent(running ? 1 : 0.7).setFill()
                for (i, h) in heights.enumerated() {
                    let bar = NSRect(x: CGFloat(i) * 3.5 + 1, y: 11 - h / 2, width: 2.2, height: h)
                    NSBezierPath(roundedRect: bar, xRadius: 1.1, yRadius: 1.1).fill()
                }
                if error {
                    NSColor.black.setFill()
                    NSBezierPath(ovalIn: NSRect(x: 14, y: 16, width: 4, height: 4)).fill()
                }
            }
            if speeds {
                let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold)
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
                func line(_ arrow: String, _ value: Double?, y: CGFloat) {
                    let text = (value.map(Format.compactSpeed) ?? "—") as NSString
                    let width = text.size(withAttributes: attrs).width
                    (arrow as NSString).draw(at: NSPoint(x: offset, y: y), withAttributes: attrs)
                    text.draw(at: NSPoint(x: offset + 53 - width, y: y), withAttributes: attrs)
                }
                line("↑", rate?.up, y: 10.5)
                line("↓", rate?.down, y: 0)
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
