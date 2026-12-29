// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Reads once what the configuration of `ssh` says about a place, with `ssh -G`, and binds it to a closed list.
///
/// `ssh -G` runs the command of any `Match exec` line that applies, so it runs only when a connection
/// is made, never to show a list, and always under the cancellation of that connection: giving it up
/// ends `ssh -G` and what it launched. It runs with the environment it is given, never with the helper
/// or its socket, so what it runs cannot ask the app anything.
///
/// `ssh` refuses a user with a `\` in its arguments. For one, `ssh -G` is given, over the channel of its errors, a
/// configuration that sets the user and then includes that of the person, whose `Match user` lines see it. One that
/// `ssh` reads twice (`Match final`, `CanonicalizeHostname`) fails then: the channel gives it once.
public struct SSHResolver: Sendable {
    private let sshURL: URL
    private let configFile: String?
    private let environment: [String: String]

    /// Creates a resolver.
    ///
    /// - Parameters:
    ///   - sshURL: The `ssh` to run.
    ///   - configFile: The configuration to read, or `nil` for the one `ssh` reads by itself.
    ///   - environment: The whole environment of `ssh -G`.
    public init(sshURL: URL = SSHCommand.executableURL, configFile: String? = nil, environment: [String: String]) {
        self.sshURL = sshURL
        self.configFile = configFile
        self.environment = environment
    }

    /// Returns what the real `ssh` is to connect to and with, for what was asked. It blocks.
    ///
    /// It runs `ssh -G` for what was asked and `ssh -F none -G` for the host that resolved to, and
    /// keeps what the configuration changed that passes the rules of `BoundOptions`.
    ///
    /// - Throws: `ResolveError`, or the error of launching `ssh` or of reading what it writes.
    public func resolve(_ request: ConnectionRequest, cancellation: ConnectionCancellation) throws -> ResolvedHost {
        var asked: [String]
        var given: [UInt8]?
        if let user = request.target.user, SSHCommand.needsConfiguration(forUser: user) {
            asked = ["-F", SSHCommand.configurationPath, "-G"]
            given = configuration(settingUser: user)
        } else {
            asked = (configFile.map { ["-F", $0] } ?? []) + ["-G"] + (request.target.user.map { ["-l", $0] } ?? [])
        }
        if let port = request.target.port {
            asked += ["-p", String(port)]
        }
        asked += ["--", request.target.host]
        let configured = try SSHConfigDump.parse(run(asked, configuration: given, cancellation: cancellation))

        // The host comes from a file another program may write: it is checked before it is given to ssh again.
        let hosts = configured.filter { $0.key == "hostname" }
        guard hosts.count == 1 else {
            throw ResolveError.outputMalformed
        }
        let host: String
        do {
            host = try ConnectionTarget(user: nil, host: String(decoding: hosts[0].value, as: UTF8.self), port: nil).host
        } catch {
            throw ResolveError.invalidValue(option: "hostname")
        }
        let baseline = try SSHConfigDump.parse(run(["-F", "none", "-G", "--", host], cancellation: cancellation))
        return try BoundOptions.bind(configured: configured, baseline: baseline, request: request)
    }

    // The user, and then the configuration of this resolver or, without one, those ssh reads by itself, in its order.
    private func configuration(settingUser user: String) -> [UInt8] {
        let included = configFile.map { [Self.literal($0)] } ?? ["~/.ssh/config", "/etc/ssh/ssh_config"]
        let lines = [SSHCommand.userLine(user)] + included.map { "Include " + SSHCommand.quoted($0) }
        return Array(lines.map { $0 + "\n" }.joined().utf8)
    }

    // `Include` takes a pattern of the shell with `%` tokens.
    private static func literal(_ path: String) -> String {
        path.unicodeScalars.reduce(into: "") { text, scalar in
            switch scalar {
            case "*", "?", "[", "\\":
                text += "\\"
            case "%":
                text += "%"
            default:
                break
            }
            text.unicodeScalars.append(scalar)
        }
    }

    // Runs `ssh` with these arguments to its end and returns what it wrote, up to one byte more than is read.
    private func run(_ arguments: [String], configuration: [UInt8]? = nil, cancellation: ConnectionCancellation) throws -> [UInt8] {
        let begun = try cancellation.begin(
            launching: { try ProgramRun(executableURL: sshURL, arguments: arguments, environment: environment, configuration: configuration) },
            endedBy: { run in
                let handle = run.handle
                // `ssh -G` has nothing to close, and what a `Match exec` launched may ignore being asked to end.
                return { handle.killAndWait() }
            }
        )
        guard let run = begun else {
            throw ResolveError.cancelled
        }
        let output: [UInt8]
        do {
            // Without a deadline, all of it is read.
            output = try run.readOutput(upTo: SSHConfigDump.maxLength + 1) ?? []
        } catch {
            run.handle.killAndWait()
            throw error
        }
        guard output.count <= SSHConfigDump.maxLength else {
            run.handle.killAndWait()
            throw ResolveError.outputTooLarge
        }
        let exit = run.handle.waitForExit(until: nil)
        guard !cancellation.isCancelled else {
            throw ResolveError.cancelled
        }
        guard exit == .exited(0) else {
            throw ResolveError.sshFailed(lines: run.lines(waitingUpTo: SSHConnector.exitWait))
        }
        return output
    }
}
