import Foundation
import Testing

@testable import HeelerCore
@testable import HeelerTransport
import HeelerCoreTestSupport
import HeelerTransportTestSupport

/// The app closes a Host's connection once it has been in the background for
/// a while, so every return pays for a fresh connection. What an earlier
/// connection learned about the Host spares the next one its remote commands,
/// but only for as long as the Host still agrees.
@Suite("Remembered Host facts")
struct RememberedHostFactsE2ETests {
    @Test("a reconnect reaches a home-relative socket without probing HOME again")
    func reconnectReusesRememberedHome() async throws {
        let environment = try #require(HeelerSSHTransportBehaviorEnvironment.current)
        let probePath = environment.countFilePath + ".home-remembered-\(UUID().uuidString)"
        var settings = environment.directSettings(socket: .defaultSession)
        settings.sessionListCommand = environment.removeFileThenSessionListCommand(probePath)
        settings.homeCommand = environment.countingHomeCommand(probePath)
        settings.agentDiscoveryCommand = environment.countAssertionCommand(probePath, expected: 1)
        settings.rememberedFacts = RememberedHostFacts()

        let first = try await HeelerSSHTransportBehaviorE2ETests.connectTransport(settings: settings)
        _ = try await first.listSessions()
        #expect(try await first.ping().protocolVersion == 17)
        try await first.close()

        let second = try await HeelerSSHTransportBehaviorE2ETests.connectTransport(settings: settings)
        defer { Task { try? await second.close() } }
        #expect(try await second.ping().protocolVersion == 17)
        // Exactly one HOME probe across both connections.
        #expect(try await second.availableAgentKinds() == [.codex])
    }

    @Test("a remembered home that no longer holds the socket is read again, and the request still answers")
    func staleRememberedHomeIsReadAgain() async throws {
        let environment = try #require(HeelerSSHTransportBehaviorEnvironment.current)
        let probePath = environment.countFilePath + ".home-stale-\(UUID().uuidString)"
        var settings = environment.directSettings(socket: .defaultSession)
        settings.sessionListCommand = environment.removeFileThenSessionListCommand(probePath)
        settings.homeCommand = environment.countingHomeCommand(probePath)
        settings.agentDiscoveryCommand = environment.countAssertionCommand(probePath, expected: 1)
        let facts = RememberedHostFacts(home: "/nonexistent/heeler-moved-home")
        settings.rememberedFacts = facts

        let transport = try await HeelerSSHTransportBehaviorE2ETests.connectTransport(settings: settings)
        defer { Task { try? await transport.close() } }
        _ = try await transport.listSessions()
        #expect(try await transport.ping().protocolVersion == 17)
        #expect(facts.home == environment.homePath)
        #expect(try await transport.availableAgentKinds() == [.codex])
    }

    /// A wake at the old path would start a herdr server under the wrong
    /// home, so the home is read again first.
    @Test("a remembered home whose old socket refuses is read again before anything wakes there")
    func staleRememberedHomeNeverWakesTheOldPath() async throws {
        let environment = try #require(HeelerSSHTransportBehaviorEnvironment.current)
        let probePath = environment.countFilePath + ".home-refused-\(UUID().uuidString)"
        let movedHome = "\(environment.homePath)/.heeler-ci/moved-\(UUID().uuidString.prefix(8))"
        let staleSocket = "\(movedHome)/.config/herdr/herdr.sock"
        let quotedDirectory = try #require(RemoteShellPath.quotedAbsolute("\(movedHome)/.config/herdr"))
        let quotedProbe = try #require(RemoteShellPath.quotedAbsolute(probePath))
        let quotedMarker = try #require(RemoteShellPath.quotedAbsolute(staleSocket + ".woke"))
        var settings = environment.directSettings(socket: .defaultSession)
        settings.sessionListCommand =
            "/bin/sh -c 'mkdir -p \"$1\" && rm -f \"$2\"' prepare \(quotedDirectory) \(quotedProbe); "
            + environment.resetStaleSocketCommand(staleSocket)
        settings.homeCommand = environment.countingHomeCommand(probePath)
        settings.wakeCommand = "printf x >> \"$HERDR_SOCKET_PATH.woke\""
        settings.agentDiscoveryCommand =
            "/bin/sh -c '[ \"$(wc -c < \"$1\")\" -eq 1 ] && [ ! -e \"$2\" ] && "
            + "printf \"__HEELER_AGENT_KIND__=codex\\n\"' count \(quotedProbe) \(quotedMarker)"
        settings.rememberedFacts = RememberedHostFacts(home: movedHome)

        let transport = try await HeelerSSHTransportBehaviorE2ETests.connectTransport(settings: settings)
        defer { Task { try? await transport.close() } }
        _ = try await transport.listSessions()
        #expect(try await transport.ping().protocolVersion == 17)
        // One HOME probe, and no wake at the old path.
        #expect(try await transport.availableAgentKinds() == [.codex])
    }

