import XCTest
@testable import BubbleCore

final class PhoneNumberTests: XCTestCase {
    func testLocalNumberGetsTheRegionsCode() {
        // 555 numbers are possible but not assigned: the contract accepts them.
        XCTAssertEqual(Numbers.normalize("(415) 555-0101", region: "US")?.e164, "+14155550101")
        XCTAssertEqual(Numbers.normalize("555 123 4567", region: "US")?.e164, "+15551234567")
        XCTAssertEqual(Numbers.normalize("07400 123456", region: "GB")?.e164, "+447400123456")
    }

    func testInternationalNumberIgnoresTheRegion() {
        XCTAssertEqual(Numbers.normalize("+44 20 7946 0958", region: "US")?.e164, "+442079460958")
        XCTAssertEqual(Numbers.normalize("+1 415 555 0101", region: "GB")?.e164, "+14155550101")
    }

    func testShortCodesAndSendersAreNotBubbleNumbers() {
        XCTAssertNil(Numbers.normalize("22000", region: "US"))
        XCTAssertNil(Numbers.normalize("AMAZON", region: "US"))
        XCTAssertNil(Numbers.normalize("", region: "US"))
    }

    /// A local number is not a Bubble number, even where 7 digits can be one.
    func testLocalNumberWithoutAreaCodeStaysRaw() {
        XCTAssertNil(Numbers.normalize("555-1234", region: "CA"))
        XCTAssertNil(Numbers.normalize("555-1234", region: "US"))
        XCTAssertEqual(Numbers.normalize("(416) 555-0101", region: "CA")?.e164, "+14165550101")
    }

    func testE164Shape() {
        XCTAssertNotNil(PhoneNumber(e164: "+15551234567"))
        XCTAssertNil(PhoneNumber(e164: "15551234567"))
        XCTAssertNil(PhoneNumber(e164: "+05551234567"))
        XCTAssertNil(PhoneNumber(e164: "+1555"))
    }

    /// Two spellings of a short or local number are one address; a sender's name stays as it came.
    func testNumbersThatAreNotFullLoseTheirSeparators() {
        for spelling in ["555-1234", "5551234", "555 1234", "555.1234", " (555) 1234 ", "tel:555-1234", "555\u{2013}1234"] {
            XCTAssertEqual(Numbers.address(spelling, region: "US"), "5551234", spelling)
        }
        XCTAssertEqual(Numbers.address("22 000", region: "US"), "22000")
        XCTAssertEqual(Numbers.address("*123#", region: "US"), "*123#")
        XCTAssertEqual(Numbers.address("#31", region: "US"), "#31")
        XCTAssertEqual(Numbers.address("\u{0661}\u{0669}\u{0667}\u{0667}\u{0667}", region: "EG"), "19777")
        XCTAssertEqual(Numbers.address("AMAZON", region: "US"), "AMAZON")
        XCTAssertEqual(Numbers.address("My-Bank 24", region: "US"), "My-Bank 24")
        XCTAssertEqual(Numbers.address("VERIFY2345678", region: "US"), "VERIFY2345678")
        XCTAssertNil(Numbers.normalize("VERIFY2345678", region: "US"))
        XCTAssertEqual(Numbers.address("(415) 555-0101", region: "US"), "+14155550101")
    }

    func testASavedShortNumberIsDialledWithoutSeparators() {
        let entry = Contact.LabeledNumber(label: "work", raw: "555-1234", region: "US")
        XCTAssertNil(entry.number)
        XCTAssertEqual(entry.raw, "555-1234")
        XCTAssertEqual(entry.address, "5551234")
    }

    func testDisplay() {
        let number = PhoneNumber(e164: "+14155550101")!
        XCTAssertEqual(Numbers.display(number, region: "US"), "(415) 555-0101")
        XCTAssertTrue(Numbers.display(number, region: "GB").hasPrefix("+1 "))
        XCTAssertTrue(Numbers.display(number, region: nil).hasPrefix("+1 "))
    }

    func testFormattingAsTyped() {
        XCTAssertEqual(Numbers.formatPartial("4155550101", region: "US"), "(415) 555-0101")
        XCTAssertEqual(Numbers.formatPartial("*123#", region: "US"), "*123#")
    }
}
