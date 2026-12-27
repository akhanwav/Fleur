import CoreGraphics
import XCTest
@testable import Rivulet

final class SubtitlePlacementTests: XCTestCase {

    private let screen = CGSize(width: 1920, height: 1080)
    private let twoLines: CGFloat = 107
    private var safe: CGFloat { CaptionBaseline.safeInset(container: screen) }

    /// A centred picture of `aspect` filling the screen's width.
    private func picture(aspect: CGFloat) -> CGRect {
        let h = min(screen.height, screen.width / aspect)
        return CGRect(x: 0, y: (screen.height - h) / 2, width: screen.width, height: h)
    }

    private func inset(_ picture: CGRect, _ placement: SubtitlePlacement, offset: CGFloat = 0,
                       controls: CGFloat? = nil) -> CGFloat {
        CaptionBaseline.bottomInset(container: screen, picture: picture, placement: placement,
                                    twoLineHeight: twoLines, heightOffset: offset, controlsFloor: controls)
    }

    // MARK: Position

    func test_lowestPosition_staysOnTheSafeEdge() {
        let full = picture(aspect: 16.0 / 9)
        XCTAssertEqual(safe, 60, accuracy: 0.01)
        for placement in SubtitlePlacement.allCases {
            XCTAssertEqual(inset(full, placement, offset: -100), safe, accuracy: 0.01)
            XCTAssertEqual(inset(picture(aspect: 2.39), placement, offset: -100), safe, accuracy: 0.01)
        }
    }

    func test_highestPosition_keepsATwoLineCueInsideTheSafeArea() {
        let v = inset(picture(aspect: 16.0 / 9), .inPicture, offset: 5000)
        XCTAssertLessThanOrEqual(v + twoLines, screen.height - safe + 0.01)
    }

    func test_inPicture_widescreenRestsOnThePicture() {
        let p = picture(aspect: 2.39)
        let bar = screen.height - p.maxY
        XCTAssertGreaterThan(inset(p, .inPicture), bar)
    }

    func test_belowPicture_twoLineCueFitsUnderThePicture() {
        let p = picture(aspect: 2.39)    // bar about 138 pt: short of gap + two lines + safe
        let roomy = picture(aspect: 2.76)  // bar about 192 pt
        let v = inset(roomy, .belowPicture)
        let gap = screen.height * CaptionBaseline.belowPictureGapFraction
        XCTAssertGreaterThan(v, safe, "a roomy bar rests above the safe edge")
        XCTAssertEqual(screen.height - v - twoLines, roomy.maxY + gap, accuracy: 0.01,
                       "a two-line cue's top edge one gap under the picture")
        // A short bar sits as low as the safe area allows.
        XCTAssertEqual(inset(p, .belowPicture), safe, accuracy: 0.01)
    }

    func test_noBar_bothPlacementsAgree() {
        let full = picture(aspect: 16.0 / 9)
        XCTAssertEqual(inset(full, .inPicture), inset(full, .belowPicture), accuracy: 0.01)
    }

    func test_rail_liftsTheBand() {
        XCTAssertEqual(inset(picture(aspect: 16.0 / 9), .belowPicture, controls: 360), 360, accuracy: 0.01)
    }

    func test_lowestUsefulUnits() {
        // On the safe edge already: no lowering at all.
        XCTAssertEqual(CaptionBaseline.lowestUsefulUnits(container: screen, picture: picture(aspect: 16.0 / 9),
                                                         placement: .inPicture, twoLineHeight: twoLines), 0)
        // 2.39 In Picture rests ~150 pt above the safe edge: 15 units, capped at 10.
        XCTAssertEqual(CaptionBaseline.lowestUsefulUnits(container: screen, picture: picture(aspect: 2.39),
                                                         placement: .inPicture, twoLineHeight: twoLines),
                       -SubtitleAdjustments.heightUnitMax)
    }

    // MARK: Detection

