// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Prompt bridge", .timeLimit(.minutes(10)))
@MainActor
struct PromptBridgeTests {
    @MainActor
    private final class Shown {
        var questions: [PromptQuestion] = []
        var notices: [ClippedLines] = []
    }

    private static func bridge() -> (PromptBridge, Shown) {
        let shown = Shown()
        let bridge = PromptBridge(
            onQuestion: { shown.questions.append($0) },
            onNotice: { shown.notices.append($0) }
        )
        return (bridge, shown)
    }

    private static func asking(
        _ bridge: PromptBridge,
        _ prompt: SSHPrompt,
        attempt: Int = 1,
        origin: PromptRequest.Origin = .destination
    ) -> Latch<PromptReply> {
        let reply = Latch<PromptReply>()
        Thread {
            reply.set(bridge.ask(PromptRequest(prompt: prompt, attempt: attempt, origin: origin)))
        }.start()
        return reply
    }

    private static func reply(of latch: Latch<PromptReply>, seconds: TimeInterval = patience) async -> PromptReply? {
        _ = await eventually(seconds: seconds) { latch.wait(until: .distantPast) != nil }
        return latch.wait(until: .distantPast)
    }

    private static func eventually(seconds: TimeInterval = patience, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                return false
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private static let password = SSHPrompt.password(account: Array("root@h".utf8))
    private static let passphrase = SSHPrompt.passphrase(keyPath: Array("/k".utf8))

    private static func allowing(_ bridge: PromptBridge, _ command: ProxyCommand, origin: PromptRequest.Origin = .destination) -> Latch<Bool> {
        let answer = Latch<Bool>()
        Thread {
            answer.set(bridge.allows(ProxyCommandRequest(command: command, origin: origin)))
        }.start()
        return answer
    }

    @Test("Shows a command whole and by its codes, with the text it comes from only when that is another, and takes only a yes for one", arguments: [
        (PromptReply.accept, true), (.decline, false), (.cancel, false), (.text([]), false), (.useSaved, false),
    ])
    func asksAboutCommand(reply: PromptReply, isAllowed: Bool) async throws {
        let (bridge, shown) = Self.bridge()
        let long = String(repeating: "x", count: 4_000)
        let command = ProxyCommand(template: Array("nc\t%h \(long)".utf8), command: Array("nc\tweb \(long)".utf8))

        let answer = Self.allowing(bridge, command, origin: .jump(0))
        #expect(await Self.eventually { shown.questions.count == 1 })
        let question = try #require(shown.questions.first)
        bridge.answer(reply, to: question.id)
        #expect(await Self.eventually { answer.wait(until: .distantPast) != nil })

        #expect(answer.wait(until: .distantPast) == isAllowed)
        #expect(question.kind == .command("nc⟨0009⟩web \(long)", template: "nc⟨0009⟩%h \(long)"))
        #expect(question.origin == .jump(0))
        #expect(PromptQuestion(id: 1, request: ProxyCommandRequest(
            command: ProxyCommand(template: [0x61], command: [0x61]), origin: .destination
        )).kind == .command("a", template: nil))
    }

    @Test("Lets go of whoever asks about a command, with a no, once it is retired")
    func retiresCommand() async {
        let (bridge, shown) = Self.bridge()
        let command = ProxyCommand(template: [0x61], command: [0x61])

        let answer = Self.allowing(bridge, command)
        #expect(await Self.eventually { shown.questions.count == 1 })
        bridge.retire()
        #expect(await Self.eventually { answer.wait(until: .distantPast) != nil })
        let late = Self.allowing(bridge, command)
        #expect(await Self.eventually { late.wait(until: .distantPast) != nil })

        #expect(answer.wait(until: .distantPast) == false)
        #expect(late.wait(until: .distantPast) == false)
        #expect(shown.questions.count == 1)
    }

    @Test("Numbers no two questions alike, whichever bridge asks them")
    func numbersQuestionsApart() async {
        let (first, shownFirst) = Self.bridge()
        let (second, shownSecond) = Self.bridge()

        let one = Self.asking(first, .password(account: Array("a@h".utf8)))
        let two = Self.asking(second, .password(account: Array("a@h".utf8)))
        #expect(await Self.eventually { shownFirst.questions.count == 1 && shownSecond.questions.count == 1 })
        let ids = [shownFirst.questions[0].id, shownSecond.questions[0].id]
        #expect(ids[0] != ids[1])

        second.answer(.text([0x78]), to: ids[0])
        #expect(second.isAsking)
        first.answer(.cancel, to: ids[0])
        second.answer(.cancel, to: ids[1])
        #expect(await Self.reply(of: one) == .cancel)
        #expect(await Self.reply(of: two) == .cancel)
    }

    @Test("Shows a question on the main thread and hands the answer back to the thread that asked")
    func handsAnswerBack() async throws {
        let (bridge, shown) = Self.bridge()

        let reply = Self.asking(bridge, Self.password, attempt: 2)

        #expect(await Self.eventually { shown.questions.count == 1 })
        let question = try #require(shown.questions.first)
        #expect(question.kind == .password(account: "root@h", keySetAside: false))
        #expect(question.attempt == 2)
        #expect(reply.wait(until: .distantPast) == nil)
        bridge.answer(.text(Array("secret".utf8)), to: question.id)
        #expect(await Self.reply(of: reply) == .text(Array("secret".utf8)))
    }

    @Test("Answers a notice at once and shows it, without asking anything")
    func answersNotice() async {
        let (bridge, shown) = Self.bridge()

        let reply = Self.asking(bridge, .notice(text: Array("Banner\u{1B}".utf8)))

        #expect(await Self.reply(of: reply) != nil)
        #expect(await Self.eventually { shown.notices.count == 1 })
        #expect(shown.notices.first?.lines == ["Banner\u{241B}"])
        #expect(shown.questions.isEmpty)
    }

    @Test("Says the key was set aside only when the answer just before was an empty passphrase")
    func tellsKeySetAside() async throws {
        let (bridge, shown) = Self.bridge()
        let answers: [(SSHPrompt, PromptReply)] = [
            (Self.password, .text([])),
            (Self.password, .text(Array("x".utf8))),
            (Self.passphrase, .text(Array("wrong".utf8))),
            (Self.password, .text(Array("x".utf8))),
            (Self.passphrase, .text([])),
            (Self.password, .text(Array("x".utf8))),
            (Self.password, .text(Array("x".utf8))),
        ]

        for (number, (prompt, answer)) in answers.enumerated() {
            let reply = Self.asking(bridge, prompt)
            #expect(await Self.eventually { shown.questions.count == number + 1 })
            bridge.answer(answer, to: try #require(shown.questions.last).id)
            #expect(await Self.reply(of: reply) == answer)
        }

        let setAside = shown.questions.map { question -> Bool? in
            guard case .password(_, let keySetAside) = question.kind else {
                return nil
            }
            return keySetAside
        }
        #expect(setAside == [false, false, nil, false, nil, true, false])
        #expect(Set(shown.questions.map(\.id)).count == answers.count)
    }

    @Test("Takes an empty passphrase to be remembered for one left empty, as ssh does")
    func tellsKeySetAsideWhenRemembered() async throws {
        let (bridge, shown) = Self.bridge()
        let answers: [(SSHPrompt, PromptReply)] = [
            (Self.passphrase, .remember([])),
            (Self.password, .text(Array("x".utf8))),
            (Self.passphrase, .remember(Array("x".utf8))),
            (Self.password, .text(Array("x".utf8))),
        ]

        for (number, (prompt, answer)) in answers.enumerated() {
            let reply = Self.asking(bridge, prompt)
            #expect(await Self.eventually { shown.questions.count == number + 1 })
            bridge.answer(answer, to: try #require(shown.questions.last).id)
            #expect(await Self.reply(of: reply) == answer)
        }

        let setAside = shown.questions.map { question -> Bool? in
            guard case .password(_, let keySetAside) = question.kind else {
                return nil
            }
            return keySetAside
        }
        #expect(setAside == [nil, true, nil, false])
    }

    @Test("Says which ssh asks, and that the key was set aside only when that same ssh had its passphrase left empty")
    func tellsKeySetAsideBySSH() async throws {
        let (bridge, shown) = Self.bridge()
        let answers: [(SSHPrompt, PromptRequest.Origin, PromptReply)] = [
            (Self.passphrase, .jump(0), .text([])),
            (Self.password, .destination, .text(Array("x".utf8))),
            (Self.passphrase, .jump(0), .text([])),
            (Self.password, .jump(0), .text(Array("x".utf8))),
            (Self.passphrase, .destination, .text([])),
            (Self.password, .destination, .text(Array("x".utf8))),
        ]

        for (number, (prompt, origin, answer)) in answers.enumerated() {
            let reply = Self.asking(bridge, prompt, origin: origin)
            #expect(await Self.eventually { shown.questions.count == number + 1 })
            bridge.answer(answer, to: try #require(shown.questions.last).id)
            #expect(await Self.reply(of: reply) == answer)
        }

        let setAside = shown.questions.map { question -> Bool? in
            guard case .password(_, let keySetAside) = question.kind else {
                return nil
            }
            return keySetAside
        }
        #expect(shown.questions.map(\.origin) == answers.map(\.1))
        #expect(setAside == [nil, false, nil, true, nil, true])
    }

    @Test("Cancels the question on screen when retired, and every question after it without showing it")
    func cancelsWhenRetired() async {
        let (bridge, shown) = Self.bridge()
        let first = Self.asking(bridge, Self.password)
        #expect(await Self.eventually { shown.questions.count == 1 })

        bridge.retire()

        #expect(await Self.reply(of: first) == .cancel)
        let second = Self.asking(bridge, Self.passphrase)
        #expect(await Self.reply(of: second) == .cancel)
        let notice = Self.asking(bridge, .notice(text: Array("late".utf8)))
        #expect(await Self.reply(of: notice) != nil)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(shown.questions.count == 1)
        #expect(shown.notices.isEmpty)
    }

    @Test("Takes no answer for a question that is not the one on screen, nor a second answer")
    func takesOneAnswer() async throws {
        let (bridge, shown) = Self.bridge()
        let reply = Self.asking(bridge, Self.password)
        #expect(await Self.eventually { shown.questions.count == 1 })
        let id = try #require(shown.questions.first).id

        bridge.answer(.text(Array("other".utf8)), to: id + 1)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(reply.wait(until: .distantPast) == nil)
        bridge.answer(.text(Array("right".utf8)), to: id)
        bridge.answer(.text(Array("again".utf8)), to: id)
        bridge.retire()
        bridge.answer(.accept, to: id)

        #expect(await Self.reply(of: reply) == .text(Array("right".utf8)))
    }

    @Test("Never shows a question that was retired before the main thread got to it")
    func dropsRetiredQuestion() async {
        let (bridge, shown) = Self.bridge()

        let reply = Self.asking(bridge, Self.password)
        // The main thread is held here, so the question cannot be shown before it is retired.
        let deadline = Date().addingTimeInterval(patience)
        while !bridge.isAsking, Date() < deadline {
            usleep(1_000)
        }
        #expect(bridge.isAsking)
        bridge.retire()

        #expect(await Self.reply(of: reply) == .cancel)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(shown.questions.isEmpty)
    }

    @Test("Asks one question at a time: one that comes while another is on screen is cancelled")
    func asksOneAtATime() async throws {
        let (bridge, shown) = Self.bridge()
        let first = Self.asking(bridge, Self.password)
        #expect(await Self.eventually { shown.questions.count == 1 })

        let second = Self.asking(bridge, Self.passphrase)

        #expect(await Self.reply(of: second) == .cancel)
        #expect(shown.questions.count == 1)
        bridge.answer(.decline, to: try #require(shown.questions.first).id)
        #expect(await Self.reply(of: first) == .decline)
    }

    @Test("Cancels at once a fingerprint ssh did not take, without showing anything")
    func cancelsUntakenFingerprint() async {
        let (bridge, shown) = Self.bridge()

        let reply = Self.asking(bridge, .hostKeyNotAccepted)

        #expect(await Self.reply(of: reply) == .cancel)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(shown.questions.isEmpty)
        #expect(shown.notices.isEmpty)
    }
}
