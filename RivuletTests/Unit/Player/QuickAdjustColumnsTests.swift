// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

import XCTest
import UIKit
@testable import Rivulet

/// Quick Adjust's two columns: moves, editing, Back, and Quality's single apply.
@MainActor
final class QuickAdjustNavigatorTests: XCTestCase {

    private typealias Nav = QuickAdjustNavigator
    private typealias P = QuickAdjustNavigator.Position

    /// Subtitles' shape: four tracks and Get More… on the left (the third
    /// track selected), seven settings on the right.
    private func subtitlesNavigator() -> Nav {
        Nav(columns: [Array(repeating: .choice, count: 5), Array(repeating: .setting, count: 7)],
            initialRows: [0: 2])
    }

    func test_firstEntry_landsOnTheSelectedTrack() {
        var nav = subtitlesNavigator()
        XCTAssertEqual(nav.enter(), P(column: 0, row: 2))
    }

    func test_rightThenLeft_returnsToTheLastRowInEachColumn() {
        var nav = subtitlesNavigator()
        _ = nav.enter()
        XCTAssertEqual(nav.move(.down), .moved(P(column: 0, row: 3)))
        XCTAssertEqual(nav.move(.right), .moved(P(column: 1, row: 0)))
        XCTAssertEqual(nav.move(.down), .moved(P(column: 1, row: 1)))
        XCTAssertEqual(nav.move(.left), .moved(P(column: 0, row: 3)), "the last focused track, not the selected one")
        XCTAssertEqual(nav.move(.right), .moved(P(column: 1, row: 1)))
    }

    func test_edges_stopOrLeaveUpward() {
        var nav = subtitlesNavigator()
        _ = nav.enter()
        XCTAssertEqual(nav.move(.left), .none, "nothing left of the first column")
        _ = nav.move(.right)
        XCTAssertEqual(nav.move(.right), .none, "nothing right of the last column")
        XCTAssertEqual(nav.move(.up), .exitUp, "Up from a column's first row goes to the tab bar")
        for _ in 0..<6 { _ = nav.move(.down) }
        XCTAssertEqual(nav.move(.down), .none, "Down stops at the last row")
    }

    func test_reentryAfterTheTabBar_returnsToTheLastRow() {
        var nav = subtitlesNavigator()
        _ = nav.enter()
        _ = nav.move(.right)
        XCTAssertEqual(nav.move(.up), .exitUp)
        XCTAssertEqual(nav.enter(), P(column: 1, row: 0))
    }

    func test_textOnlyColumn_isSkipped() {
        // Video: DETAILS is read-only text, OPTIONS holds Zoom and Quality.
        var nav = Nav(columns: [[.text, .text], [.setting, .setting]])
        XCTAssertEqual(nav.enter(), P(column: 1, row: 0))
        XCTAssertEqual(nav.move(.left), .none)
    }

    func test_selectOnASetting_editsAndLeftRightStep() {
        var nav = subtitlesNavigator()
        _ = nav.enter()
        _ = nav.move(.right)
        XCTAssertEqual(nav.select(), .beganEditing)
        XCTAssertTrue(nav.isEditing)
        XCTAssertEqual(nav.move(.right), .step(1))
        XCTAssertEqual(nav.move(.left), .step(-1))
        XCTAssertEqual(nav.move(.up), .none, "Up cannot leave a row being edited")
        XCTAssertEqual(nav.move(.down), .none)
        XCTAssertEqual(nav.focus, P(column: 1, row: 0))
        XCTAssertEqual(nav.select(), .endedEditing)
        XCTAssertFalse(nav.isEditing)
        XCTAssertEqual(nav.move(.left), .moved(P(column: 0, row: 2)), "Left moves columns again")
    }

    func test_twoValueSetting_switchesOnSelectWithoutEditing() {
        var nav = Nav(columns: [[.flip, .setting]])
        _ = nav.enter()
        XCTAssertEqual(nav.select(), .step(1))
        XCTAssertFalse(nav.isEditing)
        XCTAssertEqual(nav.move(.down), .moved(P(column: 0, row: 1)), "no edit mode to leave")
    }

    func test_selectOnATrack_activatesWithoutEditing() {
        var nav = subtitlesNavigator()
        _ = nav.enter()
        XCTAssertEqual(nav.select(), .activate(P(column: 0, row: 2)))
        XCTAssertFalse(nav.isEditing)
    }

    func test_back_finishesAnEditFirst() {
        var nav = subtitlesNavigator()
        _ = nav.enter()
        _ = nav.move(.right)
        _ = nav.select()
        XCTAssertTrue(nav.menu(), "Back while editing is used, so the panel stays")
        XCTAssertFalse(nav.isEditing)
        XCTAssertFalse(nav.menu(), "Back with nothing being edited lets the panel close")
    }
}

@MainActor
final class PendingChoiceTests: XCTestCase {

