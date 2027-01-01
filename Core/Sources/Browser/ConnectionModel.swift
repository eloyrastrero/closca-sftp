// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// The connection of a window: where to, where it stands, what `ssh` asks and says, and how it ended.
///
/// Every connection is launched, answered and given up from here, and its session runs on the
/// worker of the remote pane. Only one connection lives at a time: the `ssh` of the one before
/// is gone before the next is launched.
@MainActor
@Observable
public final class ConnectionModel {
    /// Where the connection stands.
    public enum State: Equatable, Sendable {
        /// There is no connection.
        case disconnected

        /// `ssh -G` is reading the configuration of `ssh` for the target, which can take as long as a command it runs.
        case resolving(target: String)

        /// `ssh` is establishing the connection.
        case connecting(target: String)

        /// `ssh` waits for the person to answer this question.
        case asking(target: String, question: PromptQuestion)

        /// The connection is established and the remote pane runs on it.
        case connected(target: String)

        /// The connection could not be established.
        case failed(target: String, failure: ConnectionFailure)

        /// An established connection was lost; the remote pane keeps what it showed, as stale.
        case lost(target: String, failure: ConnectionFailure)
    }

    /// What the person answers to a question.
    public enum Reply: Equatable, Sendable {
        /// Yes: trust the key, or allow what is asked.
        case accept

        /// No: do not trust the key, or do not allow what is asked.
        case decline

        /// The text typed.
        case text(String)

        /// The text typed, to be kept in the keychain once the connection is established, where the question offers it.
        case textToRemember(String)

        /// The secret saved for the account, where the question offers it.
        case useSaved

        /// Gives the connection up.
        case cancel
    }

    /// The most lines of `ssh` kept to tell why an established connection was lost.
    static let lostLinesKept = 20

    /// The most bytes of those lines kept: a server can have `ssh` write lines of 64 KiB each.
    static let lostBytesKept = 64 * 1_024

    /// Where the connection stands.
    public private(set) var state: State = .disconnected

    /// What `ssh` said, the command it was launched with, and what happened to the connection.
    public private(set) var log = LogBuffer()

    /// The last notice of `ssh`, which asks nothing, for the connection being established.
    public private(set) var notice: ClippedLines?

    /// Why the text given last to `connect(typed:)` is not a place to connect to, if it is not.
    private(set) var targetError: TypedDestination.Problem?

    /// Whether there is a connection that `reconnect()` can make again.
    public private(set) var canReconnect = false

    /// The entry of the connection there is now, or of the last one.
    public private(set) var entry: ServerEntry?

    /// Where `ssh` goes for the connection being made, once the configuration is read, when it is not what the entry names.
    public private(set) var resolvedDestination: ResolvedDestination?

    /// The servers the connection there is now, or the last one, goes through on the way, as the site or the
    /// configuration names them, the first one crossed first.
    public private(set) var jumpServers: [String] = []

    /// Returns the name of the jump that is asking, or `nil` for the destination; one that is not known yet gets its place on the way.
    public func jumpServer(at origin: PromptRequest.Origin) -> String? {
        guard case .jump(let index) = origin else {
            return nil
        }
        return jumpServers.indices.contains(index) ? jumpServers[index] : "#\(index + 1)"
    }

    /// What the configuration resolved the connection there is now, or the last one, and the servers on the way to.
    private(set) var route: Route?

    /// Tells whether `connect(to:)` would connect: there is no connection, or the last one failed.
    ///
    /// A connection that is being made, made or lost is never given up for another one.
    public var acceptsConnection: Bool {
        switch state {
        case .disconnected, .failed:
            true
        case .resolving, .connecting, .asking, .connected, .lost:
            false
        }
    }

    /// The command that removes from `known_hosts` the saved key of the server the last connection failed at, or else
    /// of its destination, to run once the person knows why the key changed.
    ///
    /// It names the server as `ssh` was given it, once the configuration was read, in lowercase: the name `known_hosts` keeps.
    /// The single quotes are safe: a host is checked to have none.
    public var keyRemovalCommand: String? {
        var origin = PromptRequest.Origin.destination
        if case .failed(_, let failure) = state {
            origin = failure.origin
        }
        return route?.host(at: origin).map { "ssh-keygen -R '\($0.account.knownHostsName.lowercased())'" }
    }

