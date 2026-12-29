// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// The longest a test waits for what has to happen, in seconds: only so that it fails instead of hanging, never to tell slow from quick.
let patience: TimeInterval = 120

/// The longest something a test holds back stays held when nobody lets it go, in seconds: more than any wait for what happens meanwhile.
let holdLimit: TimeInterval = 2 * patience
