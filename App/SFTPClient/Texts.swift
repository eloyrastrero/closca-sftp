// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import Foundation

/// The sentences the window says about a pane and a connection, in the language of the system.
///
/// Text that came from a server or from `ssh` is never a key of the catalog: it goes in as an argument.
@MainActor
enum Texts {
    /// Says why a folder could not be shown.
    static func failure(_ failure: BrowseFailure) -> String {
        switch failure {
        case .notFound:
            // Also what a link leads to, when it is gone by the time it is followed.
            String(localized: "The folder, or what the link leads to, does not exist.")
        case .accessDenied:
            String(localized: "You do not have permission to open this folder.")
        case .privacyDenied:
            String(localized: "macOS did not let the app into this folder. You can allow it in System Settings, under Privacy & Security.")
        case .notADirectory:
            String(localized: "That is not a folder.")
        case .refused(let message):
            String(localized: "The server refused: \(message)")
        case .invalidName:
            String(localized: "The server listed a name that is not safe to use, so the folder is not shown.")
        case .invalidPath:
            String(localized: "That is not a full path.")
        case .connectionLost:
            String(localized: "The connection was lost.")
        case .readOnlyDisk:
            String(localized: "The disk is read-only.")
        case .noSpace:
            String(localized: "There is no room left on the disk.")
        case .timedOut:
            String(localized: "The disk did not answer in time.")
        case .diskError:
            String(localized: "The disk could not be read or written.")
        case .system(let domain, let code):
            // A code is a name more than a number: it is never written with a separator of thousands.
            String(localized: "macOS gave an error the app does not know: \(Formatting.isolated("\(domain) \(code)")).")
        case .other(let text):
            text
        }
    }

    /// Says why what a pane shows is not the whole folder.
    static func incomplete(_ incomplete: PaneModel.Incomplete) -> String {
        switch incomplete {
        case .stopped:
            String(localized: "Stopped: only part of the folder is shown.")
        case .limitReached:
            String(localized: "This folder has more than \(PaneModel.itemLimit) items; only the first \(PaneModel.itemLimit) are shown.")
        case .nameLimitReached:
            String(localized: "The names in this folder take more room than a pane keeps; only the first part of the folder is shown.")
        case .failed(let reason):
            String(localized: "Only part of the folder is shown. \(failure(reason))")
        }
    }

    /// Says what a pane is doing, or nothing when it is idle.
    static func activity(_ activity: PaneModel.Activity) -> String? {
        switch activity {
        case .idle:
            nil
        case .listing(let count):
            String(localized: "Listing… \(count) items")
        case .resolvingLinks(let left):
            String(localized: "Checking where \(left) links lead…")
        }
    }

    /// Says where the connection stands, naming the server as given or else as the connection names it.
    static func connection(_ state: ConnectionModel.State, named name: String? = nil) -> String {
        switch state {
        case .disconnected:
            String(localized: "Not connected")
        case .resolving(let target):
            String(localized: "Reading the ssh configuration for \(name ?? target)…")
        case .connecting(let target):
            String(localized: "Connecting to \(name ?? target)…")
        case .asking(let target, _):
            String(localized: "\(name ?? target) is waiting for an answer")
        case .connected(let target):
            String(localized: "Connected to \(name ?? target)")
        case .failed(let target, _):
            String(localized: "Could not connect to \(name ?? target)")
        case .lost(let target, _):
            String(localized: "The connection to \(name ?? target) was lost")
        }
    }

    /// Says that a password was taken out of the field of the list, without repeating it.
    static let passwordTakenOut = String(localized: "A password does not go in the address. Type it when the server asks for it.")

    /// Says that the server still does not answer a connection, a while after it began.
    static let noAnswerYet = String(localized: "Still no answer. If this server is behind a VPN, check that the VPN is connected.")

    /// Says why no site can be saved while the file of sites is of a newer version of the app.
    static let newerSitesFile = String(localized: "The file of saved servers is from a newer version of the app, so no server can be saved here.")

    /// Names a section of the list of servers, or nothing for the row of what is typed.
    /// What a question for a password or a passphrase says about the one saved for it.
    static func savedSecretNotice(_ notice: PromptQuestion.Notice, isPassphrase: Bool) -> String {
        switch notice {
        case .otherHostKey:
            String(localized: "The key of this server is not the one it had when you saved the password.")
        case .savedNotAccepted:
            isPassphrase
                ? String(localized: "The saved passphrase was not accepted.")
                : String(localized: "The saved password was not accepted.")
        case .savedFailedLastTime:
            isPassphrase
                ? String(localized: "The saved passphrase did not work last time.")
                : String(localized: "The saved password did not work last time.")
        }
    }

    static func sectionTitle(_ section: ServerEntry.Section) -> String? {
        switch section {
        case .typed:
            nil
        case .recents:
            String(localized: "Recents")
        case .saved:
            String(localized: "Saved")
        case .config:
            String(localized: "From ~/.ssh/config")
        }
    }

    /// Says what the person should know about the file of saved sites.
    static func catalogNotice(_ notice: ServerCatalog.Notice) -> String {
        switch notice {
        case .setAside:
            String(localized: "The file of saved servers could not be read whole, so it was moved aside before a new one was written. It is here:")
        case .newerVersion:
            String(localized: "The file of saved servers is from a newer version of the app. Its servers are not shown, and it is not changed.")
        case .sitesSkipped(let count):
            String(localized: "\(count) saved servers could not be read and are not shown. The file will be moved aside, not deleted, before the next change.")
        case .unreadable:
            String(localized: "The file of saved servers could not be read. It will be moved aside, not deleted, before the next change.")
        case .cannotSave(.full):
            String(localized: "The server was not saved: the file of saved servers is full.")
        case .cannotSave(.tooLarge):
            String(localized: "The server was not saved: the file of saved servers would be too large to read back.")
        case .cannotSave(.changedMeanwhile):
            String(localized: "The change was not saved, because another program kept changing the file of saved servers at the same time. It lasts until the app quits.")
        case .cannotSave(.busy):
            String(localized: "The change was not saved, because another copy of the app was saving at the same time. It lasts until the app quits.")
        case .cannotSave(.newerVersion):
            String(localized: "Nothing was saved: a newer version of the app wrote the file of saved servers in the meantime.")
        case .cannotSave(.cannotSetAside):
            String(localized: "The change was not saved, because the file of saved servers, which could not be read, could not be moved aside either. It lasts until the app quits.")
        case .cannotSave(.cannotWrite(let code)):
            String(localized: "The change was not saved: \(String(cString: strerror(code))). It lasts until the app quits.")
        case .cannotSaveRecents(.newerVersion):
            String(localized: "The recents were not saved: a newer version of the app wrote their file.")
        case .cannotSaveRecents(.cannotWrite(let code)):
            String(localized: "The recents were not saved: \(String(cString: strerror(code))).")
        case .cannotSaveRecents(.changedMeanwhile):
            String(localized: "The recents were not saved, because another program kept changing their file at the same time.")
        case .cannotSaveRecents(.busy):
            String(localized: "The recents were not saved, because another copy of the app was saving at the same time.")
        case .cannotSaveRecents:
            String(localized: "The recents were not saved.")
        }
    }

