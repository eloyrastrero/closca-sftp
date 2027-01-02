// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Browser
@testable import Core

@Suite("Marks of a comparison")
struct SyncMarksTests {
    private static let old: ComparisonBuilder.Facts = (10, 1_000)
    private static let new: ComparisonBuilder.Facts = (20, 2_000)

    // One row of each kind, whose paths say what they are.
    private static func everyKind() -> FolderComparison {
        var builder = ComparisonBuilder()
        builder.add("changed-newer-here", .size, here: new, there: old)
        builder.add("changed-newer-there", .size, here: old, there: new)
        builder.add("changed-no-size-there", .unknown, here: new, there: (nil, 1_000))
        builder.add("changed-no-date-here", .unknown, here: (20, nil), there: old)
        builder.add("changed-same-date", .size, here: (10, 1_000), there: (11, 1_000))
        builder.add("date-newer-here", .date, here: (10, 2_000), there: old)
        builder.add("link", .link, here: old, there: old, kind: .link)
        builder.add("only-here", .onlyLocal, here: old)
        builder.add("only-here-no-date", .onlyLocal, here: (10, nil))
        builder.add("only-there", .onlyRemote, there: old)
        builder.add("only-there-no-size", .onlyRemote, there: (nil, 1_000))
        builder.add("other-case|OTHER-CASE", .otherCase, here: old, there: old)
        builder.add("other-kind", .otherKind, here: old, there: old)
        builder.add("clashes", .clashes, here: old, there: old)
        builder.add("special", .special, here: old, there: old, kind: .other)
        builder.add("suspicious\u{202E}", .onlyLocal, here: old)
        builder.add("suspicious-there\u{202E}", .onlyRemote, there: old)
        builder.add("suspicious-changed\u{202E}", .size, here: new, there: old)
        builder.add("unread", .unread(.remote, .hidden), here: old, there: old, kind: .directory)
        return builder.comparison
    }

    private static func names(_ comparison: FolderComparison, where matches: (Int) -> Bool) -> [String] {
        comparison.differences.filter { matches($0.id) }.map { String(decoding: ($0.local ?? $0.remote)!.name.bytes, as: UTF8.self) }
    }

    @Test("Starts with what is new and what is newer in the source marked, and nothing else")
    func startsMarked() {
        let comparison = Self.everyKind()
        let up = SyncMarks(comparison, .upload)
        #expect(Self.names(comparison) { up[$0] == .on } == ["changed-newer-here", "date-newer-here", "only-here"])
        let down = SyncMarks(comparison, .download)
        #expect(Self.names(comparison) { down[$0] == .on } == ["changed-newer-there", "only-there"])
    }

    @Test("Takes no mark for what was not compared, cannot have its name there, or is not known well enough to be looked at again")
    func refusesMarks() {
        let comparison = Self.everyKind()
        var up = SyncMarks(comparison, .upload)
        let canUp = [
            "changed-newer-here", "changed-newer-there", "changed-same-date", "date-newer-here", "only-here",
            "only-there", "suspicious-there\u{202E}",
        ]
        #expect(Self.names(comparison) { up.canMark($0) } == canUp)
        var down = SyncMarks(comparison, .download)
        let canDown = [
            "changed-newer-here", "changed-newer-there", "changed-same-date", "date-newer-here", "only-here",
            "only-there", "suspicious\u{202E}",
        ]
        #expect(Self.names(comparison) { down.canMark($0) } == canDown)
        for id in comparison.differences.indices {
            up.set(id, true)
            down.set(id, true)
        }
        #expect(Self.names(comparison) { up[$0] == .on } == canUp)
        #expect(Self.names(comparison) { down[$0] == .on } == canDown)
    }

    @Test("Ignores a row that is not there")
    func ignoresOtherRows() {
        var marks = SyncMarks(Self.everyKind(), .upload)
        let before = marks
        for id in [-1, 1_000] {
            marks.set(id, true)
            #expect(marks[id] == .off)
            #expect(!marks.canMark(id))
        }
        #expect(marks == before)
    }

