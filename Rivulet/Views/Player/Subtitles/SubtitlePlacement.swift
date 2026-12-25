// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

//
//  SubtitlePlacement.swift
//  Rivulet
//
//  Where the caption band rests: on the picture, or in the black bar below a
//  letterboxed picture (Infuse's "below video"). `CaptionBaseline` is the one
//  rule for the band's bottom line, pure so it is testable without a view;
//  `CaptionOverlayView` is its only caller.
//

import CoreGraphics
import Foundation

// MARK: - Setting

enum SubtitlePlacement: String, CaseIterable {
    /// Captions sit in the bar under a letterboxed picture. With no bar (a
    /// 16:9 picture) this is the same as `inPicture`.
    case belowPicture
    /// Captions sit on the picture, just above its bottom edge.
    case inPicture

    static let settingKey = "subtitlePlacement"

    /// One global value, read by both caption hosts at mount and changed from
    /// Settings or the player's Subtitles panel.
    static var current: SubtitlePlacement {
        get {
            UserDefaults.standard.string(forKey: settingKey).flatMap(Self.init(rawValue:)) ?? .belowPicture
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: settingKey) }
    }

    var title: String {
        switch self {
        case .belowPicture: return "Below Picture"
        case .inPicture: return "In Picture"
        }
    }

    var toggled: SubtitlePlacement { self == .belowPicture ? .inPicture : .belowPicture }
}

// MARK: - Margin

/// How close captions may come to the screen's bottom edge. Standard keeps
/// tvOS's title-safe inset, which a TV that overscans crops into; Minimal is
/// for a TV set to show the whole picture (Just Scan, Screen Fit), where the
/// inset only wastes the black bar under a widescreen film.
enum SubtitleMargin: String, CaseIterable {
    case standard
    case minimal

    static let settingKey = "subtitleMargin"

    static var current: SubtitleMargin {
        get { UserDefaults.standard.string(forKey: settingKey).flatMap(Self.init(rawValue:)) ?? .standard }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: settingKey) }
    }

    var title: String {
        switch self {
        case .standard: return "Standard"
        case .minimal: return "Minimal"
        }
    }

    var toggled: SubtitleMargin { self == .standard ? .minimal : .standard }

    /// The inset as a fraction of the screen height: 60 pt or 20 pt of 1080.
    var verticalFraction: CGFloat {
        switch self {
        case .standard: return 60.0 / 1080
        case .minimal: return 20.0 / 1080
        }
    }
}

// MARK: - Size

/// Text caption size on top of the system caption size, one global value.
/// Image subtitles (PGS) and libass keep their own size.
enum SubtitleSize {
    static let minimum = 70
    static let maximum = 150
    static let step = 10
    static let settingKey = "subtitleSizePercent"

    static var percent: Int {
        get {
            let defaults = UserDefaults.standard
            guard defaults.object(forKey: settingKey) != nil else { return 100 }
            return clamped(defaults.integer(forKey: settingKey))
        }
        set { UserDefaults.standard.set(clamped(newValue), forKey: settingKey) }
    }

    static func stepped(_ percent: Int, by steps: Int) -> Int { clamped(percent + steps * step) }

    static func clamped(_ percent: Int) -> Int {
        let snapped = Int((Double(percent) / Double(step)).rounded()) * step
        return min(max(snapped, minimum), maximum)
    }

    /// Settings' cycle: up to 150%, then round to 70%.
    static func cycled(_ percent: Int) -> Int { percent >= maximum ? minimum : stepped(percent, by: 1) }

    static func formatted(_ percent: Int) -> String { "\(percent)%" }
}

// MARK: - Black bars in the picture itself

/// Black bands encoded into the video frame (a 2.39:1 film mastered at
/// 1920x1080), as fractions of the frame height. The player's own letterbox
/// comes from the aspect fit and is not counted here.
struct BakedLetterbox: Equatable, Codable {
    var top: CGFloat
    var bottom: CGFloat

