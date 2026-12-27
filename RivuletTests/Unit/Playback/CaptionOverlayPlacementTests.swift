// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

import XCTest
import CoreGraphics
@testable import Rivulet

/// Horizontal anchoring for cues that positioned themselves.
///
/// The picture fills the canvas here, so picture fractions read straight off
/// the numbers: `sideSafeFraction` 5% is x=50/950, `bandSideFraction` 10% is
/// x=100/900, and the TV-safe inset (`CaptionBaseline.safeVerticalFraction`)
/// is the shared floor every bottom-resting box rests on (`defaultFloor`).
@MainActor
final class CaptionOverlayPlacementTests: XCTestCase {

    private let canvas = CGSize(width: 1_000, height: 1_000)
    /// The default band's bottom edge: the safe inset above the frame's foot,
    /// which is higher than the picture's own margin on a full-frame picture.
    private var defaultFloor: CGFloat { canvas.height * (1 - CaptionBaseline.safeVerticalFraction) }

    // MARK: Anchored edge

    /// The regression this suite exists for. A left-aligned cue names its own
    /// LEFT edge, so `position:10%` starts the box at 10%. Centring the box on
    /// the anchor instead pinned it at 18.5% and wrapped it into a column.
    func testLeftAlignedFinePositionAnchorsLeftEdge() {
        let frame = captionFrame(
            placement: .init(alignment: 1, position: CGPoint(x: 0.10, y: 0.70)))

        XCTAssertEqual(frame.minX, 100, accuracy: 0.5)
        XCTAssertEqual(frame.minY, 700, accuracy: 0.5)
    }

    func testRightAlignedFinePositionAnchorsRightEdge() {
        let frame = captionFrame(
            placement: .init(alignment: 3, position: CGPoint(x: 0.90, y: 0.70)))

        XCTAssertEqual(frame.maxX, 900, accuracy: 0.5)
    }

    func testCentreAlignedFinePositionCentresTheBox() {
        let frame = captionFrame(
            placement: .init(alignment: 2, position: CGPoint(x: 0.50, y: 0.70)))

        XCTAssertEqual(frame.midX, 500, accuracy: 0.5)
    }

    // MARK: Wrapping

    /// A side-anchored cue wraps into the room between its anchor and the far
    /// safe edge (100...950 here), not into the narrow half beside it. The old
    /// maths capped this box at 270pt regardless of how much room was free.
    func testSideAnchoredCueWrapsIntoTheRoomBesideIt() {
        let frame = captionFrame(
            placement: .init(alignment: 1, position: CGPoint(x: 0.10, y: 0.40)),
            text: "A sign long enough that it has to wrap somewhere before the "
                + "right hand edge of the picture")

        XCTAssertEqual(frame.minX, 100, accuracy: 0.5)
        XCTAssertLessThanOrEqual(frame.maxX, 950.5)
        XCTAssertGreaterThan(frame.width, 400)
    }

    // MARK: Floor and coarse bands

    /// A placed cue still obeys the shared floor, which is what keeps Live TV
    /// (almost entirely placed cues) level with VOD's default band.
    func testPlacedCueStillObeysTheSharedFloor() {
        let frame = captionFrame(
            placement: .init(alignment: 1, position: CGPoint(x: 0.10, y: 0.99)))

        XCTAssertEqual(frame.maxY, defaultFloor, accuracy: 0.5)
    }

    /// Teletext arrives with a coarse `\an` and no percentage, so the column
    /// borrows the 10% anchor the WebVTT proxy writes for the same page, and
    /// the bottom band rests on the default band's line, so it follows Position.
    func testCoarseLeftBandUsesTheColumnAnchorAndTheDefaultBand() {
        let frame = captionFrame(placement: .init(alignment: 1, position: nil))

        XCTAssertEqual(frame.minX, 100, accuracy: 0.5)
        XCTAssertEqual(frame.maxY, defaultFloor, accuracy: 0.5)
    }

