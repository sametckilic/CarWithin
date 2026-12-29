import XCTest
import TDSCarKitCore

final class JPEGTouchReaderTests: XCTestCase {
    private let down: [UInt8] = [1, 0, 0, 0, 0]
    private let edge: [UInt8] = [1, 1, 143, 0, 239]
    private let up = [UInt8](repeating: 0, count: 5)

    func testEverySplitAndCoalescedReports() {
        let stream = down + edge + up + up
        for split in 0...stream.count {
            var r = JPEGTouchReader(width: 400, height: 240)!
            var events = [JPEGTouchReader.Event]()
            r.feed(stream.prefix(split), nowMilliseconds: 0) { events.append($0) }
            r.feed(stream.dropFirst(split), nowMilliseconds: 1) { events.append($0) }
            XCTAssertEqual(events, [.contact(x: 0, y: 0), .contact(x: 1, y: 1), .release])
        }
    }

    func testMalformedInputEndsSession() {
        let invalid: [[UInt8]] = [[2,0,0,0,0], [1,1,144,0,0], [1,0,0,0,240]]
        for report in invalid {
            var r = JPEGTouchReader(width: 400, height: 240)!
            var events = [JPEGTouchReader.Event]()
            r.feed(down + report + edge, nowMilliseconds: 0) { events.append($0) }
            r.feed(down, nowMilliseconds: 1) { events.append($0) }
            XCTAssertEqual(events, [.contact(x: 0, y: 0), .release, .invalid])
        }
    }

    func testHoldRefreshTimeoutAndDisconnect() {
        var r = JPEGTouchReader(width: 400, height: 240)!
        r.feed(down, nowMilliseconds: 0) { _ in }
        r.feed(down, nowMilliseconds: 100) { _ in }
        XCTAssertNil(r.expire(nowMilliseconds: 599))
        XCTAssertEqual(r.expire(nowMilliseconds: 600), .release)
        XCTAssertNil(r.expire(nowMilliseconds: 601))
        r.feed(edge + [1], nowMilliseconds: 700) { _ in }
        XCTAssertEqual(r.disconnect(), .release)
        XCTAssertNil(r.disconnect())
    }

    func testDimensions() {
        XCTAssertNil(JPEGTouchReader(width: 1, height: 240))
        XCTAssertNil(JPEGTouchReader(width: 400, height: 65537))
    }
}
