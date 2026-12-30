import BubbleCore
import XCTest
@testable import BubbleNet

/// Every frame in CONTRACT.md §5 survives decode → encode unchanged.
final class WireTests: XCTestCase {
    private let id = "0b6c2a1e-6f0b-4a57-9c3e-1d2f3a4b5c6d"

    private var frames: [String] {
        let conv = "d:+14155550100,+14155550101"
        let attachment = #"{"id":"\#(id)","mime":"image/jpeg","size":10,"name":"a.jpg","w":3,"h":4,"durMs":5}"#
        let events: [String] = [
            #"{"k":"msg","id":"\#(id)","conv":"\#(conv)","from":"+14155550101","ts":1700000000000,"text":"hi","attachments":[\#(attachment)],"replyTo":"\#(id)"}"#,
            #"{"k":"msg.edit","id":"\#(id)","conv":"\#(conv)","from":"+14155550101","ts":1,"text":"hello"}"#,
            #"{"k":"msg.unsend","id":"\#(id)","conv":"\#(conv)","from":"+14155550101","ts":1}"#,
            #"{"k":"react","msg":"\#(id)","conv":"\#(conv)","from":"+14155550101","ts":1,"emoji":"👍"}"#,
            #"{"k":"receipt","conv":"\#(conv)","from":"+14155550101","kind":"read","upTo":"\#(id)","ts":1}"#,
            #"{"k":"group","conv":"g:\#(id)","name":"Trip","members":["+14155550100","+14155550101"],"by":"+14155550101","ts":1,"change":"add"}"#,
            #"{"k":"call.missed","callId":"\#(id)","from":"+14155550101","video":true,"ts":1}"#,
            #"{"k":"profile","number":"+14155550101","name":"Ada","avatar":"\#(id)"}"#
        ]
        var list: [String] = [
            #"{"t":"msg.send","rid":"1","id":"\#(id)","conv":"\#(conv)","text":"hi","attachments":[\#(attachment)],"replyTo":"\#(id)"}"#,
            #"{"t":"msg.edit","rid":"1","id":"\#(id)","conv":"\#(conv)","text":"hello"}"#,
            #"{"t":"msg.unsend","rid":"1","id":"\#(id)","conv":"\#(conv)"}"#,
            #"{"t":"react","rid":"1","msg":"\#(id)","conv":"\#(conv)","emoji":"❤️"}"#,
            #"{"t":"receipt","rid":"1","conv":"\#(conv)","kind":"delivered","upTo":"\#(id)"}"#,
            #"{"t":"typing","conv":"\#(conv)","on":true}"#,
            #"{"t":"typing","conv":"\#(conv)","from":"+14155550101","on":false}"#,
            #"{"t":"ping"}"#, #"{"t":"pong"}"#, #"{"t":"ready"}"#,
            #"{"t":"ack","seq":41}"#,
            #"{"t":"ok","rid":"1","id":"\#(id)","ts":1700000000000}"#,
            #"{"t":"err","rid":"1","code":"not_registered","message":"This number is not on Bubble"}"#,
            #"{"t":"call.invite","rid":"1","callId":"\#(id)","to":"+14155550101","video":false}"#,
            #"{"t":"call.invite","callId":"\#(id)","from":"+14155550101","fromDevice":"\#(id)","video":true,"ts":1}"#,
            #"{"t":"call.ringing","callId":"\#(id)"}"#,
            #"{"t":"call.accept","callId":"\#(id)","from":"+14155550101","fromDevice":"\#(id)"}"#,
            #"{"t":"call.sdp","callId":"\#(id)","sdp":{"type":"offer","sdp":"v=0"}}"#,
            #"{"t":"call.ice","callId":"\#(id)","candidate":{"candidate":"candidate:1","sdpMid":"0","sdpMLineIndex":0}}"#,
            #"{"t":"call.state","callId":"\#(id)","video":true,"muted":false}"#,
            #"{"t":"call.end","callId":"\#(id)","reason":"answered_elsewhere"}"#
        ]
        for (index, event) in events.enumerated() { list.append(#"{"t":"ev","seq":\#(index + 1),"ev":\#(event)}"#) }
        return list
    }

    private func object(_ json: String) throws -> NSDictionary {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary)
    }

    func testFramesRoundTrip() throws {
        for json in frames {
            let frame = try XCTUnwrap(Frame.parse(json), json)
            XCTAssertEqual(try object(try frame.json()), try object(json), json)
        }
    }

    func testEveryEventKindIsUnderstood() throws {
        let events = frames.compactMap { Frame.parse($0)?.ev }
        XCTAssertEqual(events.count, 8)
        for event in events { XCTAssertNotNil(event.transportEvent(me: me), event.k) }
    }

    func testMyOwnMessageFromAnotherDevice() throws {
        let json = #"{"t":"ev","seq":1,"ev":{"k":"msg","id":"a","conv":"c","from":"+14155550100","ts":2000,"text":"x"}}"#
        guard case .message(let message)? = Frame.parse(json)?.ev?.transportEvent(me: me) else { return XCTFail() }
        XCTAssertTrue(message.isMine)
        XCTAssertEqual(message.date, Date(timeIntervalSince1970: 2))
    }

    func testRemovingAReactionSendsNull() throws {
        let frame = Frame("react") { $0.msg = "m"; $0.conv = "c" }
        XCTAssertTrue(try frame.json().contains(#""emoji":null"#))
    }

    func testRestPayloads() throws {
        let decoder = JSONDecoder()
        let turn = #"{"iceServers":[{"urls":["stun:a"]},{"urls":["turn:b"],"username":"u","credential":"c"}],"ttl":86400}"#
        let ice = try decoder.decode(IceServers.self, from: Data(turn.utf8))
        XCTAssertEqual(ice.iceServers.count, 2)
        XCTAssertEqual(try decoder.decode(IceServers.self, from: JSONEncoder().encode(ice)), ice)
        let group = #"{"conv":"g:1","name":null,"members":["+14155550100"],"ts":1}"#
        XCTAssertNil(try decoder.decode(GroupAnswer.self, from: Data(group.utf8)).name)
    }
}
