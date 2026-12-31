// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

@testable import Browser
@testable import Core

/// Makes the result of a comparison by hand, one row after another, in the order of their paths.
///
/// A path is written with `/`; a name that each side writes its own way is `here|there`, and a path that ends in `/` is a
/// folder that is on one side only.
struct ComparisonBuilder {
    typealias Facts = (size: UInt64?, date: UInt32?)

    private var folders = [ComparedFolder(parent: nil, local: nil, remote: nil)]
    private var positions: [String: Int] = ["": 0]
    private var differences: [FolderDifference] = []

    /// The result made so far.
    var comparison: FolderComparison {
        FolderComparison(folders: folders, differences: differences, sameFiles: 0, filesSeen: 0, foldersSeen: 0, excluded: 0)
    }

    /// Adds a row, and the folders on both sides that lead to it.
    mutating func add(_ path: String, _ finding: FolderDifference.Finding, here: Facts? = nil, there: Facts? = nil, kind: FileItem.Kind? = nil) {
        let isFolder = path.hasSuffix("/")
        var parts = path.split(separator: "/").map(String.init)
        let last = parts.removeLast()
        var parent = 0
        var key = ""
        for part in parts {
            key += "/" + part
            parent = position(of: key, part, in: parent, hasLocal: true, hasRemote: true)
        }
        let (hasLocal, hasRemote) = (finding != .onlyRemote, finding != .onlyLocal)
        let kind = kind ?? (isFolder ? .directory : .file)
        let names = Self.names(last)
        differences.append(FolderDifference(
            id: differences.count, parent: parent,
            local: hasLocal ? ComparedFile(name: names.local, kind: kind, size: here?.size, modified: here?.date) : nil,
            remote: hasRemote ? ComparedFile(name: names.remote, kind: kind, size: there?.size, modified: there?.date) : nil,
            finding: finding,
            folder: isFolder ? position(of: key + "/" + last, last, in: parent, hasLocal: hasLocal, hasRemote: hasRemote) : nil
        ))
    }

    private mutating func position(of key: String, _ part: String, in parent: Int, hasLocal: Bool, hasRemote: Bool) -> Int {
        if let position = positions[key] {
            return position
        }
        let names = Self.names(part)
        folders.append(ComparedFolder(parent: parent, local: hasLocal ? names.local : nil, remote: hasRemote ? names.remote : nil))
        positions[key] = folders.count - 1
        return folders.count - 1
    }

    private static func names(_ part: String) -> (local: FileName, remote: FileName) {
        let both = part.split(separator: "|").map { FileName(Array($0.utf8))! }
        return (both[0], both[both.count - 1])
    }
}