    /// Says what is wrong with a field of the sheet of a site.
    static func fieldProblem(_ problem: SiteDraft.FieldProblem) -> String {
        switch problem {
        case .site(.nameEmpty):
            String(localized: "Type a name.")
        case .site(.nameTooLong):
            String(localized: "The name is too long.")
        case .site(.nameHasControl):
            String(localized: "A name cannot have a line break, a tab or another control character.")
        case .site(.nameHasHidden):
            String(localized: "A name cannot have characters that do not show, line separators, or spaces other than the plain one.")
        case .site(.pathNotAbsolute):
            String(localized: "Type a full path, starting with / or ~/.")
        case .site(.pathInvalid):
            String(localized: "The path has a character that is not allowed, or is too long.")
        case .site(.folderInvalid):
            String(localized: "The folder has a character that is not allowed, or is too long.")
        case .target(.emptyHost):
            String(localized: "Type a host.")
        case .target(.invalidHost):
            String(localized: "The host has a character that is not allowed, starts with a dash or is too long.")
        case .target(.emptyUser), .target(.invalidUser):
            String(localized: "The user has a character that is not allowed, starts with a dash or is too long.")
        case .target(.invalidPort), .portNotANumber:
            String(localized: "The port has to be a number from 1 to 65535.")
        case .portInHost:
            String(localized: "The port goes in its own field.")
        case .jump(let name, let problem):
            // Which of the several it is, and what is wrong with it.
            Formatting.isolated(name) + ": " + fieldProblem(.target(problem))
        case .tooManyJumps:
            String(localized: "There cannot be more than \(SiteDraft.maxJumps) jump servers.")
        case .repeatedJump(let name):
            String(localized: "The jump server \(Formatting.isolated(name)) is there twice.")
        case .target(.unbalancedBrackets):
            String(localized: "An IPv6 address goes between brackets, and only a port can follow them: [::1]:22.")
        }
    }

    /// Says why the text typed is not a place to connect to, or nothing if the rows say nothing of it.
    static func targetError(of rows: ServerPicker.Rows) -> String? {
        switch rows.problem {
        case nil:
            nil
        case .passwordInAddress?:
            passwordTakenOut
        case .notSFTP?:
            String(localized: "This app only speaks SFTP: an address has to start with sftp://.")
        case .pathInvalid?:
            String(localized: "The folder of the address has an escape that is not one, or a character that is not allowed.")
        case .target(.emptyHost)?:
            String(localized: "Type a host, as user@host or user@host:port.")
        case .target(.invalidHost)?:
            String(localized: "The host has a character that is not allowed, starts with a dash or is too long.")
        case .target(.emptyUser)?:
            String(localized: "There is nothing before the @.")
        case .target(.invalidUser)?:
            String(localized: "The user has a character that is not allowed, starts with a dash or is too long.")
        case .target(.invalidPort)?:
            String(localized: "The port has to be a number from 1 to 65535.")
        case .target(.unbalancedBrackets)?:
            String(localized: "An IPv6 address goes between brackets, and only a port can follow them: [::1]:22.")
        }
    }

    /// Says why a command allowed could not be taken away, so it is still allowed.
    static func commandNotRemoved(_ error: AllowedCommands.Problem) -> String {
        switch error {
        case .newerVersion:
            String(localized: "The command was not removed: a newer version of the app wrote the file.")
        case .busy, .changedMeanwhile:
            String(localized: "The command was not removed, because another program was changing the file at the same time. Try again.")
        case .cannotWrite(let code):
            String(localized: "The command was not removed: \(String(cString: strerror(code))).")
        case .cannotSetAside, .full, .tooLarge:
            String(localized: "The command was not removed.")
        }
    }

    /// Says why a connection could not be established.
    ///
    /// The reason only explains: nothing is allowed or refused because of it.
    static func connectionFailure(_ failure: ConnectionFailure) -> String {
        switch failure.reason {
        case nil:
            String(localized: "The connection could not be established. The log says what ssh wrote.")
        case .helperMissing?:
            String(localized: "The askpass helper is missing from the app, so ssh could not ask anything. Build the app again.")
        case .hostKeyRejected?:
            String(localized: "You did not trust the key of the server. No password or key was offered to it.")
        case .cancelled?:
            String(localized: "The connection was cancelled.")
        case .hostKeyNotAccepted?:
            String(localized: "The key of the server is not the one you were shown, so the connection was ended. No password or key was offered to it.")
        case .unsendableAnswer?:
            String(localized: "The answer could not reach ssh whole, because it has a line break or is too long, so it was not sent.")
        case .helperNotTrusted?:
            String(localized: "The app on disk is not the one that is running, or its helper is not the one expected, so the connection was ended. If you have just updated the app, quit it and open it again; if it happens again, install it again.")
        case .hostKeyChanged?:
            String(localized: "The key of the server is not the one this Mac has saved for it.")
        case .permissionDenied?:
            String(localized: "The server did not accept the login. Check the user, the password or the key.")
        case .noSFTPSubsystem?:
            String(localized: "The server accepted the login, but it does not offer SFTP.")
        case .unreachable?:
            String(localized: "The server could not be reached. Check the host, the port, the network and, if the server is behind a VPN, that the VPN is connected.")
        case .notSFTP?:
            String(localized: "What came through the connection is not SFTP. The server may print text when a session starts, for example from a shell startup file.")
        case .connectionReset?:
            String(localized: "The server closed the connection as soon as it began. It may be refusing this address for a while after failed attempts: wait a minute before trying again.")
        case .sshFailed?:
            String(localized: "ssh could not connect. The log says what it wrote.")
        case .configurationRejected(.sshFailed)?:
            String(localized: "ssh could not read its configuration. The log says what it wrote.")
        case .configurationRejected(.outputTooLarge)?:
            String(localized: "What ssh -G wrote is longer than the app reads, so the connection was not tried.")
        case .configurationRejected(.outputMalformed)?:
            String(localized: "What ssh -G wrote does not have its usual shape, so the connection was not tried.")
        case .configurationRejected(.invalidValue(let option))?:
            String(localized: "The ssh configuration gives \(option) a value the app does not take, so the connection was not tried.")
        case .commandFailed?:
            String(localized: "No server answered through the command that opens the connection (ProxyCommand). The log says what the command wrote. If it was not found, write its full path in the ssh configuration. It does not get the environment variables of your terminal, such as AWS_PROFILE or HTTPS_PROXY, and an ssh inside it cannot ask you anything.")
        case .configurationRejected(.proxyCommand(.nobodyToAsk))?:
            String(localized: "The ssh configuration sets a ProxyCommand for this server. The app does not run it, so the connection was not tried.")
        case .configurationRejected(.proxyCommand(.standardStreams))?:
            String(localized: "The ssh configuration sets ProxyCommand to a dash for this server, which the app does not support, so the connection was not tried.")
        case .configurationRejected(.proxyCommand(.passesDescriptor))?:
            String(localized: "The ssh configuration sets ProxyUseFdpass for this server, which the app does not support, so the connection was not tried.")
        case .configurationRejected(.proxyCommand(.tooLong))?:
            String(localized: "The ProxyCommand of the ssh configuration is longer than the app takes, so the connection was not tried.")
        case .configurationRejected(.proxyCommand(.notOneLine))?:
            String(localized: "The ProxyCommand of the ssh configuration is not one line of text, so the connection was not tried.")
        case .configurationRejected(.proxyCommand(.unknownToken))?:
            String(localized: "The ProxyCommand of the ssh configuration has a percent sign the app does not understand, so the connection was not tried. It takes these: \("%h %n %p %r %%")")
        case .configurationRejected(.proxyCommand(.unsafeValue(let token)))?:
            String(localized: "The ProxyCommand of the ssh configuration uses \(token), and its value for this server has characters a shell could take for something else, so the connection was not tried.")
        case .configurationRejected(.proxyCommand(.domainUser))?:
            String(localized: "The ProxyCommand of the ssh configuration uses the user, and the \\ of a user of a domain means something else to a shell, so the connection was not tried.")
        case .configurationRejected(.tooManyJumps)?:
            String(localized: "This connection goes through more than \(SiteDraft.maxJumps) jump servers, so it was not tried.")
        case .configurationRejected(.jumpLoop)?:
            String(localized: "This connection goes through the same jump server twice, so it was not tried.")
        case .configurationRejected(.domainUserAtJump)?:
            String(localized: "The user of the jump server has a \\, and the app does not support that at a jump server yet, so the connection was not tried.")
        case .configurationRejected(.jumpTooLong)?:
            String(localized: "The ssh configuration gives the jump server more than the app can pass on to it, so the connection was not tried.")
        case .configurationRejected(.cancelled)?:
            String(localized: "The connection was cancelled.")
        }
    }

