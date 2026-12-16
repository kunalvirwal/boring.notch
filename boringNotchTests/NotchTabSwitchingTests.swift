import XCTest
@testable import boringNotch

final class NotchTabSwitchingTests: XCTestCase {
    private let a = NotchViews.extensionTab(ExtensionTabID(providerID: "com.example.a", localID: "one"))
    private let b = NotchViews.extensionTab(ExtensionTabID(providerID: "com.example.b", localID: "two"))

    func testStepsThroughTabsInStripOrder() {
        let tabs: [NotchViews] = [.home, .shelf, a, b]
        XCTAssertEqual(NotchViews.home.adjacent(in: tabs, step: 1), .shelf)
        XCTAssertEqual(NotchViews.shelf.adjacent(in: tabs, step: 1), a)
        XCTAssertEqual(a.adjacent(in: tabs, step: 1), b)
        XCTAssertEqual(b.adjacent(in: tabs, step: -1), a)
        XCTAssertEqual(NotchViews.shelf.adjacent(in: tabs, step: -1), .home)
    }

    func testWrapsAtBothEnds() {
        let tabs: [NotchViews] = [.home, .shelf, a]
        XCTAssertEqual(a.adjacent(in: tabs, step: 1), .home)
        XCTAssertEqual(NotchViews.home.adjacent(in: tabs, step: -1), a)
    }

    func testSelectionMissingFromTabsMovesToAnEnd() {
        // The shelf can be turned off while it is selected.
        let tabs: [NotchViews] = [.home, a, b]
        XCTAssertEqual(NotchViews.shelf.adjacent(in: tabs, step: 1), .home)
        XCTAssertEqual(NotchViews.shelf.adjacent(in: tabs, step: -1), b)
    }

    func testNothingToSwitchTo() {
        XCTAssertNil(NotchViews.home.adjacent(in: [.home], step: 1))
        XCTAssertNil(NotchViews.home.adjacent(in: [], step: 1))
        XCTAssertNil(NotchViews.home.adjacent(in: [.home, .shelf], step: 0))
        XCTAssertEqual(NotchViews.shelf.adjacent(in: [.home], step: 1), .home)
    }
}
