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

    func testCallsInARowAreOneRow() {
        let ada = SampleData.number(1), ben = SampleData.number(2)
        let log = [
            CallLogEntry(id: "1", number: ada, direction: .incoming, missed: true),
            CallLogEntry(id: "2", number: ada, direction: .incoming, missed: true),
            CallLogEntry(id: "3", number: ada, direction: .outgoing),
            CallLogEntry(id: "4", number: ben, direction: .outgoing),
            CallLogEntry(id: "5", number: ada, direction: .outgoing),
            CallLogEntry(id: "6", number: ada, video: true, direction: .outgoing)
        ]
        XCTAssertEqual(log.runs().map { $0.entries.map(\.id) }, [["1", "2"], ["3"], ["4"], ["5"], ["6"]])
        XCTAssertTrue([CallLogEntry]().runs().isEmpty)
        XCTAssertNil([CallLogEntry]().lastCalled)
    }

    /// Settings of an older build do not know the new keys.
    func testOldSettingsCanStillBeRead() throws {
        let old = #"{"sendReadReceipts":false,"notifications":true,"onboarded":true}"#
        let values = try JSONDecoder().decode(SettingsValues.self, from: Data(old.utf8))
        XCTAssertFalse(values.sendReadReceipts)
        XCTAssertTrue(values.onboarded)
        XCTAssertNil(values.videoQuality)
        XCTAssertNil(values.favourites)
    }
}
