import Foundation

/// Made-up people and conversations. Numbers are from the reserved 555-01xx range.
public struct SampleData: Sendable {
    public let me = PhoneNumber(e164: "+14155550100")!
    public var contacts: [Contact] = []
    public var bubbleNumbers: Set<PhoneNumber> = []
    public var threads: [ChatThread] = []
    public var messages: [String: [Message]] = [:]
    public var callLog: [CallLogEntry] = []
    public var blocked: Set<PhoneNumber> = []
    public var kept: [Kept] = []

    /// File names the app generates for sample photos and the sample video.
    public static let photoNames = ["sunset.jpg", "lake.jpg", "market.jpg", "trail.jpg"]
    public static let videoName = "clip.mp4"
    public static let documentName = "Budget.pdf"

    public static func number(_ suffix: Int) -> PhoneNumber {
        PhoneNumber(e164: String(format: "+141555501%02d", suffix))!
    }

    public init(now: Date = .now, mediaDirectory: URL = FileManager.default.temporaryDirectory) {
        let people: [(String, String, Int, Bool)] = [
            ("Ada", "Moreno", 1, true), ("Ben", "Okafor", 2, true), ("Chloe", "Lindqvist", 3, true),
            ("Dev", "Raman", 4, true), ("Elena", "Petrova", 5, true), ("Farid", "Haddad", 6, false),
            ("Grace", "Kim", 7, true), ("Hugo", "Silva", 8, true), ("Imani", "Brooks", 9, true),
            ("Jonas", "Weber", 10, false), ("Kaia", "Tanaka", 11, true), ("Leo", "Marchetti", 12, true),
            ("Mum", "", 13, true), ("Nadia", "Costa", 14, false), ("Priya", "Shah", 15, true),
            ("Theo", "Vance", 16, true), ("Corner Bakery", "", 17, false)
        ]
        contacts = people.map { given, family, suffix, _ in
            Contact(id: "c\(suffix)", givenName: given, familyName: family, numbers: [
                Contact.LabeledNumber(label: "mobile", raw: String(format: "(415) 555-01%02d", suffix), region: "US")
            ])
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        bubbleNumbers = Set(people.filter { $0.3 }.map { Self.number($0.2) })

        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        func photo(_ index: Int) -> Attachment {
            Attachment(id: "photo\(index)", mime: "image/jpeg", name: Self.photoNames[index], width: 900, height: 1200,
                       url: mediaDirectory.appendingPathComponent(Self.photoNames[index]))
        }
        let video = Attachment(id: "clip", mime: "video/mp4", name: Self.videoName, width: 720, height: 960,
                               durationMs: 3000, url: mediaDirectory.appendingPathComponent(Self.videoName))

        func direct(_ suffix: Int, unread: Int = 0, muted: Bool = false, pinned: Bool = false, _ lines: [Message]) {
            let other = Self.number(suffix)
            add(ChatThread(id: ChatThread.directID(me, other), members: [other], bubbleAvailable: bubbleNumbers.contains(other),
                           unread: unread, muted: muted, pinned: pinned), lines)
        }
        func group(_ name: String?, _ suffixes: [Int], unread: Int = 0, muted: Bool = false, _ lines: [Message]) {
            add(ChatThread(id: "g:" + UUID().uuidString.lowercased(), members: suffixes.map(Self.number), groupName: name,
                           isGroup: true, unread: unread, muted: muted), lines)
        }
        /// `from` 0 = me.
        func line(_ from: Int, _ minutes: Double, _ text: String, id: String = UUID().uuidString.lowercased(),
                  attachments: [Attachment] = [], reactions: [Reaction] = [], replyTo: String? = nil,
                  status: Message.Status = .read, edited: Bool = false, unsent: Bool = false) -> Message {
            Message(id: id, threadID: "", from: from == 0 ? nil : Self.number(from), date: ago(minutes), text: text,
                    attachments: attachments, reactions: reactions, replyTo: replyTo, status: status,
                    readAt: from == 0 && status == .read ? ago(minutes - 1) : nil, edited: edited, unsent: unsent)
        }

        direct(13, pinned: true, [
            line(13, 1600, "Are you still coming on Sunday?"),
            line(0, 1590, "Yes! I'll bring dessert."),
            line(13, 180, "Lovely. Your aunt is coming too."),
            line(0, 172, "Great, see you at 1", reactions: [Reaction(from: Self.number(13), emoji: "❤️")])
        ])
        direct(1, unread: 2, [
            line(0, 300, "How was the hike?"),
            line(1, 240, "", attachments: [photo(3)]),
            line(1, 239, "Worth every blister", id: "ada-hike"),
            line(0, 230, "That view!", reactions: [Reaction(from: Self.number(1), emoji: "😂")], replyTo: "ada-hike"),
            line(1, 12, "Next one is the ridge loop: https://example.com/ridge-loop"),
            line(1, 11, "You in?")
        ])
        group("Weekend trip", [2, 3, 4], unread: 1, [
            line(2, 2000, "I booked the cabin"),
            line(3, 1995, "🎉🎉", reactions: [Reaction(from: nil, emoji: "👍"), Reaction(from: Self.number(4), emoji: "👍")]),
            line(0, 1990, "Amazing. Who's driving?"),
            line(4, 90, "I can take four"),
            line(2, 30, "", attachments: [photo(1), photo(0), photo(2)])
        ])
        direct(4, [
            line(4, 500, "Can you send me the file from yesterday?"),
            line(0, 480, "", attachments: [Attachment(id: "doc", mime: "application/pdf", size: 182_000, name: Self.documentName,
                                               url: mediaDirectory.appendingPathComponent(Self.documentName))]),
            line(4, 470, "Thank you 🙏"),
            line(0, 460, "Any time", status: .failed)
        ])
        direct(5, [
            line(0, 3000, "Happy birthday! 🥳"),
            line(5, 2990, "Thank you!! Come by for cake", attachments: [video]),
            line(0, 2980, "", unsent: true),
            line(0, 2979, "Save me a slice", status: .delivered, edited: true)
        ])
        group(nil, [7, 8], muted: true, [
            line(7, 4000, "Lunch Thursday?"),
            line(8, 3990, "Works for me"),
            line(0, 3980, "Same")
        ])
        direct(9, [
            line(9, 5800, "The meeting moved to 3"),
            line(0, 5790, "Got it, thanks")
        ])
        direct(11, [
            line(0, 7300, "Did you finish the book?"),
            line(11, 7200, "Last chapter tonight. No spoilers!")
        ])
        direct(12, [line(12, 8700, "Ciao! Dinner next week?"), line(0, 8690, "Absolutely")])
        direct(6, [line(6, 9000, "Switching phones, text me for a while")])
        group("Climbing", [15, 16, 2], [
            line(15, 10000, "Wall at 7?"),
            line(16, 9990, "In"),
            line(0, 9980, "Running late, start without me")
        ])
        direct(10, [line(0, 15000, "Here is the address"), line(10, 14990, "Thanks!")])
        direct(16, [line(16, 20000, "Thanks for the lift 🚗")])

        callLog = [
            CallLogEntry(number: Self.number(13), direction: .incoming, date: ago(200), duration: 640),
            CallLogEntry(number: Self.number(1), video: true, direction: .incoming, missed: true, date: ago(320)),
            CallLogEntry(number: Self.number(3), direction: .outgoing, date: ago(900), duration: 75),
            CallLogEntry(number: Self.number(4), video: true, direction: .outgoing, date: ago(1500), duration: 1260),
            CallLogEntry(number: Self.number(2), direction: .incoming, missed: true, date: ago(2900)),
            CallLogEntry(number: Self.number(7), direction: .outgoing, date: ago(4400), duration: 30),
            CallLogEntry(number: Self.number(9), direction: .outgoing, date: ago(9000), duration: 120)
        ]

        let stranger = Self.number(18)
        blocked = [stranger]
        kept = [
            .call(CallLogEntry(number: stranger, direction: .incoming, missed: true, date: ago(95))),
            .message(Message(threadID: ChatThread.directID(me, stranger), from: stranger, date: ago(400),
                             text: "You have won a prize! Reply with your address to get it.", status: .delivered)),
            .call(CallLogEntry(number: stranger, video: true, direction: .incoming, missed: true, date: ago(1700))),
            .message(Message(threadID: ChatThread.directID(me, stranger), from: stranger, date: ago(3100), text: "Hello, is this still your number?",
                             status: .delivered))
        ]
    }

    private mutating func add(_ thread: ChatThread, _ lines: [Message]) {
        var thread = thread
        thread.lastActivity = lines.last?.date ?? .distantPast
        threads.append(thread)
        messages[thread.id] = lines.map {
            var message = $0
            message.threadID = thread.id
            return message
        }
    }
}
