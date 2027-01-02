// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Darwin

/// The files of a comparison whose contents have to be read to know whether they are the same.
///
/// Those with another date or size go first, and then, if asked for, those with the same size and date. The position of a
/// file here is the tag it is read with.
struct ContentSelection {
    /// How many files there are to look at, and the bytes there are to read of them.
    struct Total: Equatable, Sendable {
        var files = 0
        /// How many of them have to be read; the sizes of the others say already that they are different.
        var reads = 0
        var bytes: UInt64 = 0

        init(_ files: some Collection<FolderDifference>) {
            self.files = files.count
            reads = files.count(where: ContentSelection.isWorthReading)
            bytes = files.reduce(0) { $0.addingClamped(ContentSelection.isWorthReading($1) ? $1.remote?.size ?? 0 : 0) }
        }
    }

    /// What was found of the files read, by their positions; one that is in neither stays as it was.
    struct Findings {
        var identical: Set<Int> = []
        /// The same text, with other line endings.
        var sameText: Set<Int> = []
        var different: Set<Int> = []
        /// What the identical ones and those with the same text were on this Mac when they were read.
        var versions: [Int: LocalVersion] = [:]
    }

    let comparison: FolderComparison
    // The positions among the differences of those with another date or size.
    private let listed: [Int]
    private let includesSame: Bool

    /// The positions of those with another date or size.
    var listedPositions: Range<Int> {
        0..<listed.count
    }

    /// Chooses the files of a comparison to read.
    init(_ comparison: FolderComparison, includingSame: Bool) {
        self.comparison = comparison
        listed = comparison.differences.indices.filter { Self.canBeTheSame(comparison.differences[$0]) }
        includesSame = includingSame
    }

    // Tells whether a difference is between two files whose contents may say more than their sizes and dates.
    private static func canBeTheSame(_ file: FolderDifference) -> Bool {
        file.finding == .date || file.finding == .size && file.local?.modified != nil && file.remote?.modified != nil
    }

    // Tells whether a file has to be read to know it: the sizes of some say already that they are different.
    private static func isWorthReading(_ file: FolderDifference) -> Bool {
        guard file.finding == .size, let here = file.local?.size, let there = file.remote?.size else {
            return true
        }
        return ContentCheck.canBeSameText(here, there)
    }

    var count: Int {
        listed.count + (includesSame ? comparison.unchecked.count : 0)
    }

    var total: Total {
        Total((0..<count).map { self[$0] })
    }

    /// The file at a position.
    subscript(position: Int) -> FolderDifference {
        position < listed.count ? comparison.differences[listed[position]] : comparison.unchecked[position - listed.count]
    }