    /// The saved secrets the connection there is now used or saved, without those it removed, for the person to forget them.
    private(set) var usedSecrets: [SecretAccount] = []

    /// What forgetting the saved secrets of the connection there is now forgets: those it used or saved, or `nil` for none.
    public var forgettable: ForgetRequest? {
        ForgetRequest(usedSecrets)
    }

    /// Is told once each time a connection is established, with its entry and the account `ssh` went to.
    @ObservationIgnored public var onEstablished: (@MainActor (ServerEntry, ServerAccount) -> Void)?

    @ObservationIgnored private let askpassURL: URL
    @ObservationIgnored private let sshURL: URL
    @ObservationIgnored private let knownHosts: KnownHostsFiles
    @ObservationIgnored private let secrets: (any SecretStore)?
    @ObservationIgnored private let commands: AllowedCommands?
    // Set only by the tests: whether a saved secret goes without asking, whatever the signature.
    @ObservationIgnored private let canSendUnasked: Bool?
    @ObservationIgnored private let pane: PaneModel
    @ObservationIgnored private let logInterval: TimeInterval
    @ObservationIgnored private var current: Attempt?
    // Ends, one after the other, the connections that were given up.
    @ObservationIgnored private var ending: Task<Void, Never>?
    /// How many connections have been asked for.
    @ObservationIgnored private(set) var attempts = 0

    /// Is given the session of each connection once it is made, with the server it went to: the accounts the configuration
    /// resolved, and the key the server presented, or none if `ssh` told none.
    @ObservationIgnored var onConnected: (@MainActor (SFTPSession, ServerIdentity) -> Void)?

    /// Is told when a connection is lost or given up, made or not.
    @ObservationIgnored var onConnectionEnded: (@MainActor () -> Void)?

    /// Creates a model with no connection, whose sessions the remote pane given lists.
    ///
    /// - Parameters:
    ///   - askpassURL: The askpass helper, which `ssh` runs each time it has a question.
    ///   - sshURL: The `ssh` to read the configuration with and to launch.
    ///   - knownHosts: The files `ssh` looks up the keys of servers in.
    ///   - secrets: Where passwords and passphrases are saved, or `nil` to save, offer and send none.
    ///   - commands: The commands of the configuration the person allowed, or `nil` to ask each time.
    ///   - pane: The remote pane; its worker runs the connection and the session.
    public convenience init(
        askpassURL: URL,
        sshURL: URL = SSHCommand.executableURL,
        knownHosts: KnownHostsFiles,
        secrets: (any SecretStore)? = nil,
        commands: AllowedCommands? = nil,
        pane: PaneModel
    ) {
        self.init(
            askpassURL: askpassURL, sshURL: sshURL, knownHosts: knownHosts, secrets: secrets, commands: commands, pane: pane, logInterval: 0.1
        )
    }

    /// Creates a model whose lines of `ssh` reach the log at most once every `logInterval` seconds, and whose saved
    /// secrets go without asking as `canSendUnasked` says, if it says anything; otherwise, as the connector decides from
    /// the helper, the protection of this process and the seal of the app.
    init(
        askpassURL: URL,
        sshURL: URL,
        knownHosts: KnownHostsFiles,
        secrets: (any SecretStore)? = nil,
        commands: AllowedCommands? = nil,
        canSendUnasked: Bool? = nil,
        pane: PaneModel,
        logInterval: TimeInterval
    ) {
        self.askpassURL = askpassURL
        self.sshURL = sshURL
        self.knownHosts = knownHosts
        self.secrets = secrets
        self.commands = commands
        self.canSendUnasked = canSendUnasked
        self.pane = pane
        self.logInterval = logInterval
        pane.onConnectionLost = { [weak self] in
            self?.paneLostConnection()
        }
    }

    /// Connects to an entry unless the window has a connection, being made, made or lost; it tells whether it did.
    ///
    /// It returns once the connection is made, has failed or was given up. The remote pane starts
    /// in the folder of the entry, if it has one. Choosing another server never ends a connection:
    /// with one, nothing is touched, and the entry is for a new window.
    public func connect(to entry: ServerEntry) async -> Bool {
        guard acceptsConnection else {
            return false
        }
        await open(entry, at: nil)
        return true
    }

