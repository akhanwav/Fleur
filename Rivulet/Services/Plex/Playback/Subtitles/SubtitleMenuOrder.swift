// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

import Foundation

/// The order of every subtitle list (the player's bar menu, Quick Adjust,
/// the detail page's picker), so all three read the same:
/// 1. the selected subtitle (or Off);
/// 2. Search Subtitles, then the files searches downloaded, English first;
/// 3. the other English tracks (SDH and forced too), Off, other languages.
/// Each group keeps the tracks' own order; empty groups are dropped, and
/// every list draws a line between groups.
enum SubtitleMenuOrder {

    enum Entry<Track> {
        case off
        case search
        case track(Track)
    }

    static func groups<Track>(
        _ tracks: [Track],
        offSelected: Bool,
        showsSearch: Bool,
        isSelected: (Track) -> Bool,
        isDownloaded: (Track) -> Bool,
        language: (Track) -> String?
    ) -> [[Entry<Track>]] {
        let selected = offSelected ? nil : tracks.first(where: isSelected)
        let rest = tracks.filter { !(selected != nil && isSelected($0)) }
        let downloads = rest.filter(isDownloaded)
        let shipped = rest.filter { !isDownloaded($0) }
        func english(_ track: Track) -> Bool { isEnglish(language(track)) }

        var top: [Entry<Track>] = []
        if offSelected { top = [.off] } else if let selected { top = [.track(selected)] }
        let searchGroup = (showsSearch ? [Entry<Track>.search] : [])
            + (downloads.filter { english($0) } + downloads.filter { !english($0) }).map { .track($0) }
        let others = shipped.filter { english($0) }.map { Entry<Track>.track($0) }
            + (offSelected ? [] : [.off])
            + shipped.filter { !english($0) }.map { .track($0) }
        return [top, searchGroup, others].filter { !$0.isEmpty }
    }

    /// "en", "eng", "English", "en-US".
    static func isEnglish(_ code: String?) -> Bool {
        TrackLanguage.normalize(code) == TrackLanguage.english || code?.lowercased().hasPrefix("en-") == true
    }
}
