import Foundation
import Testing
@testable import MatineeKit

struct SyncInviteTests {
    @Test func roundTripsThroughItsURL() throws {
        let invite = SyncInvite(secret: SyncCrypto.generatePairingSecret(), deviceId: "A1B2", name: "Studio Mac", port: 47922, hosts: ["100.101.1.2", "192.168.1.20"])
        #expect(SyncInvite(url: invite.url) == invite)
    }

    @Test func rejectsAnythingIncomplete() {
        let s = SyncCrypto.generatePairingSecret()
        #expect(SyncInvite(url: URL(string: "matinee-pair:?s=\(s)&p=47922&h=1.2.3.4")!)?.secret == s)
        #expect(SyncInvite(url: URL(string: "https://example.com/?s=\(s)&p=47922&h=1.2.3.4")!) == nil)
        #expect(SyncInvite(url: URL(string: "matinee-pair:?c=123456&p=47922&h=1.2.3.4")!) == nil)     // an older version's
        #expect(SyncInvite(url: URL(string: "matinee-pair:?s=\(s)&p=0&h=1.2.3.4")!) == nil)           // no port
        #expect(SyncInvite(url: URL(string: "matinee-pair:?s=\(s)&p=47922&h=")!) == nil)              // no hosts
    }

    @Test func reachableAddressesAreUsableIPv4() {
        for ip in SyncInvite.reachableAddresses() {
            #expect(ip.split(separator: ".").count == 4)
            #expect(!ip.hasPrefix("127.") && !ip.hasPrefix("169.254."))
        }
    }
}