    func test_steppingAppliesNothingUntilCommit() {
        let choice = PendingChoice(choices: ["Original", "Auto", "1080p", "720p"], current: "Original")
        choice.begin(current: "Original")
        choice.step(by: 1)
        choice.step(by: 1)
        XCTAssertEqual(choice.preview, "1080p")
        XCTAssertEqual(choice.commit(), "1080p")
        XCTAssertNil(choice.commit(), "a second commit with no change applies nothing")
    }

    func test_endingWhereItStarted_appliesNothing() {
        let choice = PendingChoice(choices: ["Original", "Auto", "1080p"], current: "Auto")
        choice.begin(current: "Auto")
        choice.step(by: 1)
        choice.step(by: -1)
        XCTAssertNil(choice.commit())
    }

    func test_steppingWraps() {
        let choice = PendingChoice(choices: ["A", "B", "C"], current: "A")
        choice.step(by: -1)
        XCTAssertEqual(choice.preview, "C")
    }
}

/// The views: editing through a row's input, Back, and Quality applied once.
@MainActor
final class QuickAdjustColumnsViewTests: XCTestCase {

    private func qualityView(applied: @escaping (String) -> Void) -> QuickAdjustColumnsView {
        var current = "Original"
        let choice = PendingChoice(choices: ["Original", "Auto", "1080p", "720p"], current: current)
        return QuickAdjustColumnsView(columns: [
            [QuickAdjustSection(header: "Details", items: [.text("4K • Dolby Vision"), .text("Direct Play")])],
            [QuickAdjustSection(header: "Options", items: [
                .setting(QuickAdjustSetting(title: "Zoom", value: { "Fit" }, onStep: { _ in })),
                .setting(QuickAdjustSetting(
                    title: "Quality", value: { choice.preview }, onStep: { choice.step(by: $0) },
                    onBeginEditing: { choice.begin(current: current) },
                    onEndEditing: {
                        if let next = choice.commit() {
                            current = next
                            applied(next)
                        }
                    })),
            ])],
        ])
    }

    private let quality = QuickAdjustNavigator.Position(column: 1, row: 1)

    func test_quality_appliesOnceWhenTheEditEnds() {
        var applies: [String] = []
        let view = qualityView { applies.append($0) }
        view.handle(.select, at: quality)
        for _ in 0..<3 { view.handle(.direction(.right, held: false), at: quality) }
        XCTAssertEqual(applies, [], "stepping only previews")
        view.handle(.select, at: quality)
        XCTAssertEqual(applies, ["720p"])
    }

    func test_quality_backAppliesTooAndKeepsThePanel() {
        var applies: [String] = []
        let view = qualityView { applies.append($0) }
        view.handle(.select, at: quality)
        view.handle(.direction(.right, held: false), at: quality)
        XCTAssertTrue(view.handleMenuPress(), "Back ends the edit; the panel stays")
        XCTAssertEqual(applies, ["Auto"])
        XCTAssertFalse(view.handleMenuPress(), "the next Back closes the panel")
    }

    func test_quality_unchangedAppliesNothing() {
        var applies: [String] = []
        let view = qualityView { applies.append($0) }
        view.handle(.select, at: quality)
        view.handle(.direction(.right, held: false), at: quality)
        view.handle(.direction(.left, held: false), at: quality)
        view.handle(.select, at: quality)
        XCTAssertEqual(applies, [])
    }

    func test_liveSetting_stepsWhileEditing() {
        var steps: [Int] = []
        let view = QuickAdjustColumnsView(columns: [[QuickAdjustSection(header: "Appearance", items: [
            .setting(QuickAdjustSetting(title: "Size", value: { "100%" }, onStep: { steps.append($0) })),
        ])]])
        let size = QuickAdjustNavigator.Position(column: 0, row: 0)
        view.handle(.direction(.right, held: false), at: size)
        XCTAssertEqual(steps, [], "Right before editing does not change the value")
        view.handle(.select, at: size)
        view.handle(.direction(.right, held: false), at: size)
        view.handle(.direction(.left, held: false), at: size)
        XCTAssertEqual(steps, [1, -1])
    }

    func test_back_returnsToTheTabBarBeforeClosing() {
        let panel = PlayerTopPanelView(contentByTab: [
            .video: qualityView { _ in },
            .audio: UIView(),
            .subtitles: UIView(),
        ])
        panel.enterContent()
        XCTAssertTrue(panel.handleMenuPress(), "Back in a tab's rows goes to the tab bar")
        XCTAssertFalse(panel.isInContent)
        XCTAssertFalse(panel.handleMenuPress(), "Back on the tab bar closes the panel")
    }

    func test_selectedTrack_comesFirstAboveALine() {
        let items: [QuickAdjustItem] = ["None", "English", "French"].map { title in
            .track(title: title, detail: nil, isSelected: title == "French", onSelect: {})
        }
        let ordered = PlayerContainerViewController.selectedFirst(items)
        XCTAssertEqual(ordered.count, 4)
        XCTAssertTrue(ordered[0].isSelectedTrack)
        if case .separator = ordered[1] {} else { XCTFail("a line under the selected track") }
        XCTAssertEqual(ordered.map(\.navigationKind), [.choice, .text, .choice, .choice])
    }