    /// Says how `ssh` ended, if it is known.
    static func exit(of failure: ConnectionFailure) -> String? {
        switch failure.exit {
        case nil:
            nil
        case .exited(let status)?:
            String(localized: "ssh exited with status \(Int(status)).")
        case .signaled(let signal)?:
            String(localized: "ssh was ended by signal \(Int(signal)).")
        }
    }

    /// Says how many rows a pane shows and how many are selected.
    static func count(items: Int, selected: Int) -> String {
        selected == 0
            ? String(localized: "\(items) items")
            : String(localized: "\(selected) of \(items) selected")
    }

    // MARK: Operations

    /// Says why an operation on a file did not happen.
    static func operationFailure(_ failure: OperationFailure) -> String {
        switch failure {
        case .browse(let reason):
            switch reason {
            case .notFound:
                String(localized: "It no longer exists.")
            case .accessDenied:
                String(localized: "You do not have permission.")
            case .privacyDenied:
                String(localized: "macOS did not let the app in there. You can allow it in System Settings, under Privacy & Security.")
            case .notADirectory:
                String(localized: "A part of the path is not a folder.")
            case .refused(let message):
                String(localized: "The server refused: \(message)")
            case .invalidName:
                String(localized: "The server listed a name that is not safe to use.")
            case .invalidPath:
                String(localized: "The path is not valid.")
            case .connectionLost, .readOnlyDisk, .noSpace, .timedOut, .diskError, .system:
                self.failure(reason)
            case .other(let text):
                reason == .serverStalls
                    ? String(localized: "The server sent the file a few bytes at a time, so the download was stopped.")
                    : text
            }
        case .alreadyExists:
            String(localized: "Something with that name already exists.")
        case .invalidName(let problem):
            nameProblem(problem)
        case .notEmptied:
            String(localized: "Some of what it holds could not be deleted, so it stays.")
        case .tooDeep:
            String(localized: "It is too deep to go into.")
        case .tooManyFailures:
            String(localized: "Too much of what it holds could not be deleted, so it was left as it is.")
        case .otherDisk:
            String(localized: "It is on another disk, which is not gone into.")
        case .hidden:
            String(localized: "The server does not let everything inside be seen.")
        case .longPath:
            String(localized: "Its path is so long that the server may not have listed everything inside it.")
        case .isLink:
            String(localized: "It is a symbolic link: the permissions of a link are not changed.")
        case .kindUnknown:
            String(localized: "The server did not say what kind of file it is, so its permissions were not changed: if it were a link, those of what it points to would change.")
        case .notAllowedByMacOS:
            String(localized: "macOS did not allow it. The file may be locked, protected by the system, or need a permission you can give in System Settings, under Privacy & Security.")
        case .refusedLongName(let message):
            String(localized: "The server refused the name. It may be too long for this server: most take \(NewName.usualServerByteLimit) bytes at most. The server said: \(message)")
        case .placeChanged:
            String(localized: "The pane moved to another folder or connection before it was confirmed, so nothing was done.")
        case .noAnswer:
            String(localized: "Stopped waiting for the server. It may still have done it.")
        case .copy(let reason):
            transferFailure(reason)
        }
    }

    /// Says why a typed name cannot be used.
    static func nameProblem(_ problem: NewName.Problem) -> String {
        switch problem {
        case .empty:
            String(localized: "Type a name.")
        case .dotOrDotDot:
            String(localized: "“.” and “..” are not names.")
        case .slash:
            String(localized: "A name cannot have a slash (/).")
        case .control:
            String(localized: "A name cannot have a line break, a tab or another control character.")
        case .tooLong:
            String(localized: "The name is too long.")
        case .invisible:
            String(localized: "A name cannot have characters that do not show, line separators, or spaces other than the plain one.")
        }
    }

    /// Says what an operation of a pane is doing, or nothing when none is running.
    static func operation(_ activity: PaneOperations.Activity) -> String? {
        guard case .running(let kind, let done, _) = activity else {
            return nil
        }
        switch kind {
        case .rename:
            return String(localized: "Renaming…")
        case .makeDirectory:
            return String(localized: "Making the folder…")
        case .makeFile:
            return String(localized: "Making the file…")
        case .delete:
            return String(localized: "Deleting… \(done) done")
        case .trash:
            return String(localized: "Moving to the Trash… \(done) done")
        case .permissions:
            return String(localized: "Changing permissions… \(done) done")
        }
    }

