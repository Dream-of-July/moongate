import XCTest
@testable import MoongateRemoteCore

/// The local channel: what one end seals only the other end opens, in order.
final class LanChannelTests: XCTestCase {
    private let ticket = LanTicket.fresh(port: 50_000, addresses: ["192.168.1.20"])

    private func body(_ frame: Data) throws -> Data {
        let length = try LanSession.frameLength(frame.prefix(4))
        XCTAssertEqual(frame.count, 4 + length)
        return frame.dropFirst(4)
    }

    func testFramesOpenOnTheOtherEndInOrder() throws {
        let salt = LanSession.salt()
        var phone = LanSession(ticketKey: ticket.key, salt: salt, isPhone: true)
        var mac = LanSession(ticketKey: ticket.key, salt: salt, isPhone: false)
        let request = Data("read".utf8)
        XCTAssertEqual(try mac.open(body(phone.seal(request))), request)
        let chunks = (0..<3).map { Data(repeating: UInt8($0), count: 1000) }
        let sealed = try chunks.map { try mac.seal($0) }
        XCTAssertEqual(try sealed.map { try phone.open(body($0)) }, chunks)
    }

    func testAChangedReorderedOrForeignFrameDoesNotOpen() throws {
        let salt = LanSession.salt()
        var phone = LanSession(ticketKey: ticket.key, salt: salt, isPhone: true)
        var mac = LanSession(ticketKey: ticket.key, salt: salt, isPhone: false)
        let first = try body(mac.seal(Data("one".utf8)))
        let second = try body(mac.seal(Data("two".utf8)))

        var changed = second
        changed[changed.startIndex] ^= 1
        var copy = phone
        XCTAssertThrowsError(try copy.open(changed))
        copy = phone
        XCTAssertThrowsError(try copy.open(second), "Out of order")
        XCTAssertEqual(try phone.open(first), Data("one".utf8))

        // Another connection's salt, or the phone's own frame sent back.
        var stranger = LanSession(ticketKey: ticket.key, salt: LanSession.salt(), isPhone: true)
        XCTAssertThrowsError(try stranger.open(first))
        var echo = LanSession(ticketKey: ticket.key, salt: salt, isPhone: true)
        let own = try body(echo.seal(Data("x".utf8)))
        var phoneAgain = LanSession(ticketKey: ticket.key, salt: salt, isPhone: true)
        XCTAssertThrowsError(try phoneAgain.open(own))
    }

    func testTheOpeningCarriesTheTicketAndSalt() throws {
        let salt = LanSession.salt()
        let parsed = try LanSession.parseOpening(LanSession.opening(ticketID: ticket.id, salt: salt))
        XCTAssertEqual(parsed.ticketID, ticket.id)
        XCTAssertEqual(parsed.salt, salt)
        XCTAssertThrowsError(try LanSession.parseOpening(Data("GET / HTTP/1.1\r\n\r\n".utf8)))
        XCTAssertThrowsError(try LanSession.frameLength(Data([0xFF, 0xFF, 0xFF, 0xFF])), "No unbounded frames")
    }

    func testTicketsAreFreshAndRoundTrip() throws {
        let other = LanTicket.fresh(port: 50_000, addresses: [])
        XCTAssertNotEqual(ticket.id, other.id)
        XCTAssertNotEqual(ticket.key, other.key)
        XCTAssertEqual(ticket.key.count, 32)
        XCTAssertEqual(try RemoteJSON.decoder.decode(LanTicket.self, from: RemoteJSON.encoder.encode(ticket)), ticket)
        XCTAssertEqual(try RemoteJSON.decoder.decode(RemoteRequest.self, from: RemoteJSON.encoder.encode(RemoteRequest.lan)), .lan)
    }
}
