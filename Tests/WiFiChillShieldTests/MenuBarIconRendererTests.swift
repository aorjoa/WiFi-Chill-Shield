import XCTest
import AppKit
@testable import WiFiChillShieldApp
@testable import WiFiChillShieldCore

final class MenuBarIconRendererTests: XCTestCase {
    func testVisualStyleMappingForAllProtectionStates() {
        XCTAssertEqual(
            MenuBarIconRenderer.visualStyle(for: .secureDNSActive, connectedToDaemon: true),
            .secureGreenOutline
        )
        XCTAssertEqual(
            MenuBarIconRenderer.visualStyle(for: .probingLocalDNS, connectedToDaemon: true),
            .captiveAmberOutline
        )
        XCTAssertEqual(
            MenuBarIconRenderer.visualStyle(for: .captivePortalWaiting, connectedToDaemon: true),
            .captiveAmberOutline
        )
        XCTAssertEqual(
            MenuBarIconRenderer.visualStyle(for: .verifyingDoH, connectedToDaemon: true),
            .captiveAmberOutline
        )
        XCTAssertEqual(
            MenuBarIconRenderer.visualStyle(for: .pausedLocalDNS, connectedToDaemon: true),
            .neutralLocalOutline
        )
        XCTAssertEqual(
            MenuBarIconRenderer.visualStyle(for: .offline, connectedToDaemon: true),
            .offlineSlashedOutline
        )
        XCTAssertEqual(
            MenuBarIconRenderer.visualStyle(for: .error("Port 53 in use"), connectedToDaemon: true),
            .offlineSlashedOutline
        )
        // Disconnected from helper always falls back to neutral outline
        XCTAssertEqual(
            MenuBarIconRenderer.visualStyle(for: .secureDNSActive, connectedToDaemon: false),
            .neutralLocalOutline
        )
    }

    func testRenderedIconDimensionsAndTemplateFlags() {
        let green = MenuBarIconRenderer.image(for: .secureGreenOutline)
        XCTAssertEqual(green.size, NSSize(width: 18, height: 18))
        XCTAssertFalse(green.isTemplate, "Green outline must disable template mode to preserve color")

        let amber = MenuBarIconRenderer.image(for: .captiveAmberOutline)
        XCTAssertEqual(amber.size, NSSize(width: 18, height: 18))
        XCTAssertFalse(amber.isTemplate, "Amber outline must disable template mode to preserve color")

        let neutral = MenuBarIconRenderer.image(for: .neutralLocalOutline)
        XCTAssertEqual(neutral.size, NSSize(width: 18, height: 18))
        XCTAssertTrue(neutral.isTemplate)

        let offline = MenuBarIconRenderer.image(for: .offlineSlashedOutline)
        XCTAssertEqual(offline.size, NSSize(width: 18, height: 18))
        XCTAssertTrue(offline.isTemplate)
    }

    func testGreenOutlineRendersVisibleGreenPixels() throws {
        let image = MenuBarIconRenderer.image(for: .secureGreenOutline)
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else {
            XCTFail("Failed to rasterize menu bar icon")
            return
        }

        var foundGreenPixel = false
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                    if color.alphaComponent > 0.5 && color.greenComponent > 0.6 && color.greenComponent > color.redComponent * 2 {
                        foundGreenPixel = true
                        break
                    }
                }
            }
            if foundGreenPixel { break }
        }
        XCTAssertTrue(foundGreenPixel, "Expected green outline stroke pixels in rendered secureDNSActive icon")
    }
}
