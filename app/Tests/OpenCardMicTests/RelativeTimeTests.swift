import XCTest
@testable import OpenCardMic

final class RelativeTimeTests: XCTestCase {
    func testRelative() {
        let now = Date()
        XCTAssertFalse(Fmt.relative(now.addingTimeInterval(-120), now: now).isEmpty)
        XCTAssertFalse(Fmt.relative(now.addingTimeInterval(500), now: now).contains("in "))
    }
}
