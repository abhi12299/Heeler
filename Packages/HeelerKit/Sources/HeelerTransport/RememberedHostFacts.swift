import Foundation
import HeelerCore
import Synchronization

/// What earlier connections to one Host read from it, for the next connection
/// to start from.
///
/// The app closes a Host's connection soon after it goes to the background,
/// so each return opens a new one. A Transport that kept these answers to
/// itself made every new connection ask the Host again before its first
/// request. Neither is trusted on its own: a connection uses the home only to
/// reach the herdr socket, which confirms it by answering and sends it back to
/// the Host when it does not, and uses the plugin id only to ask for that
/// plugin's config dir sooner, never in place of asking.
package final class RememberedHostFacts: Sendable {
    private let state = Mutex<State>(State())

    private struct State {
        var home: String?
        var pluginID: String?
    }

    /// The POSIX home directory a connection last read from the Host.
    package var home: String? { state.withLock { $0.home } }

    /// The Heeler plugin id the Host's plugin list last named.
    package var pluginID: String? { state.withLock { $0.pluginID } }

    package func remember(home: String) {
        state.withLock { $0.home = home }
    }

    /// Forgets `home` unless another connection has since read a newer one.
    package func forget(home: String) {
        state.withLock { if $0.home == home { $0.home = nil } }
    }

    package func remember(pluginID: String) {
        state.withLock { $0.pluginID = pluginID }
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
