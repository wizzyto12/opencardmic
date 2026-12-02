import XCTest
@testable import OpenCardMic

final class RelativeTimeTests: XCTestCase {
    func testRelative() {
        let now = Date()
        XCTAssertFalse(Fmt.relative(now.addingTimeInterval(-120), now: now).isEmpty)
        XCTAssertFalse(Fmt.relative(now.addingTimeInterval(500), now: now).contains("in "))
    }

    func testNoStrayFullStopsInRelativeTimes() {
        let now = Date()
        XCTAssertEqual(Fmt.relative(now.addingTimeInterval(-30), now: now), "just now")
        XCTAssertEqual(Fmt.relative(now.addingTimeInterval(-300), now: now), "5 min ago")
        XCTAssertEqual(Fmt.relative(now.addingTimeInterval(-7200), now: now), "2 h ago")
        XCTAssertEqual(Fmt.relative(now.addingTimeInterval(-3 * 86400), now: now), "3 days ago")
        XCTAssertEqual(Fmt.relative(now.addingTimeInterval(-86400), now: now), "1 day ago")
        XCTAssertEqual(Fmt.plain("5 min. ago"), "5 min ago")
        XCTAssertEqual(Fmt.plain("2 hr. ago"), "2 h ago")
        XCTAssertEqual(Fmt.plain("3 days ago"), "3 days ago")
    }
}
