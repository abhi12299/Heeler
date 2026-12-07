import Foundation
import Testing

import HeelerCore
import HeelerChatCore
import HeelerTransport
import HeelerDomain
import HeelerCoreTestSupport
import HeelerChatCoreTestSupport
import HeelerTransportTestSupport
import HeelerDomainTestSupport

/// The Resume sheet makes a store each time it opens. A Host's last list
/// outlives the sheet in memory, so the next open shows it while it scans.
@MainActor
@Suite struct ResumeConversationStoreTests {
    private static let first = "11111111-1111-4111-8111-111111111111"
    private static let second = "22222222-2222-4222-8222-222222222222"
    private static let third = "33333333-3333-4333-8333-333333333333"

    @Test func aFirstOpenShowsLoadingUntilTheScanAnswers() async throws {
        let rig = try await Rig()
        defer { rig.end() }
        let scan = rig.scan(rig.host)
        await scan.setRows([.init(session: Self.first, title: "One")])
        await scan.hold()
        let store = rig.open()
        #expect(store.listings.isEmpty)

        let load = Task { await store.load() }
        try await Self.waitUntil { await scan.isWaiting }

        #expect(store.listings[.claude] == .loading)
        #expect(store.isLoading)
        await scan.release()
        await load.value
        #expect(Self.claudeSessions(store) == [Self.first])
        #expect(!store.isLoading)
    }

    @Test func aSecondOpenShowsTheLastListWhileTheScanRuns() async throws {
        let rig = try await Rig()
        defer { rig.end() }
        let scan = rig.scan(rig.host)
        await scan.setRows([.init(session: Self.first, title: "One"), .init(session: Self.second, title: "Two")])
        let opened = rig.open()
        await opened.load()
        // A program whose scan failed has no list to show again, so it alone waits.
        let unlisted = Set(opened.failures.map(\.program))
        #expect(!unlisted.contains(.claude))

        await scan.setRows([.init(session: Self.third, title: "Three"), .init(session: Self.first, title: "One")])
        await scan.hold()
        let reopened = rig.open()
        #expect(Self.claudeSessions(reopened) == [Self.first, Self.second])
        #expect(Set(reopened.listings.filter { $0.value == .loading }.keys) == unlisted)

        let load = Task { await reopened.load() }
        try await Self.waitUntil { await scan.isWaiting }
        #expect(Self.claudeSessions(reopened) == [Self.first, Self.second])
        #expect(Set(reopened.listings.filter { $0.value == .loading }.keys) == unlisted)
        #expect(reopened.groups.flatMap(\.conversations).map(\.conversation.sessionID) == [Self.first, Self.second])

        await scan.release()
        await load.value
        #expect(Self.claudeSessions(reopened) == [Self.third, Self.first])
        #expect(reopened.failures.filter { $0.program == .claude }.isEmpty)
    }

    @Test func aFailedRescanKeepsTheLastListAndSaysItFailed() async throws {
        let rig = try await Rig()
        defer { rig.end() }
        let scan = rig.scan(rig.host)
        await scan.setRows([.init(session: Self.first, title: "One")])
        await rig.open().load()

        await scan.setDown(true)
        let reopened = rig.open()
        await reopened.load()

        #expect(Self.claudeSessions(reopened) == [Self.first])
        #expect(reopened.failures.contains { $0.program == .claude })
        #expect(!reopened.isLoading)

        let again = rig.open()
        #expect(Self.claudeSessions(again) == [Self.first])
        #expect(again.failures.isEmpty)

        await scan.setDown(false)
        reopened.reload()
        await reopened.load()
        #expect(Self.claudeSessions(reopened) == [Self.first])
        #expect(reopened.failures.filter { $0.program == .claude }.isEmpty)
    }

    @Test func aFirstLoadThatFailsLeavesNothingToShowNextTime() async throws {
        let rig = try await Rig()
        defer { rig.end() }
        let scan = rig.scan(rig.host)
        await scan.setDown(true)
        let store = rig.open()
        await store.load()
        #expect(Self.claudeSessions(store) == nil)
        #expect(store.failures.contains { $0.program == .claude })

        #expect(rig.open().listings.isEmpty)
    }