    @Test("Keeps no mark when the direction changes: what was marked to be uploaded is never marked to be deleted here")
    func forgetsOnChangingDirection() {
        let comparison = Self.everyKind()
        var up = SyncMarks(comparison, .upload)
        for id in comparison.differences.indices {
            up.set(id, true)
        }
        #expect(up.totals.deleted.files > 0)
        #expect(SyncMarks(comparison, .download).totals.deleted == .init())
        #expect(SyncMarks(comparison, .upload).totals.deleted == .init())
    }

    @Test("Keeps the marks in a later result for what is still there, and marks nothing that was not", arguments: SyncDirection.allCases)
    func keepsMarks(_ direction: SyncDirection) {
        func result(later: Bool) -> FolderComparison {
            var builder = ComparisonBuilder()
            if later { builder.add("appeared", .onlyLocal, here: Self.old) }
            builder.add("changed-off", .size, here: later ? (30, 3_000) : Self.new, there: Self.old)
            builder.add("changed-on", .size, here: later ? (30, 3_000) : Self.new, there: Self.old)
            if !later { builder.add("gone", .date, here: Self.old, there: (10, 2_000)) }
            builder.add("in/", .onlyLocal)
            builder.add("in/off", .onlyLocal, here: Self.old)
            builder.add("in/on", .onlyLocal, here: Self.old)
            if later { builder.add("looked-same", .content, here: Self.old, there: Self.old) }
            builder.add("there-another", .onlyRemote, there: later ? Self.new : Self.old)
            builder.add("there-on", .onlyRemote, there: Self.old)
            return builder.comparison
        }
        let first = result(later: false)
        var marks = SyncMarks(first, direction)
        marks.set(.all, true)
        for id in first.differences.indices where Self.names(first, where: { $0 == id })[0].hasSuffix("off") {
            marks.set(id, false)
        }
        let later = result(later: true)
        let kept = SyncMarks(later, keeping: marks)
        #expect(kept.direction == direction && kept.comparison == later)
        // What is not what was marked is marked only if it would start so: replaced or copied, never deleted.
        #expect(Self.names(later) { kept[$0] == .on } == (direction == .upload ? ["changed-on", "on", "there-on"] : ["on", "there-another", "there-on"]))
        #expect(Self.names(later) { kept[$0] == .mixed } == ["in"])
    }

    @Test("Starts with nothing marked for being newer when the dates say nothing, and with what is new all the same")
    func distrustsDates() {
        var comparison = Self.everyKind()
        comparison.datesSayNothing = true
        let up = SyncMarks(comparison, .upload)
        #expect(Self.names(comparison) { up[$0] == .on } == ["only-here"] && up.canMark(0))
        let down = SyncMarks(comparison, .download)
        #expect(Self.names(comparison) { down[$0] == .on } == ["only-there"])
    }

    @Test("Takes the mark from what was newer once the dates turn out to say nothing, and keeps the ones the person puts after", arguments: SyncDirection.allCases)
    func losesMarksOfDates(_ direction: SyncDirection) {
        let first = Self.everyKind()
        var later = first
        later.datesSayNothing = true
        var marks = SyncMarks(first, direction)
        // One the person marked though it is older, which is not there for its date.
        let chosen = direction == .upload ? "changed-newer-there" : "changed-newer-here"
        let newer = direction == .upload ? ["changed-newer-here", "date-newer-here"] : ["changed-newer-there"]
        let new = direction == .upload ? "only-here" : "only-there"
        func id(_ name: String) -> Int {
            first.differences.firstIndex { String(decoding: ($0.local ?? $0.remote)!.name.bytes, as: UTF8.self) == name }!
        }
        marks.set(id(chosen), true)
        #expect(Set(Self.names(first) { marks[$0] == .on }) == Set(newer + [chosen, new]))
        var kept = SyncMarks(later, keeping: marks)
        #expect(Set(Self.names(later) { kept[$0] == .on }) == [chosen, new])
        kept.set(id(newer[0]), true)
        let again = SyncMarks(later, keeping: kept)
        #expect(Set(Self.names(later) { again[$0] == .on }) == [chosen, new, newer[0]])
    }