    /// Says how an operation on several rows ended.
    static func reportTitle(_ report: PaneOperations.Report) -> String {
        if report.lostConnection {
            return String(localized: "The connection was lost before the operation ended.")
        }
        if report.stopped {
            return String(localized: "The operation was stopped.")
        }
        switch report.kind {
        case .delete:
            return String(localized: "\(report.failureCount) items could not be deleted.")
        case .trash:
            return String(localized: "\(report.failureCount) items could not be moved to the Trash.")
        case .permissions:
            return String(localized: "\(report.failureCount) items could not be changed.")
        case .rename, .makeDirectory, .makeFile:
            return String(localized: "\(report.failureCount) items failed.")
        }
    }

    /// Says how much of an operation on several rows was done.
    static func reportDone(_ report: PaneOperations.Report) -> String {
        switch report.kind {
        case .delete:
            String(localized: "\(report.done) deleted.")
        case .trash:
            String(localized: "\(report.done) moved to the Trash.")
        case .permissions:
            String(localized: "\(report.done) changed.")
        case .rename, .makeDirectory, .makeFile:
            String(localized: "\(report.done) done.")
        }
    }

    // MARK: Copies

    /// Says what an item of the queue copies: the name chosen, and how many more were chosen with it.
    static func transferTitle(_ item: TransferQueue.Item) -> String {
        let title = Formatting.isolated(item.title)
        switch item.kind {
        case .synchronize:
            return String(localized: "Synchronize \(title)")
        case .setDates:
            return String(localized: "Match Dates in \(Formatting.isolated(Formatting.lastName(of: item.to)))")
        case .copy:
            break
        }
        return item.count == 1 ? title : String(localized: "\(title) and \(item.count - 1) more")
    }

    /// Says from which folder to which an item copies, by their whole paths and on which side each one is.
    static func transferRoute(_ item: TransferQueue.Item) -> String {
        let from = Formatting.isolated(item.from)
        let to = Formatting.isolated(item.to)
        return item.direction == .upload
            ? String(localized: "From \(from) on this Mac to \(to) on the server")
            : String(localized: "From \(from) on the server to \(to) on this Mac")
    }

    /// Says from which folder to which an item copies by their names alone, «mac → server»: the whole route goes in its help.
    static func transferPath(_ item: TransferQueue.Item) -> String {
        Formatting.isolated(Formatting.lastName(of: item.from)) + " → " + Formatting.isolated(Formatting.lastName(of: item.to))
    }

    /// Says where an item of the queue stands and, while it copies and the server answers, its speed and the time left.
    static func transferStatus(_ item: TransferQueue.Item, silent: Bool) -> String {
        ([transferState(item)] + transferPace(item, silent: silent)).joined(separator: " · ")
    }

    /// Returns the speed and the time left of an item while it copies and the server answers; nothing otherwise.
    ///
    /// A speed is only what was measured last: once nothing moves, it would tell what is no longer true.
    static func transferPace(_ item: TransferQueue.Item, silent: Bool) -> [String] {
        guard item.state == .copying, !silent else {
            return []
        }
        var parts: [String] = []
        if let speed = item.progress.bytesPerSecond {
            parts.append(Formatting.speed(speed))
        }
        if let left = item.progress.secondsLeft {
            parts.append(String(localized: "\(Formatting.timeLeft(left)) left"))
        }
        return parts
    }

    /// Says how much of an item is done, bytes in the unit of their total and files: «3.2 MB of 8 MB · 1 of 5»; once it
    /// ended, what happened to its files.
    static func transferAmount(_ item: TransferQueue.Item) -> String {
        switch item.state {
        case .finished(let report), .stopped(let report):
            return transferOutcome(report)
        default:
            break
        }
        let progress = item.progress
        if TransferLook.isDeleting(item) {
            return String(localized: "\(progress.deletionsDone) of \(progress.deletions)")
        }
        if item.kind == .setDates, let files = progress.totalFiles {
            return String(localized: "\(progress.filesDone) of \(files)")
        }
        if let total = progress.totalBytes, let files = progress.totalFiles {
            let bytes = Formatting.bytes(progress.doneBytes, of: total)
            return String(localized: "\(bytes.part) of \(bytes.total)") + " · " + String(localized: "\(progress.filesDone) of \(files)")
        }
        return String(localized: "\(Formatting.bytes(progress.doneBytes)) so far") + " · "
            + String(localized: "\(progress.filesDone) of \(progress.filesKnown)…")
    }

    /// Says where an item of the queue stands.
    static func transferState(_ item: TransferQueue.Item) -> String {
        switch item.state {
        case .preparing where item.kind == .setDates, .copying where item.kind == .setDates:
            String(localized: "Matching dates…")
        case .waiting:
            String(localized: "Waiting")
        case .preparing:
            String(localized: "Preparing…")
        case .copying:
            String(localized: "Copying")
        case .deleting:
            String(localized: "Deleting")
        case .deciding, .askingOversized:
            String(localized: "Waiting for your decision")
        case .pausing:
            String(localized: "Pausing…")
        case .paused:
            String(localized: "Paused")
        case .interrupted:
            String(localized: "Interrupted")
        case .finished(let report) where report.failureCount > 0:
            String(localized: "Done, \(report.failureCount) failed")
        case .finished:
            String(localized: "Done")
        case .stopped:
            String(localized: "Stopped")
        }
    }

    /// Says in a few words how the copy that runs goes, for the status bar: "12 of 340 · 4.2 MB/s · 1 min".
    static func transferSummary(_ item: TransferQueue.Item, silent: Bool) -> String {
        let progress = item.progress
        switch item.state {
        case .deciding:
            return String(localized: "A file already exists")
        case .askingOversized:
            return String(localized: "Waiting for your decision")
        case .pausing:
            return String(localized: "Pausing…")
        case .deleting:
            return transferState(item) + " · " + transferAmount(item)
        case .preparing where progress.filesKnown == 0:
            return String(localized: "Preparing the copy…")
        default:
            break
        }
        var parts = [
            progress.totalFiles.map { String(localized: "\(progress.filesDone) of \($0)") }
                ?? String(localized: "\(progress.filesDone) of \(progress.filesKnown)…"),
        ]
        if item.state == .copying, !silent {
            if let speed = progress.bytesPerSecond {
                parts.append(Formatting.speed(speed))
            }
            if let left = progress.secondsLeft {
                parts.append(Formatting.timeLeft(left))
            }
        }
        return parts.joined(separator: " · ")
    }