    @Test func anotherHostShowsOnlyItsOwnList() async throws {
        let rig = try await Rig()
        defer { rig.end() }
        await rig.scan(rig.host).setRows([.init(session: Self.first, title: "One")])
        await rig.open().load()

        let other = rig.scan(rig.otherHost)
        await other.setRows([.init(session: Self.second, title: "Two")])
        await other.hold()
        let store = rig.open()
        store.selectedHostID = rig.otherHost.id
        #expect(store.listings.isEmpty)

        let load = Task { await store.load() }
        try await Self.waitUntil { await other.isWaiting }
        #expect(store.listings[.claude] == .loading)
        #expect(store.isLoading)
        #expect(store.groups.isEmpty)
        await other.release()
        await load.value
        #expect(Self.claudeSessions(store) == [Self.second])

        store.selectedHostID = rig.host.id
        #expect(Self.claudeSessions(store) == [Self.first])
        store.selectedHostID = rig.otherHost.id
        #expect(Self.claudeSessions(store) == [Self.second])
    }

    @Test func aTitleReadOnceIsNotReadAgain() async throws {
        let rig = try await Rig()
        defer { rig.end() }
        await rig.scan(rig.host).setRows([.init(session: Self.first, title: nil)])
        await rig.files.write(
            Self.userLine("Fix the flaky test", session: Self.first),
            at: "/home/dev/.claude/projects/-home-dev-app/\(Self.first).jsonl")
        let store = rig.open()
        await store.load()
        let listed = try #require(store.groups.first?.conversations.first)
        await store.readTitle(of: listed)
        #expect(store.title(of: listed) == "Fix the flaky test")

        await rig.files.clearRecords()
        let reopened = rig.open()
        let shown = try #require(reopened.groups.first?.conversations.first)
        #expect(reopened.title(of: shown) == "Fix the flaky test")
        await reopened.readTitle(of: shown)
        await reopened.load()
        let rescanned = try #require(reopened.groups.first?.conversations.first)
        await reopened.readTitle(of: rescanned)

        #expect(reopened.title(of: rescanned) == "Fix the flaky test")
        #expect(await rig.files.reads.isEmpty)
        #expect(await rig.files.listings.isEmpty)
        #expect(await rig.files.statuses.isEmpty)
    }

    @Test func theHomeDirectoryLearnedOnceShortensPathsAtOnce() async throws {
        let rig = try await Rig()
        defer { rig.end() }
        await rig.scan(rig.host).setRows([.init(session: Self.first, title: "One")])
        let store = rig.open()
        await store.load()
        #expect(store.displayPath("/home/dev/app") == "/home/dev/app")
        await store.loadDetails()
        #expect(store.displayPath("/home/dev/app") == "~/app")

        #expect(rig.open().displayPath("/home/dev/app") == "~/app")
        let other = rig.open()
        other.selectedHostID = rig.otherHost.id
        #expect(other.displayPath("/home/dev/app") == "/home/dev/app")
    }

    @Test func aMemoryWarningForgetsTheLastList() async throws {
        let rig = try await Rig()
        defer { rig.end() }
        let scan = rig.scan(rig.host)
        await scan.setRows([.init(session: Self.first, title: "One")])
        await rig.open().load()

        rig.console.handleMemoryWarning()

        await scan.hold()
        let store = rig.open()
        #expect(store.listings.isEmpty)
        let load = Task { await store.load() }
        try await Self.waitUntil { await scan.isWaiting }
        #expect(store.listings[.claude] == .loading)
        await scan.release()
        await load.value
    }

    @Test func anEditedHostForgetsItsLastList() async throws {
        let rig = try await Rig()
        defer { rig.end() }
        let scan = rig.scan(rig.host)
        await scan.setRows([.init(session: Self.first, title: "One")])
        await rig.open().load()

        let edited = Host(id: rig.host.id, address: "moved.example", username: "dev")
        rig.console.setHosts([edited, rig.otherHost])
        await rig.console.resolveHostPlatform(edited.id)

        await scan.hold()
        let store = ResumeConversationStore(hosts: [edited, rig.otherHost], console: rig.console)
        store.selectedHostID = edited.id
        #expect(store.listings.isEmpty)
        let load = Task { await store.load() }
        try await Self.waitUntil { await scan.isWaiting }
        #expect(store.listings[.claude] == .loading)
        await scan.release()
        await load.value
        #expect(Self.claudeSessions(store) == [Self.first])
    }

    // MARK: Rig

    @MainActor
    private struct Rig {
        let console: ConsoleStore
        let host = Host(address: "one.example", username: "dev")
        let otherHost = Host(address: "two.example", username: "dev")
        let files = VirtualHostFiles()
        private let scans: [Host.ID: ScriptedScan]

