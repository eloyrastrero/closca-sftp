// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os

/// Connects to a server through `ssh` and starts an SFTP session over the connection.
///
/// The functions it is given are called from threads of its own: `onPrompt`, `onErrorLine` and `onSecretNote`
/// while `connect(to:)` waits, and `onExit` once the connection it established is over.
public struct SSHConnector: Sendable {
    /// The seconds `ssh` is given to end before a failure is reported without how it ended.
    static let exitWait: TimeInterval = 2

    /// What the program at the other end of the askpass socket has to be, or `nil` for the helper at `askpassURL`, byte
    /// for byte: the code hash of that file, read from it each time a connection begins.
    let helperRequirement: HelperRequirement?

    /// The seal of the app the helper is in, which says what the helper has to be and is looked at before anything is
    /// launched and at each message of a helper, or `nil` if the helper is not in the app this process runs from, by a
    /// path with no links: then the helper is required as its file is, and no saved secret goes without asking.
    let seal: BundleSeal?

    /// Whether a saved secret may be sent without asking: only when the helper is required, this process runs
    /// protected, with Hardened Runtime and no debugging permission, and the app the helper is in has a seal.
    let canSendUnasked: Bool

    private let askpassURL: URL
    private let sshURL: URL
    private let configFile: String?
    private let knownHosts: KnownHostsFiles
    private let keygenURL: URL
    private let secretStore: (any SecretStore)?
    private let onPrompt: @Sendable (PromptRequest) -> PromptReply
    private let onCommand: (@Sendable (ProxyCommandRequest) -> Bool)?
    private let onErrorLine: @Sendable ([UInt8]) -> Void
    private let onExit: @Sendable (ProcessExit) -> Void
    private let onSecretNote: @Sendable (SecretNote) -> Void

    /// Creates a connector.
    ///
    /// - Parameters:
    ///   - askpassURL: The askpass helper, which `ssh` runs each time it has a question.
    ///   - sshURL: The `ssh` to read the configuration with and to launch.
    ///   - configFile: The configuration of `ssh` to read, or `nil` for the one `ssh` reads by itself.
    ///   - knownHosts: The files `ssh` looks up the keys of servers in, and saves a key the person accepts to.
    ///   - secretStore: Where passwords and passphrases are saved, or `nil` to save, offer and send none. Unless this
    ///     app runs with Hardened Runtime and no debugging permission, from an app with the helper in it, a saved
    ///     secret is only ever offered, never sent without asking.
    ///   - onPrompt: Answers each question of `ssh` that a saved secret does not. It may take as long as a person needs.
    ///   - onCommand: Tells whether a command of the configuration may be run on this Mac to open the way, before anything
    ///     of the connection is launched. It may take as long as a person needs, on a thread of its own, and nothing waits
    ///     for it once the connection is given up. `nil` for nobody to ask: then such a connection is not tried.
    ///   - onErrorLine: Receives each line `ssh` writes to its error output, as bytes. Part
    ///     of them may come from the server: they go through `String(displaying:)` before
    ///     a person sees them.
    ///   - onExit: Is told once how `ssh` ended, for a connection that `connect(to:)` handed
    ///     over: whether it ended by itself, because the network went down, or because the
    ///     connection was given up. Its last lines have been handed over by then.
    ///   - onSecretNote: Is told what was done with saved secrets, for the log. It never carries a secret.
    public init(
        askpassURL: URL,
        sshURL: URL = SSHCommand.executableURL,
        configFile: String? = nil,
        knownHosts: KnownHostsFiles,
        secretStore: (any SecretStore)? = nil,
        onPrompt: @escaping @Sendable (PromptRequest) -> PromptReply,
        onCommand: (@Sendable (ProxyCommandRequest) -> Bool)? = nil,
        onErrorLine: @escaping @Sendable ([UInt8]) -> Void,
        onExit: @escaping @Sendable (ProcessExit) -> Void = { _ in },
        onSecretNote: @escaping @Sendable (SecretNote) -> Void = { _ in }
    ) {
        self.init(
            askpassURL: askpassURL,
            sshURL: sshURL,
            configFile: configFile,
            knownHosts: knownHosts,
            helperRequirement: nil,
            seal: BundleSeal.ofThisProcess(holding: askpassURL),
            secretStore: secretStore,
            onPrompt: onPrompt,
            onCommand: onCommand,
            onErrorLine: onErrorLine,
            onExit: onExit,
            onSecretNote: onSecretNote
        )
    }