    /// With the rail up, the bottom teletext cue rises with the band.
    func testCoarseLeftBandStillLiftsWhenFloorExceedsBandMargin() {
        let frame = captionFrame(
            placement: .init(alignment: 1, position: nil),
            controlsVisible: true)

        XCTAssertEqual(frame.minX, 100, accuracy: 0.5)
        XCTAssertEqual(
            frame.maxY,
            canvas.height - SubtitleAdjustments.controlsFloor(pictureHeight: canvas.height),
            accuracy: 0.5)
    }

    func testUnplacedCueSitsInTheDefaultBand() {
        let frame = captionFrame(placement: nil)

        XCTAssertEqual(frame.midX, canvas.width / 2, accuracy: 0.5)
        XCTAssertEqual(frame.maxY, defaultFloor, accuracy: 0.5)
    }

    // A track the content filter reads unseen: cues keep arriving, nothing is drawn.
    func testHiddenOverlayDrawsNoCaptions() {
        let model = SubtitleModel()
        let overlay = CaptionOverlayView(model: model, controlsVisible: false, videoSize: canvas)
        overlay.frame = CGRect(origin: .zero, size: canvas)
        overlay.isHidden = true
        model.update(cues: [AetherSubtitleCue(id: 1, startTime: 0, endTime: 10, body: .text("Caption"), placement: nil)])
        XCTAssertEqual(model.activeCues.count, 1)
        XCTAssertFalse(overlay.subviews.contains { $0 is CaptionBoxView || $0 is UIImageView })
        overlay.isHidden = false
        XCTAssertEqual(overlay.subviews.filter { $0 is CaptionBoxView || $0 is UIImageView }.count, 1)
    }

    // MARK: Helper

    private func captionFrame(
        placement: AetherSubtitleCue.TextPlacement?,
        text: String = "Caption",
        controlsVisible: Bool = false
    ) -> CGRect {
        let model = SubtitleModel()
        let overlay = CaptionOverlayView(
            model: model,
            controlsVisible: controlsVisible,
            videoSize: canvas)
        overlay.frame = CGRect(origin: .zero, size: canvas)
        model.update(cues: [
            AetherSubtitleCue(
                id: 1,
                startTime: 0,
                endTime: 10,
                body: .text(text),
                placement: placement)
        ])
        overlay.layoutIfNeeded()

        let captions = overlay.subviews.filter { $0 is CaptionBoxView || $0 is UIImageView }
        XCTAssertEqual(captions.count, 1)
        return captions.first?.frame ?? .zero
    }
}

/// Black over the screen outside the picture. A one-line caption alone in the
/// bar under a letterboxed picture went missing from the Apple TV's output on
/// some plays, never once the bar held something that stays.
@MainActor
final class CaptionBarFillTests: XCTestCase {

    private func fills(videoSize: CGSize) -> [CGRect] {
        let overlay = CaptionOverlayView(model: SubtitleModel(), videoSize: videoSize)
        overlay.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        overlay.layoutIfNeeded()
        return overlay.subviews
            .filter { type(of: $0) == UIView.self && !$0.isHidden && $0.backgroundColor == .black }
            .map(\.frame)
    }

    func test_letterboxedPicture_fillsTheBarsAboveAndBelow() {
        // 3840x1740 (about 2.2:1): the picture spans y 105...975.
        XCTAssertEqual(Set(fills(videoSize: CGSize(width: 3840, height: 1740)).map { "\($0)" }),
                       ["\(CGRect(x: 0, y: 0, width: 1920, height: 105))",
                        "\(CGRect(x: 0, y: 975, width: 1920, height: 105))"])
    }

    func test_pillarboxedPicture_fillsTheSides() {
        let frames = fills(videoSize: CGSize(width: 1440, height: 1080))
        XCTAssertEqual(frames.count, 2)
        XCTAssertTrue(frames.allSatisfy { $0.width == 240 && $0.height == 1080 })
    }

    func test_fullScreenOrUnknownPicture_fillsNothing() {
        XCTAssertTrue(fills(videoSize: CGSize(width: 3840, height: 2160)).isEmpty)
        XCTAssertTrue(fills(videoSize: .zero).isEmpty)
    }
}
