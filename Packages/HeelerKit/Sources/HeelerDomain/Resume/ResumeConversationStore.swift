import Foundation
import Observation

@MainActor
@Observable
package final class ResumeConversationStore {
    package enum Listing: Equatable {
        case loading
        case listed([ListedConversation])
        case failed(String)
    }

    package enum Availability: Equatable {
        case noHost
        case cannotStart(String)
        case notConnected
        case checking
        case unreadable
        case reads([ResumableProgram])
    }

    package enum ResumeState: Equatable {
        case idle
        case resuming(ListedConversation.ID)
        case confirmingDirectory(ListedConversation.ID, String)
        case failed(ListedConversation.ID, String)
        case started(ConsoleAgent.ID)
    }

    package struct ConversationGroup: Identifiable, Equatable {
        package enum Kind: Hashable {
            case directory(String)
            case antigravity
            case noDirectory
        }

        package let kind: Kind
        package let conversations: [ListedConversation]

        package var id: Kind { kind }

        package init(
            kind: Kind,
            conversations: [ListedConversation]
        ) {
            self.kind = kind
            self.conversations = conversations
        }
    }

    package struct PlatformKey: Hashable {
        package let hostID: Host.ID?
        package let isConnected: Bool

        package init(
            hostID: Host.ID?,
            isConnected: Bool
        ) {
            self.hostID = hostID
            self.isConnected = isConnected
        }
    }

    package struct LoadKey: Hashable {
        package let hostID: Host.ID?
        package let programs: [ResumableProgram]
        package let generation: Int
        /// Moves when the Console replaces the Host's entry, so the list
        /// loads again for the Host as it now is.
        package let hostEpoch: UInt64

        package init(
            hostID: Host.ID?,
            programs: [ResumableProgram],
            generation: Int,
            hostEpoch: UInt64 = 0
        ) {
            self.hostID = hostID
            self.programs = programs
            self.generation = generation
            self.hostEpoch = hostEpoch
        }
    }

    package struct DetailsKey: Hashable {
        package let hostID: Host.ID?
        package let hostEpoch: UInt64
    }

    package struct UntitledSearchKey: Hashable {
        package let hostID: Host.ID?
        package let hostEpoch: UInt64
        package let untitled: [ResumableConversation.ID]
    }

    package let console: ConsoleStore
    package private(set) var hosts: [Host]
    @ObservationIgnored private let recents = RecentLaunchStore()

    package var selectedHostID: Host.ID? {
        didSet {
            guard selectedHostID != oldValue else { return }
            showHost()
        }
    }

    package var searchText = ""
    /// The conversations whose preview is open: the sheet's navigation path.
    /// Resume starts only from one of them, so a row of a Host the sheet has
    /// left, or of an entry the Console replaced, can start nothing.
    package var opened: [ListedConversation] = []
    package var programFilter: ResumableProgram?
    package private(set) var listings: [ResumableProgram: Listing] = [:]
    package private(set) var holders: [ResumableConversation.ID: ConsoleAgent] = [:]
    package private(set) var accountNames: [String: String] = [:]
    package private(set) var readTitles: [ResumableConversation.ID: String] = [:]
    package private(set) var isReadingTitles = false
    package private(set) var home: String?
    package private(set) var resumeState: ResumeState = .idle
    /// Why a program's scan failed while its last list stayed on screen.
    private var refreshFailures: [ResumableProgram: String] = [:]
    /// The Host entry what the sheet shows was read from (`ResumeListCache.epoch`).
    private var shownEpoch: UInt64 = 0
    private var loadGeneration = 0
    private var checkedPlatforms: Set<Host.ID> = []

    package init(hosts: [Host], console: ConsoleStore) {
        self.hosts = hosts
        self.console = console
        let choices = LaunchHostChoice.grouped(hosts)
        selectedHostID =
            recents.preferredHostID(in: hosts) ?? (choices.count == 1 ? choices.first?.servers.first?.id : nil)
        showHost()
    }

    /// Starts over on the selected Host: nothing read or opened for another
    /// Host, or for an entry of this one the Console has replaced, stays.
    private func showHost() {
        listings = [:]
        holders = [:]
        accountNames = [:]
        readTitles = [:]
        home = nil
        programFilter = nil
        resumeState = .idle
        refreshFailures = [:]
        opened = []
        shownEpoch = hostEpoch
        showLastList()
    }

    private var hostEpoch: UInt64 { selectedHostID.map { console.resumeLists.epoch(on: $0) } ?? 0 }

    /// Whether work begun for `hostID` at `epoch` may still show, keep or
    /// start anything: not once the sheet left the Host, or the Console
    /// replaced the Host's entry under the same id. A replaced entry is
    /// handled as another Host is, here if nothing has yet.
    private func isCurrent(_ hostID: Host.ID, _ epoch: UInt64) -> Bool {
        dropReplacedHost()
        return !Task.isCancelled && selectedHostID == hostID && shownEpoch == epoch
    }

    private func dropReplacedHost() {
        guard shownEpoch != hostEpoch else { return }
        showHost()
    }

    /// Shows what this Host listed the last time the sheet was open, before
    /// anything is asked of the Host. `load()` then scans behind it.
    private func showLastList() {
        guard let hostID = selectedHostID, case .reads(let programs) = availability,
            let listings = lastListings(of: programs, on: hostID)
        else { return }
        self.listings = listings
        readTitles = console.resumeLists.titles(on: hostID)
        home = console.resumeLists.home(on: hostID)
        accountNames = console.resumeLists.accountNames(on: hostID)
    }

    /// Nil when the Host's last list has no conversation to show, so a first
    /// open, and one after an empty list, wait for the scan as before.
    private func lastListings(of programs: [ResumableProgram], on hostID: Host.ID) -> [ResumableProgram: Listing]? {
        let last = console.resumeLists.conversations(on: hostID)
        guard programs.contains(where: { last[$0]?.isEmpty == false }) else { return nil }
        return Dictionary(uniqueKeysWithValues: programs.map { ($0, last[$0].map(Listing.listed) ?? .loading) })
    }

    package var hostChoices: [LaunchHostChoice] { LaunchHostChoice.grouped(hosts) }

    package var selectedHostChoice: LaunchHostChoice? {
        guard let selectedHostID else { return nil }
        return hostChoices.first { choice in choice.servers.contains { $0.id == selectedHostID } }
    }

    package var serversForSelectedHost: [Host] { selectedHostChoice?.servers ?? [] }

    package var offersServerChoice: Bool { serversForSelectedHost.count > 1 }

    package var selectedHostConnection: HostMachine.Connection? {
        get { selectedHostChoice?.id }
        set {
            guard let newValue else {
                selectedHostID = nil
                return
            }
            guard let choice = hostChoices.first(where: { $0.id == newValue }), selectedHostChoice?.id != newValue
            else { return }
            selectedHostID = recents.preferredHostID(in: choice.servers) ?? choice.servers.first?.id
        }
    }

    package func updateHosts(_ next: [Host]) {
        guard next != hosts else { return }
        hosts = next
        if let selectedHostID, !next.contains(where: { $0.id == selectedHostID }) {
            self.selectedHostID = nil
        }
    }

    package var availability: Availability {
        guard let hostID = selectedHostID, let host = hosts.first(where: { $0.id == hostID }) else { return .noHost }
        let capabilities = console.capabilities(for: host)
        if let message = capabilities.rexAgentLaunchUnavailable { return .cannotStart(message) }
        guard capabilities.startsAgents else {
            return .cannotStart(String(localized: "This Host can't start Agents right now."))
        }
        let programs = ResumableProgram.allCases.filter { console.readsConversations(of: $0.chatProgram, on: hostID) }
        if !programs.isEmpty { return .reads(programs) }
        guard console.hostStatuses[hostID] == .connected else { return .notConnected }
        return console.knowsHostPlatform(hostID) || checkedPlatforms.contains(hostID) ? .unreadable : .checking
    }

    package var platformKey: PlatformKey {
        PlatformKey(hostID: selectedHostID, isConnected: selectedHostID.map { console.hostStatuses[$0] == .connected } ?? false)
    }

    package func checkPlatform() async {
        guard let hostID = selectedHostID, console.hostStatuses[hostID] == .connected else { return }
        await console.resolveHostPlatform(hostID)
        guard !Task.isCancelled else { return }
        checkedPlatforms.insert(hostID)
    }

    package var loadKey: LoadKey {
        let programs: [ResumableProgram] =
            switch availability {
            case .reads(let programs): programs
            case .noHost, .cannotStart, .notConnected, .checking, .unreadable: []
            }
        return LoadKey(hostID: selectedHostID, programs: programs, generation: loadGeneration, hostEpoch: hostEpoch)
    }

    package var detailsKey: DetailsKey { DetailsKey(hostID: selectedHostID, hostEpoch: hostEpoch) }

    package func load() async {
        dropReplacedHost()
        guard let hostID = selectedHostID, case .reads(let programs) = availability else {
            listings = [:]
            return
        }
        let epoch = shownEpoch
        let scan = console.resumeLists.beginScan()
        refreshFailures = [:]
        listings =
            lastListings(of: programs, on: hostID)
            ?? Dictionary(uniqueKeysWithValues: programs.map { ($0, Listing.loading) })
        let reader = HostConversationReader(files: console.chatHostFiles(for: hostID))
        let scanned = await reader.scannedConversations(of: programs)
        for (program, result) in scanned {
            finish(program, with: result, on: hostID, epoch: epoch, scan: scan)
        }
        guard isCurrent(hostID, epoch) else { return }
        await withTaskGroup(of: Void.self) { group in
            for program in programs where scanned[program] == nil {
                group.addTask { [weak self] in
                    let result: Result<[ListedConversation], any Error>
                    do {
                        result = .success(try await reader.conversations(of: program))
                    } catch {
                        result = .failure(error)
                    }
                    await self?.finish(program, with: result, on: hostID, epoch: epoch, scan: scan)
                }
            }
        }
    }

    private func finish(
        _ program: ResumableProgram, with result: Result<[ListedConversation], any Error>, on hostID: Host.ID,
        epoch: UInt64, scan: UInt64
    ) {
        guard isCurrent(hostID, epoch) else { return }
        defer {
            // The filter bar goes when one program is left, so a filter on a
            // program that lost its last row would hide the rest for good.
            if programFilter == program, !programsWithConversations.contains(program) { programFilter = nil }
        }
        switch result {
        case .success(let conversations):
            listings[program] = .listed(conversations)
            console.resumeLists.keep(conversations, of: program, on: hostID, epoch: epoch, scan: scan)
        case .failure(let error):
            // A scan that fails behind a list already showing leaves the list
            // and says so beside it.
            if case .listed = listings[program] {
                refreshFailures[program] = Self.message(for: error)
            } else {
                listings[program] = .failed(Self.message(for: error))
            }
        }
    }

    package func loadDetails() async {
        dropReplacedHost()
        guard let hostID = selectedHostID else { return }
        let epoch = shownEpoch
        let found = await console.conversationHolders(on: hostID)
        guard isCurrent(hostID, epoch) else { return }
        holders = found
        let home = try? await console.chatHostFiles(for: hostID).home()
        guard isCurrent(hostID, epoch) else { return }
        // A read that fails keeps what the last list showed.
        if let home {
            self.home = home
            console.resumeLists.keep(home: home, on: hostID, epoch: epoch)
        }
        let accounts = console.hostAccountsStore(for: hostID)
        try? await accounts.load()
        guard isCurrent(hostID, epoch) else { return }
        var names: [String: String] = [:]
        for program in ResumableProgram.allCases {
            for account in accounts.file.accounts(for: program.agentKind) {
                names[Self.trimmed(account.directory)] = account.name
            }
        }
        accountNames = names
        console.resumeLists.keep(accountNames: names, on: hostID, epoch: epoch)
    }

    package func reload() {
        loadGeneration += 1
    }

    private static func message(for error: any Error) -> String {
        if let failure = error as? TransportError { return failure.presentation.message }
        if let failure = error as? ChatSourceUnavailable { return failure.reason.explanation }
        return error.localizedDescription
    }

    private static func trimmed(_ directory: String) -> String {
        var directory = directory
        while directory.count > 1, directory.hasSuffix("/") { directory.removeLast() }
        return directory
    }

    package var isLoading: Bool { listings.values.contains(.loading) }

    package struct ProgramFailure: Identifiable, Equatable {
        package let program: ResumableProgram
        package let message: String

        package var id: ResumableProgram { program }

        package init(
            program: ResumableProgram,
            message: String
        ) {
            self.program = program
            self.message = message
        }
    }

    package var failures: [ProgramFailure] {
        ResumableProgram.allCases.compactMap { program in
            if let message = refreshFailures[program] { return ProgramFailure(program: program, message: message) }
            guard case .failed(let message) = listings[program] else { return nil }
            return ProgramFailure(program: program, message: message)
        }
    }

    package var programsWithConversations: [ResumableProgram] {
        ResumableProgram.allCases.filter { program in
            guard case .listed(let conversations) = listings[program] else { return false }
            return !conversations.isEmpty
        }
    }

    package var hasConversations: Bool { !programsWithConversations.isEmpty }

    package var groups: [ConversationGroup] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = ResumableProgram.allCases
            .filter { programFilter == nil || programFilter == $0 }
            .flatMap { program -> [ListedConversation] in
                guard case .listed(let conversations) = listings[program] else { return [] }
                return conversations
            }
            .filter { query.isEmpty || matches($0, query) }
            .sorted { ($0.conversation.modified ?? .distantPast) > ($1.conversation.modified ?? .distantPast) }
        var order: [ConversationGroup.Kind] = []
        var members: [ConversationGroup.Kind: [ListedConversation]] = [:]
        for listed in shown {
            let kind = Self.groupKind(of: listed)
            if members[kind] == nil { order.append(kind) }
            members[kind, default: []].append(listed)
        }
        return order.map { ConversationGroup(kind: $0, conversations: members[$0] ?? []) }
    }

    private static func groupKind(of listed: ListedConversation) -> ConversationGroup.Kind {
        guard listed.conversation.program.keepsDirectory else { return .antigravity }
        guard let directory = listed.conversation.directory else { return .noDirectory }
        return .directory(trimmed(directory))
    }

    package func title(of listed: ListedConversation) -> String {
        if let title = listed.conversation.title, !title.isEmpty { return title }
        if let title = readTitles[listed.id], !title.isEmpty { return title }
        return ChatCandidateCopy.untitledConversation(listed.conversation.sessionID)
    }

    package func readTitle(of listed: ListedConversation) async {
        dropReplacedHost()
        // A row the list no longer holds may be another Host's.
        guard let hostID = selectedHostID, case .listed(let rows) = listings[listed.conversation.program],
            rows.contains(where: { $0.id == listed.id })
        else { return }
        await readTitle(of: listed, on: hostID, epoch: shownEpoch)
    }

    /// `hostID` and `epoch` are the Host entry `listed` was listed on: a read
    /// that starts after the sheet moved on would ask another Host for this row.
    private func readTitle(of listed: ListedConversation, on hostID: Host.ID, epoch: UInt64) async {
        guard isCurrent(hostID, epoch), listed.conversation.title?.isEmpty != false, readTitles[listed.id] == nil,
            listed.conversation.program != .amp, let host = hosts.first(where: { $0.id == hostID }),
            let adapter = console.chatTranscriptAdapter(for: listed.conversation.program.chatProgram)
        else { return }
        let reference = ConversationReference(
            program: listed.conversation.program.chatProgram, sessionID: listed.conversation.sessionID)
        let title = await ChatSwitchList.readTitle(
            reference,
            cacheKey: ChatCacheKey(hostID: hostID, socketLocation: host.socketLocation, reference: reference),
            files: console.chatHostFiles(for: hostID), adapter: adapter, transcriptRoot: listed.root,
            directories: listed.conversation.directory.map { [$0] } ?? [], context: ChatProjectionContext(),
            now: { Date() })
        guard isCurrent(hostID, epoch) else { return }
        readTitles[listed.id] = title ?? ""
        if let title, !title.isEmpty { console.resumeLists.keep(title: title, of: listed.id, on: hostID, epoch: epoch) }
    }

    package var searchesUntitled: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isLoading
    }

    private var untitledConversations: [ListedConversation] {
        ResumableProgram.allCases
            .flatMap { program -> [ListedConversation] in
                guard case .listed(let conversations) = listings[program] else { return [] }
                return conversations
            }
            .filter { $0.conversation.title?.isEmpty != false }
    }

    /// What the title search reads for: nil when there is none to run, and
    /// otherwise the Host and its untitled rows, so rows a scan brings behind
    /// a list already showing, and another Host's, are read too.
    package var untitledSearchKey: UntitledSearchKey? {
        guard searchesUntitled else { return nil }
        return UntitledSearchKey(
            hostID: selectedHostID, hostEpoch: hostEpoch, untitled: untitledConversations.map(\.id))
    }

    package func readUntitledTitles() async {
        dropReplacedHost()
        guard searchesUntitled, let hostID = selectedHostID else {
            isReadingTitles = false
            return
        }
        let epoch = shownEpoch
        var pending = untitledConversations.filter { readTitles[$0.id] == nil }[...]
        isReadingTitles = !pending.isEmpty
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<Self.concurrentTitleReads {
                guard let listed = pending.popFirst() else { break }
                group.addTask { await self.readTitle(of: listed, on: hostID, epoch: epoch) }
            }
            while await group.next() != nil, isCurrent(hostID, epoch), let listed = pending.popFirst() {
                group.addTask { await self.readTitle(of: listed, on: hostID, epoch: epoch) }
            }
        }
        if !Task.isCancelled { isReadingTitles = false }
    }

    private static let concurrentTitleReads = 4

    package func displayPath(_ path: String) -> String {
        RemoteHostPath.abbreviatingHome(path, home: home)
    }

    package func accountName(of listed: ListedConversation) -> String? {
        guard let directory = listed.conversation.accountDirectory else { return nil }
        return accountNames[Self.trimmed(directory)] ?? displayPath(directory)
    }

    package func holder(of listed: ListedConversation) -> ConsoleAgent? {
        holders[listed.id]
    }

    private func matches(_ listed: ListedConversation, _ query: String) -> Bool {
        [
            title(of: listed), listed.conversation.directory.map(displayPath), accountName(of: listed),
            listed.conversation.program.displayName, listed.conversation.sessionID,
        ]
        .compactMap { $0 }
        .contains { $0.localizedStandardContains(query) }
    }

    package func preview(_ listed: ListedConversation) async -> ChatCandidatePreview {
        let program = listed.conversation.program.chatProgram
        if program == .amp {
            return .unreadable(
                String(localized: "Heeler reads an Amp thread through the Amp that has it open, so this one shows once it resumes."))
        }
        guard let hostID = selectedHostID, let host = hosts.first(where: { $0.id == hostID }),
            let adapter = console.chatTranscriptAdapter(for: program)
        else { return .unreadable(String(localized: "Heeler can't read this conversation on this Host.")) }
        let reference = ConversationReference(program: program, sessionID: listed.conversation.sessionID)
        var files = console.chatHostFiles(for: hostID)
        if program == .opencode, let query = files.queryOpenCode {
            files.queryOpenCode = { sent in
                var closed = sent
                closed.readsClosedStore = true
                return try await query(closed)
            }
        }
        return await ChatCandidatePreview.read(
            reference,
            cacheKey: ChatCacheKey(hostID: hostID, socketLocation: host.socketLocation, reference: reference),
            files: files, adapter: adapter, transcriptRoot: listed.root,
            directories: listed.conversation.directory.map { [$0] } ?? [], context: ChatProjectionContext(),
            now: { Date() })
    }

    package var isResuming: Bool {
        if case .resuming = resumeState { return true }
        return false
    }

    package func placement(for listed: ListedConversation) -> ResumePlacement? {
        guard let selectedHostID else { return nil }
        return console.resumePlacement(for: listed.conversation, on: selectedHostID, home: home)
    }

    package var workspaces: [ConsoleWorkspace] {
        guard let selectedHostID else { return [] }
        return console.workspaces(for: selectedHostID)
            .sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    package func workspaceLabel(_ id: String) -> String? {
        guard let selectedHostID else { return nil }
        return console.workspaces(for: selectedHostID).first { $0.id == id }?.label
    }

    package var defaultWorkspaceID: String? {
        guard let selectedHostID else { return nil }
        let ids = workspaces.map(\.id)
        if let remembered = recents.workspaceID(for: selectedHostID), ids.contains(remembered) { return remembered }
        return ids.first
    }

    package func cancelDirectoryRecreation() {
        guard case .confirmingDirectory = resumeState else { return }
        resumeState = .idle
    }

    private func directoryIsMissing(_ directory: String, on hostID: Host.ID) async -> Bool {
        do {
            return try await console.chatHostFiles(for: hostID).status(directory) == nil
        } catch {
            return false
        }
    }

    package func resume(
        _ listed: ListedConversation, inWorkspace workspaceID: String? = nil, recreatingDirectory: Bool = false
    ) async {
        dropReplacedHost()
        guard let hostID = selectedHostID, !isResuming, opened.contains(listed) else { return }
        let epoch = shownEpoch
        let kind = listed.conversation.program.agentKind
        resumeState = .resuming(listed.id)
        // Asked after every wait, before anything is started or made on the
        // Host and before anything is shown: leaving the Host, or the Console
        // replacing its entry, puts the state back and this resume stops.
        let isLive = { [self] in resumeState == .resuming(listed.id) && isCurrent(hostID, epoch) }
        // The list can show before the sheet knows which Agents hold its
        // conversations, and an Agent can open one after. Asking again here
        // opens that Agent instead of starting a second on the conversation.
        let open = await console.conversationHolders(on: hostID)
        guard isLive() else { return }
        if let holder = open[listed.id] {
            holders = open
            resumeState = .started(holder.id)
            return
        }
        do {
            let placement: ResumePlacement
            if listed.conversation.program.keepsDirectory {
                guard let resolved = console.resumePlacement(for: listed.conversation, on: hostID, home: home) else {
                    resumeState = .idle
                    return
                }
                if let directory = resolved.directory {
                    if recreatingDirectory {
                        try await console.makeRemoteDirectory(at: directory, on: hostID)
                        guard isLive() else { return }
                    } else {
                        let isMissing = await directoryIsMissing(directory, on: hostID)
                        guard isLive() else { return }
                        if isMissing {
                            resumeState = .confirmingDirectory(listed.id, directory)
                            return
                        }
                    }
                }
                placement = resolved
            } else if let workspaceID, let workspace = console.workspaces(for: hostID).first(where: { $0.id == workspaceID }) {
                placement = .workspace(id: workspaceID, directory: workspace.launchDirectory ?? workspace.checkoutPath)
            } else {
                let home = try await console.remoteHomeDirectory(on: hostID)
                guard isLive() else { return }
                placement = .newWorkspace(directory: home)
            }
            let agent = try await console.resume(listed.conversation, at: placement, on: hostID)
            guard isLive() else { return }
            recents.rememberHost(hostID)
            if case .workspace(let id, _) = placement {
                recents.rememberWorkspace(id, for: hostID)
            } else {
                recents.rememberWorkspace(agent.workspaceID, for: hostID)
            }
            let startedID = ConsoleAgent.ID(hostID: hostID, paneID: agent.paneID)
            await console.waitForAgent(startedID)
            guard isLive() else { return }
            if let exit = console.programExit(of: startedID) {
                resumeState = .failed(
                    listed.id, StartAgentStore.launchFailureMessage(for: ProgramEndedAtLaunch(exit: exit), starting: kind))
            } else {
                resumeState = .started(startedID)
            }
        } catch {
            guard isLive() else { return }
            resumeState = .failed(listed.id, StartAgentStore.launchFailureMessage(for: error, starting: kind))
        }
    }
}

