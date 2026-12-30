import Foundation
import Network

/// iOS asks once whether an app may reach the other devices in its Wi-Fi, at the first packet to one of them. Two phones at home need that to
/// talk directly. Without this the question would come in the middle of the first call, and that call would go the long way round.
enum LocalNetwork {
    /// There is no way to ask for it but to try: one empty packet to the first address of the Wi-Fi, usually the router, which throws it away.
    static func ask() {
        guard let router = firstAddress() else { return }
        let connection = NWConnection(host: .ipv4(router), port: .init(integerLiteral: 9), using: .udp)
        connection.start(queue: .main)
        connection.send(content: Data([0]), completion: .contentProcessed { _ in connection.cancel() })
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { connection.cancel() }
    }

    private static func firstAddress() -> IPv4Address? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        for entry in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let one = entry?.pointee, String(cString: one.ifa_name) == "en0", one.ifa_addr?.pointee.sa_family == UInt8(AF_INET),
                  let address = one.ifa_addr, let mask = one.ifa_netmask else { continue }
            func number(_ pointer: UnsafeMutablePointer<sockaddr>) -> UInt32 {
                pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            }
            let first = (number(address) & number(mask)) + 1
            return IPv4Address(withUnsafeBytes(of: first.bigEndian) { Data($0) })
        }
        return nil
    }
}
