import XCTest
@testable import BubbleCore

final class PresentationTests: XCTestCase {
    private let other = PhoneNumber(e164: "+14155550101")!
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func message(_ seconds: Double, mine: Bool = false) -> Message {
        Message(threadID: "t", from: mine ? nil : other, date: start.addingTimeInterval(seconds), text: "x")
    }

    func testRunsAndTimeHeaders() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let rows = Transcript.rows([message(0), message(10), message(20, mine: true), message(3000, mine: true)], calendar: utc)
        XCTAssertEqual(rows.map(\.showsTime), [true, false, false, true])
        XCTAssertEqual(rows.map(\.startsRun), [true, false, true, true])
        XCTAssertEqual(rows.map(\.endsRun), [false, true, true, true])
    }

    func testEmojiOnly() {
        XCTAssertTrue("🎉🎉".isEmojiOnly)
        XCTAssertTrue("❤️".isEmojiOnly)
        XCTAssertFalse("1".isEmojiOnly)
        XCTAssertFalse("ok 👍".isEmojiOnly)
        XCTAssertFalse("👍👍👍👍".isEmojiOnly)
        XCTAssertFalse("".isEmojiOnly)
    }

    func testSectionsAndDialMatch() {
        let contacts = [
            Contact(givenName: "Ada", familyName: "Moreno", numbers: [.init(label: "mobile", raw: "(415) 555-0101", region: "US")]),
            Contact(givenName: "Élodie"),
            Contact(givenName: "7-Eleven")
        ]
        XCTAssertEqual(contacts.sections().map(\.letter), ["E", "M", "#"])
        XCTAssertEqual(contacts.dialMatch("555010")?.givenName, "Ada")
        XCTAssertNil(contacts.dialMatch("55"))
        XCTAssertEqual(contacts.matching("elev").map(\.givenName), ["7-Eleven"])
    }

    func testAnErrorIsShownOnce() {
        var gate = ErrorGate(quiet: 30)
        gate.report("No connection", now: start)
        XCTAssertEqual(gate.current, "No connection")
        gate.dismiss(now: start)
        for second in 1...20 { gate.report("No connection", now: start.addingTimeInterval(Double(second))) }
        XCTAssertNil(gate.current)
        gate.report("No connection", now: start.addingTimeInterval(31))
        XCTAssertEqual(gate.current, "No connection")
    }
}
