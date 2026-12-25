// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

import XCTest
@testable import Rivulet

/// The once-per-outage gate behind the offline popup. A flapping connection
/// must not stack popups, playback holds the popup back, and a second outage
/// later in the session must still be announced.
final class ConnectionAlertGateTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    func test_connected_neverPresents() {
        var gate = ConnectionAlertGate()
        XCTAssertFalse(gate.shouldPresent(isConnected: true, now: at(0)))
        XCTAssertFalse(gate.shouldPresent(isConnected: true, now: at(1)))
    }

    func test_firstOffline_presentsOnce() {
        var gate = ConnectionAlertGate()
        XCTAssertTrue(gate.shouldPresent(isConnected: false, now: at(0)))
        XCTAssertFalse(gate.shouldPresent(isConnected: false, now: at(60)), "repeat offline checks must not stack popups")
        XCTAssertFalse(gate.shouldPresent(isConnected: false, now: at(600)))
    }

    /// The reported bug: the health check answered for a moment every minute
    /// or two of one outage, and each blip announced the outage again.
    func test_briefBlipsDuringOneOutage_doNotReannounce() {
        var gate = ConnectionAlertGate()
        XCTAssertTrue(gate.shouldPresent(isConnected: false, now: at(0)))
        var t: TimeInterval = 0
        for _ in 0..<10 {
            t += 70
            gate.observe(isConnected: true, now: at(t))          // a probe answers
            t += 20
            XCTAssertFalse(gate.shouldPresent(isConnected: false, now: at(t)), "still the same outage at \(t)s")
        }
    }

    func test_backOnlineLongEnough_rearmsForTheNextOutage() {
        var gate = ConnectionAlertGate()
        XCTAssertTrue(gate.shouldPresent(isConnected: false, now: at(0)))
        XCTAssertFalse(gate.shouldPresent(isConnected: true, now: at(10)), "recovery itself is not an announcement")
        XCTAssertTrue(gate.shouldPresent(isConnected: false, now: at(10 + ConnectionAlertGate.rearmAfter + 1)),
                      "a second outage after a real recovery is a new outage")
    }

    func test_outageDuringPlayback_waitsAndShowsOnceAfter() {
        var gate = ConnectionAlertGate()
        XCTAssertFalse(gate.shouldPresent(isConnected: false, canPresent: false, now: at(0)), "never over a player")
        XCTAssertFalse(gate.shouldPresent(isConnected: false, canPresent: false, now: at(30)))
        XCTAssertTrue(gate.shouldPresent(isConnected: false, canPresent: true, now: at(60)), "back on the menus")
        XCTAssertFalse(gate.shouldPresent(isConnected: false, canPresent: true, now: at(90)))
    }

    func test_outageThatEndsDuringPlayback_isNeverShown() {
        var gate = ConnectionAlertGate()
        XCTAssertFalse(gate.shouldPresent(isConnected: false, canPresent: false, now: at(0)))
        XCTAssertFalse(gate.shouldPresent(isConnected: true, canPresent: true, now: at(60)))
    }
}

@MainActor
final class ServerStatusBoardTests: XCTestCase {
    func test_recordsChecksAndDescribesThem() {
        let board = ServerStatusBoard()
        let now = Date()
        XCTAssertEqual(board.entry(for: "a", isMain: false).state, .checking)
        board.markChecking(["a"])
        XCTAssertEqual(ServerStatusBoard.text(for: board.entry(for: "a", isMain: false)), "Checking")
        board.record("a", online: false, at: now.addingTimeInterval(-125))
        XCTAssertEqual(ServerStatusBoard.text(for: board.entry(for: "a", isMain: false), now: now),
                       "Offline · 2 min ago")
        board.markChecking(["a"])
        XCTAssertEqual(board.entry(for: "a", isMain: false).state, .offline, "a recheck keeps the last result")
        board.record("a", online: true, at: now.addingTimeInterval(-12))
        XCTAssertEqual(ServerStatusBoard.text(for: board.entry(for: "a", isMain: false), now: now),
                       "Online · 12 s ago")
        XCTAssertEqual(ServerStatusBoard.color(for: .online), .systemGreen)
        XCTAssertEqual(ServerStatusBoard.color(for: .offline), .systemRed)
        XCTAssertEqual(ServerStatusBoard.color(for: .checking), .systemGray)
    }
}