    /// Connects to the place typed as `connect(to:)` does, but in place of any connection there is, for the tests.
    ///
    /// Text that is not a place to connect to launches nothing and leaves any connection as it is.
    func connect(typed text: String) async {
        let typed: TypedDestination
        do {
            typed = try TypedDestination(parsing: text)
        } catch {
            targetError = error as? TypedDestination.Problem
            return
        }
        targetError = nil
        await open(ServerEntry(typed: typed, section: .typed), at: nil)
    }

    /// Makes the last connection again, with the same entry, and opens the remote pane where it was.
    public func reconnect() async {
        guard let entry else {
            return
        }
        await open(entry, at: pane.path)
    }

    /// Answers the question on screen; it does nothing if there is none.
    public func answer(_ reply: Reply) {
        guard case .asking(let name, let question) = state, let current else {
            return
        }
        state = .connecting(target: name)
        current.bridge.answer(PromptReply(reply), to: question.id)
    }

    /// Answers a question only if it is still the one on screen, so that what was typed for one never goes to the next.
    public func answer(_ reply: Reply, to questionID: Int) {
        guard case .asking(_, let question) = state, question.id == questionID else {
            return
        }
        answer(reply)
    }

    /// Gives the connection up, whether it is being established or established, and returns once its `ssh` no longer exists.
    public func disconnect() async {
        if current != nil {
            log.append("Disconnected", from: .event)
        }
        endCurrent(keepingItems: false)
        state = .disconnected
        notice = nil
        await ending?.value
    }

    // MARK: - Connecting