    func test_twoValueSetting_selectFlipsLive() {
        var steps: [Int] = []
        let view = QuickAdjustColumnsView(columns: [[QuickAdjustSection(header: "Position", items: [
            .setting(QuickAdjustSetting(title: "Margin", value: { "" }, onStep: { steps.append($0) }, flips: true)),
        ])]])
        let margin = QuickAdjustNavigator.Position(column: 0, row: 0)
        view.handle(.select, at: margin)
        view.handle(.select, at: margin)
        XCTAssertEqual(steps, [1, 1])
        XCTAssertFalse(view.handleMenuPress(), "no edit is open for Back to finish")
    }

    func test_englishTracks_comeFirstInTheirOwnOrder() {
        let tracks = [
            MediaTrack(id: 1, name: "French", languageCode: "fra"),
            MediaTrack(id: 2, name: "English SDH", languageCode: "eng", isHearingImpaired: true),
            MediaTrack(id: 3, name: "Spanish", languageCode: "spa"),
            MediaTrack(id: 4, name: "English Forced", language: "English", isForced: true),
            MediaTrack(id: 5, name: "English (US)", languageCode: "en-US"),
        ]
        XCTAssertEqual(PlayerContainerViewController.englishFirst(tracks).map(\.id), [2, 4, 5, 1, 3])
    }

    func test_everyTab_takesTheTallestSettingsColumn() {
        let settings = (0..<7).map { i in
            QuickAdjustItem.setting(QuickAdjustSetting(title: "S\(i)", value: { "" }, onStep: { _ in }))
        }
        let tracks = (0..<20).map { i in QuickAdjustItem.track(title: "T\(i)", detail: nil, isSelected: i == 0, onSelect: {}) }
        let subtitles = QuickAdjustColumnsView(columns: [
            [QuickAdjustSection(header: "Appearance", items: settings)],
            [QuickAdjustSection(header: "Tracks", items: tracks)],
        ])
        let panel = PlayerTopPanelView(contentByTab: [
            .video: qualityView { _ in },
            .audio: UIView(),
            .subtitles: subtitles,
        ])
        XCTAssertEqual(panel.contentHeight, subtitles.settingsHeight, accuracy: 0.5, "every setting shows")
        XCTAssertLessThan(panel.contentHeight, subtitles.naturalHeight, "the long track list scrolls")
    }

    func test_selectedTrack_staysAboveTheScrollingList() {
        let tracks = (0..<20).map { i in QuickAdjustItem.track(title: "T\(i)", detail: nil, isSelected: i == 0, onSelect: {}) }
        let view = QuickAdjustColumnsView(columns: [
            [QuickAdjustSection(header: "Tracks", items: PlayerContainerViewController.selectedFirst(tracks))],
        ])
        view.limitHeight(to: 300)
        view.frame = CGRect(x: 0, y: 0, width: QuickAdjustColumnsView.Metrics.width, height: 300)
        view.layoutIfNeeded()
        let scroll = try? XCTUnwrap(firstScrollView(in: view))
        let selectedRow = allSubviews(of: view).compactMap { $0 as? QuickAdjustRowView }
            .first { $0.item.isSelectedTrack }
        XCTAssertNotNil(selectedRow)
        XCTAssertFalse(selectedRow!.isDescendant(of: scroll!), "the selected track is not in the scrolling list")
        XCTAssertLessThan(selectedRow!.convert(selectedRow!.bounds, to: view).maxY,
                          scroll!.convert(scroll!.bounds, to: view).minY + 1, "it sits above the list")
    }

    private func allSubviews(of view: UIView) -> [UIView] {
        view.subviews + view.subviews.flatMap(allSubviews)
    }

    private func firstScrollView(in view: UIView) -> UIScrollView? {
        allSubviews(of: view).first { $0 is UIScrollView } as? UIScrollView
    }

    func test_subtitleTracks_selectedThenSearchAndDownloadsThenTheRest() {
        func track(_ title: String, _ selected: Bool = false) -> QuickAdjustItem {
            .track(title: title, detail: nil, isSelected: selected, onSelect: {})
        }
        let search = QuickAdjustItem.action(title: "Search Subtitles") { _ in }
        let ordered = PlayerContainerViewController.trackGroups([
            [search, track("Downloaded")],
            [track("None"), track("English", true), track("French")],
        ])
        func name(_ item: QuickAdjustItem) -> String {
            switch item {
            case .track(let title, _, _, _, _): return title
            case .action(let title, _): return title
            case .separator: return "—"
            default: return "?"
            }
        }
        XCTAssertEqual(ordered.map(name), ["English", "—", "Search Subtitles", "Downloaded", "—", "None", "French"])
    }
}
