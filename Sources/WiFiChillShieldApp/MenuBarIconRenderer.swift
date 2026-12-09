import AppKit
import WiFiChillShieldCore

/// Renders crisp Retina vector outline icons (18x18pt) for the macOS top-right menu bar.
enum MenuBarIconRenderer {
    enum VisualStyle: Equatable, Hashable {
        case secureGreenOutline
        case captiveAmberOutline
        case neutralLocalOutline
        case offlineSlashedOutline
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cachedImages: [VisualStyle: NSImage] = [:]

    static func visualStyle(for state: ProtectionState, connectedToDaemon: Bool) -> VisualStyle {
        guard connectedToDaemon else {
            return .neutralLocalOutline
        }
        switch state {
        case .secureDNSActive:
            return .secureGreenOutline
        case .probingLocalDNS, .captivePortalWaiting, .verifyingDoH:
            return .captiveAmberOutline
        case .pausedLocalDNS:
            return .neutralLocalOutline
        case .offline, .error:
            return .offlineSlashedOutline
        }
    }

    static func image(for style: VisualStyle) -> NSImage {
        if let cached = cacheLock.withLock({ cachedImages[style] }) {
            return cached
        }
        let rendered = renderImage(for: style)
        cacheLock.withLock {
            cachedImages[style] = rendered
        }
        return rendered
    }

    private static func renderImage(for style: VisualStyle) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            let strokeColor: NSColor
            switch style {
            case .secureGreenOutline:
                // Bright, crisp green outline visible on both Light & Dark macOS menu bars
                strokeColor = NSColor(srgbRed: 0.16, green: 0.80, blue: 0.34, alpha: 1.0)
            case .captiveAmberOutline:
                strokeColor = NSColor(srgbRed: 0.98, green: 0.62, blue: 0.08, alpha: 1.0)
            case .neutralLocalOutline:
                strokeColor = NSColor.labelColor
            case .offlineSlashedOutline:
                strokeColor = NSColor.labelColor.withAlphaComponent(0.60)
            }

            strokeColor.setStroke()

            // Minimalist shield outline (crisp 1.55pt stroke)
            let shield = NSBezierPath()
            shield.lineWidth = 1.55
            shield.lineJoinStyle = .round
            shield.lineCapStyle = .round

            let midX = rect.midX
            shield.move(to: NSPoint(x: midX, y: 15.6))
            shield.line(to: NSPoint(x: 14.5, y: 13.6))
            shield.line(to: NSPoint(x: 14.5, y: 8.7))
            shield.curve(
                to: NSPoint(x: midX, y: 2.4),
                controlPoint1: NSPoint(x: 14.5, y: 5.4),
                controlPoint2: NSPoint(x: 11.7, y: 3.3)
            )
            shield.curve(
                to: NSPoint(x: 3.5, y: 8.7),
                controlPoint1: NSPoint(x: 6.3, y: 3.3),
                controlPoint2: NSPoint(x: 3.5, y: 5.4)
            )
            shield.line(to: NSPoint(x: 3.5, y: 13.6))
            shield.close()
            shield.stroke()

            switch style {
            case .secureGreenOutline:
                // Small crisp checkmark inside the green outline shield
                let check = NSBezierPath()
                check.lineWidth = 1.55
                check.lineCapStyle = .round
                check.lineJoinStyle = .round
                check.move(to: NSPoint(x: 6.6, y: 9.0))
                check.line(to: NSPoint(x: 8.4, y: 7.2))
                check.line(to: NSPoint(x: 11.7, y: 11.0))
                check.stroke()

            case .captiveAmberOutline:
                // Three subtle probing dots / horizontal dash inside shield
                let dot = NSBezierPath()
                dot.lineWidth = 1.6
                dot.lineCapStyle = .round
                dot.move(to: NSPoint(x: 6.8, y: 9.0))
                dot.line(to: NSPoint(x: 11.2, y: 9.0))
                dot.stroke()

            case .neutralLocalOutline:
                // Empty clean shield outline indicating local DHCP DNS
                break

            case .offlineSlashedOutline:
                // Subtle diagonal slash across shield indicating offline/error
                let slash = NSBezierPath()
                slash.lineWidth = 1.5
                slash.lineCapStyle = .round
                slash.move(to: NSPoint(x: 4.0, y: 4.0))
                slash.line(to: NSPoint(x: 14.0, y: 14.0))
                slash.stroke()
            }

            return true
        }

        // Non-template for colored outlines so macOS preserves the green/amber outline color.
        switch style {
        case .secureGreenOutline, .captiveAmberOutline:
            image.isTemplate = false
        case .neutralLocalOutline, .offlineSlashedOutline:
            image.isTemplate = true
        }
        return image
    }
}
