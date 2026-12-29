// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Observation

/// Keeps every value something observed left behind, however quickly it changes, which looking at it now and then would miss.
@MainActor
final class ObservedChanges<Value> {
    /// The values there were just before each change, in order.
    private(set) var left: [Value] = []

    private let read: @MainActor () -> Value

    /// Watches what `read` looks at, from now on.
    init(_ read: @escaping @MainActor () -> Value) {
        self.read = read
        watch()
    }

    // Watches again from inside the change, so that none goes by meanwhile.
    private func watch() {
        withObservationTracking {
            _ = read()
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else {
                    return
                }
                self.left.append(self.read())
                self.watch()
            }
        }
    }
}