    /// A reconnect pings and subscribes at once; both meet the stale path and
    /// must recover together rather than one of them failing the connect.
    @Test("a concurrent ping and Events subscribe recover from a stale home with one probe")
    func concurrentRequestsRecoverFromStaleHomeTogether() async throws {
        let environment = try #require(HeelerSSHTransportBehaviorEnvironment.current)
        let probePath = environment.countFilePath + ".home-concurrent-\(UUID().uuidString)"
        var settings = environment.directSettings(socket: .defaultSession)
        settings.sessionListCommand = environment.removeFileThenSessionListCommand(probePath)
        settings.homeCommand = environment.countingHomeCommand(probePath)
        settings.agentDiscoveryCommand = environment.countAssertionCommand(probePath, expected: 1)
        settings.rememberedFacts = RememberedHostFacts(home: "/nonexistent/heeler-moved-home")

        let transport = try await HeelerSSHTransportBehaviorE2ETests.connectTransport(settings: settings)
        defer { Task { try? await transport.close() } }
        _ = try await transport.listSessions()
        async let pinged = transport.ping()
        async let subscribed = transport.subscribeToEvents([.global(.paneCreated)])
        #expect(try await pinged.protocolVersion == 17)
        let stream = try await subscribed
        await stream.end()
        #expect(try await transport.availableAgentKinds() == [.codex])
    }

    /// Only the herdr socket can confirm a remembered home: Chat, the
    /// directory browser and the Host Helper read the Host's own answer until
    /// the socket has answered under it.
    @Test("a remembered home is not handed to other readers before the socket confirms it")
    func unconfirmedRememberedHomeStaysWithTheSocket() async throws {
        let environment = try #require(HeelerSSHTransportBehaviorEnvironment.current)
        var settings = environment.directSettings(socket: .defaultSession)
        settings.rememberedFacts = RememberedHostFacts(home: "/nonexistent/heeler-moved-home")

        let transport = try await HeelerSSHTransportBehaviorE2ETests.connectTransport(settings: settings)
        defer { Task { try? await transport.close() } }
        #expect(try await transport.remoteHomeDirectory() == environment.homePath)
    }

    @Test("once the socket answers under a remembered home, other readers use it without probing")
    func confirmedRememberedHomeSparesOtherReaders() async throws {
        let environment = try #require(HeelerSSHTransportBehaviorEnvironment.current)
        let probePath = environment.countFilePath + ".home-confirmed-\(UUID().uuidString)"
        let quotedProbe = try #require(RemoteShellPath.quotedAbsolute(probePath))
        var settings = environment.directSettings(socket: .defaultSession)
        settings.sessionListCommand =
            "/bin/sh -c ': > \"$1\"; printf \"{\\\"sessions\\\":[]}\\n\"' reset \(quotedProbe)"
        settings.homeCommand = environment.countingHomeCommand(probePath)
        settings.agentDiscoveryCommand = environment.countAssertionCommand(probePath, expected: 0)
        settings.rememberedFacts = RememberedHostFacts(home: environment.homePath)

        let transport = try await HeelerSSHTransportBehaviorE2ETests.connectTransport(settings: settings)
        defer { Task { try? await transport.close() } }
        _ = try await transport.listSessions()
        #expect(try await transport.ping().protocolVersion == 17)
        #expect(try await transport.remoteHomeDirectory() == environment.homePath)
        #expect(try await transport.availableAgentKinds() == [.codex])
    }

