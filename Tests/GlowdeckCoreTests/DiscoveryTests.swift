import Foundation
import Testing
@testable import GlowdeckCore

struct DiscoveryTests {
    /// A light that comes back at a new IP (DHCP) must be reported again so the manager swaps its handle.
    @Test func yeelightAtNewAddressIsReportedAgain() {
        let found = Found()
        let p = YeelightProvider()
        p.start(ProviderContext(found: found.add, needsPairing: { _ in }, paired: { _ in }))
        func reply(_ ip: String) -> String {
            "HTTP/1.1 200 OK\r\nLocation: yeelight://\(ip):55443\r\nid: 0x000000000015243f\r\nmodel: color\r\nsupport: get_prop set_rgb\r\nname: Desk\r\n"
        }
        p.handle(reply("192.168.1.20"))
        p.handle(reply("192.168.1.20"))
        #expect(found.addresses == ["192.168.1.20"])
        p.handle(reply("192.168.1.31"))
        #expect(found.addresses == ["192.168.1.20", "192.168.1.31"])
        #expect(Set(found.ids).count == 1)
    }
}

private final class Found: @unchecked Sendable {
    var ids: [String] = []
    var addresses: [String] = []
    func add(_ d: LightDevice) { ids.append(d.id); addresses.append(d.address) }
}
