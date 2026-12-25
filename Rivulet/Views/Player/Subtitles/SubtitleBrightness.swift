// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

//
//  SubtitleBrightness.swift
//  Rivulet
//
//  How bright text captions draw, kept apart for HDR / Dolby Vision playback
//  and SDR playback: white text on an HDR picture can glare, and dimming it
//  for a Dolby Vision film should not dim an SDR show. Text captions only;
//  image subtitles (PGS) and libass keep their own colours.
//

import UIKit

enum SubtitleBrightness {

    static let minimum = 50
    static let maximum = 100
    static let step = 10

    static let sdrKey = "subtitleBrightnessSDR"
    static let hdrKey = "subtitleBrightnessHDR"

    static func key(hdr: Bool) -> String { hdr ? hdrKey : sdrKey }

    /// The saved percentage for this kind of playback, 100 when unset.
    static func percent(hdr: Bool) -> Int {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: key(hdr: hdr)) != nil else { return maximum }
        return clamped(defaults.integer(forKey: key(hdr: hdr)))
    }

    static func set(_ percent: Int, hdr: Bool) {
        UserDefaults.standard.set(clamped(percent), forKey: key(hdr: hdr))
    }

    /// One press of a stepper: 10% a step, held to 50...100.
    static func stepped(_ percent: Int, by steps: Int) -> Int {
        clamped(percent + steps * step)
    }

    static func clamped(_ percent: Int) -> Int {
        let snapped = Int((Double(percent) / Double(step)).rounded()) * step
        return min(max(snapped, minimum), maximum)
    }

    static func formatted(_ percent: Int) -> String { "\(percent)%" }

    /// `color` at `fraction` of its brightness, alpha kept. Black stays black,
    /// so a dark outline or shadow keeps its full contrast against the text.
    static func dimmed(_ color: UIColor, by fraction: CGFloat) -> UIColor {
        guard fraction < 1 else { return color }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if color.getHue(&h, saturation: &s, brightness: &b, alpha: &a) {
            return UIColor(hue: h, saturation: s, brightness: b * fraction, alpha: a)
        }
        var white: CGFloat = 0
        if color.getWhite(&white, alpha: &a) {
            return UIColor(white: white * fraction, alpha: a)
        }
        return color
    }
}