    static let none = BakedLetterbox(top: 0, bottom: 0)
}

// MARK: - Baseline

enum CaptionBaseline {

    /// tvOS's title-safe inset at the top and bottom of a 1080 pt screen. A TV
    /// that overscans crops into this band, which is what hid one-line cues
    /// and cut two-line ones in half when Position pushed them to the edge.
    /// The Standard margin; Minimal uses `SubtitleMargin.minimal`'s.
    static let safeVerticalFraction: CGFloat = SubtitleMargin.standard.verticalFraction

    /// Gap between the picture's bottom edge and a two-line caption under it.
    static let belowPictureGapFraction: CGFloat = 0.02

    static func safeInset(container: CGSize, margin: SubtitleMargin = .standard) -> CGFloat {
        container.height * margin.verticalFraction
    }

    /// Distance from the container's bottom to the caption band's bottom
    /// line before the Position stepper and the rail, never below the safe
    /// inset.
    ///
    /// `picture` is the image as shown: the aspect-fit rect less any black
    /// bars baked into the frame. Below Picture rests a TWO-line cue just
    /// under the picture, so one- and two-line cues share one bottom line and
    /// grow upward; a bar too short for that rests at the safe inset, which
    /// covers as little of the picture as the safe area allows.
    static func resting(container: CGSize,
                        picture: CGRect,
                        placement: SubtitlePlacement,
                        twoLineHeight: CGFloat,
                        margin: SubtitleMargin = .standard) -> CGFloat {
        let lowest = safeInset(container: container, margin: margin)
        let bar = max(0, container.height - picture.maxY)
        switch placement {
        case .inPicture:
            return max(lowest, bar + picture.height * SubtitleAdjustments.bottomMarginFraction)
        case .belowPicture:
            let gap = container.height * belowPictureGapFraction
            return max(lowest, bar - gap - twoLineHeight)
        }
    }

    /// The band's bottom line with the Position offset and the rail applied,
    /// clamped so a two-line cue stays inside the safe area at any setting.
    static func bottomInset(container: CGSize,
                            picture: CGRect,
                            placement: SubtitlePlacement,
                            twoLineHeight: CGFloat,
                            heightOffset: CGFloat,
                            controlsFloor: CGFloat?,
                            margin: SubtitleMargin = .standard) -> CGFloat {
        let lowest = safeInset(container: container, margin: margin)
        let highest = max(lowest, container.height - lowest - twoLineHeight)
        let base = resting(container: container, picture: picture,
                           placement: placement, twoLineHeight: twoLineHeight, margin: margin)
        var inset = min(max(base + heightOffset, lowest), highest)
        if let controlsFloor { inset = max(inset, controlsFloor) }
        return inset
    }

    /// Below Picture's line for a caption block of `blockHeight` that fits in
    /// the bar: the block centred between the picture's edge (plus the gap)
    /// and the margin, so one line sits mid-bar and two fill it. Returned as
    /// a distance from the container's bottom, like `bottomInset`, with the
    /// Position offset applied and clamped to the safe area. Nil when the
    /// block is taller than the bar, which keeps `bottomInset`'s rest.
    /// How far a block may overshoot the bar and still be centred in it.
    static let centredFitTolerance: CGFloat = 2

    static func centredInBar(container: CGSize,
                             picture: CGRect,
                             blockHeight: CGFloat,
                             heightOffset: CGFloat,
                             margin: SubtitleMargin = .standard) -> CGFloat? {
        let lowest = safeInset(container: container, margin: margin)
        let top = picture.maxY + container.height * belowPictureGapFraction
        let floorY = container.height - lowest
        let space = floorY - top
        // A couple of points of slack: on a 2.39 film with the Minimal margin
        // a two-line cue at 90% overshoots the bar by under a tenth of a
        // point, and falling back for that reads as a different rule.
        guard blockHeight > 0, space + centredFitTolerance >= blockHeight else { return nil }
        let centred = (space - blockHeight) / 2 + lowest
        let highest = max(lowest, container.height - lowest - blockHeight)
        return min(max(centred + heightOffset, lowest), highest)
    }