    /// Creates a connector that sends saved secrets without asking as told, however this process runs: for the tests
    /// of the package, which run without Hardened Runtime. The app is not in the package and cannot call it.
    package init(
        askpassURL: URL,
        sshURL: URL,
        knownHosts: KnownHostsFiles,
        secretStore: (any SecretStore)?,
        canSendUnasked: Bool,
        onPrompt: @escaping @Sendable (PromptRequest) -> PromptReply,
        onCommand: (@Sendable (ProxyCommandRequest) -> Bool)? = nil,
        onErrorLine: @escaping @Sendable ([UInt8]) -> Void,
        onExit: @escaping @Sendable (ProcessExit) -> Void,
        onSecretNote: @escaping @Sendable (SecretNote) -> Void
    ) {
        self.init(
            askpassURL: askpassURL,
            sshURL: sshURL,
            knownHosts: knownHosts,
            helperRequirement: nil,
            seal: BundleSeal.ofThisProcess(holding: askpassURL),
            secretStore: secretStore,
            canSendUnasked: canSendUnasked,
            onPrompt: onPrompt,
            onCommand: onCommand,
            onErrorLine: onErrorLine,
            onExit: onExit,
            onSecretNote: onSecretNote
        )
    }

    /// Creates a connector whose helper has to meet the requirement given, which a test chooses, or by default its code
    /// hash, in an app with the seal given, if any, and which sends saved secrets without asking only if told to; by
    /// default, only if the requirement is enforced, the protection of this process allows it and there is a seal.
    /// A test may also choose the `ssh-keygen` that tells the known keys of a server.
    init(
        askpassURL: URL,
        sshURL: URL = SSHCommand.executableURL,
        configFile: String? = nil,
        knownHosts: KnownHostsFiles,
        helperRequirement: HelperRequirement?,
        seal: BundleSeal? = nil,
        secretStore: (any SecretStore)? = nil,
        canSendUnasked: Bool? = nil,
        runtimeAllows: Bool = RuntimeProtection.ofThisProcess,
        keygenURL: URL = KnownHostKeys.programURL,
        onPrompt: @escaping @Sendable (PromptRequest) -> PromptReply,
        onCommand: (@Sendable (ProxyCommandRequest) -> Bool)? = nil,
        onErrorLine: @escaping @Sendable ([UInt8]) -> Void,
        onExit: @escaping @Sendable (ProcessExit) -> Void = { _ in },
        onSecretNote: @escaping @Sendable (SecretNote) -> Void = { _ in }
    ) {
        self.askpassURL = askpassURL
        self.sshURL = sshURL
        self.configFile = configFile
        self.knownHosts = knownHosts
        self.keygenURL = keygenURL
        self.helperRequirement = helperRequirement
        self.seal = seal
        self.canSendUnasked = canSendUnasked ?? ((helperRequirement?.isEnforced ?? true) && runtimeAllows && seal != nil)
        self.secretStore = secretStore
        self.onPrompt = onPrompt
        self.onCommand = onCommand
        self.onErrorLine = onErrorLine
        self.onExit = onExit
        self.onSecretNote = onSecretNote
    }

    /// A connection just made: its session, and the key the server presented to the main `ssh`.
    public struct Established: Sendable {
        /// The SFTP session, once the server has greeted.
        public let session: SFTPSession

        /// The key the helper told for the main `ssh`, which through jumps is that of the destination; `nil` if it told none.
        public let hostKey: PresentedHostKey?
    }

    /// Connects as `establish(to:cancellation:onResolved:)` does, and returns only the session.
    ///
    /// - Throws: What `establish(to:cancellation:onResolved:)` throws.
    public func connect(
        to request: ConnectionRequest,
        cancellation: ConnectionCancellation = ConnectionCancellation(),
        onResolved: (Route) -> Void = { _ in }
    ) throws -> SFTPSession {
        try establish(to: request, cancellation: cancellation, onResolved: onResolved).session
    }