    /// A gray frame with black bands of `top` and `bottom` rows.
    private func frame(width: Int = 320, height: Int = 180, top: Int, bottom: Int, luma: UInt8 = 120) -> CGImage {
        var pixels = [UInt8](repeating: luma, count: width * height)
        for row in 0..<top { for x in 0..<width { pixels[row * width + x] = 8 } }
        for row in (height - bottom)..<height { for x in 0..<width { pixels[row * width + x] = 8 } }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    func test_detector_findsTopAndBottomBands() throws {
        let bands = try XCTUnwrap(LetterboxDetector.bands(in: frame(top: 20, bottom: 30)))
        XCTAssertEqual(bands.top, 20.0 / 180, accuracy: 0.001)
        XCTAssertEqual(bands.bottom, 30.0 / 180, accuracy: 0.001)
    }

    func test_detector_darkFrameIsNotJudged() {
        XCTAssertNil(LetterboxDetector.bands(in: frame(top: 0, bottom: 0, luma: 10)))
        XCTAssertNil(LetterboxDetector.bands(in: frame(top: 60, bottom: 60)))
    }

    func test_combine_takesTheThinnestBandAndNeedsThreeFrames() {
        let a = BakedLetterbox(top: 0.12, bottom: 0.12)
        let dark = BakedLetterbox(top: 0.2, bottom: 0.25)
        XCTAssertEqual(LetterboxDetector.combine([a, dark, a]), a)
        XCTAssertEqual(LetterboxDetector.combine([a, a]), .none)
        XCTAssertEqual(LetterboxDetector.combine([BakedLetterbox(top: 0.01, bottom: 0.12), a, a]),
                       BakedLetterbox(top: 0, bottom: 0.12))
    }
}

// MARK: - Caption width and balanced wrapping

@MainActor
final class CaptionWidthTests: XCTestCase {

    private let screen = CGSize(width: 1920, height: 1080)

    private func boxes(_ text: String, placement: AetherSubtitleCue.TextPlacement? = nil,
                       video: CGSize = CGSize(width: 3840, height: 1396)) -> [(frame: CGRect, text: String)] {
        let model = SubtitleModel()
        let overlay = CaptionOverlayView(model: model, videoSize: video)
        overlay.frame = CGRect(origin: .zero, size: screen)
        model.update(cues: [AetherSubtitleCue(id: 1, startTime: 0, endTime: 10, body: .text(text), placement: placement)])
        overlay.layoutIfNeeded()
        return overlay.subviews.filter { $0 is CaptionBoxView || $0 is UIImageView }.map { box in
            let label = box.subviews.compactMap { $0 as? UILabel }.first
            return (box.frame, label?.attributedText?.string ?? "")
        }
    }

    func test_authoredTwoLineCue_staysTwoLines() throws {
        let text = "You take all your pain and humiliation,\nchannel it into your work,"
        for placement in [nil, AetherSubtitleCue.TextPlacement(alignment: 2, position: nil)] {
            let box = try XCTUnwrap(boxes(text, placement: placement).first)
            XCTAssertEqual(box.text, text, "no extra breaks when every line fits")
            XCTAssertGreaterThan(box.frame.width, screen.width * 0.3)
        }
    }

    func test_longLine_wrapsBalancedInsideTheBox() throws {
        let text = "This is a single very long subtitle line that keeps going well past the width of the caption box on screen"
        let box = try XCTUnwrap(boxes(text).first)
        XCTAssertLessThanOrEqual(box.frame.width, screen.width * CaptionOverlayView.Metrics.bandMaxWidthFraction + 0.5)
        let lines = box.text.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 2)
        let lengths = lines.map { CGFloat($0.count) }
        XCTAssertLessThan(abs(lengths[0] - lengths[1]), 12, "lines about equal: \(lines)")
    }

    func test_centredPlacedCue_isNotSqueezedByAMisreportedPicture() throws {
        let text = "You take all your pain and humiliation,"
        let box = try XCTUnwrap(boxes(text, placement: .init(alignment: 2, position: CGPoint(x: 0.5, y: 0.9)),
                                      video: CGSize(width: 700, height: 1080)).first)
        XCTAssertEqual(box.text, text)
    }

    func test_balanced_keepsAuthorBreaksAndLeavesShortLines() {
        let font = UIFont.systemFont(ofSize: 40)
        let text = NSAttributedString(string: "Short.\nAnother short one.", attributes: [.font: font])
        XCTAssertEqual(CaptionBoxView.balanced(text, width: 1000).string, text.string)
    }
}