    @Test("The mark of everything is that of what is different when the dates say nothing and there is nothing else", arguments: SyncDirection.allCases)
    func marksAllThatIsDifferent(_ direction: SyncDirection) {
        func marks(saysNothing: Bool, alsoHas finding: FolderDifference.Finding? = nil) -> SyncMarks {
            var builder = ComparisonBuilder()
            builder.add("a", .size, here: Self.new, there: Self.old)
            builder.add("b", .size, here: Self.old, there: Self.new)
            if let finding {
                builder.add("c", finding, here: Self.old, there: Self.old)
            }
            var comparison = builder.comparison
            comparison.datesSayNothing = saysNothing
            return SyncMarks(comparison, direction)
        }
        var alone = marks(saysNothing: true)
        #expect(alone.canToggle(.all) && !alone.isSelective(.all) && alone[.all] == .off)
        alone.toggle(.all)
        #expect(alone[0] == .on && alone[1] == .on)
        alone.toggle(.all)
        #expect(alone.totals.isEmpty)
        // With something only on one side, or with dates that say something, it is as ever.
        for finding in [FolderDifference.Finding.onlyLocal, .onlyRemote] {
            var other = marks(saysNothing: true, alsoHas: finding)
            let isNew = (finding == .onlyLocal) == (direction == .upload)
            #expect(other.isSelective(.all) && other.canToggle(.all) == isNew)
            other.toggle(.all)
            #expect(other[0] == .off && other[1] == .off)
        }
        #expect(marks(saysNothing: false).isSelective(.all) && !marks(saysNothing: true).isSelective(.changed))
    }

    @Test("Comparing again because the person asks keeps what was marked while it is the same, what was not, and starts the rest", arguments: SyncDirection.allCases)
    func keepsWhatIsTheSame(_ direction: SyncDirection) {
        let (new, extra) = direction == .upload ? (FolderDifference.Finding.onlyLocal, FolderDifference.Finding.onlyRemote) : (.onlyRemote, .onlyLocal)
        func result(later: Bool) -> FolderComparison {
            var builder = ComparisonBuilder()
            func add(_ path: String, _ finding: FolderDifference.Finding, _ facts: ComparisonBuilder.Facts) {
                builder.add(path, finding, here: finding == .onlyRemote ? nil : facts, there: finding == .onlyLocal ? nil : facts)
            }
            if later { add("appeared", new, Self.old) }
            add("extra-changed", extra, later ? Self.new : Self.old)
            add("extra-off", extra, Self.old)
            add("extra-on", extra, Self.old)
            add("new-changed", new, later ? Self.new : Self.old)
            add("new-off", new, Self.old)
            add("new-off-changed", new, later ? Self.new : Self.old)
            add("new-on", new, Self.old)
            add("new-on-changed", new, later ? Self.new : Self.old)
            return builder.comparison
        }
        let first = result(later: false)
        var marks = SyncMarks(first, direction)
        for id in first.differences.indices {
            let name = Self.names(first) { $0 == id }[0]
            marks.set(id, name.hasPrefix("extra") ? !name.hasSuffix("off") : name.hasPrefix("new-on"))
        }
        let later = result(later: true)
        let again = SyncMarks(later, comparingAgain: marks)
        // What would be deleted and is another one now is not what the person marked.
        #expect(Self.names(later) { again[$0] == .on } == ["appeared", "extra-on", "new-on", "new-on-changed"])
        #expect(again.direction == direction && again.comparison == later)
    }

