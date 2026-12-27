// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

import XCTest
@testable import Rivulet

/// One order for every subtitle list: selected, search and downloads, then
/// English, Off and the other languages.
final class SubtitleMenuOrderTests: XCTestCase {

    private struct T {
        let name: String
        let language: String
        var downloaded = false
    }

    private let tracks = [
        T(name: "fr", language: "fra"),
        T(name: "en", language: "eng"),
        T(name: "es-dl", language: "spa", downloaded: true),
        T(name: "en-sdh", language: "en"),
        T(name: "en-dl", language: "eng", downloaded: true),
        T(name: "de", language: "deu"),
    ]

    private func names(_ groups: [[SubtitleMenuOrder.Entry<T>]]) -> [[String]] {
        groups.map { group in
            group.map { entry in
                switch entry {
                case .off: return "Off"
                case .search: return "Search"
                case .track(let track): return track.name
                }
            }
        }
    }

    private func order(selected: String?, search: Bool = true) -> [[String]] {
        names(SubtitleMenuOrder.groups(
            tracks, offSelected: selected == nil, showsSearch: search,
            isSelected: { $0.name == selected }, isDownloaded: \.downloaded, language: \.language))
    }

    func test_selectedTrack_thenSearchAndDownloads_thenEnglishOffAndTheRest() {
        XCTAssertEqual(order(selected: "de"), [
            ["de"],
            ["Search", "en-dl", "es-dl"],
            ["en", "en-sdh", "Off", "fr"],
        ])
    }

    func test_offSelected_isOnTopAndNotRepeated() {
        XCTAssertEqual(order(selected: nil), [
            ["Off"],
            ["Search", "en-dl", "es-dl"],
            ["en", "en-sdh", "fr", "de"],
        ])
    }

    func test_selectedDownload_leavesItsGroup_andNoSearchDropsNothingElse() {
        XCTAssertEqual(order(selected: "en-dl", search: false), [
            ["en-dl"],
            ["es-dl"],
            ["en", "en-sdh", "Off", "fr", "de"],
        ])
    }

    func test_englishSpellings() {
        for code in ["en", "eng", "English", "en-US"] { XCTAssertTrue(SubtitleMenuOrder.isEnglish(code), code) }
        for code in ["fra", "", nil] { XCTAssertFalse(SubtitleMenuOrder.isEnglish(code)) }
    }
}