@MainActor
final class CaptionMergeTests: XCTestCase {
    private func text(_ s: String) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: UIFont.systemFont(ofSize: 42)])
    }

    func test_threeAuthoredLines_rejoinIntoTheMostEvenPair() {
        let merged = CaptionBoxView.balanced(text("You take all your pain\nand humiliation,\nchannel it into your work,"), width: 1600)
        XCTAssertEqual(merged.string, "You take all your pain and humiliation,\nchannel it into your work,")
    }

    func test_speakerDashes_areNeverJoined() {
        let s = "- Who's there?\n- Me.\n- Who?"
        XCTAssertEqual(CaptionBoxView.balanced(text(s), width: 1600).string, s)
    }

    func test_twoAuthoredLines_stayAsWritten() {
        let s = "I'm trying to tell you\nwhat acting can do for you."
        XCTAssertEqual(CaptionBoxView.balanced(text(s), width: 1600).string, s)
    }
}

// MARK: - Brightness

@MainActor
final class SubtitleBrightnessTests: XCTestCase {
    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: SubtitleBrightness.sdrKey)
        UserDefaults.standard.removeObject(forKey: SubtitleBrightness.hdrKey)
        super.tearDown()
    }

    func test_defaultsTo100_andStepsIn10sBetween50And100() {
        UserDefaults.standard.removeObject(forKey: SubtitleBrightness.sdrKey)
        XCTAssertEqual(SubtitleBrightness.percent(hdr: false), 100)
        XCTAssertEqual(SubtitleBrightness.stepped(100, by: 1), 100)
        XCTAssertEqual(SubtitleBrightness.stepped(100, by: -2), 80)
        XCTAssertEqual(SubtitleBrightness.stepped(60, by: -3), 50)
        XCTAssertEqual(SubtitleBrightness.clamped(73), 70)
    }

    func test_hdrAndSDRAreSavedApart() {
        SubtitleBrightness.set(60, hdr: true)
        SubtitleBrightness.set(90, hdr: false)
        XCTAssertEqual(SubtitleBrightness.percent(hdr: true), 60)
        XCTAssertEqual(SubtitleBrightness.percent(hdr: false), 90)
    }

    func test_dimmedKeepsBlackAndAlpha() {
        var w: CGFloat = 0, a: CGFloat = 0
        SubtitleBrightness.dimmed(.white, by: 0.5).getWhite(&w, alpha: &a)
        XCTAssertEqual(w, 0.5, accuracy: 0.01)
        SubtitleBrightness.dimmed(UIColor.black.withAlphaComponent(0.8), by: 0.5).getWhite(&w, alpha: &a)
        XCTAssertEqual(w, 0, accuracy: 0.01)
        XCTAssertEqual(a, 0.8, accuracy: 0.01)
    }

    private func textColor(_ overlay: CaptionOverlayView) -> UIColor? {
        let label = overlay.subviews.lazy.compactMap { $0.subviews.compactMap { $0 as? UILabel }.first }.first
        return label?.attributedText?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor
    }

    func test_overlayDimsTextCaptions_andPreviewsWithNoCue() throws {
        let model = SubtitleModel()
        let overlay = CaptionOverlayView(model: model, videoSize: CGSize(width: 1920, height: 1080))
        overlay.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        overlay.textBrightness = 0.6
        overlay.showPreview()
        overlay.layoutIfNeeded()
        var b: CGFloat = 0, a: CGFloat = 0, h: CGFloat = 0, s: CGFloat = 0
        try XCTUnwrap(textColor(overlay)).getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        XCTAssertEqual(b, 0.6, accuracy: 0.02, "the sample caption is dimmed too")
        model.update(cues: [AetherSubtitleCue(id: 1, startTime: 0, endTime: 10, body: .text("Hello"), placement: nil)])
        overlay.layoutIfNeeded()
        let labels = overlay.subviews.compactMap { $0.subviews.compactMap { $0 as? UILabel }.first }
        XCTAssertEqual(labels.map { $0.attributedText?.string }, ["Hello"], "a real cue replaces the sample")
        try XCTUnwrap(textColor(overlay)).getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        XCTAssertEqual(b, 0.6, accuracy: 0.02)
    }
}

// MARK: - Size and margin