    // Opens the remote pane at the path given; without one, in the folder of the entry, or where the server starts.
    private func open(_ entry: ServerEntry, at path: FilePath?) async {
        endCurrent(keepingItems: path != nil)
        attempts += 1
        let number = attempts
        let target = entry.target
        let name = target.text
        let bridge = PromptBridge(
            onQuestion: { [weak self] question in
                self?.show(question, from: number)
            },
            onNotice: { [weak self] notice in
                self?.show(notice, from: number)
            }
        )
        let lines = PendingLog(interval: logInterval) { [weak self] lines in
            self?.take(lines, from: number)
        }
        let attempt = Attempt(
            number: number,
            target: target,
            bridge: bridge,
            lines: lines,
            source: Confined(on: pane.worker)
        )
        current = attempt
        self.entry = entry
        canReconnect = true
        notice = nil
        route = nil
        resolvedDestination = nil
        usedSecrets = []
        jumpServers = entry.request.jumps.map(\.text)
        // The command is logged once the configuration has said what it is.
        state = .resolving(target: name)

        // The ssh of the connection before is gone before another one is launched.
        await ending?.value
        // Given up meanwhile; a second barrier: the connector launches nothing once cancelled.
        guard current === attempt else {
            return
        }
        let onExit: @Sendable (ProcessExit) -> Void = { [weak self] exit in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.sshEnded(exit, from: number)
                }
            }
        }
        // Waits for nobody: the note goes to the main thread, as what the configuration resolved does.
        let onSecretNote: @Sendable (SecretNote) -> Void = { [weak self] note in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.take(note, from: number)
                }
            }
        }
        let approved = commands?.store
        // On a thread of the connector, before anything is launched. A text allowed before is not asked about again.
        let onCommand: @Sendable (ProxyCommandRequest) -> Bool = { [weak self] request in
            let template = request.command.template
            var permission = CommandPermission.before
            if approved?.allows(template) != true {
                guard bridge.allows(request) else {
                    return false
                }
                do {
                    try approved?.allow(template)
                    permission = .now
                } catch {
                    permission = .notKept
                }
            }
            DispatchQueue.main.async { [permission] in
                MainActor.assumeIsolated {
                    self?.take(request, permission, from: number)
                }
            }
            return true
        }
        let connector = canSendUnasked.map { canSendUnasked in
            SSHConnector(
                askpassURL: askpassURL, sshURL: sshURL, knownHosts: knownHosts, secretStore: secrets, canSendUnasked: canSendUnasked,
                onPrompt: { bridge.ask($0) }, onCommand: onCommand, onErrorLine: { lines.add(String(displaying: $0)) }, onExit: onExit, onSecretNote: onSecretNote
            )
        } ?? SSHConnector(
            askpassURL: askpassURL,
            sshURL: sshURL,
            knownHosts: knownHosts,
            secretStore: secrets,
            onPrompt: { bridge.ask($0) },
            onCommand: onCommand,
            onErrorLine: { lines.add(String(displaying: $0)) },
            onExit: onExit,
            onSecretNote: onSecretNote
        )
        let cancellation = attempt.cancellation
        let source = attempt.source
        let request = entry.request
        // Told as soon as it is known, while ssh is being launched: its questions and lines come after this.
        let onResolved: @Sendable (Route) -> Void = { [weak self] route in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.take(route, from: number)
                }
            }
        }
        let result: Result<Established, any Error>
        do {
            result = .success(try await pane.worker.run {
                var resolved: Route?
                let made = try connector.establish(to: request, cancellation: cancellation) { route in
                    resolved = route
                    onResolved(route)
                }
                source.value = RemoteDirectory(session: made.session)
                // A session is only handed over once the configuration was read.
                return Established(session: made.session, hostKey: made.hostKey, route: resolved!)
            })
        } catch {
            result = .failure(error)
        }
        lines.flush()
        guard current === attempt else {
            return
        }
        switch result {
        case .success(let established):
            let session = established.session
            take(established.route, from: number)
            attempt.phase = .connected
            state = .connected(target: name)
            log.append(Self.greeting(session.extensions), from: .event)
            onEstablished?(entry, established.route.destination.account)
            if let exit = attempt.exit {
                // ssh ended before the main thread knew the connection was made. A second barrier:
                // otherwise the pane's first listing finds the connection closed and loses it the same way.
                lose(attempt, exit: exit)
                return
            }
            onConnected?(session, ServerIdentity(
                account: established.route.destination.account, jumps: established.route.jumps.map(\.host.account), hostKey: established.hostKey
            ))
            if path == nil, let folder = entry.remoteFolder {
                await pane.attach(source, atTyped: folder)
            } else {
                await pane.attach(source, at: path)
            }
        case .failure(let error):
            let failure = ConnectionFailure(error)
            // Its ssh is ended if it is not gone yet, and then a question still on screen counts as cancelled.
            endCurrent(keepingItems: path != nil)
            if failure.reason == .cancelled {
                log.append("Cancelled" + Self.ending(failure.exit), from: .event)
                state = .disconnected
            } else {
                // Which one it is needs no saying when it is the only one, as the log has named it.
                let jump = failure.jumpServer.map { "jump server" + (jumpServers == [$0] ? "" : " " + $0) }
                if let key = failure.presentedKey {
                    // From ssh itself, through the helper: the type and the fingerprint were checked to be plain ASCII.
                    log.append("The \(jump ?? "server") presented the key \(key.type) \(key.fingerprint), which is not one saved for it", from: .event)
                }
                log.append("Connection failed\(jump.map { " at the " + $0 } ?? ""): \(Self.reasonText(failure.reason))" + Self.ending(failure.exit), from: .event)
                state = .failed(target: name, failure: failure)
            }
        }
    }

    // Lets go of the connection there is, if any: nothing it brings is shown from now on, and its ssh is ended.
    private func endCurrent(keepingItems: Bool) {
        pane.detach(keepingItems: keepingItems)
        guard let attempt = current else {
            return
        }
        current = nil
        onConnectionEnded?()
        let previous = ending
        let worker = pane.worker
        ending = Task {
            await previous?.value
            await Self.cancel(attempt.cancellation)
            // Only once ssh is gone: a helper answered "cancel" before would have it take the failure for an answer.
            attempt.bridge.retire()
            let source = attempt.source
            // The session is let go of on its own thread.
            _ = try? await worker.run { source.value = nil }
        }
    }

    // Gives the connection up on a thread of its own: cancelling blocks until ssh no longer exists.
    private nonisolated static func cancel(_ cancellation: ConnectionCancellation) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Thread {
                cancellation.cancel()
                continuation.resume()
            }.start()
        }
    }

    // MARK: - What the connection brings

    // What the configuration resolved to, once for each connection: the commands, where they go and what is not applied.
    private func take(_ route: Route, from number: Int) {
        guard let current, current.number == number, current.route == nil else {
            return
        }
        let host = route.destination
        current.route = route
        self.route = route
        jumpServers = route.jumps.map(\.target.text)
        resolvedDestination = host.differs(from: current.target) ? ResolvedDestination(host.account) : nil
        log.append(commandLine(for: host), from: .command)
        if let configuration = SSHCommand.configuration(for: host.account) {
            log.append("The configuration given: \(configuration)", from: .event)
        }
        // The last one first, as each ssh launches the one before it.
        for index in route.jumps.indices.reversed() {
            log.append(jumpCommandLine(at: index, of: route), from: .command)
        }
        log.append("Resolved \(current.name) to \(host.account.text)", from: .event)
        if !route.jumps.isEmpty {
            log.append(
                "Through the jump server\(route.jumps.count > 1 ? "s" : "") \(jumpServers.joined(separator: ", ")), resolved to "
                    + route.jumps.map(\.host.account.text).joined(separator: ", "),
                from: .event
            )
        }
        for (name, resolved) in [(current.name, host)] + route.jumps.map({ ($0.target.text, $0.host) }) {
            if resolved.jumpIsFromCommand, let jump = resolved.jumps.first {
                log.append("The ProxyCommand of \(name) is a jump written by hand (ssh -W): taken as the jump server \(jump.text)", from: .event)
            }
        }
        if !host.unapplied.isEmpty {
            log.append("Not applied from the ssh configuration: " + host.unapplied.joined(separator: ", "), from: .event)
        }
        for jump in route.jumps where !jump.host.unapplied.isEmpty {
            let name = route.jumps.count > 1 ? " " + jump.target.text : ""
            log.append("Not applied from the ssh configuration for the jump server\(name): " + jump.host.unapplied.joined(separator: ", "), from: .event)
        }
        if case .resolving = state {
            state = .connecting(target: current.name)
        }
    }

    // How a command of the configuration came to be allowed.
    private enum CommandPermission {
        case before, now, notKept
    }

    // A command about to be run: the command whole, and whether the person was asked this time.
    private func take(_ request: ProxyCommandRequest, _ permission: CommandPermission, from number: Int) {
        guard let current, current.number == number else {
            return
        }
        let server = jumpServer(at: request.origin) ?? current.name
        let how = switch permission {
        case .before:
            "allowed before"
        case .now:
            "allowed now"
        case .notKept:
            "allowed now, but that could not be kept: it will be asked again"
        }
        log.append("Running the ProxyCommand of the ssh configuration to reach \(server), \(how):", from: .event)
        // It is written by the person, and may have the password of a proxy in it.
        log.append(String(displayingOnlyASCII: request.command.command), from: .command, isPrivate: true)
        if permission == .now {
            Task { [commands] in await commands?.refresh() }
        }
    }

    private func show(_ question: PromptQuestion, from number: Int) {
        // Asked once connected is a second barrier: the askpass server closes before connect returns.
        guard let current, current.number == number, current.phase == .connecting else {
            return
        }
        current.lines.flush()
        state = .asking(target: current.name, question: question)
    }

    private func show(_ notice: ClippedLines, from number: Int) {
        guard let current, current.number == number else {
            return
        }
        current.lines.flush()
        self.notice = notice
        for line in notice.lines(saying: { "(\($0) lines not shown)" }) {
            log.append(line, from: .ssh)
        }
    }

    // What the connection did with a saved secret: a line of the program in the log, and what it used or saved, to forget it.
    private func take(_ note: SecretNote, from number: Int) {
        guard let current, current.number == number else {
            return
        }
        current.lines.flush()
        log.append(Self.text(of: note), from: .event)
        switch note {
        case .usedSaved(let account), .saved(let account):
            if !usedSecrets.contains(account) {
                usedSecrets.append(account)
            }
        case .removed(let account):
            usedSecrets.removeAll { $0 == account }
        case .notAccepted, .otherHostKey, .storeFailed:
            break
        }
    }

    /// Takes out of what the connection used or saved the secrets that were forgotten, and says in the log which went.
    func forgot(_ request: ForgetRequest) {
        usedSecrets.removeAll(where: request.accounts.contains)
        for account in request.accounts {
            log.append(Self.text(of: .removed(account)), from: .event)
        }
    }

    private func take(_ lines: LogBuffer, from number: Int) {
        guard let current, current.number == number else {
            return
        }
        log.append(contentsOf: lines)
        current.lastLines.append(contentsOf: lines)
    }

    private func sshEnded(_ exit: ProcessExit, from number: Int) {
        guard let current, current.number == number else {
            return
        }
        current.lines.flush()
        switch current.phase {
        case .connecting:
            // The connection was handed over and ssh ended before the main thread knew: it is lost as soon as it is made.
            current.exit = exit
        case .connected:
            lose(current, exit: exit)
        case .lost:
            // Lost on a request first: now it is known how ssh ended.
            guard current.exit == nil, case .lost(let name, _) = state else {
                return
            }
            current.exit = exit
            state = .lost(target: name, failure: ConnectionFailure(lostWith: exit, lines: current.lastLines.lines.map(\.text)))
            log.append(Self.exitText(exit), from: .event)
        }
    }

    private func paneLostConnection() {
        // A second barrier: the pane is let go of before the connection stops being established, and then drops what comes late.
        guard let current, current.phase == .connected else {
            return
        }
        lose(current, exit: current.exit)
    }

    private func lose(_ attempt: Attempt, exit: ProcessExit?) {
        onConnectionEnded?()
        attempt.phase = .lost
        attempt.exit = exit
        pane.detach(keepingItems: true)
        state = .lost(target: attempt.name, failure: ConnectionFailure(lostWith: exit, lines: attempt.lastLines.lines.map(\.text)))
        log.append("Connection lost" + Self.ending(exit), from: .event)
    }

    // MARK: - Texts of the log

    private func commandLine(for host: ResolvedHost) -> String {
        ([sshURL.path] + SSHCommand.arguments(for: host, knownHosts: knownHosts, askpassURL: askpassURL)).map(Self.shellWord).joined(separator: " ")
    }

    // What the helper becomes to make a jump: no shell runs it, but written so, it can be run as shown.
    private func jumpCommandLine(at index: Int, of route: Route) -> String {
        let arguments = SSHCommand.jumpArguments(
            bastion: route.jumps[index].host, destination: route.account(after: index), knownHosts: knownHosts, askpassURL: askpassURL
        )
        return ([sshURL.path] + arguments).map(Self.shellWord).joined(separator: " ")
    }

    // Quotes a word that a shell would not take as it is, so that the line can be run as shown.
    private static func shellWord(_ word: String) -> String {
        let plain = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@%+=:,./_-".unicodeScalars)
        guard !word.isEmpty, word.unicodeScalars.allSatisfy(plain.contains) else {
            return "'" + String(displaying: Array(word.utf8)).replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        return word
    }

    /// Writes a line of the program to the log, such as what an operation of the remote pane did.
    public func appendEvent(_ text: String) {
        log.append(text, from: .event)
    }

    /// Writes a command the program had run to the log, already safe to show.
    func appendCommand(_ text: String) {
        log.append(text, from: .command)
    }

    // The names and data of the extensions come from the server: between quotes, they cannot pass for words of the program.
    private static func greeting(_ extensions: [ExtensionPair]) -> String {
        let named = extensions.map { LogText.quoted(String(displaying: $0.name)) + "=" + LogText.quoted(String(displaying: $0.data)) }
        return "SFTP version \(SFTPSession.protocolVersion)"
            + (named.isEmpty ? "" : "; extensions: " + named.joined(separator: ", "))
    }

    /// The line of the log of what the connection did with a saved secret; it names the account or the key, never the secret.
    static func text(of note: SecretNote) -> String {
        switch note {
        case .usedSaved(let account):
            "Used the saved \(kind(of: account)) for \(quoted(account))"
        case .notAccepted(let account):
            "The saved \(kind(of: account)) for \(quoted(account)) was not accepted"
        case .otherHostKey(let account):
            "The server's key is not the one the password for \(quoted(account)) was saved with"
        case .saved(let account):
            "Saved the \(kind(of: account)) for \(quoted(account)) in the keychain"
        case .removed(let account):
            "Removed the saved \(kind(of: account)) for \(quoted(account)) from the keychain"
        case .storeFailed(let account, let error):
            "The keychain failed with the \(kind(of: account)) for \(quoted(account)) (\(text(of: error)))"
        }
    }

    private static func kind(of account: SecretAccount) -> String {
        if case .passphrase = account {
            return "passphrase"
        }
        return "password"
    }

    // The whole account, as `user@host:port` and its alias if it has one, or the path of the key, safe to show and between quotes.
    private static func quoted(_ account: SecretAccount) -> String {
        switch account {
        case .password(let server):
            LogText.quoted(server.identityText)
        case .passphrase(let keyPath):
            LogText.quoted(String(displaying: Array(keyPath.utf8)))
        }
    }

    private static func text(of error: SecretStoreError) -> String {
        switch error {
        case .keychain(let status):
            "status \(status)"
        case .malformed:
            "the item is not one this app understands"
        case .unsavable:
            "the secret cannot be kept"
        case .invalidAccount:
            "no item can be named for it"
        }
    }

    private static func reasonText(_ reason: ConnectionError.Reason?) -> String {
        switch reason {
        case nil:
            "error"
        case .configurationRejected(.sshFailed)?:
            // What ssh -G wrote is in the details, not here.
            "configurationRejected(sshFailed)"
        case .configurationRejected(.proxyCommand(let problem))?:
            "configurationRejected(proxyCommand: \(problem))"
        case .configurationRejected(let problem)?:
            "configurationRejected(\(problem))"
        case let reason?:
            "\(reason)"
        }
    }

    private static func ending(_ exit: ProcessExit?) -> String {
        exit.map { "; " + exitText($0) } ?? ""
    }

    private static func exitText(_ exit: ProcessExit) -> String {
        switch exit {
        case .exited(let status):
            "ssh exited with status \(status)"
        case .signaled(let signal):
            "ssh was ended by signal \(signal)"
        }
    }
}