    /// The lowest Position value that still moves the band: below it the
    /// band is already on the safe inset, so further presses would only
    /// change the number.
    static func lowestUsefulUnits(container: CGSize,
                                  picture: CGRect,
                                  placement: SubtitlePlacement,
                                  twoLineHeight: CGFloat,
                                  margin: SubtitleMargin = .standard) -> Int {
        let room = resting(container: container, picture: picture,
                           placement: placement, twoLineHeight: twoLineHeight, margin: margin)
            - safeInset(container: container, margin: margin)
        let units = Int((max(0, room) / SubtitleAdjustments.heightUnitPt).rounded(.up))
        return -min(units, SubtitleAdjustments.heightUnitMax)
    }
}

// MARK: - Detection

/// Finds black bands at the top and bottom of sampled frames.
enum LetterboxDetector {

    /// A pixel at or under this luma (0-255) counts as black. Encoders leave
    /// a little noise in a bar; 16-24 is common for "black" in limited range.
    static let blackLuma: UInt8 = 32

    /// A row is black when no more than this share of its pixels is brighter.
    static let brightPixelAllowance: Double = 0.01

    /// Bands thinner than this are treated as none (a 1.85:1 hairline, or a
    /// dark edge in the image).
    static let minimumBand: CGFloat = 0.03

    /// The top and bottom band of one frame, or nil when the frame is too
    /// dark to tell bar from picture (a night scene, a fade).
    static func bands(in image: CGImage) -> BakedLetterbox? {
        let width = image.width, height = image.height
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height)
        let allowance = Int(Double(width) * brightPixelAllowance)

        // Bitmap memory runs top row first.
        func isBlack(_ row: Int) -> Bool {
            var bright = 0
            let base = row * width
            for x in 0..<width where pixels[base + x] > blackLuma {
                bright += 1
                if bright > allowance { return false }
            }
            return true
        }

        var top = 0
        while top < height, isBlack(top) { top += 1 }
        guard top < height else { return nil }
        var bottom = 0
        while bottom < height - top, isBlack(height - 1 - bottom) { bottom += 1 }

        let total = CGFloat(height)
        // Bands over 60% of the frame are a dark scene, not a bar.
        guard CGFloat(top + bottom) / total < 0.6 else { return nil }
        return BakedLetterbox(top: CGFloat(top) / total, bottom: CGFloat(bottom) / total)
    }

    /// The bars every judged frame agrees on: the thinnest band per edge,
    /// since a dark shot widens a band and never narrows one. Fewer than
    /// three judged frames is not enough to trust.
    static func combine(_ frames: [BakedLetterbox]) -> BakedLetterbox {
        guard frames.count >= 3 else { return .none }
        let top = frames.map(\.top).min() ?? 0
        let bottom = frames.map(\.bottom).min() ?? 0
        return BakedLetterbox(top: top >= minimumBand ? top : 0,
                              bottom: bottom >= minimumBand ? bottom : 0)
    }
}

// MARK: - Cache

/// Detection results per file, so a title is sampled once.
enum LetterboxCache {
    private static let key = "bakedLetterboxByFile"
    private static let limit = 500

    static func value(forKey file: String) -> BakedLetterbox? {
        guard let map = UserDefaults.standard.dictionary(forKey: key) as? [String: [Double]],
              let pair = map[file], pair.count == 2 else { return nil }
        return BakedLetterbox(top: pair[0], bottom: pair[1])
    }

    static func set(_ value: BakedLetterbox, forKey file: String) {
        var map = (UserDefaults.standard.dictionary(forKey: key) as? [String: [Double]]) ?? [:]
        if map.count >= limit, map[file] == nil, let any = map.keys.first { map.removeValue(forKey: any) }
        map[file] = [Double(value.top), Double(value.bottom)]
        UserDefaults.standard.set(map, forKey: key)
    }
}