    /// Says why something of a copy was not copied.
    static func transferFailure(_ reason: TransferQueue.FailureReason) -> String {
        switch reason {
        case .link:
            String(localized: "It is a symbolic link inside a folder, and those are never followed.")
        case .special:
            String(localized: "It is not a regular file or a folder.")
        case .suspiciousName:
            String(localized: "Its name has characters that do not show as what they are, so it is not copied.")
        case .notAllowedOnMac:
            String(localized: "Its name cannot be used on this Mac.")
        case .tooDeep:
            String(localized: "It is too deep inside folders to be copied.")
        case .nameClash:
            String(localized: "On this Mac it would take the name of something else this copy made, which differs only in capitals or accents.")
        case .destinationIsLink:
            String(localized: "A symbolic link has its name at the destination, and those are never followed or replaced.")
        case .destinationIsFolder:
            String(localized: "A folder has its name at the destination, and a file never replaces a folder.")
        case .destinationIsFile:
            String(localized: "A file has its name at the destination, and a folder never replaces a file.")
        case .destinationExists:
            String(localized: "Something with its name appeared at the destination while it was copied.")
        case .destinationChanged:
            String(localized: "The file at the destination is no longer the one that was going to be replaced.")
        case .partialReplaced:
            String(localized: "Something else took the name of its partial file while it was copied, so the copy was not put in its place.")
        case .largerThanListed:
            String(localized: "It is much larger than the server said, so it was not downloaded.")
        case .notRegularFile:
            String(localized: "It is no longer a regular file.")
        case .sourceShrank:
            String(localized: "The file on the server got shorter while it was copied.")
        case .sourceChanged:
            String(localized: "The file changed while it was copied.")
        case .changedSinceCompared:
            String(localized: "It has changed since the folders were compared, so it was left as it is.")
        case .appearedInSource:
            String(localized: "It was not deleted: it is on the other side now, or that could not be checked.")
        case .notEmptied(let names):
            String(localized: "The folder was not removed, because it still has things that were not going to be deleted: \(names.map(Formatting.isolated).joined(separator: ", ")).")
        case .noTrash:
            String(localized: "It was not deleted, because its disk has no Trash. You can delete it in the pane.")
        case .placeChanged:
            String(localized: "The folder is no longer the one that was compared, so nothing more was done.")
        case .dateNotSet:
            String(localized: "The server did not change the date.")
        case .openForEditing:
            String(localized: "It is open for editing in Closca, so it was left as it is.")
        case .noSpace:
            String(localized: "There is no room for it on the disk of this Mac.")
        case .sizeMismatch:
            String(localized: "The copy does not measure what the original does.")
        case .leftHalfway:
            String(localized: "The copy was cut while it wrote over the file, which was left halfway on the server.")
        case .failedHalfway(let reason):
            String(localized: "The copy failed while it wrote over the file, which was left halfway on the server. \(transferFailure(reason))")
        case .replaceCut(let old, let new):
            String(localized: "The copy was cut while it replaced the file, which may be missing on the server. The old version may be there as “\(old)”, and the new one as “\(new)”.")
        case .failed(let failure):
            operationFailure(failure)
        }
    }

    /// Says how a copy ended, or a synchronization.
    static func transferReportTitle(_ report: TransferQueue.Report, of item: TransferQueue.Item) -> String {
        guard item.kind == .copy else {
            return if report.stopped {
                String(localized: "It was stopped before the end.")
            } else if report.failureCount > 0 {
                String(localized: "Not everything was done: \(report.failureCount) failed.")
            } else {
                String(localized: "Everything is done.")
            }
        }
        if report.lostConnection {
            return String(localized: "The connection was lost before the copy ended.")
        }
        if report.stopped {
            return String(localized: "The copy was stopped.")
        }
        if report.failureCount == 0 {
            return String(localized: "The copy is done.")
        }
        return String(localized: "\(report.failureCount) items could not be copied.")
    }

    /// Says in one line what happened to the files of a copy that ended, each count only if there is any: «3 copied ·
    /// 1 skipped · 2 ._/.DS_Store left out · 1 failed», or «0 copied» when nothing happened to any.
    static func transferOutcome(_ report: TransferQueue.Report) -> String {
        var parts: [String] = []
        if report.done > 0 {
            parts.append(String(localized: "\(report.done) copied"))
        }
        if report.deleted > 0 {
            parts.append(String(localized: "\(report.deleted) deleted"))
        }
        if report.datesSet > 0 {
            parts.append(String(localized: "\(report.datesSet) dates matched"))
        }
        if report.skipped > 0 {
            parts.append(String(localized: "\(report.skipped) skipped"))
        }
        if report.omitted > 0 {
            parts.append(String(localized: "\(report.omitted) ._/.DS_Store left out"))
        }
        if report.failureCount > 0 {
            parts.append(String(localized: "\(report.failureCount) failed"))
        }
        if report.pendingDeletions > 0 {
            parts.append(String(localized: "\(report.pendingDeletions) not deleted"))
        }
        if report.unconfirmedDeletions + report.unconfirmedDates > 0 {
            parts.append(String(localized: "\(report.unconfirmedDeletions + report.unconfirmedDates) with no answer"))
        }
        return parts.isEmpty ? String(localized: "\(report.done) copied") : parts.joined(separator: " · ")
    }

    /// Says how much of a copy was done: copied, deleted, skipped and left out, each only if there is any, and what was not deleted; empty for none.
    static func transferReportDone(_ report: TransferQueue.Report, of item: TransferQueue.Item) -> String {
        var parts: [String] = []
        if report.done > 0 {
            parts.append(String(localized: "\(report.done) copied."))
        }
        if report.deleted > 0 {
            parts.append(item.direction == .upload
                ? String(localized: "\(report.deleted) deleted.") : String(localized: "\(report.deleted) moved to the Trash."))
        }
        if report.datesSet > 0 {
            parts.append(String(localized: "\(report.datesSet) dates matched."))
        }
        if report.skipped > 0 {
            parts.append(String(localized: "\(report.skipped) left as they were."))
        }
        if report.omitted > 0 {
            parts.append(String(localized: "\(report.omitted) left out (.DS_Store and ._ files of macOS)."))
        }
        if report.unconfirmedDeletions > 0 {
            parts.append(String(localized: "It is not known whether \(report.unconfirmedDeletions) were deleted: the server did not answer."))
        }
        if report.unconfirmedDates > 0 {
            parts.append(String(localized: "It is not known whether the date of \(report.unconfirmedDates) was changed: the server did not answer."))
        }
        if report.pendingDeletions > 0 {
            // Deleting waits for everything to be copied: with a failure before it, it never began.
            let hasMoved = report.failures.contains { $0.reason == .placeChanged }
            parts.append(report.stopped || hasMoved || report.deleted + report.unconfirmedDeletions > 0
                ? String(localized: "\(report.pendingDeletions) were not deleted.")
                : String(localized: "Nothing was deleted, because something could not be copied."))
        }
        return parts.joined(separator: " ")
    }

    // MARK: Comparing folders

    /// Says why nothing can be carried out in a folder that was compared.
    static var behindLink: String {
        String(localized: "This folder is reached through a link the server does not resolve. To synchronize, open the real folder.")
    }

