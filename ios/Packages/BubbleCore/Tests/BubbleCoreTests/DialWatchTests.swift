import XCTest
@testable import BubbleCore

final class DialWatchTests: XCTestCase {
    /// What the app sees, one look every tenth of a second, until it is decided. The verdict, and after how many looks.
    private func watch(_ looks: [(DialWatch.App, Bool)]) -> (DialWatch.Verdict, Int) {
        var watch = DialWatch()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for (index, look) in looks.enumerated() {
            let verdict = watch.look(look.0, calling: look.1, at: start.addingTimeInterval(Double(index) / 10))
            if verdict != .undecided { return (verdict, index) }
        }
        return (.undecided, looks.count)
    }

    private func times(_ count: Int, _ app: DialWatch.App, calling: Bool = false) -> [(DialWatch.App, Bool)] {
        Array(repeating: (app, calling), count: count)
    }

    func testCancelIsNoticedSoon() {
        let (verdict, looks) = watch(times(5, .inFront) + times(100, .covered) + times(100, .inFront))
        XCTAssertEqual(verdict, .cancelled)
        XCTAssertLessThanOrEqual(looks - 105, 16)
    }

    func testACallIsACall() {
        // The app is in front for a moment between the question and the call.
        XCTAssertEqual(watch(times(30, .covered) + times(10, .inFront) + times(1, .away)).0, .called)
        XCTAssertEqual(watch(times(30, .covered) + times(1, .inFront, calling: true)).0, .called)
        // Covered once more: the time in front starts again.
        XCTAssertEqual(watch(times(3, .covered) + times(10, .inFront) + times(3, .covered) + times(10, .inFront)).0, .undecided)
    }

    func testNothingIsDecidedWhileTheQuestionIsOpenOrHasNotCome() {
        XCTAssertEqual(watch(times(300, .covered)).0, .undecided)
        XCTAssertEqual(watch(times(300, .inFront)).0, .undecided)
    }

    func testEveryFailureOfEnablingIsOnePlainSentence() {
        let all: [BubbleError] = [.hiddenNumber, .tooLate, .noMobileNetwork] + BubbleError.Missing.allCases.map { .cannotEnable($0) }
        for error in all {
            let text = error.localizedDescription
            XCTAssertEqual(text.filter { ".!?".contains($0) }.count, 1, text)
            XCTAssertTrue(text.hasSuffix("."), text)
        }
        XCTAssertEqual(Set(all.map(\.localizedDescription)).count, all.count)
    }
}
