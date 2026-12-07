import Foundation
import Testing

@testable import HeelerCore
@testable import HeelerTransport
import HeelerCoreTestSupport

@Suite("Remembered Host facts")
struct RememberedHostFactsTests {
    @Test("a plugin config dir is remembered for the plugin id it was read for")
    func pluginConfigDirectoryFollowsItsPluginID() {
        let facts = RememberedHostFacts(home: "/home/a")
        facts.remember(pluginID: "heeler", configDirectory: "/home/a/.config/herdr/plugins/config/heeler")

        #expect(facts.pluginConfigDirectory(for: "heeler") == "/home/a/.config/herdr/plugins/config/heeler")
        #expect(facts.pluginConfigDirectory(for: "herdr-mobile.pairing") == nil)
    }

    /// herdr keeps a plugin's config under the home it runs in, so a home that
    /// moved takes the remembered directory with it.
    @Test("a moved home drops the plugin config dir read under the old one")
    func movedHomeDropsPluginConfigDirectory() {
        let facts = RememberedHostFacts(home: "/home/a")
        facts.remember(pluginID: "heeler", configDirectory: "/home/a/.config/herdr/plugins/config/heeler")

        facts.forget(home: "/home/a")
        #expect(facts.pluginConfigDirectory(for: "heeler") == nil)

        facts.remember(home: "/home/b")
        #expect(facts.pluginConfigDirectory(for: "heeler") == nil)
    }

    @Test("the same home read again keeps the plugin config dir")
    func sameHomeKeepsPluginConfigDirectory() {
        let facts = RememberedHostFacts(home: "/home/a")
        facts.remember(pluginID: "heeler", configDirectory: "/home/a/.config/herdr/plugins/config/heeler")

        facts.remember(home: "/home/a")
        #expect(facts.pluginConfigDirectory(for: "heeler") == "/home/a/.config/herdr/plugins/config/heeler")
    }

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
