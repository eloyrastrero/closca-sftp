// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Operation failure")
struct OperationFailureTests {
    @Test("Explains the errors of this Mac that are not those of a listing", arguments: [
        (POSIXError(.EPERM), OperationFailure.notAllowedByMacOS),
        (POSIXError(.EEXIST), .alreadyExists),
        (POSIXError(.ENOTEMPTY), .notEmptied),
        (POSIXError(.ENOENT), .browse(.notFound)),
        (POSIXError(.EACCES), .browse(.accessDenied)),
    ])
    func explainsLocalErrors(error: POSIXError, failure: OperationFailure) {
        #expect(OperationFailure(error) == failure)
    }

    @Test("Explains an error of Cocoa by the one of POSIX under it", arguments: [
        (EPERM, OperationFailure.notAllowedByMacOS),
        (EEXIST, .alreadyExists),
        (EROFS, .browse(.readOnlyDisk)),
    ])
    func explainsCocoaErrors(code: Int32, failure: OperationFailure) {
        let under = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        #expect(OperationFailure(NSError(domain: NSCocoaErrorDomain, code: 513, userInfo: [NSUnderlyingErrorKey: under])) == failure)
    }

    @Test("Explains the other errors as a listing would")
    func explainsOtherErrors() {
        let message = Array("Permission denied".utf8)
        #expect(OperationFailure(SFTPError.status(code: .permissionDenied, message: message)) == .browse(.accessDenied))
        #expect(OperationFailure(SFTPError.status(code: .failure, message: Array("Failure".utf8)))
            == .browse(.refused(message: "Failure")))
        #expect(OperationFailure(SFTPError.connectionClosed) == .browse(.connectionLost))
        #expect(OperationFailure(BrowseFailure.notFound) == .browse(.notFound))
    }

    @Test("Keeps a failure of its own and a problem of a typed name")
    func keepsOwnFailures() {
        #expect(OperationFailure(OperationFailure.tooDeep) == .tooDeep)
        #expect(OperationFailure(OperationFailure.refusedLongName(message: "x")) == .refusedLongName(message: "x"))
        #expect(OperationFailure(NewName.Problem.slash) == .invalidName(.slash))
    }
}