    @Test("Comparing again does not mark what the person took the mark from, though it is another one by then or is inside a folder left whole", arguments: [true, false])
    func neverMarksWhatWasLeftOut(asked: Bool) {
        func changed(_ date: UInt32) -> FolderComparison {
            var builder = ComparisonBuilder()
            builder.add("notes", .size, here: (10, 1_000), there: (20, date))
            return builder.comparison
        }
        func again(_ later: FolderComparison, _ marks: SyncMarks) -> SyncMarks {
            asked ? SyncMarks(later, comparingAgain: marks) : SyncMarks(later, afterCarryingOut: marks)
        }
        var marks = SyncMarks(changed(2_000), .download)
        #expect(marks[0] == .on)
        marks.set(0, false)
        #expect(again(changed(2_001), marks)[0] == .off)
        // The person took no mark from what never had it: by the time it is the newer one, it starts with it.
        marks = SyncMarks(changed(2_000), .upload)
        #expect(marks[0] == .off && again(changed(500), marks)[0] == .on)

        func folders(_ paths: [String]) -> FolderComparison {
            var builder = ComparisonBuilder()
            for path in paths {
                let isLink = path.hasSuffix("link")
                builder.add(path, isLink ? .link : .onlyLocal, here: path.hasSuffix("/") ? nil : Self.old, kind: isLink ? .link : .file)
            }
            return builder.comparison
        }
        let first = folders(["empty/", "half/", "half/a", "half/b", "links/", "links/link", "private/", "private/in/", "private/in/a"])
        marks = SyncMarks(first, .upload)
        for name in ["empty", "private"] {
            marks.set(first.differences.first { $0.name == name }!.id, false)
        }
        marks.set(first.differences.first { $0.name == "b" }!.id, false)
        let later = folders(["empty/", "empty/x", "half/", "half/a", "half/b", "half/c", "links/", "links/link", "links/x", "other/", "other/a", "private/", "private/b", "private/in/", "private/in/a", "private/new/", "private/new/c"])
        let now = again(later, marks)
        // What appears in a folder that was marked in part, that had nothing to mark, or that was not there, starts as anything new does.
        #expect(now.markedLeaves.map { later.differences[$0].name } == ["a", "c", "x", "a"])
        #expect(now.part(of: later.differences.first { $0.name == "half" }!.id)?.marked == 2)
    }

    @Test("Takes the mark of a folder from what is inside it, and that of an empty one from itself")
    func marksFolders() {
        var builder = ComparisonBuilder()
        builder.add("new/", .onlyLocal)
        builder.add("new/a", .onlyLocal, here: Self.old)
        builder.add("new/empty/", .onlyLocal)
        builder.add("new/in/", .onlyLocal)
        builder.add("new/in/b", .onlyLocal, here: Self.old)
        builder.add("new/in/link", .link, here: Self.old, kind: .link)
        builder.add("only-link/", .onlyLocal)
        builder.add("only-link/link", .link, here: Self.old, kind: .link)
        let comparison = builder.comparison
        var marks = SyncMarks(comparison, .upload)

        #expect((0..<8).map { marks[$0] } == [.on, .on, .on, .on, .on, .off, .off, .off])
        #expect(!marks.canMark(6))
        #expect(marks.totals.new == .init(files: 2, folders: 1, bytes: 20))
        marks.set(4, false)
        #expect((0..<5).map { marks[$0] } == [.mixed, .on, .on, .off, .off])
        marks.set(2, false)
        marks.set(1, false)
        #expect(marks[0] == .off)
        #expect(marks.totals == .init())
        marks.set(3, true)
        #expect((0..<5).map { marks[$0] } == [.mixed, .off, .off, .on, .on])
        marks.set(0, true)
        #expect((0..<5).map { marks[$0] } == [.on, .on, .on, .on, .on])
        marks.set(6, true)
        #expect(marks[6] == .off)
    }

