import Foundation
import Testing

@testable import HeelerCore
@testable import HeelerTransport
import HeelerCoreTestSupport

@Suite("Remembered Host facts")
struct RememberedHostFactsTests {
    /// Each connection's settings are built afresh from the Host, so the
    /// facts must come from one place that outlives them.
    @Test("settings for one account's herdr endpoint share its facts")
    func settingsShareFactsPerEndpoint() {
        let registry = RememberedHostFactsRegistry()
        let host = Host(address: "box.example", username: "dev")
        let facts = Self.settings(host, registry).rememberedFacts

        #expect(facts != nil)
        #expect(Self.settings(host, registry).rememberedFacts === facts)
        // Another catalog entry for the same account and endpoint.
        #expect(Self.settings(Host(address: "box.example", username: "dev"), registry).rememberedFacts === facts)
    }

    @Test("another account, machine or herdr session keeps facts of its own")
    func otherEndpointsKeepTheirOwnFacts() {
        let registry = RememberedHostFactsRegistry()
        let facts = Self.settings(Host(address: "box.example", username: "dev"), registry).rememberedFacts

        for other in [
            Host(address: "box.example", username: "ops"),
            Host(address: "other.example", username: "dev"),
            Host(address: "box.example", username: "dev", sessionName: "work"),
        ] {
            #expect(Self.settings(other, registry).rememberedFacts !== facts)
        }
    }

    private static func settings(_ host: Host, _ registry: RememberedHostFactsRegistry) -> SSHTransportSettings {
        SSHTransportSettings(
            host: host, credentials: .password("unused"),
            hostKeyPolicy: HostKeyPolicy(knownHosts: InMemoryKnownHostsStore()) { _ in false },
            rememberedFacts: registry)
    }
}
