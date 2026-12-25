// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

//
//  SettingsLeftPanelView.swift
//  Rivulet
//
//  Left description panel for the UIKit Settings split, matching
//  tvOS Settings: a per-PAGE icon tile (540×540, centred in the 870×654 panel)
//  plus a per-ROW description pinned just below the panel (Body, secondary
//  label) that crossfades as focus moves. Reuses `SettingsDescriptorStore`.
//

import UIKit

final class SettingsLeftPanelView: UIView {

    private let iconContainer = UIView()
    private let iconView = UIImageView()
    private let descriptionLabel = UILabel()
    private let subtextLabel = UILabel()
    /// Page-level instruction shown under the icon (e.g. the reorder hint on the
    /// libraries page). Collapses to zero height when the page has no hint.
    private let hintLabel = UILabel()
    private var hintHeightZero: NSLayoutConstraint!
    /// A sample caption at the focused brightness row's value, in place of
    /// the page icon, drawn by the player's own caption view.
    private let captionPreview = UIView()
    private var previewBox: UIView?
    private var shownId: String?
    private var defaultsObserver: NSObjectProtocol?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setup() {
        iconContainer.layer.cornerRadius = 110
        iconContainer.layer.cornerCurve = .continuous
        iconContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconContainer)

        iconView.contentMode = .center
        iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 200, weight: .medium)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconContainer.addSubview(iconView)

        captionPreview.backgroundColor = UIColor(white: 0.04, alpha: 1)
        captionPreview.layer.cornerRadius = 110
        captionPreview.layer.cornerCurve = .continuous
        captionPreview.clipsToBounds = true
        captionPreview.isHidden = true
        captionPreview.translatesAutoresizingMaskIntoConstraints = false
        iconContainer.addSubview(captionPreview)
        // A cycle row writes its value without moving focus.
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshCaptionPreview() }
        }

        descriptionLabel.font = .preferredFont(forTextStyle: .body)
        descriptionLabel.textColor = .secondaryLabel
        descriptionLabel.numberOfLines = 5
        descriptionLabel.adjustsFontSizeToFitWidth = true
        descriptionLabel.minimumScaleFactor = 12.0 / 29.0
        descriptionLabel.textAlignment = .center
        descriptionLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(descriptionLabel)

        hintLabel.numberOfLines = 2
        hintLabel.textAlignment = .center
        hintLabel.isHidden = true
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hintLabel)

        subtextLabel.font = .monospacedSystemFont(ofSize: 24, weight: .medium)
        subtextLabel.textColor = UIColor.white.withAlphaComponent(0.35)
        subtextLabel.numberOfLines = 2
        subtextLabel.textAlignment = .center
        subtextLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(subtextLabel)

        // Hint collapses to zero height on pages without one.
        hintHeightZero = hintLabel.heightAnchor.constraint(equalToConstant: 0)
        hintHeightZero.isActive = true

        NSLayoutConstraint.activate([
            iconContainer.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconContainer.widthAnchor.constraint(equalToConstant: 540),
            iconContainer.heightAnchor.constraint(equalToConstant: 540),

            iconView.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),
            captionPreview.leadingAnchor.constraint(equalTo: iconContainer.leadingAnchor),
            captionPreview.trailingAnchor.constraint(equalTo: iconContainer.trailingAnchor),
            captionPreview.topAnchor.constraint(equalTo: iconContainer.topAnchor),
            captionPreview.bottomAnchor.constraint(equalTo: iconContainer.bottomAnchor),

            hintLabel.topAnchor.constraint(equalTo: iconContainer.bottomAnchor, constant: 12),
            hintLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            hintLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 700),
            hintLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 32),
            hintLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -32),

            // Pinned under the panel whatever the image, as tvOS Settings does.
            descriptionLabel.topAnchor.constraint(equalTo: bottomAnchor),
            descriptionLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            descriptionLabel.trailingAnchor.constraint(equalTo: trailingAnchor),

            subtextLabel.topAnchor.constraint(equalTo: descriptionLabel.bottomAnchor, constant: 12),
            subtextLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            subtextLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 700)
        ])
    }

    /// Pages that show a page-level instruction under the icon.
    private func hint(for page: SettingsPage) -> String? {
        switch page {
        case .libraries, .liveTVFavorites: return "Long press to re-arrange items"
        default:         return nil
        }
    }

    /// Reorder-style hint: an up/down glyph + text, dim like the description.
    private func hintAttributed(_ text: String) -> NSAttributedString {
        let color = UIColor.white.withAlphaComponent(0.5)
        let result = NSMutableAttributedString()
        let cfg = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
        if let img = UIImage(systemName: "arrow.up.arrow.down", withConfiguration: cfg)?
            .withTintColor(color, renderingMode: .alwaysOriginal) {
            let attachment = NSTextAttachment()
            attachment.image = img
            result.append(NSAttributedString(attachment: attachment))
            result.append(NSAttributedString(string: "  "))
        }
        result.append(NSAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: 24, weight: .medium),
            .foregroundColor: color
        ]))
        return result
    }

    /// Set the page icon (matching `pageInfo(for:)`). Crossfades when animated
    /// (on a page change), like the SwiftUI panel's symbol-replace transition.
    func configure(page: SettingsPage, animated: Bool = false) {
        let info = SettingsDescriptorStore.pageInfo(for: page)
        let color = info.color
        let apply = {
            self.iconContainer.backgroundColor = color.withAlphaComponent(0.18)
            self.iconView.image = UIImage(systemName: info.icon)
            self.iconView.tintColor = color
        }
        if animated {
            UIView.transition(with: iconContainer, duration: 0.3, options: .transitionCrossDissolve, animations: apply)
        } else {
            apply()
        }

        // Page-level instruction under the icon (collapses when none).
        if let text = hint(for: page) {
            hintLabel.attributedText = hintAttributed(text)
            hintLabel.isHidden = false
            hintHeightZero.isActive = false
        } else {
            hintLabel.attributedText = nil
            hintLabel.isHidden = true
            hintHeightZero.isActive = true
        }
    }

    /// Update the per-row description (crossfade), keyed by `focusedSettingId`.
    func show(id: String?, subtext: String? = nil) {
        let descriptor = id.flatMap { SettingsDescriptorStore.descriptor(for: $0) }
        shownId = id
        refreshCaptionPreview()
        UIView.transition(with: self, duration: 0.25, options: .transitionCrossDissolve) {
            self.descriptionLabel.text = descriptor?.description ?? " "
            self.descriptionLabel.alpha = descriptor != nil ? 1 : 0
            self.subtextLabel.text = subtext
            self.subtextLabel.isHidden = (subtext == nil)
        }
    }

    /// Shows the sample caption while a brightness or size row has focus.
    private func refreshCaptionPreview() {
        let brightness: Int, scale: CGFloat
        switch shownId {
        case SubtitleBrightness.sdrKey?: (brightness, scale) = (SubtitleBrightness.percent(hdr: false), 1)
        case SubtitleBrightness.hdrKey?: (brightness, scale) = (SubtitleBrightness.percent(hdr: true), 1)
        case SubtitleSize.settingKey?: (brightness, scale) = (100, CGFloat(SubtitleSize.percent) / 100)
        default:
            captionPreview.isHidden = true
            iconView.isHidden = false
            return
        }
        previewBox?.removeFromSuperview()
        let box = CaptionBoxView(body: .text(CaptionOverlayView.previewText),
                                 style: SubtitleStylePreset.effectiveStyle,
                                 brightness: CGFloat(brightness) / 100,
                                 sizeScale: scale)
        box.apply(pointSize: 36)
        let size = box.fittingSize(maxWidth: 500)
        box.frame = CGRect(x: ((540 - size.width) / 2).rounded(), y: ((540 - size.height) / 2).rounded(),
                           width: size.width, height: size.height)
        captionPreview.addSubview(box)
        previewBox = box
        captionPreview.isHidden = false
        iconView.isHidden = true
    }
}