    @Test("Takes no mark for anything inside a new folder whose name cannot be made there")
    func refusesInsideARefusedFolder() {
        var builder = ComparisonBuilder()
        builder.add("bad\u{202E}/", .onlyLocal)
        builder.add("bad\u{202E}/a", .onlyLocal, here: Self.old)
        builder.add("bad\u{202E}/in/", .onlyLocal)
        builder.add("bad\u{202E}/in/b", .onlyLocal, here: Self.old)
        let comparison = builder.comparison
        let up = SyncMarks(comparison, .upload)
        #expect((0..<4).allSatisfy { !up.canMark($0) && up[$0] == .off })
        // Nothing keeps it from being deleted here.
        let down = SyncMarks(comparison, .download)
        #expect((0..<4).allSatisfy { down.canMark($0) })
    }

    @Test("Adds up what is new, replaced and deleted, and how many of the replaced are newer")
    func addsUp() {
        let comparison = Self.everyKind()
        var marks = SyncMarks(comparison, .upload)
        for id in comparison.differences.indices {
            marks.set(id, true)
        }
        #expect(marks.totals.new == .init(files: 1, folders: 0, bytes: 10))
        #expect(marks.totals.replaced == .init(files: 4, folders: 0, bytes: 20 + 10 + 10 + 10))
        #expect(marks.totals.deleted == .init(files: 2, folders: 0, bytes: 20))
        #expect(marks.totals.replacedNewer == 1)
        #expect(!marks.totals.isEmpty)
    }

    // Counts again what a set of marks adds up to, from each row.
    private static func recount(_ marks: SyncMarks, _ comparison: FolderComparison, _ direction: SyncDirection) -> SyncMarks.Totals {
        var totals = SyncMarks.Totals()
        let parents = Set(comparison.differences.map(\.parent))
        for difference in comparison.differences where marks[difference.id] == .on {
            if let folder = difference.folder, parents.contains(folder) {
                continue
            }
            let isFolder = difference.folder != nil
            let source = (direction == .upload ? difference.local : difference.remote)?.size ?? 0
            let destination = (direction == .upload ? difference.remote : difference.local)?.size ?? 0
            func add(_ count: inout SyncMarks.Count, _ bytes: UInt64) {
                count = .init(files: count.files + (isFolder ? 0 : 1), folders: count.folders + (isFolder ? 1 : 0), bytes: count.bytes.addingClamped(bytes))
            }
            switch difference.meaning(direction) {
            case .new: add(&totals.new, source)
            case .changed:
                add(&totals.replaced, source)
                totals.replacedNewer += difference.isNewerAtDestination(direction) ? 1 : 0
            case .extra: add(&totals.deleted, destination)
            case .notCompared: Issue.record("Marked what was not compared")
            }
        }
        return totals
    }

    @Test("Adds up the same after marking at random as when counted again, with sizes made up by a server too", arguments: SyncDirection.allCases)
    func keepsTotals(_ direction: SyncDirection) {
        var builder = ComparisonBuilder()
        for side in ["here", "there"] {
            let finding: FolderDifference.Finding = side == "here" ? .onlyLocal : .onlyRemote
            for folder in 0..<4 {
                builder.add("\(side)\(folder)/", finding)
                for file in 0..<5 {
                    let facts: ComparisonBuilder.Facts = (file == 0 ? .max : UInt64(file * 7), 5)
                    builder.add("\(side)\(folder)/\(file)", finding, here: facts, there: facts)
                }
                builder.add("\(side)\(folder)/empty/", finding)
                builder.add("\(side)\(folder)/link", .link, here: Self.old, there: Self.old, kind: .link)
            }
        }
        for file in 0..<10 {
            builder.add("changed\(file)", .size, here: (UInt64(file), UInt32(file)), there: (100, 5))
        }
        let comparison = builder.comparison
        var marks = SyncMarks(comparison, direction)
        #expect(marks.totals == Self.recount(marks, comparison, direction))
        var random = SystemRandomNumberGenerator()
        for _ in 0..<500 {
            let id = Int.random(in: comparison.differences.indices, using: &random)
            let on = Bool.random(using: &random)
            marks.set(id, on)
            #expect(marks.totals == Self.recount(marks, comparison, direction))
            #expect(!marks.canMark(id) || marks[id] == (on ? .on : .off))
        }
    }

