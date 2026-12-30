// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os

/// Listens on a private socket for the questions `ssh` asks through the askpass helper,
/// and answers them with what the application decides.
final class AskpassServer: Sendable {
    /// The path of the socket, for the helper to find it.
    let socketPath: String

    private let folderPath: String
    // Not private so that a test can check they are not inherited by launched processes.
    let listener: Int32
    // What the serving thread waits on besides the socket: closing the write end wakes it.
    let wake: PipeIO.PipeEnds
    private let state = OSAllocatedUnfairLock(initialState: State())

    private enum Phase {
        case idle, serving, closed
    }

    private struct State {
        var phase = Phase.idle
        var end: (reason: PromptEnd, origin: PromptRequest.Origin)?
        // Counted for each ssh: the same passphrase asked once by each is no second attempt.
        var attempts: [PromptRequest.Origin: PromptAttempts] = [:]
        // The last key each ssh told. Only a served ssh tells one.
        var presented: [PromptRequest.Origin: PresentedHostKey] = [:]
        // The ssh whose helper came for a key: each has greeted a server by then.
        var greeted: Set<PromptRequest.Origin> = []
        // The processes given what to become for a jump, each once at most: that of the last jump of the way first.
        var links: [ProcessIdentity] = []
        // The process given the command of the person, which nothing is answered to, whatever it runs: it is a child of an
        // ssh of the connection, as a helper is, and it is not to be trusted. It is no link: its children are not served.
        var excluded: ProcessIdentity?
    }

    private static let folderTemplate = "/sftp-askpass.XXXXXXXX"
    private static let socketName = "/s"
    private static let backlog: Int32 = 8

    /// Creates a folder only this user can enter and, inside it, the socket.
    ///
    /// - Parameter directory: Where the folder is created.
    /// - Throws: `AskpassError.socketPathTooLong` if the path of the socket would not fit in a
    ///   socket address, or `AskpassError.systemCallFailed`. Either way, nothing is left created.
    convenience init(in directory: URL = FileManager.default.temporaryDirectory) throws {
        try self.init(in: directory, makePipe: Darwin.pipe)
    }