@MainActor
final class SubtitleSizeAndMarginTests: XCTestCase {
    private let screen = CGSize(width: 1920, height: 1080)

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: SubtitleSize.settingKey)
        UserDefaults.standard.removeObject(forKey: SubtitleMargin.settingKey)
        super.tearDown()
    }

    func test_sizeSteps() {
        UserDefaults.standard.removeObject(forKey: SubtitleSize.settingKey)
        XCTAssertEqual(SubtitleSize.percent, 100)
        XCTAssertEqual(SubtitleSize.stepped(100, by: -4), 70)
        XCTAssertEqual(SubtitleSize.stepped(140, by: 3), 150)
        XCTAssertEqual(SubtitleSize.cycled(150), 70)
        XCTAssertEqual(SubtitleSize.cycled(90), 100)
    }

    func test_minimalMargin_lowersTheSafeEdgeAndBelowPicture() {
        let picture = CGRect(x: 0, y: (1080 - 803.0) / 2, width: 1920, height: 803)   // 2.39, bar ~138
        XCTAssertEqual(CaptionBaseline.safeInset(container: screen, margin: .minimal), 20, accuracy: 0.01)
        let standard = CaptionBaseline.bottomInset(container: screen, picture: picture, placement: .belowPicture,
                                                   twoLineHeight: 107, heightOffset: 0, controlsFloor: nil)
        let minimal = CaptionBaseline.bottomInset(container: screen, picture: picture, placement: .belowPicture,
                                                  twoLineHeight: 107, heightOffset: 0, controlsFloor: nil,
                                                  margin: .minimal)
        XCTAssertEqual(standard, 60, accuracy: 0.01)
        XCTAssertLessThan(minimal, standard)
        XCTAssertGreaterThanOrEqual(minimal, 20)
        // Position can go down to the minimal edge.
        XCTAssertEqual(CaptionBaseline.bottomInset(container: screen, picture: picture, placement: .belowPicture,
                                                   twoLineHeight: 107, heightOffset: -100, controlsFloor: nil,
                                                   margin: .minimal), 20, accuracy: 0.01)
    }

    private func frame(scale: CGFloat, margin: SubtitleMargin) -> CGRect {
        let model = SubtitleModel()
        let overlay = CaptionOverlayView(model: model, videoSize: CGSize(width: 1920, height: 1080))
        overlay.frame = CGRect(origin: .zero, size: screen)
        overlay.bakedLetterbox = BakedLetterbox(top: 0.128, bottom: 0.128)
        overlay.placement = .belowPicture
        overlay.margin = margin
        overlay.textSizeScale = scale
        model.update(cues: [AetherSubtitleCue(id: 1, startTime: 0, endTime: 10,
                                              body: .text("Two lines\nof dialogue"), placement: nil)])
        overlay.layoutIfNeeded()
        return overlay.subviews.first { $0 is CaptionBoxView || $0 is UIImageView }?.frame ?? .zero
    }

    func test_overlay_sizeAndMarginMoveTheTwoLineCueOffThePicture() {
        let pictureBottom = 1080 - 1080 * 0.128
        let standard = frame(scale: 1, margin: .standard)
        let minimal = frame(scale: 1, margin: .minimal)
        let small = frame(scale: 0.9, margin: .minimal)
        XCTAssertEqual(standard.maxY, 1020, accuracy: 0.5)
        XCTAssertEqual(minimal.maxY, 1060, accuracy: 0.5)
        XCTAssertLessThan(small.height, minimal.height)
        XCTAssertLessThan(standard.minY, pictureBottom, "standard reaches into a 2.39 picture")
        XCTAssertGreaterThan(small.minY, minimal.minY)
    }
}

// MARK: - Centred in the bar

@MainActor
final class CaptionCentredInBarTests: XCTestCase {
    private let screen = CGSize(width: 1920, height: 1080)
    /// A 2.76:1 picture: a bar of about 192 pt.
    private let picture = CGRect(x: 0, y: (1080 - 696.0) / 2, width: 1920, height: 696)
    private var gap: CGFloat { 1080 * CaptionBaseline.belowPictureGapFraction }

    func test_oneLineSitsMidBar_twoLinesFillIt() throws {
        let top = picture.maxY + gap
        let floorY = 1080 - 60.0
        let one = try XCTUnwrap(CaptionBaseline.centredInBar(container: screen, picture: picture,
                                                             blockHeight: 57, heightOffset: 0))
        let blockTop = 1080 - one - 57
        XCTAssertEqual(blockTop - top, floorY - (1080 - one), accuracy: 0.01, "equal room above and below")
        let full = floorY - top
        let filled = try XCTUnwrap(CaptionBaseline.centredInBar(container: screen, picture: picture,
                                                                blockHeight: full, heightOffset: 0))
        XCTAssertEqual(filled, 60, accuracy: 0.01)
    }

