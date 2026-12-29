// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Security

/// Tells an app by who signed it and not by the identifier it gives itself, which anyone can copy.
public enum SignedApp {
    /// Tells whether an app is signed with this identifier and a certificate Apple issued, of this team if one is given.
    ///
    /// Its main program and its information have to be as they were signed. Its resources are not read: that takes
    /// seconds with a large app. It reads the disk, so it is not for the main thread.
    public static func isSignedThroughApple(_ app: URL, identifier: String, team: String?) -> Bool {
        guard let text = requirement(identifier: identifier, team: team) else {
            return false
        }
        var requirement: SecRequirement?
        var code: SecStaticCode?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code
        else {
            return false
        }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSDoNotValidateResources), requirement) == errSecSuccess
    }

    /// Writes the requirement, or returns `nil` unless the identifier is letters, digits, dots and dashes, and the team
    /// ten capital letters or digits: nothing else can end the quotes it goes in.
    static func requirement(identifier: String, team: String?) -> String? {
        guard !identifier.isEmpty, identifier.utf8.allSatisfy({ isCapitalOrDigit($0) || isSmallLetter($0) || $0 == 0x2D || $0 == 0x2E }) else {
            return nil
        }
        let issued = "identifier \"\(identifier)\" and anchor apple generic"
        guard let team else {
            return issued
        }
        guard team.utf8.count == 10, team.utf8.allSatisfy(isCapitalOrDigit) else {
            return nil
        }
        return issued + " and certificate leaf[subject.OU] = \"\(team)\""
    }

    private static func isCapitalOrDigit(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte)
    }

    private static func isSmallLetter(_ byte: UInt8) -> Bool {
        (0x61...0x7A).contains(byte)
    }
}