    /// Names some of the differences of a comparison, with how many there are.
    static func scope(_ scope: ComparisonScope, count: Int) -> String {
        switch scope {
        case .all: String(localized: "All \(count)")
        case .onlyLocal: String(localized: "Only on This Mac \(count)")
        case .onlyRemote: String(localized: "Only on the Server \(count)")
        case .different: String(localized: "Different \(count)")
        case .notCompared: String(localized: "Not Compared \(count)")
        }
    }

    /// Says what is different, by where things are and not by what would be done: short, for a column.
    static func difference(_ difference: FolderDifference, _ direction: SyncDirection) -> String {
        let finding = switch difference.finding {
        case .onlyLocal: String(localized: "Only on this Mac")
        case .onlyRemote: String(localized: "Only on the server")
        case .size, .date:
            switch difference.newerSide {
            case .local: String(localized: "difference.newer.local", defaultValue: "Newer on this Mac", comment: "One file")
            case .remote: String(localized: "difference.newer.remote", defaultValue: "Newer on the server", comment: "One file")
            case nil: String(localized: "Different size")
            }
        case .content: String(localized: "Different contents, same size and date")
        case .unknown: String(localized: "Size or date missing")
        case .unchecked: String(localized: "Not compared")
        case .otherKind: notCompared(String(localized: "a file on one side, a folder on the other"))
        case .otherCase: notCompared(String(localized: "same name with other capitals"))
        case .clashes: notCompared(String(localized: "clashes with another name on this Mac"))
        case .link: notCompared(String(localized: "symbolic link"))
        case .special: notCompared(String(localized: "not a regular file"))
        case .unread: notCompared(String(localized: "cannot be read"))
        }
        // Which side is newer is said already, and that the size is the same is seen: what is left is why it cannot be copied.
        let notes = difference.notes(direction).filter { if case .refused = $0 { true } else { false } }
        return ([finding] + notes.map(note)).joined(separator: " · ")
    }

    /// Says what is different with its whole reason, for the help of its row and for who does not see it.
    static func differenceDetail(_ difference: FolderDifference, _ direction: SyncDirection) -> String {
        if case .unread(let side, let problem) = difference.finding {
            return unread(side) + " " + unreadCause(problem)
        }
        return self.difference(difference, direction) + (difference.finding == .date ? " · " + note(.sameSize) : "")
    }

    private static func notCompared(_ reason: String) -> String {
        String(localized: "Not compared") + " · " + reason
    }

    /// What would be done with a row: a verb, and a sign that says which way things go.
    struct RowAction {
        let text: String
        /// `nil` when nothing would be done.
        let symbol: String?
        var isDeletion = false
        /// What is lost with it.
        var help: String?
    }

    /// Says what would be done with a difference that is marked or not, or `nil` when nothing can be done with it.
    ///
    /// Of a folder with only a part marked, it says how much.
    static func action(
        of difference: FolderDifference, _ direction: SyncDirection, isMarked: Bool, part: (marked: Int, of: Int)? = nil
    ) -> RowAction? {
        guard isMarked else {
            return RowAction(text: String(localized: "Leave Alone"), symbol: nil)
        }
        let arrow = direction == .upload ? "arrow.right" : "arrow.left"
        func verb(_ verb: String) -> String {
            part.map { String(localized: "\(verb) \($0.marked) of \($0.of)", comment: "A verb and how many things inside a folder: Delete 1 of 6") } ?? verb
        }
        return switch difference.meaning(direction) {
        case .new: RowAction(text: verb(self.verb(direction)), symbol: arrow)
        case .changed: RowAction(text: String(localized: "Replace"), symbol: arrow, help: direction == .upload
            ? String(localized: "The version on the server cannot be recovered.") : String(localized: "The version on this Mac cannot be recovered."))
        case .extra where direction == .upload: RowAction(
            text: verb(String(localized: "Delete")), symbol: "trash", isDeletion: true,
            help: String(localized: "The server has no Trash: what is deleted cannot be recovered."))
        // What goes to the Trash can be taken out of it.
        case .extra: RowAction(text: verb(String(localized: "To Trash")), symbol: "trash")
        case .notCompared: nil
        }
    }

    /// Names the item of a menu that marks some rows, by what would then be done with them if it is the same with all.
    static func mark(_ meaning: SyncMeaning?, _ direction: SyncDirection) -> String {
        switch (meaning, direction) {
        case (.new, .upload): String(localized: "Mark to Upload")
        case (.new, .download): String(localized: "Mark to Download")
        case (.changed, _): String(localized: "Mark to Replace")
        case (.extra, .upload): String(localized: "Mark to Delete")
        case (.extra, .download): String(localized: "Mark to Move to Trash")
        case (.notCompared, _), (nil, _): String(localized: "Mark")
        }
    }

    /// The verb of a direction.
    static func verb(_ direction: SyncDirection) -> String {
        direction == .upload
            ? String(localized: "sync.upload", defaultValue: "Upload", comment: "A button: the verb")
            : String(localized: "sync.download", defaultValue: "Download", comment: "A button: the verb")
    }

    private static func note(_ note: DifferenceNote) -> String {
        switch note {
        case .sameSize:
            String(localized: "same size")
        case .newer(.remote):
            String(localized: "newer on the server")
        case .newer(.local):
            String(localized: "newer on this Mac")
        case .refused(.suspiciousName):
            String(localized: "cannot be copied: its name has characters that do not show as what they are")
        case .refused:
            String(localized: "cannot be copied: its name cannot be used on this Mac")
        }
    }

    /// Tells whether a difference is worth a second look: the side that would be written is newer, or its name cannot be copied.
    static func warns(of difference: FolderDifference, _ direction: SyncDirection) -> Bool {
        difference.notes(direction).contains { $0 != .sameSize }
    }

    private static func unread(_ side: FolderDifference.Side) -> String {
        side == .local ? String(localized: "Could not be read on this Mac.") : String(localized: "Could not be read on the server.")
    }

    private static func unreadCause(_ problem: FolderDifference.Unread) -> String {
        switch problem {
        case .failed(let failure):
            operationFailure(failure)
        case .hidden:
            String(localized: "The server does not let everything inside be seen.")
        case .repeatedName:
            String(localized: "The same name came twice.")
        case .tooDeep:
            operationFailure(.tooDeep)
        case .tooLarge:
            String(localized: "It has too many items.")
        }
    }