    @Test("Marks everything a filter shows and nothing else, and tells the mark of all of it", arguments: SyncDirection.allCases)
    func marksAFilter(_ direction: SyncDirection) {
        var comparison = ComparisonBuilder()
        for (path, finding) in [
            ("changed", .size), ("content", .content), ("here/", .onlyLocal), ("here/a", .onlyLocal), ("here/link", .link), ("here2", .onlyLocal),
            ("link", .link), ("there/", .onlyRemote), ("there/a", .onlyRemote), ("there/in/", .onlyRemote), ("there2", .onlyRemote),
        ] as [(String, FolderDifference.Finding)] {
            let facts: ComparisonBuilder.Facts? = path.hasSuffix("/") ? nil : Self.old
            comparison.add(path, finding, here: finding == .onlyRemote ? nil : facts, there: finding == .onlyLocal ? nil : facts)
        }
        let result = comparison.comparison
        let (new, extra) = direction == .upload ? ("here", "there") : ("there", "here")
        for (filter, prefixes) in [
            (.all, ["changed", "content", "here", "there"]), (.new, [new]), (.changed, ["changed", "content"]), (.extra, [extra]), (.notCompared, []),
        ] as [(ComparisonFilter, [String])] {
            var marks = SyncMarks(result, direction)
            marks.set(.all, false)
            #expect(marks.totals.isEmpty && marks[filter] == .off && marks.canMark(filter) == !prefixes.isEmpty)
            marks.set(filter, true)
            let marked = result.differences.filter { marks[$0.id] != .off }.map { result.shownPath(of: $0) }.map { ($0.folders + [$0.name])[0] }
            #expect(Set(marked.map { $0.replacingOccurrences(of: "2", with: "") }) == Set(prefixes))
            #expect(marks[filter] == (prefixes.isEmpty ? .off : .on))
            #expect(marks[.all] == (filter == .all ? .on : prefixes.isEmpty ? .off : .mixed))
            #expect(marks.totals == Self.recount(marks, result, direction))
            marks.set(filter, false)
            #expect(marks.totals.isEmpty)
        }
        // Two files, whichever way: one of the two marked is neither all of them nor none.
        var marks = SyncMarks(result, direction)
        marks.set(.all, false)
        marks.set(0, true)
        #expect(marks[.changed] == .mixed && marks[.new] == .off)
    }