    /// Reads the files on both sides and returns what was found of them; it writes nothing.
    ///
    /// `progress` gets how many files have ended and how many bytes are done with, since the last time it was called.
    ///
    /// - Throws: `SFTPError.gaveUp` once told to stop, or the error the connection ended with.
    func read(
        at place: SyncPlace, session: SFTPSession, stop: StopFlag, progress: (_ files: Int, _ bytes: UInt64) -> Void
    ) throws -> (findings: Findings, outcome: ComparisonModel.ContentOutcome) {
        let check = ContentCheck(session: session, limits: try session.limits(giveUp: { stop.isStopped }), giveUp: { stop.isStopped })
        var findings = Findings()
        var outcome = ComparisonModel.ContentOutcome()
        func tell(_ position: Int, _ verdict: ContentCheck.Verdict) {
            switch verdict {
            case .identical:
                findings.identical.insert(position)
                outcome.identical += 1
            case .sameText:
                findings.sameText.insert(position)
                outcome.sameText += 1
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
                guard Self.isWorthReading(file) else {
                    tell(position, .different)
                    continue
                }
                if opened?.parent != file.parent {
                    opened = (file.parent, Result { try folder(file.parent, in: place) })
                }
                do {
                    guard let opened, let here = file.local, let there = file.remote, let sizes = Self.sizes(here, there),
                          let changedHere = here.modified, let changedThere = there.modified,
                          let path = comparison.path(of: file, on: .remote) else {
                        tell(position, .changed)
                        continue
                    }
                    return ContentCheck.File(
                        tag: position, remote: path.path(from: place.resolved).bytes, folder: try opened.folder.get(),
                        name: here.name, size: sizes, modified: (changedHere, changedThere)
                    )
                } catch {
                    let error = error as? CopyError ?? .local(error is SyncPlace.Moved ? ENOENT : EIO)
                    let isGone = [.local(ENOENT), .local(ENOTDIR), .local(ELOOP)].contains(error)
                    tell(position, isGone ? .changed : .failed(error))
                    progress(0, file.remote?.size ?? 0)
                }
            }
            return nil
        }, seen: { findings.versions[$0] = $1 }, tell: tell, progress: { progress(0, $0) })
        return (findings, outcome)
    }

    /// Looks at the file of this Mac of each of those with another date or size, and hands over what it is now with its hash;
    /// one that cannot be looked at, or of which something is not known, is passed over.
    func forEachVersion(in place: SyncPlace, hashedBy hashes: ContentHashes, _ body: (Int, LocalVersion, ContentRecord.Hash) -> Void) {
        // The files of a folder come together: it is opened once.
        var opened: (parent: Int, folder: LocalFolder?)?
        for position in listedPositions {
            let file = self[position]
            if opened?.parent != file.parent {
                opened = (file.parent, try? folder(file.parent, in: place))
            }
            guard let name = file.local?.name, let version = try? opened?.folder?.version(named: name),
                  let hash = hashes.hash(of: file, version) else {
                continue
            }
            body(position, version, hash)
        }
    }

    private static func sizes(_ here: ComparedFile, _ there: ComparedFile) -> (local: UInt64, remote: UInt64)? {
        here.size.flatMap { here in there.size.map { (here, $0) } }
    }

    /// Opens a folder of this Mac name by name, through no link.
    ///
    /// - Throws: `SyncPlace.Moved` or `CopyError.local`.
    private func folder(_ index: Int, in place: SyncPlace) throws -> LocalFolder {
        var names: [FileName] = []
        var next = comparison.folders[index]
        while let parent = next.parent {
            guard let name = next.local else {
                throw CopyError.local(ENOENT)
            }
            names.append(name)
            next = comparison.folders[parent]
        }
        return try names.reversed().reduce(place.openLocal()) { try $0.folder(named: $1, creating: false) }
    }

    /// Returns the comparison once the files were read: the identical ones and those with the same text go out of the
    /// differences, and those that only looked the same and are not come in, each where its path goes.
    func applying(_ findings: Findings) -> FolderComparison {
        let same = Dictionary(uniqueKeysWithValues: findings.identical.union(findings.sameText).filter { $0 < listed.count }.map { (listed[$0], $0) })
        var identical = comparison.identical
        var versions = comparison.identicalVersions
        var sameText = comparison.sameText
        var textVersions = comparison.sameTextVersions
        var identicalSame = 0
        var differences: [FolderDifference] = []
        var unchecked: [FolderDifference] = []
        var next = 0
        for index in 0...comparison.differences.count {
            while next < comparison.unchecked.count, comparison.unchecked[next].id == index {
                let file = comparison.unchecked[next]
                if findings.identical.contains(listed.count + next) {
                    identicalSame += 1
                } else if findings.different.contains(listed.count + next) {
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
            if let position = same[index], findings.sameText.contains(position) {
                textVersions[sameText.count] = findings.versions[position]
                sameText.append(difference.with(id: sameText.count))
            } else if let position = same[index] {
                versions[identical.count] = findings.versions[position]
                identical.append(difference.with(id: identical.count))
            } else {
                differences.append(difference.with(id: differences.count))
            }
        }
        let left = differences.count { $0.finding == .size || $0.finding == .date }
        let alike = identical.count + sameText.count
        return FolderComparison(
            folders: comparison.folders, differences: differences,
            sameFiles: comparison.sameFiles - (comparison.unchecked.count - unchecked.count),
            filesSeen: comparison.filesSeen, foldersSeen: comparison.foldersSeen, excluded: comparison.excluded,
            identical: identical, identicalVersions: versions, sameText: sameText, sameTextVersions: textVersions,
            datesSayNothing: comparison.datesSayNothing || alike >= FolderComparison.fewestToDistrustDates && alike > left,
            identicalSame: comparison.identicalSame + identicalSame, unchecked: unchecked
        )
    }
}