    func test_tallerThanTheBar_fallsBack() {
        XCTAssertNil(CaptionBaseline.centredInBar(container: screen, picture: picture,
                                                  blockHeight: 200, heightOffset: 0))
        let noBar = CGRect(origin: .zero, size: screen)
        XCTAssertNil(CaptionBaseline.centredInBar(container: screen, picture: noBar,
                                                  blockHeight: 57, heightOffset: 0))
    }

    func test_positionShiftsTheBlock_withinTheMargin() throws {
        let base = try XCTUnwrap(CaptionBaseline.centredInBar(container: screen, picture: picture,
                                                              blockHeight: 57, heightOffset: 0))
        XCTAssertEqual(CaptionBaseline.centredInBar(container: screen, picture: picture,
                                                    blockHeight: 57, heightOffset: 30) ?? 0, base + 30, accuracy: 0.01)
        XCTAssertEqual(CaptionBaseline.centredInBar(container: screen, picture: picture,
                                                    blockHeight: 57, heightOffset: -500) ?? 0, 60, accuracy: 0.01)
    }

    func test_overlay_centresBelowPicture_butNotInPicture() {
        func frame(_ placement: SubtitlePlacement) -> CGRect {
            let model = SubtitleModel()
            let overlay = CaptionOverlayView(model: model, videoSize: CGSize(width: 1920, height: 696))
            overlay.frame = CGRect(origin: .zero, size: screen)
            overlay.placement = placement
            overlay.margin = .standard
            model.update(cues: [AetherSubtitleCue(id: 1, startTime: 0, endTime: 10, body: .text("One line"), placement: nil)])
            overlay.layoutIfNeeded()
            return overlay.subviews.first { $0 is CaptionBoxView || $0 is UIImageView }?.frame ?? .zero
        }
        let below = frame(.belowPicture)
        let top = picture.maxY + gap, floorY = 1080 - 60.0
        XCTAssertEqual(below.minY - top, floorY - below.maxY, accuracy: 1)
        XCTAssertLessThan(frame(.inPicture).maxY, picture.maxY)
    }
}

@MainActor
final class CaptionCentredToleranceTests: XCTestCase {
    /// Dune Part Two: a 2.39 picture with its bars in a 16:9 frame, the
    /// Minimal margin, text at 90%. The two-line block is a hair taller than
    /// the bar and must still be centred, not sent to the fallback.
    func test_twoLinesAt90Percent_centreInA239BarWithMinimalMargin() throws {
        let screen = CGSize(width: 1920, height: 1080)
        let baked = BakedLetterbox(top: 0.12777777777777777, bottom: 0.12777777777777777)
        let model = SubtitleModel()
        let overlay = CaptionOverlayView(model: model, videoSize: CGSize(width: 3840, height: 2160))
        overlay.frame = CGRect(origin: .zero, size: screen)
        overlay.bakedLetterbox = baked
        overlay.placement = .belowPicture
        overlay.margin = .minimal
        overlay.textSizeScale = 0.9
        model.update(cues: [AetherSubtitleCue(id: 1, startTime: 0, endTime: 10,
                                              body: .text("- My Lord.\n- Muad'Dib."), placement: nil)])
        overlay.layoutIfNeeded()
        let frame = try XCTUnwrap(overlay.subviews.first { $0 is CaptionBoxView || $0 is UIImageView }?.frame)

        let picture = CGRect(x: 0, y: 1080 * baked.top, width: 1920, height: 1080 * (1 - baked.top - baked.bottom))
        let gap = 1080 * CaptionBaseline.belowPictureGapFraction
        let space = (1080 - 20) - (picture.maxY + gap)
        XCTAssertGreaterThan(frame.height, space, "the case this guards: just taller than the bar")
        XCTAssertNotNil(CaptionBaseline.centredInBar(container: screen, picture: picture, blockHeight: frame.height,
                                                     heightOffset: 0, margin: .minimal))
        XCTAssertLessThanOrEqual(frame.maxY, 1060.5, "never below the margin")
        XCTAssertGreaterThanOrEqual(frame.minY, picture.maxY, "clear of the picture")
    }
}