/// Where `ssh` goes once the configuration is read, as the window shows it.
public struct ResolvedDestination: Equatable, Sendable {
    /// The user `ssh` logs in as.
    public let user: String

    /// The host `ssh` connects to.
    public let host: String

    /// The port `ssh` connects to.
    public let port: UInt16

    /// The user and the host, as `user@host`, with an IPv6 address between brackets.
    public let userAtHost: String

    init(_ account: ServerAccount) {
        user = account.user
        host = account.host
        port = account.port
        // An account always makes a target: its parts passed the same rules.
        userAtHost = (try? ConnectionTarget(user: account.user, host: account.host, port: nil))?.text ?? account.text
    }
}

/// A session just established, with the key its server presented and what the configuration resolved the way to it to.
private struct Established: @unchecked Sendable {
    let session: SFTPSession
    let hostKey: PresentedHostKey?
    let route: Route
}

/// One connection, from the moment it is asked for until it is given up.
@MainActor
private final class Attempt {
    enum Phase {
        case connecting, connected, lost
    }

    let number: Int
    let target: ConnectionTarget
    let name: String
    let cancellation = ConnectionCancellation()
    let bridge: PromptBridge
    let lines: PendingLog
    // The session, as the source of the remote pane: set and let go of on the worker.
    let source: Confined<any DirectorySource>
    var phase = Phase.connecting
    var exit: ProcessExit?
    var route: Route?
    // What ssh wrote last, to tell with a lost connection: few lines and little text, whatever the server has it write.
    var lastLines = LogBuffer(maxLines: ConnectionModel.lostLinesKept, maxBytes: ConnectionModel.lostBytesKept)

    init(number: Int, target: ConnectionTarget, bridge: PromptBridge, lines: PendingLog, source: Confined<any DirectorySource>) {
        self.number = number
        self.target = target
        name = target.text
        self.bridge = bridge
        self.lines = lines
        self.source = source
    }
}

extension PromptReply {
    /// Turns what the person answered into what is handed to `ssh`.
    init(_ reply: ConnectionModel.Reply) {
        switch reply {
        case .accept:
            self = .accept
        case .decline:
            self = .decline
        case .text(let text):
            self = .text(Array(text.utf8))
        case .textToRemember(let text):
            // Nothing empty is kept: for a passphrase, empty means "leave this key aside".
            self = text.isEmpty ? .text([]) : .remember(Array(text.utf8))
        case .useSaved:
            self = .useSaved
        case .cancel:
            self = .cancel
        }
    }
}