/// Each Host's last Resume list, in memory only, so the sheet can show it
/// again while it scans. A program holds at most `HostConversationReader.limit`
/// rows, and a title is kept only while its row is.
///
/// A read keeps what it found only for the Host entry it began on: `epoch`
/// moves when the Console replaces or removes that entry, and every `keep`
/// names the epoch its read began at.
@MainActor
@Observable
package final class ResumeListCache {
    private struct HostLists {
        var conversations: [ResumableProgram: [ListedConversation]] = [:]
        var titles: [ResumableConversation.ID: String] = [:]
        var home: String?
        var accountNames: [String: String] = [:]
    }

    @ObservationIgnored private var hosts: [Host.ID: HostLists] = [:]
    private var epochs: [Host.ID: UInt64] = [:]
    @ObservationIgnored private var lastScan: UInt64 = 0
    /// The scan each kept list came from. It outlives `removeAll`, so a scan
    /// older than one already kept stays out after a memory warning too.
    @ObservationIgnored private var keptScans: [Host.ID: [ResumableProgram: UInt64]] = [:]

    package init() {}

    package func epoch(on hostID: Host.ID) -> UInt64 {
        epochs[hostID] ?? 0
    }

    /// Numbers a scan as it starts. Two windows can scan one Host at once,
    /// and the list kept is the one whose scan started last.
    package func beginScan() -> UInt64 {
        lastScan += 1
        return lastScan
    }

    package func conversations(on hostID: Host.ID) -> [ResumableProgram: [ListedConversation]] {
        hosts[hostID]?.conversations ?? [:]
    }

    package func titles(on hostID: Host.ID) -> [ResumableConversation.ID: String] {
        hosts[hostID]?.titles ?? [:]
    }

    package func home(on hostID: Host.ID) -> String? {
        hosts[hostID]?.home
    }

    package func accountNames(on hostID: Host.ID) -> [String: String] {
        hosts[hostID]?.accountNames ?? [:]
    }

    package func keep(
        _ conversations: [ListedConversation], of program: ResumableProgram, on hostID: Host.ID, epoch: UInt64,
        scan: UInt64
    ) {
        guard epoch == self.epoch(on: hostID), scan >= keptScans[hostID]?[program] ?? 0 else { return }
        keptScans[hostID, default: [:]][program] = scan
        var lists = hosts[hostID] ?? HostLists()
        lists.conversations[program] = conversations
        let listed = Set(lists.conversations.values.joined().map(\.id))
        lists.titles = lists.titles.filter { listed.contains($0.key) }
        hosts[hostID] = lists
    }

    package func keep(home: String, on hostID: Host.ID, epoch: UInt64) {
        guard epoch == self.epoch(on: hostID) else { return }
        hosts[hostID, default: HostLists()].home = home
    }

    package func keep(accountNames: [String: String], on hostID: Host.ID, epoch: UInt64) {
        guard epoch == self.epoch(on: hostID) else { return }
        hosts[hostID, default: HostLists()].accountNames = accountNames
    }

    package func keep(title: String, of id: ResumableConversation.ID, on hostID: Host.ID, epoch: UInt64) {
        guard epoch == self.epoch(on: hostID),
            hosts[hostID]?.conversations.values.contains(where: { $0.contains { $0.id == id } }) == true
        else { return }
        hosts[hostID]?.titles[id] = title
    }

    /// The Host's entry was removed or replaced: reads still out for it keep nothing.
    package func removeHost(_ hostID: Host.ID) {
        hosts[hostID] = nil
        keptScans[hostID] = nil
        epochs[hostID, default: 0] += 1
    }

    /// A memory warning. The Hosts are who they were, so a scan under way
    /// may keep its list again.
    package func removeAll() {
        hosts.removeAll()
    }
}