    /// Reads the configuration of `ssh` for what was asked, launches `ssh` bound to what it resolved to,
    /// answers its questions and returns the SFTP session once the server has greeted, with the key the server presented.
    ///
    /// It blocks until the session is established, the connection fails or it is given up.
    /// Reading the configuration has no time limit of its own: a command of a `Match exec` may take long.
    /// Each jump, of the site or of the configuration, is read with the same configuration and launched by the app,
    /// with the same protections as the main `ssh`; a way of more than `JumpList.maxCount` jumps or that asks for one
    /// twice is not tried, nor one with a jump with a user of a domain or whose command would not fit in a message to the
    /// helper. A command of the configuration, for the server reached first, is run only if `onCommand` allows it, byte for
    /// byte as it was asked about, and gets nothing of this app. A saved password goes unasked only to an `ssh` that asks again for one refused.
    /// When a connection fails by itself after a server presented its key, that key is compared with the known hosts
    /// to tell whether it changed: `ssh-keygen` reads them, for two seconds at most.
    ///
    /// - Parameters:
    ///   - request: What to connect to, and the key and the jumps of the site.
    ///   - cancellation: What another thread gives the connection up with. Giving it up ends
    ///     `ssh` (or the `ssh -G` reading the configuration) and makes this call fail as if the person
    ///     had cancelled at a question. It goes on covering the session that is returned: giving it up
    ///     later ends that `ssh` too.
    ///   - onResolved: Is told, once, what the configuration resolved the destination and each jump to, before `ssh`
    ///     is launched.
    /// - Throws: A `ConnectionError` that says why there is no connection, and at which server, or the
    ///   error itself when it is not about how the connection ended: `ssh` could not be launched,
    ///   the askpass socket could not be created, or the server speaks another version of SFTP.
    public func establish(
        to request: ConnectionRequest,
        cancellation: ConnectionCancellation = ConnectionCancellation(),
        onResolved: (Route) -> Void = { _ in }
    ) throws -> Established {
        // Without its helper ssh takes every question as answered with nothing, and it
        // would send an empty password to the server.
        guard Self.isProgram(askpassURL) else {
            throw ConnectionError(reason: .helperMissing, exit: nil, lines: [])
        }
        // Before anything is launched, not even ssh to read the configuration.
        let requirement = try requirementOfHelper()
        let base = SSHEnvironment.current
        // Without the helper or its socket, which does not exist yet: what the configuration runs cannot ask anything.
        let resolver = SSHResolver(sshURL: sshURL, configFile: configFile, environment: base)
        let route = try Route.resolve(request) { try resolver.resolve($0, cancellation: cancellation) }
        let resolved = route.destination
        let targets = route.jumps.map(\.target)
        if let request = route.command, onCommand == nil {
            throw ConnectionError(
                reason: .configurationRejected(.proxyCommand(.nobodyToAsk)), exit: nil, lines: [],
                origin: request.origin, jump: request.origin.target(among: targets)
            )
        }
        onResolved(route)
        guard allowsCommand(of: route, cancellation: cancellation) else {
            throw ConnectionError(reason: .cancelled, exit: nil, lines: [])
        }
        // What was asked about, whatever the configuration says by now.
        let proxyCommand = route.command.map { ProxyCommandLaunch.launch($0.command.command, base: base) }
        let recent = OSAllocatedUnfairLock(initialState: RecentLines())
        let begun = try cancellation.begin(
            launching: {
                let server = try AskpassServer()
                // Made before ssh is launched: one that the helper could not be sent is never tried.
                let jumps = route.jumps.indices.map { jumpCommand(at: $0, of: route, base: base, socketPath: server.socketPath) }
                if let index = jumps.firstIndex(where: { !$0.fitsInOneMessage }) {
                    throw ConnectionError(
                        reason: .configurationRejected(.jumpTooLong), exit: nil, lines: [], origin: .jump(index), jump: targets[index]
                    )
                }
                let transport = try ProcessTransport(
                    executableURL: sshURL,
                    arguments: SSHCommand.arguments(for: resolved, knownHosts: knownHosts, askpassURL: askpassURL),
                    environment: SSHEnvironment.launching(
                        base: base,
                        askpassURL: askpassURL,
                        socketPath: server.socketPath,
                        throughJump: resolved.isBehindHelper
                    ),
                    configuration: SSHCommand.configuration(for: resolved.account).map { Array(($0 + "\n").utf8) },
                    onErrorLine: { [onErrorLine] line in
                        recent.withLock { $0.append(line) }
                        onErrorLine(line)
                    }
                )
                return (server: server, transport: transport, jumps: jumps)
            },
            endedBy: { launched in
                let (server, handle) = (launched.server, launched.transport.handle)
                return {
                    // First ssh, then the questions: a helper that found nobody to ask would
                    // fail, and ssh would take that for an empty answer. Closing the questions
                    // here, and not only when this call notices, removes the socket before
                    // whoever gave the connection up goes on, which may be to end the program.
                    handle.terminateAndWait()
                    server.close()
                }
            }
        )
        guard let (server, transport, jumps) = begun else {
            throw ConnectionError(reason: .cancelled, exit: nil, lines: [])
        }
        // The questions end with this call, however it ends.
        defer { server.close() }
        let handle = transport.handle
        // The account each ssh was given: a password question has to name it to be answered with a saved one.
        let accounts = Dictionary(uniqueKeysWithValues: route.origins.compactMap { ssh in route.host(at: ssh).map { (ssh, $0.account) } })
        // Each ssh by what its own configuration says: one that does not ask again would hide a saved password that fails.
        let asksPasswordAgain = Set(route.origins.filter { route.host(at: $0)?.asksPasswordAgain == true })
        let secrets = secretStore.map { store in
            ConnectionSecrets(
                store: store, accounts: accounts, canSendUnasked: canSendUnasked, asksPasswordAgain: asksPasswordAgain, onNote: onSecretNote
            )
        }
        let sealHolds: (@Sendable () -> Bool)?
        if let seal {
            sealHolds = { seal.holds() }
        } else {
            sealHolds = nil
        }
        server.start(
            servingChildrenOf: handle.identifier,
            requiring: requirement,
            sealHolds: sealHolds,
            jumps: jumps,
            proxyCommand: proxyCommand,
            secrets: secrets,
            onPrompt: onPrompt,
            // It ends with ssh even if it leaves its group.
            onProxyCommand: { handle.alsoEnds($0) },
            // The group of ssh, while it leads it: the ssh of each jump and every helper end with it.
            endProcess: { handle.terminateAndWait() }
        )

        // Tells how ssh ended and what it wrote last.
        func ending() -> (exit: ProcessExit?, lines: [[UInt8]]) {
            // First of all, so that nobody is asked anything for a connection that is over.
            server.close()
            let exit = transport.waitForExit(upTo: Self.exitWait)
            return (exit, recent.withLock { $0.lines })
        }

        // Tells why the connection was ended on purpose, if it was: at a question or from outside.
        func endedOnPurpose() -> PromptEnd? {
            server.end ?? (cancellation.isCancelled ? .cancelled : nil)
        }

        // Which ssh asked the question that ended the connection; given up from outside, none in particular.
        func endedAt() -> PromptRequest.Origin {
            server.end == nil ? .destination : server.endOrigin ?? .destination
        }

        let session: SFTPSession
        do {
            // The greeting comes once ssh has finished with its questions.
            session = try SFTPSession(transport: transport)
        } catch {
            let (exit, lines) = ending()
            // Only for a connection that closed by itself: one ended on purpose says why, and so does one that is not SFTP.
            let changed = endedOnPurpose() == nil && ConnectionError.isClosed(error)
                ? changedKey(told: server, on: route, base: base)
                : nil
            let commandWithoutServer = route.command.flatMap { server.hasGreeted($0.origin) ? nil : $0.origin }
            // Asked again: ending the connection on purpose has the last word, also while the keys were compared.
            throw ConnectionError.explaining(
                error, end: endedOnPurpose(), endOrigin: endedAt(), exit: exit, lines: lines, jumps: targets,
                firstSuspect: firstSuspect(told: server, on: route), changedKey: changed, commandWithoutServer: commandWithoutServer
            )
        }

        // Ending the connection on purpose has the last word, whatever ssh did after it.
        if let end = endedOnPurpose() {
            session.close()
            let (exit, lines) = ending()
            let origin = endedAt()
            throw ConnectionError(
                reason: ConnectionError.Reason(end), exit: exit, lines: lines, origin: origin, jump: origin.target(among: targets)
            )
        }
        // Established: what was sent loses its mark, and what was to be kept is kept. Not before: a connection that
        // never gets here leaves the mark, and keeps nothing typed.
        secrets?.connectionEstablished()
        // The cancellation keeps the connection: giving it up ends the ssh of this session too.
        transport.onExit(lastLineWait: Self.exitWait, onExit)
        // Told by the helper the main ssh ran, which through jumps went to the destination.
        return Established(session: session, hostKey: server.presented(to: .destination))
    }

