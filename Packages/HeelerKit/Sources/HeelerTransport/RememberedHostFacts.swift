import Foundation
import HeelerCore
import Synchronization

/// What earlier connections to one Host read from it, for the next connection
/// to start from.
///
/// The app closes a Host's connection soon after it goes to the background,
/// so each return opens a new one. A Transport that kept these answers to
/// itself made every new connection ask the Host again before its first
/// request. Nothing here is trusted on its own: a connection uses the home
/// only for the herdr socket, which confirms it by answering and sends it back
/// to the Host when it does not, and uses the plugin config dir only after the
/// Host's plugin list names the same plugin.
package final class RememberedHostFacts: Sendable {
    private let state = Mutex<State>(State())

    private struct PluginConfiguration {
        let pluginID: String
        let directory: String
        /// The home known when the directory was read; herdr keeps it there.
        let home: String?
    }

    private struct State {
        var home: String?
        var pluginConfiguration: PluginConfiguration?
    }

    /// The POSIX home directory a connection last read from the Host.
    package var home: String? { state.withLock { $0.home } }

    package func remember(home: String) {
        state.withLock { $0.home = home }
    }

    /// Forgets `home` unless another connection has since read a newer one.
    package func forget(home: String) {
        state.withLock { if $0.home == home { $0.home = nil } }
    }

    package func remember(pluginID: String, configDirectory: String) {
        state.withLock {
            $0.pluginConfiguration = PluginConfiguration(
                pluginID: pluginID, directory: configDirectory, home: $0.home)
        }
    }

    /// The config dir read for `pluginID`, while the home it was read under
    /// is still the one remembered.
    package func pluginConfigDirectory(for pluginID: String) -> String? {
        state.withLock {
            guard let configuration = $0.pluginConfiguration,
                configuration.pluginID == pluginID, configuration.home == $0.home
            else { return nil }
            return configuration.directory
        }
    }

    package init(home: String? = nil) {
        state.withLock { $0.home = home }
    }
}

/// Every Host endpoint's facts, for as long as the app runs. Catalog entries
/// for one account on one machine share them while they also name the same
/// server and herdr endpoint, whose config the plugin directory belongs to.
package final class RememberedHostFactsRegistry: Sendable {
    package static let shared = RememberedHostFactsRegistry()

    private struct Key: Hashable {
        let connection: HostMachine.Connection
        let serverKind: ServerKind
        let socket: HerdrSocketLocation
        let endpoint: HerdrEndpoint?
    }

    private let byEndpoint = Mutex<[Key: RememberedHostFacts]>([:])

    package func facts(for host: HeelerCore.Host) -> RememberedHostFacts {
        let key = Key(
            connection: HostMachine.Connection(host), serverKind: host.serverKind,
            socket: host.socketLocation, endpoint: host.herdrEndpoint)
        return byEndpoint.withLock { known in
            if let facts = known[key] { return facts }
            let facts = RememberedHostFacts()
            known[key] = facts
            return facts
        }
    }

    package init() {}
}