    @Test("The mark of everything marks what the direction starts with, and never in passing what would be deleted or is newer there", arguments: SyncDirection.allCases)
    func togglesEverything(_ direction: SyncDirection) {
        var builder = ComparisonBuilder()
        let (source, destination): (ComparisonBuilder.Facts?, ComparisonBuilder.Facts?) = ((1, 9), (2, 5))
        for (path, finding, from, to) in [
            ("added", direction == .upload ? .onlyLocal : .onlyRemote, source, nil),
            // Its name cannot be copied: it is neither marked nor waited for.
            ("bad\u{202E}", direction == .upload ? .onlyLocal : .onlyRemote, source, nil), ("changed", .size, source, destination),
            ("extra", direction == .upload ? .onlyRemote : .onlyLocal, nil, destination), ("newerthere", .size, destination, source),
        ] as [(String, FolderDifference.Finding, ComparisonBuilder.Facts?, ComparisonBuilder.Facts?)] {
            builder.add(path, finding, here: direction == .upload ? from : to, there: direction == .upload ? to : from)
        }
        let result = builder.comparison
        func marked(_ marks: SyncMarks) -> [String] {
            result.differences.filter { marks[$0.id] == .on }.map { result.shownPath(of: $0).name }
        }
        var marks = SyncMarks(result, direction)
        #expect(marked(marks) == ["added", "changed"] && marks.canToggle(.all))
        // All it marks is marked: the first press takes the marks away, and the next gives back those and no more.
        marks.toggle(.all)
        #expect(marked(marks).isEmpty && marks.canToggle(.all))
        marks.toggle(.all)
        #expect(marked(marks) == ["added", "changed"])
        // What the person marked stays when the rest is marked, and goes with it.
        marks.set(0, false)
        marks.set(3, true)
        marks.toggle(.all)
        #expect(marked(marks) == ["added", "changed", "extra"])
        marks.toggle(.all)
        #expect(marks.totals.isEmpty)
        // The filter of a kind marks all of it: that is what the person is looking at.
        marks.toggle(.extra)
        #expect(marked(marks) == ["extra"])
        marks.toggle(.extra)
        marks.toggle(.changed)
        #expect(marked(marks) == ["changed", "newerthere"])
        marks.toggle(.changed)
        #expect(marks.totals.isEmpty && !marks.canToggle(.notCompared))
        #expect(marks.totals == Self.recount(marks, result, direction))
    }

    @Test("Says how much of a folder is marked only when it is a part")
    func saysThePart() {
        var builder = ComparisonBuilder()
        for path in ["new/", "new/a", "new/in/", "new/in/b", "new/in/c"] {
            builder.add(path, .onlyLocal, here: path.hasSuffix("/") ? nil : Self.old)
        }
        var marks = SyncMarks(builder.comparison, .upload)
        #expect(marks.part(of: 0) == nil)
        marks.set(3, false)
        #expect(marks.part(of: 0).map { [$0.marked, $0.of] } == [2, 3])
        #expect(marks.part(of: 2).map { [$0.marked, $0.of] } == [1, 2])
        #expect(marks.part(of: 1) == nil && marks.part(of: 3) == nil)
        marks.set(0, false)
        #expect(marks.part(of: 0) == nil)

        // With something inside that cannot be marked, all that can be is still a part.
        builder.add("old/", .onlyRemote)
        builder.add("old/a", .onlyRemote, there: Self.old)
        builder.add("old/link", .link, there: Self.old, kind: .link)
        marks = SyncMarks(builder.comparison, .upload)
        let folder = builder.comparison.differences.first { $0.name == "old" }!.id
        #expect(marks.part(of: folder) == nil)
        marks.set(folder, true)
        #expect(marks[folder] == .on && marks.part(of: folder).map { [$0.marked, $0.of] } == [1, 2])
        #expect(marks.part(of: -1) == nil && marks.part(of: 1_000) == nil)
    }

    @Test("The mark of everything does nothing when all there is would be deleted, until something is marked")
    func togglesNothingToCopy() {
        var builder = ComparisonBuilder()
        builder.add("extra", .onlyRemote, here: nil, there: Self.old)
        var marks = SyncMarks(builder.comparison, .upload)
        #expect(!marks.canToggle(.all) && marks.canMark(.all))
        marks.toggle(.all)
        #expect(marks.totals.isEmpty)
        marks.toggle(.extra)
        #expect(marks.canToggle(.all) && marks[.all] == .on)
        marks.toggle(.all)
        #expect(marks.totals.isEmpty)
    }