        init() async throws {
            let scans = [host.id: ScriptedScan(), otherHost.id: ScriptedScan()]
            self.scans = scans
            let files = files
            console = ConsoleStore(
                makeProjection: { host in
                    ResumeProjection(host: host, scan: scans[host.id] ?? ScriptedScan(), files: files)
                })
            console.setHosts([host, otherHost])
            await console.resolveHostPlatform(host.id)
            await console.resolveHostPlatform(otherHost.id)
            let programs = ResumableProgram.allCases.filter { console.readsConversations(of: $0.chatProgram, on: host.id) }
            try #require(programs.contains(.claude))
        }

        func scan(_ host: Host) -> ScriptedScan {
            scans[host.id] ?? ScriptedScan()
        }

        /// What presenting the sheet does: a new store, on `host`.
        func open() -> ResumeConversationStore {
            let store = ResumeConversationStore(hosts: [host, otherHost], console: console)
            store.selectedHostID = host.id
            return store
        }

        func end() {
            console.setHosts([])
        }
    }

    private static func claudeSessions(_ store: ResumeConversationStore) -> [String]? {
        guard case .listed(let conversations) = store.listings[.claude] else { return nil }
        return conversations.map(\.conversation.sessionID)
    }

    private static func userLine(_ text: String, session: String) -> String {
        let uuid = UUID().uuidString.lowercased()
        return
            #"{"type":"user","uuid":"\#(uuid)","parentUuid":null,"timestamp":"2026-11-01T00:00:00.000Z","cwd":"/home/dev/app","sessionId":"\#(session)","message":{"role":"user","content":"\#(text)"}}"#
            + "\n"
    }

    private static func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<400 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("The condition never held.")
    }
}

