// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch
import Foundation
import Testing
@testable import Core

@Suite(
    "Measures of disconnecting",
    .enabled(if: ProcessInfo.processInfo.environment["MEASURE"] != nil && TemporarySSHD.isAvailable),
    .serialized,
    .onOwnThreads,
    .timeLimit(.minutes(5))
)
struct DisconnectMeasureTests {
    @Test("Measures giving up a connection that works, straight to its server and through a jump", arguments: [false, true])
    func measuresDisconnecting(throughJump: Bool) throws {
        let server = try TemporarySSHD()
        defer { server.stop() }
        let bastion = try TemporarySSHD()
        defer { bastion.stop() }
        try bastion.accept(keyOf: server)
        try server.trust(bastion)
        let request = ConnectionRequest(target: try server.target, jumps: throughJump ? [try bastion.target] : [])

        var seconds: [Double] = []
        for _ in 0..<21 {
            let cancellation = ConnectionCancellation()
            let connector = SSHConnector(
                askpassURL: try builtProduct("sftp-askpass"),
                sshURL: server.sshProgram,
                knownHosts: server.knownHostsFiles,
                helperRequirement: nil,
                onPrompt: { _ in .cancel },
                onErrorLine: { _ in }
            )
            let session = try connector.connect(to: request, cancellation: cancellation)
            _ = try session.realPath(Array(".".utf8))
            let start = DispatchTime.now().uptimeNanoseconds
            cancellation.cancel()
            seconds.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
            session.close()
        }

        let sorted = seconds.sorted()
        print(String(
            format: "MEASURE disconnecting %@: median %.2f ms, min %.2f ms, max %.2f ms (%d runs)",
            throughJump ? "through a jump" : "straight", sorted[sorted.count / 2] * 1000, sorted[0] * 1000, sorted[sorted.count - 1] * 1000, sorted.count
        ))
        #expect(sorted[sorted.count / 2] < ProcessHandle.killDelay)
    }
}