    /// Says what one side has of a difference: the size and the date of a file, what a folder that is only there holds, or its name when that is what differs.
    static func side(_ side: FolderDifference.Side, of difference: FolderDifference, _ row: ComparisonRow) -> String {
        guard let file = side == .local ? difference.local : difference.remote else {
            return Formatting.missing
        }
        if difference.finding == .otherCase {
            return Formatting.isolated(DisplayName.text(for: file.name.bytes).text)
        }
        if difference.folder != nil {
            let files = String(localized: "\(row.files) files")
            return row.files == 0 ? files : files + " · " + Formatting.bytes(row.bytes)
        }
        guard file.kind == .file else {
            return kind(file.kind)
        }
        let date = file.modified.map { Formatting.shortDate(Date(timeIntervalSince1970: TimeInterval($0))) }
        return [file.size.map(Formatting.bytes) ?? Formatting.missing, date ?? Formatting.missing].joined(separator: " · ")
    }

    /// Says how many files and folders a comparison has seen.
    static func seen(files: Int, folders: Int) -> String {
        String(localized: "\(files) files") + " · " + String(localized: "\(folders) folders")
    }

    /// Says how much has been read of the files whose contents are being compared.
    static func reading(_ reading: ComparisonModel.Reading) -> String {
        let (part, total) = Formatting.bytes(reading.bytes, of: reading.totalBytes)
        return String(localized: "\(part) of \(total)")
    }

    /// Says what a mark is, for who does not see it.
    static func mark(_ mark: SyncMarks.Mark) -> String {
        switch mark {
        case .on: String(localized: "marked")
        case .off: String(localized: "not marked")
        case .mixed: String(localized: "partly marked")
        }
    }