    /// Tells whether the way needs no command, or the person allows the one it needs. It blocks until there is an answer
    /// or the connection is given up, which counts as a no.
    private func allowsCommand(of route: Route, cancellation: ConnectionCancellation) -> Bool {
        guard let request = route.command else {
            return true
        }
        guard let onCommand else {
            return false
        }
        let answer = Latch<Bool>()
        let waiting = try? cancellation.begin(launching: { answer }, endedBy: { answer in { answer.set(false) } })
        guard waiting != nil else {
            return false
        }
        // On a thread of its own: this one goes on as soon as the connection is given up, whenever that one comes back.
        Thread.detachNewThread {
            answer.set(onCommand(request))
        }
        let isAllowed = answer.wait(until: nil) ?? false
        return isAllowed && !cancellation.isCancelled
    }

    /// Returns what the program at the other end of the socket has to be in this connection, before anything is launched.
    ///
    /// With a seal, it is the code hash the signature of the app sealed for its helper, which no file on disk changes,
    /// and the app has to be as it was signed just before and just after. Without one, it is the code hash of the file
    /// `ssh` will be told to run, read now: one replaced on disk since the last connection is required as it is now.
    ///
    /// - Throws: A `ConnectionError` with `helperNotTrusted` when the seal does not hold or the hash cannot be read.
    private func requirementOfHelper() throws -> HelperRequirement {
        let notTrusted = ConnectionError(reason: .helperNotTrusted, exit: nil, lines: [])
        guard seal?.holds() ?? true else {
            throw notTrusted
        }
        let requirement: HelperRequirement
        if let helperRequirement {
            requirement = helperRequirement
        } else if let seal {
            guard let sealed = seal.helperRequirement() else {
                throw notTrusted
            }
            requirement = sealed
        } else {
            do {
                requirement = try HelperRequirement.ofHelper(at: askpassURL)
            } catch {
                throw notTrusted
            }
        }
        guard seal?.holds() ?? true else {
            throw notTrusted
        }
        return requirement
    }

