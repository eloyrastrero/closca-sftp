// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import Observation

/// A comparison of the folders of the two panes, from when it is asked for until its sheet is closed.
///
/// What the person chose stays here while a question of `ssh` or an alert takes the place of the sheet.
@MainActor
@Observable
final class ShownComparison {
    let id: Int
    let model: ComparisonModel

    /// The server, by the name of its row.
    let server: String?
    /// What the habits of comparing with it are kept by.
    let habitsKey: String?

    /// The differences the person asked to see.
    var scope = ComparisonScope.all

    /// Whether the person asked for what is left after carrying something out.
    var showsRest = false

    /// How many times the person compared.
    private(set) var runs = 0

    /// The question over the sheet before what is marked is carried out.
    @ObservationIgnored let question = SyncAlert()

    init(id: Int, model: ComparisonModel, server: String?, habitsKey: String?) {
        self.id = id
        self.model = model
        self.server = server
        self.habitsKey = habitsKey
    }

    /// Compares the first time the sheet appears; when it comes back after an alert, it leaves what there is.
    func start() {
        if runs == 0 {
            compare()
        }
    }

    /// Compares from the beginning.
    func compare() {
        runs += 1
        model.compare()
    }

    /// Compares again without the names of a list.
    func compare(leavingOut exclusions: ExclusionList) {
        runs += 1
        model.compare(leavingOut: exclusions)
    }

    /// Carries out what was marked; once done, that is what shows, and not what is left.
    func synchronize(_ marks: SyncMarks) {
        showsRest = false
        scope = .all
        model.synchronize(marks)
    }
}
