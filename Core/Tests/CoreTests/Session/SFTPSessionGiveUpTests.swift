// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("SFTP session: giving up a wait", .timeLimit(.minutes(10)), .onOwnThreads)
struct SFTPSessionGiveUpTests {
    private static let path = Array("/new".utf8)

    private static func open() throws -> (server: MemorySFTPServer, transport: ScriptedTransport, session: SFTPSession) {
        let server = MemorySFTPServer()
        server.realPaths = [Array("/a".utf8): Array("/a".utf8), Array("/b".utf8): Array("/b".utf8)]
        let transport = server.transport()
        return (server, transport, try SFTPSession(transport: transport))
    }

    private static let calls: [String: @Sendable (SFTPSession, @escaping GiveUp) throws -> Void] = [
        "attributes": { _ = try $0.attributes(of: path, giveUp: $1) },
        "linkAttributes": { _ = try $0.linkAttributes(of: path, giveUp: $1) },
        "setPermissions": { try $0.setPermissions(0o644, of: path, giveUp: $1) },
        "remove": { try $0.remove(path, giveUp: $1) },
        "makeDirectory": { try $0.makeDirectory(path, giveUp: $1) },
        "makeFile": { try $0.makeFile(path, giveUp: $1) },
        "removeDirectory": { try $0.removeDirectory(path, giveUp: $1) },
        "rename": { try $0.rename(path, to: Array("/other".utf8), giveUp: $1) },
        "readLink": { _ = try $0.readLink(path, giveUp: $1) },
        "openDirectory": { _ = try $0.openDirectory(path, giveUp: $1) },
        "readDirectory": {
            var cursor = DirectoryCursor(handle: [1])
            _ = try $0.readDirectory(&cursor, giveUp: $1)
        },
        "closeDirectory": { try $0.closeDirectory(DirectoryCursor(handle: [1]), giveUp: $1) },
    ]

    @Test("Gives up waiting for a reply the server holds back", arguments: calls.keys.sorted())
    func givesUp(name: String) throws {
        let transport = ScriptedTransport { packet in packet.first == 1 ? [versionReply] : [] }
        let session = try SFTPSession(transport: transport)
        let call = try #require(Self.calls[name])

        #expect(throws: SFTPError.gaveUp) { try call(session, { transport.sent.count == 2 }) }

        #expect(transport.sent.count == 2)
        #expect(!transport.isClosed)
    }

    @Test("Keeps working after giving up, and drops the late reply")
    func keepsWorking() throws {
        let (server, transport, session) = try Self.open()
        server.holdsReplies = { if case .makeDirectory = $0 { true } else { false } }
        #expect(throws: SFTPError.gaveUp) { try session.makeDirectory(Self.path) { server.heldCount == 1 } }

        #expect(try session.realPath(Array("/a".utf8)) == Array("/a".utf8))
        transport.release(server.takeHeld())

        #expect(try session.realPath(Array("/b".utf8)) == Array("/b".utf8))
        #expect(!transport.isClosed)
    }

    @Test("Closes the connection when a late reply breaks the protocol")
    func closesOnBadLateReply() throws {
        let (server, transport, session) = try Self.open()
        server.holdsReplies = { _ in true }
        #expect(throws: SFTPError.gaveUp) { try session.makeDirectory(Self.path) { server.heldCount == 1 } }

        transport.release([handleReply(id: 1)])

        #expect(waitUntil { transport.isClosed })
        #expect(throws: (any Error).self) { try session.realPath(Self.path) }
    }

    @Test("Closes the handle of an open it gave up on")
    func closesLateHandle() throws {
        let (server, transport, session) = try Self.open()
        server.holdsReplies = { if case .open = $0 { true } else { false } }
        #expect(throws: SFTPError.gaveUp) { try session.makeFile(Self.path) { server.heldCount == 1 } }
        #expect(server.openHandles == 1)

        transport.release(server.takeHeld())

        #expect(waitUntil { server.openHandles == 0 })
        #expect(!transport.isClosed)
    }

    @Test("Takes the reply that came while it was giving up, so that the file it opened is closed")
    func takesReplyThatJustCame() throws {
        let (server, transport, session) = try Self.open()
        server.holdsReplies = { if case .open = $0 { true } else { false } }

        try session.makeFile(Self.path) {
            guard server.heldCount == 1 else {
                return false
            }
            transport.release(server.takeHeld())
            // Answered after the reply released, so that one has been matched by now.
            _ = try? session.realPath(Array("/a".utf8))
            return true
        }

        #expect(server.openHandles == 0)
    }

    @Test("Has made a file once it was opened, even if nobody waits for it to be closed")
    func makesFileWithoutWaitingForClose() throws {
        let (server, _, session) = try Self.open()
        server.holdsReplies = { if case .close = $0 { true } else { false } }

        try session.makeFile(Self.path) { server.heldCount == 1 }

        #expect(server.paths == ["/new"])
        #expect(server.heldCount == 1)
    }

    @Test("Waits without end with nobody to give up")
    func waitsWithoutEnd() throws {
        let (server, transport, session) = try Self.open()
        server.holdsReplies = { _ in true }
        let ended = Latch<Bool>()
        Thread.detachNewThread {
            ended.set((try? session.makeDirectory(Self.path)) != nil)
        }
        #expect(waitUntil { server.heldCount == 1 })
        #expect(ended.wait(until: Date().addingTimeInterval(4 * SFTPSession.giveUpPoll)) == nil)

        transport.release(server.takeHeld())

        #expect(ended.wait(until: Date().addingTimeInterval(patience)) == true)
    }

    @Test("Says the connection ended, not that it gave up, when the stream ends first")
    func saysTheConnectionEnded() throws {
        let (server, transport, session) = try Self.open()
        server.holdsReplies = { _ in true }

        #expect(throws: SFTPError.connectionClosed) {
            try session.makeDirectory(Self.path) {
                if server.heldCount == 1 {
                    transport.close()
                }
                return false
            }
        }
    }
}
