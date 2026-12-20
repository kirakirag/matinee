import Foundation
import Testing
@testable import MatineeKit

struct SyncInviteTests {
    @Test func roundTripsThroughItsURL() throws {
        let invite = SyncInvite(code: "123456", deviceId: "A1B2", name: "Studio Mac", port: 47922, hosts: ["100.101.1.2", "192.168.1.20"])
        #expect(SyncInvite(url: invite.url) == invite)
    }

    @Test func rejectsAnythingIncomplete() {
        #expect(SyncInvite(url: URL(string: "https://example.com/?c=123456")!) == nil)
        #expect(SyncInvite(url: URL(string: "matinee-pair:?c=12345&p=47922&h=1.2.3.4")!) == nil)      // 5 digits
        #expect(SyncInvite(url: URL(string: "matinee-pair:?c=123456&p=0&h=1.2.3.4")!) == nil)         // no port
        #expect(SyncInvite(url: URL(string: "matinee-pair:?c=123456&p=47922&h=")!) == nil)            // no hosts
        #expect(SyncInvite(url: URL(string: "matinee-pair:?c=123%20456&p=47922&h=1.2.3.4")!)?.code == "123456")
    }

    @Test func reachableAddressesAreUsableIPv4() {
        for ip in SyncInvite.reachableAddresses() {
            #expect(ip.split(separator: ".").count == 4)
            #expect(!ip.hasPrefix("127.") && !ip.hasPrefix("169.254."))
        }
    }
}
