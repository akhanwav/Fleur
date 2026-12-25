// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

//
//  ConnectionAlert.swift
//  Rivulet
//
//  How the app says "the server is gone". Cached content keeps rendering and
//  we tell the user once, with the app's standard popup card.
//
//  This replaces `ConnectionErrorBannerView`, which reserved 120pt of
//  `contentInset.top` on the home. The connection check resolves a second or
//  two after content renders, so every row jumped down 120pt mid-session, and
//  its Retry button was a focusable island floating outside the collection
//  view. A modal costs the layout nothing.
//
//  Two entry points:
//  - `presentOnceIfOffline` — unprompted, once per outage.
//  - `allowPlayback` — gates the one thing that genuinely cannot work from
//    cache. Browsing cached metadata is fine and is deliberately not gated.
//

import UIKit

/// Once-per-outage gate for the unprompted popup. A pure value type so the
/// state machine is testable without a device.
///
/// An outage ends only once the server has stayed reachable for `rearmAfter`.
/// While it is down the health check probes every 10 s, and a probe or a
/// reconnect that answers for a moment used to re-arm the gate, so the same
/// outage was announced again every minute or two.
struct ConnectionAlertGate {

    /// How long the server must stay reachable before the next drop counts
    /// as a new outage.
    static let rearmAfter: TimeInterval = 180

    private(set) var hasShown = false
    /// When the server was last seen to come back, nil while it is down.
    private var onlineSince: Date?

    /// Records what the connection is doing, with or without a popup to show.
    mutating func observe(isConnected: Bool, now: Date = Date()) {
        if isConnected {
            if onlineSince == nil { onlineSince = now }
            if hasShown, let since = onlineSince, now.timeIntervalSince(since) >= Self.rearmAfter {
                hasShown = false
            }
        } else {
            // Up long enough before this drop: a new outage.
            if hasShown, let since = onlineSince, now.timeIntervalSince(since) >= Self.rearmAfter {
                hasShown = false
            }
            onlineSince = nil
        }
    }

    /// True the first time we go offline, then false while this outage lasts.
    /// `canPresent` false (a video playing) leaves the outage unannounced, so
    /// the next call that can present does.
    mutating func shouldPresent(isConnected: Bool, canPresent: Bool = true, now: Date = Date()) -> Bool {
        observe(isConnected: isConnected, now: now)
        guard !isConnected, !hasShown, canPresent else { return false }
        hasShown = true
        return true
    }
}

/// A screen that plays video. The offline popup never covers one: it waits
/// until the player closes.
protocol PlaybackScreen: UIViewController {}

@MainActor
enum ConnectionAlert {

    private static var gate = ConnectionAlertGate()
    private static var observers: [NSObjectProtocol] = []
    /// The page that asked while a video was playing, asked again when it closes.
    private weak static var waitingPresenter: UIViewController?
    private static var waitTimer: Timer?

    /// Feeds every connection change to the gate, so a recovery is seen even
    /// when no page asks for the popup. Idempotent.
    static func startObserving() {
        guard observers.isEmpty else { return }
        observers.append(NotificationCenter.default.addObserver(
            forName: MainServerHealth.didChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { gate.observe(isConnected: isMainServerReachable) }
        })
        gate.observe(isConnected: isMainServerReachable)
    }

    /// Unprompted popup for a connection that just dropped. No-op while
    /// connected, while signed out (`HomeStateView.notConnected` covers that
    /// case with its own full-screen prompt), or once this outage has already
    /// been announced. While a video plays it waits, and shows once the
    /// player has closed if the server is still offline.
    static func presentOnceIfOffline(from presenter: UIViewController) {
        startObserving()
        let auth = PlexAuthManager.shared
        guard auth.hasCredentials else { return }
        let playing = isPlaybackOnScreen(above: presenter)
        guard gate.shouldPresent(isConnected: isMainServerReachable, canPresent: !playing) else {
            if playing, !isMainServerReachable { waitForPlaybackToEnd(presenter) }
            return
        }
        stopWaiting()
        present(from: presenter, retry: nil)
    }

