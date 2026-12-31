// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// Why an operation on a file did not happen, in terms a pane can explain.
public enum OperationFailure: Error, Equatable, Sendable {
    /// What a listing would say: not found, no access, the connection lost, the message of the server.
    case browse(BrowseFailure)

    /// Something already has that name.
    case alreadyExists

    case invalidName(NewName.Problem)

    /// A directory whose contents could not all be deleted.
    case notEmptied

    /// A directory too deep to enter: its path would be longer than any system takes.
    case tooDeep

    /// A directory with more names that could not be deleted than fit in memory.
    case tooManyFailures

    /// A directory on another disk, which is not entered.
    case otherDisk

    /// A directory the server lists without a name and does not let look into: what it holds is not known.
    case hidden

    /// A directory whose path is so long that the server may have left out names of its list.
    case longPath

    /// A symbolic link, whose permissions are not changed.
    case isLink

    /// The server did not say what kind of file it is: its permissions are not changed, since a link would pass the change on to what it points to.
    case kindUnknown

    /// macOS did not allow it: the file is locked, protected by the system, or needs a permission of privacy.
    case notAllowedByMacOS

    /// The server refused a name longer than 255 bytes, with its message as text that is safe to show.
    case refusedLongName(message: String)

    /// The pane moved to another directory or source after the rows were chosen, and nothing was done.
    case placeChanged

    /// Nobody waited for the server any more; it may have done it all the same.
    case noAnswer

    /// A copy of one file did not work, for a reason of copies.
    indirect case copy(TransferQueue.FailureReason)

    /// Creates the failure that explains an error of a source or of a deletion.
    public init(_ error: any Error) {
        switch error {
        case let failure as OperationFailure:
            self = failure
        case SFTPError.gaveUp:
            self = .noAnswer
        case let problem as NewName.Problem:
            self = .invalidName(problem)
        default:
            switch BrowseFailure.posixCode(of: error) {
            case .EPERM:
                self = .notAllowedByMacOS
            case .EEXIST:
                self = .alreadyExists
            case .ENOTEMPTY:
                self = .notEmptied
            default:
                self = .browse(BrowseFailure(error))
            }
        }
    }
}
