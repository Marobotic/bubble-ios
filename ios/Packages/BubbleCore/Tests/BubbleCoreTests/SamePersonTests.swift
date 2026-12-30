import BubbleCore
import XCTest

final class SamePersonTests: XCTestCase {
    private let one = PhoneNumber(e164: "+14155550170")!
    private let two = PhoneNumber(e164: "+14155550171")!
    private let three = PhoneNumber(e164: "+14155550172")!
    private func at(_ time: Double) -> Date { Date(timeIntervalSince1970: time) }

    func testTheNewestNumber() {
        var people = SamePerson(changes: [.init(was: one, now: two, date: at(1))])
        XCTAssertEqual([one, two, three].map(people.newest), [two, two, three])
        people.changes.append(.init(was: two, now: one, date: at(2)))
        XCTAssertEqual([one, two].map(people.newest), [one, one])
        people.changes.append(.init(was: one, now: three, date: at(3)))
        XCTAssertEqual(people.numbers(of: two), [one, two, three])
        XCTAssertEqual(people.newest(two), three)
    }

    func testWhomToCallBack() {
        let people = SamePerson(ends: [.init(number: two, date: at(5), stays: one)])
        XCTAssertEqual(people.reach(two, at: at(5)), one)
        XCTAssertEqual(people.reach(two, at: at(6)), two)
        let alone = SamePerson(ends: [.init(number: two, date: at(5), stays: nil)])
        XCTAssertEqual(alone.reach(two, at: at(4)), two)
    }

    func testWhoIsOfferedInThePhoneApp() {
        func contact(_ id: String, _ numbers: PhoneNumber...) -> Contact {
            Contact(id: id, givenName: id, numbers: numbers.map { .init(label: "mobile", raw: $0.e164) })
        }
        let book = [contact("mum", one, two), contact("ben", three)]
        XCTAssertEqual(book.callOffers(onBubble: [one, three], blocked: []), [CallOffer(number: one, contactID: "mum"), CallOffer(number: three, contactID: "ben")])
        XCTAssertEqual(book.callOffers(onBubble: [one, three], blocked: [three]), [CallOffer(number: one, contactID: "mum")])
        XCTAssertEqual(book.callOffers(onBubble: [], blocked: []), [])
        // Ben goes on from number two: his card stays, and leads there. Blocked with one is blocked with both.
        let changed = SamePerson(changes: [.init(was: three, now: two, date: at(1))])
        XCTAssertEqual([book[1]].callOffers(onBubble: [two], blocked: [], people: changed), [CallOffer(number: three, contactID: "ben")])
        XCTAssertEqual([book[1]].callOffers(onBubble: [two, three], blocked: [two], people: changed), [])
        // His number has a new owner, who is on Bubble too: not under Ben's name.
        XCTAssertEqual([book[1]].callOffers(onBubble: [three], blocked: [], people: SamePerson(ends: [.init(number: three, date: at(2), stays: nil)])), [])
    }

    func testAContactIsFoundByTheNewNumber() {
        let mum = Contact(givenName: "Mum", numbers: [.init(label: "mobile", raw: one.e164)])
        let people = SamePerson(changes: [.init(was: one, now: two, date: at(1))])
        let shown = [mum].map { $0.with(people) }
        XCTAssertEqual(shown.displayName(two), "Mum")
        XCTAssertEqual(shown[0].numbers.map(\.number), [two, one], "the newest first")
        XCTAssertEqual(shown[0].numbers.map(\.isLent), [true, false])
        XCTAssertEqual(mum.with(SamePerson()), mum)
    }
}