    /// Returns which `ssh` was presented a key the known hosts do not hold for its server, while they hold another, and
    /// that key: first that of the server crossed first and the main one last, each only if its helper told a key.
    ///
    /// It is how `ssh` decides that a key changed, done again by comparing keys, because what `ssh` writes about it can
    /// come from any server. `ssh-keygen` runs with the environment made from nothing, and all of it within `exitWait`.
    private func changedKey(
        told server: AskpassServer,
        on route: Route,
        base: [String: String]
    ) -> (origin: PromptRequest.Origin, key: PresentedHostKey)? {
        let deadline = Date().addingTimeInterval(Self.exitWait)
        for ssh in route.origins {
            guard let account = route.host(at: ssh)?.account, let key = server.presented(to: ssh) else {
                continue
            }
            // The home of the account, as the system has it: the one ssh takes `~/` for.
            let known = KnownHostKeys.lookUp(
                account.knownHostsName, in: knownHosts, home: base["HOME"], program: keygenURL, environment: base, until: deadline
            )
            if KnownHostKeys.isChanged(key, known: known) {
                return (ssh, key)
            }
        }
        return nil
    }

    /// Returns the first server on the way that can be the one that failed, counting the destination last: that of the
    /// last `ssh` known to have greeted its server, because every jump before it did its part.
    ///
    /// An `ssh` that may greet its server and not tell counts as if it had: what is written could come from that server.
    private func firstSuspect(told server: AskpassServer, on route: Route) -> Int {
        route.origins.lastIndex { ssh in
            server.hasGreeted(ssh) || route.host(at: ssh)?.asksForKeysEarly == false
        } ?? 0
    }

    /// Returns what the helper that makes a jump becomes: this same `ssh`, with the arguments of the jump and the
    /// environment of the main one, made from nothing, with the program of a jump only if it goes through another.
    private func jumpCommand(at index: Int, of route: Route, base: [String: String], socketPath: String) -> JumpCommand {
        let bastion = route.jumps[index].host
        return JumpCommand(
            program: sshURL.path,
            arguments: SSHCommand.jumpArguments(
                bastion: bastion, destination: route.account(after: index), knownHosts: knownHosts, askpassURL: askpassURL
            ),
            environment: SSHEnvironment.launching(
                base: base, askpassURL: askpassURL, socketPath: socketPath, throughJump: bastion.isBehindHelper
            )
        )
    }

    private static func isProgram(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return url.isFileURL
            && FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: url.path)
    }
}