    init(in directory: URL, makePipe: PipeIO.SystemPipe) throws {
        // mkdtemp puts random characters in the place of the X's and creates the folder
        // with permissions 700, or fails if something has that name already.
        var name = Array((directory.path + Self.folderTemplate).utf8CString)
        guard mkdtemp(&name) != nil else {
            throw AskpassError.systemCallFailed(errno: errno)
        }
        folderPath = String(decoding: name.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        socketPath = folderPath + Self.socketName

        // Whatever fails from here on, nothing that was created is left behind.
        var created: [Int32] = []
        do {
            let pipe = try AskpassChannel.translatingErrors {
                try PipeIO.makePipe(using: makePipe)
            }
            created += [pipe.readEnd, pipe.writeEnd]
            let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            try Self.check(descriptor)
            created.append(descriptor)
            try AskpassChannel.withAddress(of: socketPath) { address, length in
                try Self.check(bind(descriptor, address, length))
            }
            // The folder already keeps other users out; this is a second barrier.
            try Self.check(chmod(socketPath, 0o600))
            try Self.check(listen(descriptor, Self.backlog))
            // A process launched some other way than `Process` would otherwise inherit them.
            for end in [pipe.readEnd, pipe.writeEnd, descriptor] {
                try Self.check(fcntl(end, F_SETFD, FD_CLOEXEC))
            }
            wake = pipe
            listener = descriptor
        } catch {
            created.forEach { Darwin.close($0) }
            unlink(socketPath)
            rmdir(folderPath)
            throw error
        }
    }

    /// Starts answering the questions of the children of a process, on a thread of its own.
    ///
    /// Only the first call does anything, and none does once the server is closed.
    ///
    /// - Parameters:
    ///   - parent: The `ssh` this program launched. Nobody else's children are answered, but those of its jumps.
    ///   - requirement: The signature whoever sends a message has to have.
    ///   - sealHolds: Tells whether the app the helper is in is still as it was signed, or `nil` if there is no seal to
    ///     look at. It has to hold just before and just after the signature of whoever sends a message is checked;
    ///     otherwise that program is taken for one not signed as required.
    ///   - jumps: What the helper that makes each jump becomes, that of the first server crossed first, or none. Each
    ///     is given once: the last one to a child of `parent`, which is the `ssh` of that jump from then on, and each of
    ///     the others to a child of the `ssh` of the jump after it. Their children are answered too.
    ///   - proxyCommand: What the helper of the server reached first becomes to open the way with a command of the person, or
    ///     `nil` for none. It is given once, after every jump, and to a child of the `ssh` of that server only. Nothing is
    ///     answered to that process from then on, nor to its children.
    ///   - secrets: The saved secrets of the connection, or `nil` for none: nothing saved is sent, offered or kept.
    ///   - onPrompt: Called on that thread with each question it does not answer with a saved secret. It may take as
    ///     long as a person needs.
    ///   - onProxyCommand: Told which process was given the command, before it has it.
    ///   - endProcess: Ends that `ssh`, and those of the jumps with it, and returns once it no longer runs.
    func start(
        servingChildrenOf parent: Int32,
        requiring requirement: HelperRequirement,
        sealHolds: (@Sendable () -> Bool)? = nil,
        jumps: [JumpCommand] = [],
        proxyCommand: JumpCommand? = nil,
        secrets: ConnectionSecrets? = nil,
        onPrompt: @escaping @Sendable (PromptRequest) -> PromptReply,
        onProxyCommand: @escaping @Sendable (ProcessIdentity) -> Void = { _ in },
        endProcess: @escaping @Sendable () -> Void
    ) {
        let isFirst = state.withLock { state in
            guard state.phase == .idle else {
                return false
            }
            state.phase = .serving
            return true
        }
        guard isFirst else {
            return
        }
        // The thread holds the descriptors and not this object, so that letting go of the
        // object closes it. From here on the listening socket is the thread's to close.
        let service = Service(
            listener: listener,
            wake: wake.readEnd,
            parent: parent,
            requirement: requirement,
            sealHolds: sealHolds,
            jumpCommands: jumps,
            proxyCommand: proxyCommand,
            secrets: secrets,
            state: state,
            onPrompt: onPrompt,
            onProxyCommand: onProxyCommand,
            endProcess: endProcess
        )
        let thread = Thread {
            service.run()
        }
        thread.name = "Askpass server"
        thread.start()
    }

    /// The first reason a question ended the connection, or `nil` if none has.
    var end: PromptEnd? {
        state.withLock { $0.end?.reason }
    }

    /// Which `ssh` asked the question that ended the connection first, or `nil` if none has.
    var endOrigin: PromptRequest.Origin? {
        state.withLock { $0.end?.origin }
    }

    /// The processes given what to become for a jump, which are the `ssh` of the jumps: that of the last jump of the way first.
    var links: [pid_t] {
        state.withLock { $0.links.map(\.process) }
    }

    /// The key the server presented to this `ssh`, as its helper told it last, or `nil` if it told none.
    func presented(to ssh: PromptRequest.Origin) -> PresentedHostKey? {
        state.withLock { $0.presented[ssh] }
    }

    /// Tells whether this `ssh` has greeted its server, and so whether every jump before it did its part.
    ///
    /// It runs its helper for a key once before it has any, right after the greeting; not if it is given a whole list
    /// of key algorithms: then only once the server has presented its key (measured).
    func hasGreeted(_ ssh: PromptRequest.Origin) -> Bool {
        state.withLock { $0.greeted.contains(ssh) }
    }

    /// Stops answering and removes the socket and its folder.
    ///
    /// It does not wait for a question that is being answered, and it can be called more
    /// than once and from any thread: whoever calls it, the socket is gone when it returns.
    func close() {
        // All of it with the lock held: a second call that came back while the first one
        // was still removing the socket would let its caller end the program with the socket there.
        state.withLock { state in
            let previous = state.phase
            guard previous != .closed else {
                return
            }
            state.phase = .closed
            // The thread sees its end of the pipe closed, stops and closes the descriptors it
            // owns. They are never closed from here while it may be using them.
            Darwin.close(wake.writeEnd)
            if previous == .idle {
                Darwin.close(listener)
                Darwin.close(wake.readEnd)
            }
            unlink(socketPath)
            rmdir(folderPath)
        }
    }

    deinit {
        close()
    }

    private static func check(_ result: Int32) throws {
        guard result >= 0 else {
            throw AskpassError.systemCallFailed(errno: errno)
        }
    }

    // What the thread works with. It answers one connection at a time.
    private struct Service: Sendable {
        let listener: Int32
        let wake: Int32
        let parent: pid_t
        let requirement: HelperRequirement
        let sealHolds: (@Sendable () -> Bool)?
        let jumpCommands: [JumpCommand]
        let proxyCommand: JumpCommand?
        let secrets: ConnectionSecrets?
        let state: OSAllocatedUnfairLock<State>
        let onPrompt: @Sendable (PromptRequest) -> PromptReply
        let onProxyCommand: @Sendable (ProcessIdentity) -> Void
        let endProcess: @Sendable () -> Void

        func run() {
            while let connection = nextConnection() {
                answer(connection)
                Darwin.close(connection)
            }
            Darwin.close(listener)
            Darwin.close(wake)
        }

        // Waits for somebody to connect. Returns `nil` once the server is closed.
        private func nextConnection() -> Int32? {
            while true {
                var waited = [
                    pollfd(fd: listener, events: Int16(POLLIN), revents: 0),
                    pollfd(fd: wake, events: Int16(POLLIN), revents: 0),
                ]
                guard poll(&waited, 2, -1) > 0 else {
                    if errno == EINTR {
                        continue
                    }
                    return nil
                }
                guard waited[1].revents == 0, waited[0].revents & Int16(POLLIN) != 0 else {
                    return nil
                }
                let connection = accept(listener, nil, nil)
                if connection >= 0 {
                    return connection
                }
                guard errno == EINTR || errno == ECONNABORTED else {
                    return nil
                }
            }
        }

        // Answers what comes over a connection, if whoever sends it may ask.
        private func answer(_ connection: Int32) {
            // Who is asking comes before anything is read: nothing a stranger sends is looked at.
            let (links, excluded) = state.withLock { ($0.links, $0.excluded) }
            guard let peer = AskpassChannel.peer(of: connection),
                  let process = peer.process,
                  process != excluded,
                  let origin = AskpassChannel.origin(
                      peerUser: peer.user,
                      peerParent: peer.parent,
                      user: geteuid(),
                      main: parent,
                      links: links,
                      jumps: jumpCommands.count
                  ),
                  let message = try? AskpassChannel.receive(from: connection)
            else {
                return
            }
            // Once the message is in and before anything is done with it, for the program at the other end now:
            // the one that connected may have become another since.
            switch verdict(on: connection) {
            case .meets:
                break
            case .gone:
                // Nobody gets an answer, not even a child that shares the connection, and ssh goes on: it may
                // have taken back a notice before it was seen, as when a security key is touched.
                return
            case .fails:
                note(.helperNotTrusted, from: origin)
                // First ssh ends, and only then the helper is let go without an answer. The other way
                // round, ssh would take its failure at a question for an empty password and send it.
                endProcess()
                return
            }
            guard let request = try? AskpassRequest(decoding: message) else {
                return
            }

            let response: AskpassResponse
            switch request {
            case .prompt(let hint, let prompt):
                response = respond(to: hint, prompt, from: origin)
            case .hostKey(_, let type, let fingerprint):
                response = keep(type: type, fingerprint: fingerprint, presentedTo: origin)
            case .jumpArguments:
                response = launchJump(for: process, from: origin)
            }
            // The helper may be gone by now: ssh ends the one that shows a notice.
            try? AskpassChannel.send(response.encoded(), to: connection)
        }

        // Checks the program at the other end with the seal of the app looked at just before and just after: the check
        // requires the helper file there is on disk, so whoever replaces it in the app has to get two changes right,
        // unseen, at each message. A seal that does not hold is a program not signed as required.
        private func verdict(on connection: Int32) -> PeerSignature.Verdict {
            guard sealHolds?() ?? true else {
                return .fails
            }
            let verdict = PeerSignature.check(connection, against: requirement)
            guard sealHolds?() ?? true else {
                return .fails
            }
            return verdict
        }

        // Gives what to become for the next jump, each once, to a helper the last ssh there is ran, and notes it as the ssh
        // of that jump: the main ssh goes through the last one, and each one through the one before. After them all, the
        // ssh of the server reached first gets the command of the person, if there is one.
        private func launchJump(for process: ProcessIdentity, from origin: PromptRequest.Origin) -> AskpassResponse {
            let given: (command: JumpCommand, isTrusted: Bool)? = state.withLock { state in
                let count = state.links.count
                guard state.phase != .closed, origin == (count == 0 ? .destination : .jump(jumpCommands.count - count)) else {
                    return nil
                }
                guard count < jumpCommands.count else {
                    guard let proxyCommand, state.excluded == nil else {
                        return nil
                    }
                    // Before it is sent: from here on this process runs what the configuration of the person says.
                    state.excluded = process
                    return (proxyCommand, false)
                }
                // Noted before it is sent: a second helper that asks never gets it, even if this one never did.
                state.links.append(process)
                return (jumpCommands[jumpCommands.count - 1 - count], true)
            }
            guard let given else {
                return .cancel
            }
            if !given.isTrusted {
                onProxyCommand(process)
            }
            return .launch(given.command)
        }

        // Answers a question of ssh with a saved secret, or with what the application decides.
        private func respond(to hint: [UInt8], _ prompt: [UInt8], from origin: PromptRequest.Origin) -> AskpassResponse {
            switch outcome(of: hint, prompt, from: origin) {
            case .answer(let answer):
                return .answer(answer)
            case .rejectHostKey:
                note(.hostKeyRejected, from: origin)
                return .answer(Array("no".utf8))
            case .refuse:
                return .cancel
            case .end(let reason):
                note(reason, from: origin)
                // First ssh ends, and only then the helper is told to fail. The other way
                // round, ssh would take that failure for an empty password and send it.
                endProcess()
                return .cancel
            }
        }

        // Keeps the key an ssh says the server presented, if it has the shape of one, and tells whether it was taken.
        // Taken or not, the helper writes nothing: ssh goes on deciding by its known hosts alone.
        private func keep(type: [UInt8], fingerprint: [UInt8], presentedTo ssh: PromptRequest.Origin) -> AskpassResponse {
            // ssh runs its command once before it has a key, to choose the algorithms, with this for both (measured).
            if type == Self.noKey, fingerprint == Self.noKey {
                state.withLock { _ = $0.greeted.insert(ssh) }
                return .answer([])
            }
            guard let key = try? PresentedHostKey(type: type, fingerprint: fingerprint) else {
                // The helper fails, and ssh ends with it.
                return .cancel
            }
            state.withLock { state in
                state.presented[ssh] = key
                state.greeted.insert(ssh)
            }
            return .answer([])
        }

        private static let noKey = Array("NONE".utf8)

        private func outcome(of hint: [UInt8], _ text: [UInt8], from origin: PromptRequest.Origin) -> PromptOutcome {
            let prompt = SSHPrompt(text: text, hint: hint)
            guard prompt != .hostKeyNotAccepted else {
                // Nobody is asked: whatever the reply, the connection ends.
                return PromptOutcome(prompt: prompt, reply: .cancel)
            }
            let question = AskpassRequest.prompt(hint: hint, prompt: text).encoded()
            // A question may come over a connection that was taken before the server was
            // closed: nobody is asked anything for a connection that is over.
            let recorded = state.withLock { state in
                state.phase == .closed ? nil : state.attempts[origin, default: PromptAttempts()].record(question)
            }
            guard let attempt = recorded else {
                return PromptOutcome(prompt: prompt, reply: .cancel)
            }
            guard let secrets else {
                return PromptOutcome(prompt: prompt, reply: ask(prompt, attempt: attempt, origin: origin, offer: .nothing))
            }
            // The key of the ssh that asks: that of the destination, or that of its jump.
            var step = secrets.decide(prompt, from: origin, presented: state.withLock { $0.presented[origin] })
            while true {
                switch step {
                case .send(let secret):
                    return PromptOutcome(prompt: prompt, reply: .text(secret))
                case .ask(let offer):
                    let reply = ask(prompt, attempt: attempt, origin: origin, offer: offer)
                    if reply == .useSaved, offer.offersSaved {
                        // Marked first, or asked again without it.
                        step = secrets.useSaved(offer, from: origin)
                        continue
                    }
                    let outcome = PromptOutcome(prompt: prompt, reply: reply)
                    secrets.noteAnswer(reply, outcome: outcome, to: prompt, offer: offer, from: origin)
                    return outcome
                }
            }
        }

        // Asks the application, with what the question offers about the saved secret.
        private func ask(_ prompt: SSHPrompt, attempt: Int, origin: PromptRequest.Origin, offer: ConnectionSecrets.Offer) -> PromptReply {
            let reply = onPrompt(PromptRequest(
                prompt: prompt,
                attempt: attempt,
                origin: origin,
                notice: offer.notice,
                offersSaved: offer.offersSaved,
                offersRemember: offer.offersRemember,
                remembersByDefault: offer.remembersByDefault
            ))
            // A person may take minutes to reply, and the application may have given up
            // by then. What was typed for a connection that is over is not handed to ssh.
            let isClosed = state.withLock { $0.phase == .closed }
            return isClosed ? .cancel : reply
        }

        private func note(_ reason: PromptEnd, from origin: PromptRequest.Origin) {
            state.withLock { state in
                if state.end == nil {
                    state.end = (reason, origin)
                }
            }
        }
    }
}
