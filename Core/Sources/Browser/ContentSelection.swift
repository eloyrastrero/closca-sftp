// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Darwin

/// The files of a comparison whose contents have to be read to know whether they are the same.
///
/// Those with another date go first, and then, if asked for, those with the same size and date. The position of a file
/// here is the tag it is read with.
struct ContentSelection {
    /// How many files there are to read, and their bytes.
    struct Total: Equatable, Sendable {
        var files = 0
        var bytes: UInt64 = 0

        init(_ files: some Collection<FolderDifference>) {
            self.files = files.count
            bytes = files.reduce(0) { $0.addingClamped($1.remote?.size ?? 0) }
        }
    }

    /// What was found of the files read, by their positions; one that is in neither stays as it was.
    struct Findings {
        var identical: Set<Int> = []
        var different: Set<Int> = []
    }

    private let comparison: FolderComparison
    // The positions among the differences of those with another date.
    private let dates: [Int]
    private let includesSame: Bool

    /// Chooses the files of a comparison to read.
    init(_ comparison: FolderComparison, includingSame: Bool) {
        self.comparison = comparison
        dates = comparison.differences.indices.filter { comparison.differences[$0].finding == .date }
        includesSame = includingSame
    }

    var count: Int {
        dates.count + (includesSame ? comparison.unchecked.count : 0)
    }

    var total: Total {
        Total((0..<count).map { self[$0] })
    }

    /// The file at a position.
    subscript(position: Int) -> FolderDifference {
        position < dates.count ? comparison.differences[dates[position]] : comparison.unchecked[position - dates.count]
    }

    /// Reads the files on both sides and returns what was found of them; it writes nothing.
    ///
    /// `progress` gets how many files have ended and how many bytes are done with, since the last time it was called.
    ///
    /// - Throws: `SFTPError.gaveUp` once told to stop, or the error the connection ended with.
    func read(
        local: FilePath, remote: FilePath, session: SFTPSession, stop: StopFlag, progress: (_ files: Int, _ bytes: UInt64) -> Void
    ) throws -> (findings: Findings, outcome: ComparisonModel.ContentOutcome) {
        let check = ContentCheck(session: session, limits: try session.limits(giveUp: { stop.isStopped }), giveUp: { stop.isStopped })
        var findings = Findings()
        var outcome = ComparisonModel.ContentOutcome()
        func tell(_ position: Int, _ verdict: ContentCheck.Verdict) {
            switch verdict {
            case .identical:
                findings.identical.insert(position)
                outcome.identical += 1
            case .different:
                findings.different.insert(position)
                outcome.different += 1
            case .changed:
                outcome.changed += 1
            case .failed(let error):
                outcome.failed += 1
                // Only the first one is kept: the server chooses how long its messages are.
                outcome.failure = outcome.failure ?? TransferRun.reason(error)
            }
            progress(1, 0)
        }
        var next = 0
        // The files of a folder come together: it is opened once.
        var opened: (parent: Int, folder: Result<LocalFolder, any Error>)?
        try check.run(next: {
            while next < count {
                let position = next
                next += 1
                let file = self[position]
                if opened?.parent != file.parent {
                    opened = (file.parent, Result { try folder(file.parent, in: local) })
                }
                do {
                    guard let opened, let here = file.local, let there = file.remote, let size = there.size,
                          let changedHere = here.modified, let changedThere = there.modified,
                          let path = comparison.path(of: file, on: .remote) else {
                        tell(position, .changed)
                        continue
                    }
                    return ContentCheck.File(
                        tag: position, remote: path.components.reduce(remote) { $0.appending($1) }.bytes, folder: try opened.folder.get(),
                        name: here.name, size: size, modified: (changedHere, changedThere)
                    )
                } catch {
                    let error = error as? CopyError ?? .local(EIO)
                    let isGone = [.local(ENOENT), .local(ENOTDIR), .local(ELOOP)].contains(error)
                    tell(position, isGone ? .changed : .failed(error))
                    progress(0, file.remote?.size ?? 0)
                }
            }
            return nil
        }, tell: tell, progress: { progress(0, $0) })
        return (findings, outcome)
    }

    // Opens a folder of this Mac name by name, through no link.
    private func folder(_ index: Int, in root: FilePath) throws -> LocalFolder {
        var names: [FileName] = []
        var next = comparison.folders[index]
        while let parent = next.parent {
            guard let name = next.local else {
                throw CopyError.local(ENOENT)
            }
            names.append(name)
            next = comparison.folders[parent]
        }
        return try names.reversed().reduce(LocalFolder(opening: root.bytes)) { try $0.folder(named: $1, creating: false) }
    }

    /// Returns the comparison once the files were read: the identical ones go out of the differences, and those that only
    /// looked the same and are not come in, each where its path goes.
    func applying(_ findings: Findings) -> FolderComparison {
        let identicalDates = Set(findings.identical.filter { $0 < dates.count }.map { dates[$0] })
        var identical = comparison.identical
        var identicalSame = 0
        var differences: [FolderDifference] = []
        var unchecked: [FolderDifference] = []
        var next = 0
        for index in 0...comparison.differences.count {
            while next < comparison.unchecked.count, comparison.unchecked[next].id == index {
                let file = comparison.unchecked[next]
                if findings.identical.contains(dates.count + next) {
                    identicalSame += 1
                } else if findings.different.contains(dates.count + next) {
                    differences.append(file.with(finding: .content, id: differences.count))
                } else {
                    unchecked.append(file.with(id: differences.count))
                }
                next += 1
            }
            guard index < comparison.differences.count else {
                break
            }
            let difference = comparison.differences[index]
            if identicalDates.contains(index) {
                identical.append(difference.with(id: identical.count))
            } else {
                differences.append(difference.with(id: differences.count))
            }
        }
        return FolderComparison(
            folders: comparison.folders, differences: differences,
            sameFiles: comparison.sameFiles - (comparison.unchecked.count - unchecked.count),
            filesSeen: comparison.filesSeen, foldersSeen: comparison.foldersSeen, excluded: comparison.excluded,
            identical: identical, identicalSame: comparison.identicalSame + identicalSame, unchecked: unchecked
        )
    }
}
