import XCTest
@testable import DMShot

final class GIFViewerWindowTests: XCTestCase {
    func testPortraitReservesFooterOnShortDisplay() {
        let size = GIFViewerWindow.contentSize(image: .init(width: 1000, height: 1406),
                                               available: .init(width: 1024, height: 600),
                                               minimumWidth: 400)
        XCTAssertEqual(size, .init(width: 400, height: 600))
    }

    func testWidePreviewScalesBothDimensions() {
        let size = GIFViewerWindow.contentSize(image: .init(width: 1800, height: 900),
                                               available: .init(width: 800, height: 600),
                                               minimumWidth: 400)
        XCTAssertEqual(size, .init(width: 800, height: 444))
    }
}
