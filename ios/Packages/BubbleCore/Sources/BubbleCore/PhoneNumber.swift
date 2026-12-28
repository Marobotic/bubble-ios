import Foundation
import PhoneNumberKit

/// A Bubble number on the wire: always E.164 (CONTRACT.md §2).
public struct PhoneNumber: Hashable, Codable, Sendable, Identifiable, CustomStringConvertible {
    public let e164: String
    public var id: String { e164 }
    public var description: String { e164 }

    public init?(e164: String) {
        guard e164.range(of: #"^\+[1-9][0-9]{6,14}$"#, options: .regularExpression) != nil else { return nil }
        self.e164 = e164
    }
}

public enum Numbers {
    // PhoneNumberKit is costly to create and not thread safe: one instance, one lock.
    private static let utility = PhoneNumberUtility()
    private static let lock = NSLock()

    private static let home = Live<String?>(nil)

    /// The contract's default region: the own number's, before verification the locale's.
    public static var deviceRegion: String { home.value ?? Locale.current.region?.identifier ?? "US" }

    public static func setHomeRegion(_ region: String?) { home.update { $0 = region } }

    public static func region(of number: PhoneNumber) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let parsed = try? utility.parse(number.e164, withRegion: "US", ignoreType: true, ignorePrefixValidation: true) else {
            return nil
        }
        return utility.getRegionCode(of: parsed) ?? utility.mainCountry(forCode: parsed.countryCode)
    }

    /// Contract rule: parses and is *possible* (not necessarily assigned) → E.164.
    /// nil means "not a Bubble number" (short code, alphanumeric sender): keep the raw string.
    public static func normalize(_ raw: String, region: String = deviceRegion) -> PhoneNumber? {
        let text = trimmed(raw)
        // "VERIFY2345678" is a sender's name, not a number.
        if text.first?.isLetter == true { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let parsed = try? utility.parse(text, withRegion: region, ignoreType: true, ignorePrefixValidation: true) else {
            return nil
        }
        let e164 = utility.format(parsed, toType: .e164)
        // Canada has 7-digit company numbers, so a local "555-1234" would pass; the contract
        // (§2, IS_POSSIBLE_LOCAL_ONLY is not possible) wants ten digits after +1.
        if parsed.countryCode == 1 && e164.count != 12 { return nil }
        return PhoneNumber(e164: e164)
    }

    private static func trimmed(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasPrefix("tel:") ? String(text.dropFirst(4)) : text
    }

    /// One spelling per number: E.164 when it is a full number. A short or local one loses what people
    /// write between the digits ("555-1234" is "5551234"); a sender with a letter stays as it came.
    public static func address(_ raw: String, region: String = deviceRegion) -> String {
        if let number = normalize(raw, region: region) { return number.e164 }
        let text = trimmed(raw)
        let bare = String(text.compactMap { character -> Character? in
            if character.isWhitespace || ".()[]".contains(character) { return nil }
            guard let kind = character.unicodeScalars.first?.properties else { return character }
            if kind.generalCategory == .dashPunctuation { return nil }
            // Arabic digits and the like, but not words for numbers.
            if kind.numericType == .decimal, let digit = character.wholeNumberValue { return Character(String(digit)) }
            return character
        })
        return bare.range(of: "^[+*#]?[0-9]+$", options: .regularExpression) == nil ? text : bare
    }

    /// For showing a number: national form inside `region`, international otherwise (or with no region).
    public static func display(_ number: PhoneNumber, region: String? = deviceRegion) -> String {
        lock.lock()
        defer { lock.unlock() }
        // An E.164 string carries its own country code; the parse region does not matter.
        guard let parsed = try? utility.parse(number.e164, withRegion: "US", ignoreType: true, ignorePrefixValidation: true) else {
            return number.e164
        }
        let sameCountry = region.flatMap { utility.countryCode(for: $0) } == parsed.countryCode
        return utility.format(parsed, toType: sameCountry ? .national : .international)
    }

    /// Formats what has been typed so far.
    public static func formatPartial(_ typed: String, region: String = deviceRegion) -> String {
        lock.lock()
        defer { lock.unlock() }
        // `*` and `#` codes are not numbers; leave them as typed.
        if typed.contains(where: { $0 == "*" || $0 == "#" }) { return typed }
        return PartialFormatter(utility: utility, defaultRegion: region).formatPartial(typed)
    }
}
