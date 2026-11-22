import XCTest
import AppKit
@testable import AgentSessions

@MainActor
final class ZoomableImageViewTests: XCTestCase {
    private func image(_ width: CGFloat, _ height: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            NSColor.systemBlue.setFill(); rect.fill(); return true
        }
    }

    /// The image fits the pane inside a 20 pt margin, and a full image is never
    /// scaled past its own size.
    func testFitsThePaneButDoesNotUpscaleAFullImage() {
        let view = ZoomableImageScrollView()
        view.frame = NSRect(x: 0, y: 0, width: 540, height: 290)
        view.show(image(1000, 500), itemID: "a", allowsUpscaleToFit: false)
        XCTAssertEqual(view.magnification, 0.5, accuracy: 0.001)

        view.show(image(100, 100), itemID: "b", allowsUpscaleToFit: false)
        XCTAssertEqual(view.magnification, 1, accuracy: 0.001)

        // A thumbnail standing in for the full image fills the pane.
        view.show(image(100, 100), itemID: "c", allowsUpscaleToFit: true)
        XCTAssertEqual(view.magnification, 2.5, accuracy: 0.001)
    }

    func testFollowsThePaneSizeUntilTheUserZooms() {
        let view = ZoomableImageScrollView()
        view.frame = NSRect(x: 0, y: 0, width: 540, height: 290)
        view.show(image(1000, 500), itemID: "a", allowsUpscaleToFit: false)
        view.setFrameSize(NSSize(width: 1040, height: 540))
        XCTAssertEqual(view.magnification, 1, accuracy: 0.001)
    }
}