    /// Says what carrying out some marks does, each thing with how many: «Upload 12 new, replace 21 and delete 2»; with nothing marked, only which way.
    static func synchronize(_ actions: [SyncAction], _ direction: SyncDirection) -> String {
        let parts = actions.map { action in
            switch action {
            case .add(let count):
                direction == .upload ? String(localized: "upload \(count) new") : String(localized: "download \(count) new")
            case .replace(let count): String(localized: "replace \(count)")
            case .delete(let count): String(localized: "delete \(count)")
            }
        }
        guard !parts.isEmpty else {
            return verb(direction)
        }
        let text = listed(parts)
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    // Joins some parts of a sentence as a list.
    private static func listed(_ parts: [String]) -> String {
        let list = ListFormatter()
        // The language of the app, which may not be that of the region of the Mac.
        list.locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
        return list.string(from: parts) ?? parts.joined(separator: ", ")
    }

    /// Says what was carried out just now, all of it: «Done: 12 uploaded, 21 replaced and 2 deleted».
    static func accomplished(_ accomplishment: ComparisonModel.Accomplishment) -> String {
        String(localized: "Done: \(ending(accomplishment))")
    }

    /// Says what was carried out just now, as a title: «12 uploaded, 21 replaced and 2 deleted».
    static func ending(_ accomplishment: ComparisonModel.Accomplishment) -> String {
        let parts: [String] = switch accomplishment {
        case .synchronized(let actions, let direction):
            actions.map { action in
                switch action {
                case .add(let count):
                    direction == .upload ? String(localized: "\(count) uploaded") : String(localized: "\(count) downloaded")
                case .replace(let count): String(localized: "\(count) replaced")
                case .delete(let count):
                    direction == .upload ? String(localized: "\(count) deleted") : String(localized: "\(count) moved to the Trash")
                }
            }
        case .matchedDates(let count):
            [String(localized: "\(count) dates matched")]
        }
        return listed(parts)
    }

    /// Says how many differences stay after carrying out the others.
    static func left(_ count: Int) -> String {
        String(localized: "\(count) differences are left.")
    }

    /// Says how many of the differences that stay are newer where things were written.
    static func leftNewer(_ count: Int, _ direction: SyncDirection) -> String {
        direction == .upload ? String(localized: "\(count) files are newer on the server.") : String(localized: "\(count) files are newer on this Mac.")
    }

    /// Says how much would be copied.
    static func toCopy(_ bytes: UInt64) -> String {
        String(localized: "\(Formatting.bytes(bytes)) to copy")
    }

    /// Says what the button that confirms a question does.
    static func confirm(_ question: SyncQuestion) -> String {
        switch (question.confirmation, question.direction) {
        case (.copyAndDelete, .upload): String(localized: "Upload and Delete")
        case (.copyAndDelete, .download): String(localized: "Download and Move to Trash")
        case (.delete, .upload): String(localized: "Delete")
        case (.delete, .download): String(localized: "Move to Trash")
        case (.replace, _): String(localized: "Replace")
        }
    }

    /// Says how many files and bytes reading the contents would read; without the bytes of all of them, that they are more than the ones known.
    static func toCheck(files: Int, bytes: UInt64?, known: UInt64) -> String {
        String(localized: "\(files) files") + " · "
            + (bytes.map(Formatting.bytes) ?? String(localized: "more than \(Formatting.bytes(known))"))
    }

    /// Says how reading the contents ended, with how many of the files found identical were in the table and no longer are.
    static func contentEnd(_ end: ComparisonModel.ContentEnd, unlisted: Int) -> String {
        switch end {
        case .read(let outcome):
            let missing = outcome.changed + outcome.failed
            let isListed = unlisted > 0 && unlisted == outcome.identical
            let same = isListed ? String(localized: "\(outcome.identical) were identical and are no longer listed") : String(localized: "\(outcome.identical) identical")
            let other = isListed ? String(localized: "\(outcome.different) really are different") : String(localized: "\(outcome.different) different")
            // Those identical go last, beside the button about their date.
            return ((missing > 0 ? [String(localized: "\(missing) could not be compared")] : [])
                + (outcome.different > 0 || !isListed ? [other] : []) + [same]).joined(separator: " · ")
        case .connectionLost:
            return String(localized: "The connection was lost.")
        case .failed(let failure):
            return comparisonFailure(failure).title
        }
    }

    /// Says how many files are the same as far as was looked.
    static func unchanged(_ count: Int) -> String {
        String(localized: "\(count) unchanged")
    }

    /// Says how many files have the same size and date, which is all that was looked at.
    static func sameFiles(_ count: Int) -> String {
        String(localized: "\(count) files with the same size and date")
    }

    /// Says why something typed cannot be left out of a comparison.
    static func exclusionProblem(_ problem: ExclusionList.Problem) -> String {
        switch problem {
        case .notName(let word):
            String(localized: "“\(Formatting.isolated(word.count > 60 ? word.prefix(60) + "…" : word))” is not a name. Write names without their path.")
        case .tooMany:
            String(localized: "No more than \(ExclusionList.mostNames) names can be left out.")
        }
    }

    /// Says which names a comparison leaves out.
    static func leftOut(_ list: ExclusionList) -> String {
        list.text.isEmpty ? String(localized: "Nothing left out") : String(localized: "Left out: \(Formatting.isolated(list.text))")
    }

    /// Says how many names a comparison left out, and which it always does.
    static func excluded(_ count: Int) -> String {
        String(localized: "\(count) names left out. .DS_Store, ._ files and unfinished copies always are.")
    }

    /// Says why there is no result, and what can be done about it.
    static func comparisonFailure(_ failure: ComparisonModel.Failure) -> (title: String, detail: String?) {
        switch failure {
        case .unreadable(let side, let problem):
            (side == .local
                ? String(localized: "The folder on this Mac could not be read.")
                : String(localized: "The folder on the server could not be read."), unreadCause(problem))
        case .tooManyNames:
            (String(localized: "There are too many files to compare."), String(localized: "Choose a smaller folder, or leave out more names."))
        case .tooManyDifferences:
            (String(localized: "There are too many differences to show."), String(localized: "Choose a smaller folder, or leave out more names."))
        case .connectionLost:
            (String(localized: "The connection was lost."), nil)
        }
    }

    // MARK: Files of the server open for editing

    /// Says why the folder of the copies of files being edited cannot be used, and so files of the server do not open.
    static func editingProblem(_ error: ServerCatalog.EditingError) -> String {
        switch error {
        case .isLink:
            String(localized: "The folder for their copies, Editing.noindex, is a symbolic link.")
        case .notFolder:
            String(localized: "Something that is not a folder has the name of the folder for their copies, Editing.noindex.")
        case .notPrivate:
            String(localized: "The folder for their copies, Editing.noindex, can be opened by other users of this Mac.")
        case .notOwned:
            String(localized: "The folder for their copies, Editing.noindex, belongs to another user.")
        case .cannotCreate(let code):
            String(localized: "The folder for their copies could not be made or opened: \(String(cString: strerror(code))).")
        }
    }

    /// The entry of a menu that would open a terminal, for a server asked for with a domain user.
    static var terminalRefusedTitle: String {
        String(localized: "Open Terminal Here (not with a domain user)")
    }

    /// Says why no terminal opens on a server asked for with a domain user, and what to do instead.
    static var terminalRefused: String {
        String(localized: "ssh takes no domain user, such as COMPANY\\ana, in a command. Connect with a name of ~/.ssh/config.")
    }

    /// Says why the script for a terminal could not be written in its folder.
    static func terminalProblem(_ error: any Error, folder: [UInt8]) -> String {
        let path = Formatting.isolated(DisplayName.text(for: folder).text)
        let code: Int32
        switch error {
        case WindowModel.TerminalsError.isLink, WindowModel.TerminalsError.notFolder, WindowModel.TerminalsError.notPrivate,
             WindowModel.TerminalsError.notOwned:
            return String(localized: "\(path) is not a private folder of this account. Remove it and try again.")
        case WindowModel.TerminalsError.cannotCreate(let number):
            code = number
        case let error as POSIXError:
            code = error.code.rawValue
        default:
            code = EIO
        }
        return String(localized: "The command could not be written in \(path): \(String(cString: strerror(code))).")
    }

    /// Says where a file open for editing stands, and why its changes wait when they do.
    static func openFileState(_ state: OpenFiles.State) -> String {
        switch state {
        case .downloading:
            String(localized: "Downloading…")
        case .open(let uploaded?) where Calendar.current.isDateInToday(uploaded):
            String(localized: "Uploaded at \(uploaded.formatted(date: .omitted, time: .shortened))")
        case .open(let uploaded?):
            String(localized: "Uploaded on \(uploaded.formatted(date: .abbreviated, time: .shortened))")
        case .open(nil):
            String(localized: "Up to date")
        case .saving:
            String(localized: "Saving…")
        case .uploading:
            String(localized: "Uploading…")
        case .unsent(.uploadOff):
            String(localized: "Changes not uploaded: Upload on Save is off")
        case .unsent(.offline):
            String(localized: "Changes not uploaded: not connected")
        case .unsent(.otherServer):
            String(localized: "Changes not uploaded: connected to another server")
        case .unsent(.waitingAnswer):
            String(localized: "Changes not uploaded: waiting for your answer")
        case .unsent(.fromBefore):
            String(localized: "Changes not uploaded, from before")
        case .unsent(.failed(let failure)):
            String(localized: "Could not upload: \(operationFailure(failure))")
        case .missing:
            String(localized: "Its copy has no file: it was moved or deleted")
        }
    }

    /// Says why a file of the server was not opened, when something failed.
    static func notOpened(_ reason: OpenFiles.NotOpened.Reason) -> String {
        switch reason {
        case .failed(let failure):
            operationFailure(failure)
        case .notQuarantined:
            String(localized: "Its copy could not be marked with the quarantine of macOS, so it was deleted.")
        case .notConnected:
            String(localized: "There is no connection to the server.")
        }
    }

    /// Says why files of the server were not downloaded to this Mac.
    static func notDownloaded(_ problem: OpenFiles.DownloadProblem) -> String {
        switch problem {
        case .noFolder:
            String(localized: "The pane of this Mac shows no folder to put them in.")
        case .notConnected:
            String(localized: "There is no connection to the server.")
        }
    }

    /// Says why a file of the server does not open.
    static func openRefusal(_ refusal: OpenRule.Refusal) -> String {
        switch refusal {
        case .notRegularFile:
            String(localized: "It is not a regular file.")
        case .name(.suspiciousName):
            String(localized: "Its name has characters that do not show as what they are.")
        case .name:
            String(localized: "Its name cannot be used on this Mac.")
        case .notText:
            String(localized: "It is not text, so it does not open in the editor.")
        }
    }

    /// Says what a row is.
    static func kind(of item: FileItem) -> String {
        kind(item.kind)
    }

    /// Names a kind of row.
    static func kind(_ kind: FileItem.Kind) -> String {
        switch kind {
        case .directory:
            String(localized: "Folder")
        case .file:
            String(localized: "File")
        case .link:
            String(localized: "Symbolic link")
        case .other:
            String(localized: "Device, pipe or socket")
        case .unknown:
            String(localized: "Unknown kind")
        }
    }

    /// Says what the icon of a row shows, for who does not see it: its kind and why it is marked, if it is.
    static func iconDescription(of item: FileItem) -> String {
        ([kind(of: item)] + warnings(for: item)).joined(separator: ". ")
    }

    /// Says why a row is marked, followed by the bytes of its name.
    static func warning(for item: FileItem) -> String? {
        guard !item.warnings.isEmpty else {
            return nil
        }
        return (warnings(for: item) + [String(localized: "Bytes: \(item.hexName)")]).joined(separator: "\n")
    }

    private static func warnings(for item: FileItem) -> [String] {
        var lines: [String] = []
        if item.warnings.contains(.suspiciousCharacters) {
            lines.append(String(localized: "This name has characters that do not show as what they are."))
        }
        if item.warnings.contains(.looksLikeAnother) {
            lines.append(String(localized: "This name looks the same as another one in this folder."))
        }
        return lines
    }
}