    /// Whether a player is on screen over (or as) `presenter`.
    static func isPlaybackOnScreen(above presenter: UIViewController) -> Bool {
        var current: UIViewController? = presenter.view.window?.rootViewController ?? presenter
        while let vc = current {
            if vc is PlaybackScreen { return true }
            current = vc.presentedViewController
        }
        return false
    }

    /// Checks every two seconds until the player has closed, then asks once.
    private static func waitForPlaybackToEnd(_ presenter: UIViewController) {
        waitingPresenter = presenter
        guard waitTimer == nil else { return }
        waitTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let presenter = waitingPresenter, !isMainServerReachable else {
                    stopWaiting()
                    return
                }
                guard !isPlaybackOnScreen(above: presenter) else { return }
                stopWaiting()
                // Back on the menus, and only if a page is there to show it on.
                guard presenter.view.window != nil else { return }
                presentOnceIfOffline(from: presenter)
            }
        }
    }

    private static func stopWaiting() {
        waitTimer?.invalidate()
        waitTimer = nil
        waitingPresenter = nil
    }

    /// The offline card on demand (a card for a title on the server that is down).
    static func presentOffline(from presenter: UIViewController) {
        present(from: presenter, retry: nil)
    }

    /// The main server answers: its launch check passed and it has not gone
    /// quiet since (`MainServerHealth`).
    static var isMainServerReachable: Bool {
        PlexAuthManager.shared.isConnected && !MainServerHealth.shared.isOffline
    }

    /// "Sesama is offline. Try Search or Watchlist.": the other servers and
    /// the account's own lists still work while the main one is down.
    static var offlineMessage: String {
        "\(serverName) is offline. Try Search or Watchlist."
    }

    static var serverName: String {
        PlexAuthManager.shared.mainServerName ?? PlexAuthManager.shared.savedServerName ?? "Your Plex server"
    }

    /// Gate for anything that needs a live server. Returns true when the
    /// caller may proceed; when offline it shows the popup and returns false.
    /// A Retry that reconnects runs `retry`, so the user doesn't have to find
    /// the item and press Play a second time.
    static func allowPlayback(from presenter: UIViewController,
                              retry: (() -> Void)? = nil) -> Bool {
        guard !isMainServerReachable else { return true }
        present(from: presenter, retry: retry)
        return false
    }

    private static func present(from presenter: UIViewController, retry: (() -> Void)?) {
        let host = presenter.topmostPresented
        // Never stack two of these — a flap and a double Play press both get here.
        guard !(host is ConfirmationPopupViewController) else { return }

        let popup = ConfirmationPopupViewController(
            title: "\(serverName) Is Offline",
            message: offlineMessage + " Recently loaded content is still here to browse.",
            confirmTitle: "Retry",
            cancelTitle: "OK",
            onConfirm: { retryConnection(from: presenter, then: retry) }
        )
        host.present(popup, animated: true)
    }

    /// `onConfirm` fires from the popup's dismiss completion, so the card is
    /// already gone by the time we get here and re-presenting on a failed
    /// retry is safe.
    private static func retryConnection(from presenter: UIViewController,
                                        then retry: (() -> Void)?) {
        Task { @MainActor in
            await PlexAuthManager.shared.verifyAndFixConnection()
            MainServerHealth.shared.probeSoon()
            try? await Task.sleep(for: .seconds(MainServerHealth.probeTimeout + 0.5))
            guard isMainServerReachable else {
                present(from: presenter, retry: retry)
                return
            }
            NotificationCenter.default.post(name: .plexDataNeedsRefresh, object: nil)
            retry?()
        }
    }
}

extension UIViewController {
    /// The controller actually on screen above this one. Presenting onto a
    /// covered controller silently does nothing.
    var topmostPresented: UIViewController {
        var top = self
        while let presented = top.presentedViewController { top = presented }
        return top
    }
}