    @Test("After carrying out, leaves without a mark what was left so, also if it is another one or inside a folder that was made", arguments: SyncDirection.allCases)
    func leavesOut(_ direction: SyncDirection) {
        let isUpload = direction == .upload
        let only: FolderDifference.Finding = isUpload ? .onlyLocal : .onlyRemote
        func add(_ builder: inout ComparisonBuilder, _ path: String, _ facts: ComparisonBuilder.Facts? = nil) {
            builder.add(path, only, here: isUpload ? facts : nil, there: isUpload ? nil : facts)
        }
        var before = ComparisonBuilder()
        for path in ["a", "b", "c", "d/", "d/a", "d/in/", "d/in/b", "e/", "f/", "f/a"] {
            add(&before, path, path.hasSuffix("/") ? nil : Self.old)
        }
        var marks = SyncMarks(before.comparison, direction)
        #expect(marks.totals.new == .init(files: 6, folders: 1, bytes: 6 * Self.old.size!))
        marks.set(.all, false)
        marks.set(before.comparison.differences.first { $0.name == "a" && $0.parent == 0 }!.id, true)

        // `d` and `d/in` were made, and `f` was not; `b` is another one, and `g` is new.
        var after = ComparisonBuilder()
        for path in ["a", "b", "c", "d/a", "d/in/b", "e/", "f/", "f/a", "g"] {
            add(&after, path, path.hasSuffix("/") ? nil : path == "b" ? (Self.old.size! + 1, Self.old.date) : Self.old)
        }
        let now = SyncMarks(after.comparison, afterCarryingOut: marks)
        let marked = now.markedLeaves.map { after.comparison.differences[$0] }
        #expect(marked.map(\.name) == ["a", "g"] && marked.allSatisfy { $0.parent == 0 })
        // To read the contents, what was not marked is not, and nothing new is.
        let kept = SyncMarks(after.comparison, keeping: marks)
        #expect(kept.markedLeaves == [0] && kept.direction == direction)
    }

    @Test("Marks all of some rows when any of what can be marked is not, and takes the marks away when all of it is")
    func togglesRows() {
        var builder = ComparisonBuilder()
        builder.add("a", .onlyLocal, here: Self.old)
        builder.add("d/", .onlyLocal)
        builder.add("d/x", .onlyLocal, here: Self.old)
        builder.add("d/y", .onlyLocal, here: Self.old)
        builder.add("link", .link, here: Self.old, there: Self.old, kind: .link)
        builder.add("z", .onlyRemote, there: Self.old)
        var marks = SyncMarks(builder.comparison, .upload)
        func now() -> [SyncMarks.Mark] { builder.comparison.differences.map { marks[$0.id] } }
        marks.toggle([0, 4, 5])
        #expect(now() == [.on, .on, .on, .on, .off, .on])
        // What cannot be marked does not count.
        marks.toggle([0, 4])
        #expect(now() == [.off, .on, .on, .on, .off, .on])
        marks.toggle([2])
        #expect(now() == [.off, .mixed, .off, .on, .off, .on])
        marks.toggle([1])
        #expect(now() == [.off, .on, .on, .on, .off, .on])
        marks.toggle([1])
        #expect(now() == [.off, .off, .off, .off, .off, .on])
        let before = marks
        marks.toggle([])
        marks.toggle([4, 1_000])
        #expect(marks == before)
    }

    @Test("Marks a folder of a hundred thousand files, a thousand times one inside it, without going through all of them each time")
    func marksManyFiles() {
        var builder = ComparisonBuilder()
        builder.add("new/", .onlyLocal)
        for file in 0..<100_000 {
            builder.add("new/\(file)", .onlyLocal, here: (1, 1))
        }
        var marks = SyncMarks(builder.comparison, .upload)
        let clock = ContinuousClock()
        let took = clock.measure {
            marks.set(0, false)
            marks.set(0, true)
            for file in 1...20_000 {
                marks.set(file, false)
                _ = marks.totals
                _ = marks[0]
            }
        }
        #expect(marks[0] == .mixed)
        #expect(marks.totals.new.files == 80_000)
        #expect(took < .seconds(20))
    }
}

extension FolderDifference {
    fileprivate var name: String {
        String(decoding: (local ?? remote)!.name.bytes, as: UTF8.self)
    }
}