/// A Host's answer to the conversation scan: Claude Code rows, newest first,
/// which a test can hold back or fail along with the Host's other reads.
private actor ScriptedScan {
    struct Row {
        let session: String
        let title: String?
    }

    struct Down: Error {}

    private var rows: [Row] = []
    private var isDown = false
    private var isHeld = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isWaiting: Bool { !waiters.isEmpty }

    func setRows(_ rows: [Row]) {
        self.rows = rows
    }

    func setDown(_ isDown: Bool) {
        self.isDown = isDown
    }

    func hold() {
        isHeld = true
    }

    func release() {
        isHeld = false
        for waiter in waiters { waiter.resume() }
        waiters = []
    }

    func home() throws -> String {
        if isDown { throw Down() }
        return "/home/dev"
    }

    func listing(for request: HostConversationScan.Request) async throws -> HostConversationScan.Listing {
        if isHeld {
            await withCheckedContinuation { waiters.append($0) }
        }
        if isDown { throw Down() }
        let now = UInt32(Date().timeIntervalSince1970)
        var lines = [HostConversationScan.beginMarker(request.nonce)]
        for program in HostConversationScan.Program.allCases {
            for index in (request.roots[program] ?? []).indices {
                lines.append("P \(program.rawValue) \(index)")
                if program == .claude, index == 0 {
                    for (age, row) in rows.enumerated() {
                        lines.append("F \(now - UInt32(age) * 60) \(row.session).jsonl")
                        lines.append(
                            #"L {"type":"user","uuid":"\#(UUID().uuidString.lowercased())","parentUuid":null,"cwd":"/home/dev/app","sessionId":"\#(row.session)","message":{"role":"user","content":"hi"}}"#)
                        if let title = row.title {
                            lines.append(#"L {"type":"custom-title","customTitle":"\#(title)","sessionId":"\#(row.session)"}"#)
                        }
                    }
                }
                lines.append("E \(program.rawValue) \(index)")
            }
        }
        lines.append(HostConversationScan.endMarker(request.nonce))
        return try HostConversationScan.parse(stdout: Data(lines.joined(separator: "\n").utf8), request: request)
    }
}

/// A connected POSIX Host that answers the scan and serves its files.
@MainActor
private final class ResumeProjection: ConsoleHostProjection {
    var host: Host
    let scan: ScriptedScan
    let files: VirtualHostFiles
    var status: EventsSessionStatus? = .connected
    var standingFailure: TransportError? = nil
    var latency: Duration? = nil
    var routeID: UUID? = nil
    var syncError: String? = nil
    var leakedEnvironmentNames: Set<String> = []
    var transportGeneration: UInt64 = 0
    var isAwaitingSnapshot = false
    var workspaces: [ConsoleWorkspace] = []
    var removedWorktreesByAgent: [ConsoleAgent.ID: WorktreeRemovalReceipt] = [:]
    var terminalsByPane: [String: ConsoleTerminal] = [:]
    var agentsByPane: [String: ConsoleAgent] = [:]
    var lastKnownAgentsByPane: [String: ConsoleAgent] = [:]
    var sidebarRevision: UInt64 = 0
    var terminalLabelKeys: [String] = []
    let keepsDetailsToInventory = false
    let leftInventoryMessage = TerminalStatusPresentation.coreGoneMessage
    let leftInventoryError = TransportError.herdrCoreTerminalGone

    init(host: Host, scan: ScriptedScan, files: VirtualHostFiles) {
        self.host = host
        self.scan = scan
        self.files = files
    }

    func start(isActive _: Bool) {}
    func resume() async {}
    func revalidate() async {}
    func handleNetworkPathChange() async {}
    func suspend() async {}
    func retry() async {}
    func cancelConnecting() async {}
    func end() {}
    func refreshTerminalInventory() async {}
    func refreshSidebarMetadata() async {}
    func setShownAgents(_: Set<String>) {}
    func promptAgent(_: AgentPromptParams) async throws -> Agent { throw TransportError.cancelled }
    func availableAgentKinds() async throws -> [SupportedAgentKind] { throw TransportError.cancelled }
    func startAgent(_: AgentLaunchRequest) async throws -> Agent { throw TransportError.cancelled }
    func startAgentInNewWorktree(_: AgentLaunchRequest, worktree _: WorktreeSpec) async throws -> Agent {
        throw TransportError.cancelled
    }
    func startAgentInNewWorkspace(_: AgentLaunchRequest, workspace _: NewWorkspaceSpec) async throws -> Agent {
        throw TransportError.cancelled
    }
    func createShellTerminal(_: ShellTerminalCreationRequest) async throws -> ShellTerminalIdentity {
        throw TransportError.cancelled
    }
    func createShellWorkspace(_: NewWorkspaceSpec, tabLabel _: String?) async throws -> ShellTerminalIdentity {
        throw TransportError.cancelled
    }
    func paneExists(_: String) async throws -> Bool { throw TransportError.cancelled }
    func closePane(_: String) async throws {}
    func closeTab(_: String) async throws {}
    func listWorktrees(forWorkspaceID _: String) async throws -> WorktreeListResponse {
        throw TransportError.cancelled
    }
    func removeWorktree(_: WorktreeRemovalRequest) async throws -> WorktreeRemovalReceipt {
        throw TransportError.cancelled
    }
    func worktreeRemovalRisk(_: WorktreeRemovalRequest) async throws -> WorktreeRemovalRisk? {
        throw TransportError.cancelled
    }
    func focusAgent(_: String) async throws {}
    func renameAgent(_: String, name _: String?) async throws {}
    func renameWorkspace(_: String, label _: String) async throws {}
    func agentInfo(paneID _: String) async throws -> Agent { throw TransportError.cancelled }
    func processInfo(paneID _: String) async throws -> PaneProcessInfo { throw TransportError.cancelled }
    func readAgentScreen(_: String) async throws -> ANSIScreen { throw TransportError.cancelled }
    func readTerminalScreen(_: String) async throws -> ANSIScreen { throw TransportError.cancelled }
    func sendAgentKeys(_: [String], to _: String) async throws {}
    func pasteIntoAgent(_: String, paneID _: String) async throws {}
    func terminalRunner() -> TerminalSessionRunner { { _, _ in } }
    func imageStager(beside _: String, keepingTo _: TerminalCorePin) -> ImageStager {
        { _, _ in throw TransportError.cancelled }
    }
    func fileStager(beside _: String, keepingTo _: TerminalCorePin) -> FileStager {
        { _, _ in throw TransportError.cancelled }
    }
    func sessionFileReader() -> SessionFileReader { { _ in throw TransportError.cancelled } }
    func modelContextWindowResolver() -> ModelContextWindowResolver { { _ in throw TransportError.cancelled } }
    func chatHostFiles() -> ChatHostFiles {
        let scan = scan
        let served = files.hostFiles()
        var files = ChatHostFiles(
            status: served.status, list: served.list, read: served.read,
            home: { try await scan.home() })
        files.scanConversations = { try await scan.listing(for: $0) }
        return files
    }
    func remoteHomeDirectory() async throws -> String { throw TransportError.cancelled }
    func listRemoteDirectories(at _: String) async throws -> RemoteDirectoryListing {
        throw TransportError.cancelled
    }
    func withHostServices<Value: Sendable>(
        _ operation: @escaping @Sendable (any HostServices) async throws -> Value
    ) async throws -> Value {
        try await operation(ScriptedCoreServices(home: "/home/dev"))
    }
    func withNotificationTransport<Value: Sendable>(
        _: @escaping @Sendable (any Transport) async throws -> Value
    ) async throws -> Value {
        throw TransportError.cancelled
    }
}