    /// The plugin list still runs on every connection: it is the check that
    /// the plugin is installed and enabled. Only the config-dir probe that
    /// follows it is spared, while the plugin id it names is unchanged.
    @Test("a reconnect skips the config-dir probe while the plugin id is unchanged", E2ENotificationFilesTrait())
    func reconnectReusesRememberedPluginConfigDirectory() async throws {
        let environment = try #require(HeelerSSHTransportBehaviorEnvironment.current)
        let probePath = environment.countFilePath + ".config-dir-\(UUID().uuidString)"
        let directory = "\(environment.homePath)/.heeler-ci/plugin-config-\(UUID().uuidString.prefix(8))"
        var settings = try Self.pluginSettings(
            environment: environment, probePath: probePath, directory: directory,
            pluginID: "heeler")
        settings.agentDiscoveryCommand = environment.countAssertionCommand(probePath, expected: 1)
        let facts = RememberedHostFacts()
        settings.rememberedFacts = facts

        let first = try await HeelerSSHTransportBehaviorE2ETests.connectTransport(settings: settings)
        _ = try await first.listSessions()
        #expect(try await first.readSidebarLayout() == nil)
        try await first.close()

        let second = try await HeelerSSHTransportBehaviorE2ETests.connectTransport(settings: settings)
        defer { Task { try? await second.close() } }
        // A write lands in the directory the first connection read.
        let contents = Data(#"{"v":1}"#.utf8)
        try await second.replaceUsageAccountFile(contents)
        #expect(
            try await second.readRemoteFileForTesting(at: "\(directory)/\(UsageAccountFile.fileName)")
                == contents)
        #expect(try await second.availableAgentKinds() == [.codex])
    }

    @Test("a plugin installed under another id reads its config dir again", E2ENotificationFilesTrait())
    func changedPluginIDReadsConfigDirectoryAgain() async throws {
        let environment = try #require(HeelerSSHTransportBehaviorEnvironment.current)
        let probePath = environment.countFilePath + ".config-dir-moved-\(UUID().uuidString)"
        let directory = "\(environment.homePath)/.heeler-ci/plugin-config-\(UUID().uuidString.prefix(8))"
        var settings = try Self.pluginSettings(
            environment: environment, probePath: probePath, directory: directory,
            pluginID: "heeler")
        settings.agentDiscoveryCommand = environment.countAssertionCommand(probePath, expected: 1)
        let facts = RememberedHostFacts()
        facts.remember(pluginID: "herdr-mobile.pairing", configDirectory: "/nonexistent/old-plugin-config")
        settings.rememberedFacts = facts

        let transport = try await HeelerSSHTransportBehaviorE2ETests.connectTransport(settings: settings)
        defer { Task { try? await transport.close() } }
        _ = try await transport.listSessions()
        #expect(try await transport.readSidebarLayout() == nil)
        #expect(facts.pluginConfigDirectory(for: "heeler") == directory)
        #expect(try await transport.availableAgentKinds() == [.codex])
    }

    /// Settings whose plugin list names `pluginID`, enabled, and whose
    /// config-dir probe makes `directory` and counts each run in `probePath`.
    private static func pluginSettings(
        environment: HeelerSSHTransportBehaviorEnvironment, probePath: String,
        directory: String, pluginID: String
    ) throws -> SSHTransportSettings {
        let quotedProbe = try #require(RemoteShellPath.quotedAbsolute(probePath))
        let quotedDirectory = try #require(RemoteShellPath.quotedAbsolute(directory))
        var settings = environment.directSettings()
        settings.sessionListCommand = environment.removeFileThenSessionListCommand(probePath)
        settings.pluginListCommand =
            "printf '%s' '{\"id\":\"cli:plugin\",\"result\":{\"plugins\":["
            + "{\"plugin_id\":\"\(pluginID)\",\"enabled\":true}]}}'"
        settings.notificationConfigDirCommand =
            "/bin/sh -c 'printf x >> \"$1\"; umask 077; mkdir -p \"$2\" || exit 1; "
            + "printf \"__HEELER_PLUGIN_CONFIG_DIR__=%s\\n\" \"$2\"' notify "
            + "\(quotedProbe) \(quotedDirectory)"
        return settings
    }
}
