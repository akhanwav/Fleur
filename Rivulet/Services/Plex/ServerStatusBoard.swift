// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

//
//  ServerStatusBoard.swift
//  Rivulet
//
//  What Settings → Servers shows for each Plex server: online, offline or
//  checking, and when it was last checked. Display only: it records the
//  results of the checks that already run (`MainServerHealth` for the main
//  server, `OtherServersAvailabilityChecker`'s connection race for the rest)
//  and never starts one.
//

import UIKit

@MainActor
final class ServerStatusBoard {
    static let shared = ServerStatusBoard()

    init() {}

    enum State: Equatable { case checking, online, offline }

    struct Entry: Equatable {
        var state: State
        var checkedAt: Date?
    }

    private var entries: [String: Entry] = [:]

    /// A check of these servers has started; each keeps its last result's time.
    func markChecking(_ machineIds: [String]) {
        for id in machineIds where entries[id]?.state != .online && entries[id]?.state != .offline {
            entries[id] = Entry(state: .checking, checkedAt: entries[id]?.checkedAt)
        }
    }

    func record(_ machineId: String, online: Bool, at date: Date = Date()) {
        entries[machineId] = Entry(state: online ? .online : .offline, checkedAt: date)
    }

    /// The main server's status comes from its health check, the others' from
    /// the last connection race. Unknown is checking.
    func entry(for machineId: String, isMain: Bool) -> Entry {
        if isMain {
            let health = MainServerHealth.shared
            guard let checked = health.lastCheckedAt else { return Entry(state: .checking, checkedAt: nil) }
            return Entry(state: health.isOffline ? .offline : .online, checkedAt: checked)
        }
        return entries[machineId] ?? Entry(state: .checking, checkedAt: nil)
    }

    // MARK: Display

    static func color(for state: State) -> UIColor {
        switch state {
        case .online: return .systemGreen
        case .offline: return .systemRed
        case .checking: return .systemGray
        }
    }

    /// "Online · 12 s ago", "Offline · 3 min ago", "Checking": short, so a long
    /// server name keeps its room.
    static func text(for entry: Entry, now: Date = Date()) -> String {
        let word: String
        switch entry.state {
        case .online: word = "Online"
        case .offline: word = "Offline"
        case .checking: word = "Checking"
        }
        guard let checked = entry.checkedAt else { return word }
        return "\(word) · \(ago(checked, now: now))"
    }

    static func ago(_ date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 5 { return "just now" }
        if seconds < 60 { return "\(seconds) s ago" }
        if seconds < 3600 { return "\(seconds / 60) min ago" }
        return "at " + date.formatted(date: .omitted, time: .shortened)
    }
}
