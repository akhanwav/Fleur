// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

//
//  UniversalPlayerViewModel.swift
//  Rivulet
//
//  ViewModel managing VOD playback state
//

import SwiftUI
import Combine
import UIKit
import Sentry
import AVFoundation
import AVKit

// MARK: - Post-Video State
//
// Track memory (audio + subtitle intent, resolution, migration) lives in
// Services/Plex/Playback/TrackIntent.swift.

/// State machine for post-video summary experience
enum PostVideoState: Equatable {
    case hidden
    case loading
    case showingEpisodeSummary
    /// A show's latest available episode ended: `UniversalPlayerViewModel.endCard`.
    case showingEndCard
}

/// The end card: "You're all caught up on <show>", with related titles to
/// open and the way back to the show.
struct EndCardContent {
    let title: String
    let related: [MediaItem]
    /// Back to Show; nil when the show could not be read.
    let show: MediaItem?
}

/// Seek indicator shown briefly when user taps left/right to skip
enum SeekIndicator: Equatable {
    case forward(Int)   // seconds skipped forward
    case backward(Int)  // seconds skipped backward

    var systemImage: String {
        let base: String
        switch self {
        case .forward: base = "goforward"
        case .backward: base = "gobackward"
        }
        // SF Symbols only ships numbered variants for these magnitudes; fall
        // back to the plain glyph for anything else so we never render a
        // missing-symbol box.
        let numbered: Set<Int> = [5, 10, 15, 30, 45, 60, 75, 90]
        let magnitude = abs(seconds)
        return numbered.contains(magnitude) ? "\(base).\(magnitude)" : base
    }

    var seconds: Int {
        switch self {
        case .forward(let s), .backward(let s): return s
        }
    }

    /// The glyph with the number in it: the numbered symbol where SF Symbols
    /// has one, else the plain arrow with the number drawn where the symbol
    /// would put it (20 seconds has none).
    func image(pointSize: CGFloat, weight: UIImage.SymbolWeight) -> UIImage? {
        let configuration = UIImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        if let numbered = UIImage(systemName: systemImage, withConfiguration: configuration),
           systemImage.contains(".") { return numbered }
        // The plain arrow draws a lighter ring than the numbered ones: one
        // weight up matches them.
        let heavier = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .bold)
        guard let arrow = UIImage(systemName: systemImage, withConfiguration: heavier) else { return nil }
        let number = "\(abs(seconds))" as NSString
        let size = arrow.size
        // Sized and weighted like the numbers inside goforward.10/.30.
        let font = UIFont.systemFont(ofSize: pointSize * 0.47, weight: .bold)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.black]
        let textSize = number.size(withAttributes: attributes)
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = max(format.scale, 2)
        let drawn = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            arrow.withTintColor(.black).draw(in: CGRect(origin: .zero, size: size))
            number.draw(at: CGPoint(x: (size.width - textSize.width) / 2,
                                    y: (size.height - textSize.height) / 2 + size.height * 0.04),
                        withAttributes: attributes)
        }
        return drawn.withRenderingMode(.alwaysTemplate)
    }
}

@MainActor
final class UniversalPlayerViewModel: ObservableObject {

    // MARK: - Published State

    @Published private(set) var playbackState: UniversalPlaybackState = .idle {
        didSet {
            // Mirror playback lifecycle onto the Sentry App Hang scope so a
            // main-thread hang during e.g. loading/buffering is attributable.
            // See RIVULET-41 and AppHangContext.
            guard playbackState != oldValue else { return }
            AppHangContext.setPlaybackState(playbackState.appHangLabel)
        }
    }
    @Published private(set) var currentTime: TimeInterval = 0 {
        didSet { if case .playing = playbackState { lastPlayedTime = currentTime } }
    }
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var isBuffering = false
    @Published private(set) var errorMessage: String?

    @Published var showControls = true {
        didSet {
            // Focus mode cannot outlive visible controls.
            if !showControls { controlsFocusActive = false }
        }
    }

    /// True while the focus engine is navigating the transport bar's
    /// buttons (Subtitles/Audio/Info/Skip). While active, the SwiftUI
    /// content layer is not focusable, directional input is left to the
    /// focus engine, and controls do not auto-hide.
    @Published var controlsFocusActive = false
    /// The scrub bar itself holds focus (a subset of `controlsFocusActive`).
    var scrubberOwnsFocus = false
    @Published var isScrubbing = false

    /// True while iPod-style circular clickpad rotation is actively
    /// driving the scrub (see `handleWheelScrub(by:)`). Distinct from
    /// `isScrubbing`, which also covers swipe/click-step scrubbing — this
    /// flag is only for the wheel-specific ring indicator in
    /// `PlayerProgressBarView`. Cleared 0.8s after the last rotation tick,
    /// or immediately on `commitScrub()` / `cancelScrub()`.
    @Published private(set) var wheelScrubbing = false

    /// Every image the player loads picks its URL here. A Plex path is
    /// server-relative and needs the server and token; a provider's art is
    /// already absolute and never gets a Plex token.
    private func artworkURL(plex: () -> URL?, provider: (ProviderPlayback) -> URL?) -> URL? {
        switch source {
        case .plex: return plex()
        case .provider(let playback): return provider(playback)
        }
    }

    /// A Plex server-relative image path with the token.
    private func plexImageURL(_ path: String?) -> URL? {
        guard let path else { return nil }
        return URL(string: "\(serverURL)\(path)?X-Plex-Token=\(authToken)")
    }

    /// Now Playing artwork: an episode shows its season or show poster.
    var nowPlayingArtworkURL: URL? {
        artworkURL(
            plex: {
                let path = metadata.type == "episode"
                    ? metadata.parentThumb ?? metadata.grandparentThumb ?? metadata.thumb
                    : metadata.thumb ?? metadata.art
                return plexImageURL(path)
            },
            provider: { $0.item.grandparentArtwork?.poster ?? $0.item.artwork.poster ?? $0.item.artwork.thumbnail }
        )
    }

    @Published var shouldDismiss = false  // Used to request player dismissal on tvOS
    @Published var compatibilityNotice: String?

    // MARK: - Seek Indicator State
    /// Shows a brief indicator when user taps left/right to skip 10 seconds
    @Published var seekIndicator: SeekIndicator?
    /// The centered icon's own, shorter half of the seek indicator's life —
    /// the progress bar (gated on `seekIndicator != nil`) stays up longer.
    /// A separate flag so the two can have separate durations without either
    /// touching `showControls`/`railVisible`.
    @Published private(set) var seekIconVisible = false

    // MARK: - Chapter Thumbnails
    private var chapterThumbnails: [Int: Data] = [:]  // index → image data

    /// Part whose BIF is currently held by PlexThumbnailService. Tracked so the
    /// outgoing item's BIF can be released on teardown and across episode swaps —
    /// a BIF holds every trickplay frame of the item, so a binge would otherwise
    /// accumulate them for the process lifetime.
    private(set) var preloadedThumbnailPartId: Int?

    /// Where scrub stills come from: the Plex server's BIF, or frames the
    /// engine decodes from the playing file.
    enum ScrubThumbnailSource { case server, engine }

    /// The engine decode loop. One decode runs at a time (each one seeks the
    /// file, a range request when it is remote); a scrub that moves meanwhile
    /// parks its time in `pendingEngineThumbnailTime`, the next decode.
    private var engineThumbnailTask: Task<Void, Never>?
    private var pendingEngineThumbnailTime: TimeInterval?

    // MARK: - Skip Marker State
    @Published private(set) var activeMarker: PlexMarker?
    @Published private(set) var showSkipButton = false
    private var hasSkippedIntro = false
    private var skippedCreditsIds: Set<Int> = []  // Track skipped credits by ID (can have multiple)
    private var skippedCommercialIds: Set<Int> = []  // Track skipped commercials by ID
    private var skippedRecapIds: Set<Int> = []  // Track skipped recaps by ID (IntroDB backup)
    private var hasTriggeredPostVideo = false

    // MARK: - Auto-Skip Countdown State
    /// Current countdown value (5...4...3...2...1), 0 means no countdown active.
    /// Runs only when the matching Auto-Skip setting (Intro/Credits/Ads) is on;
    /// drives the pill's "· N" suffix and auto-skips the active marker at 0.
    @Published var skipCountdownSeconds: Int = 0
    private var skipCountdownTimer: Timer?
    private let skipCountdownDelaySeconds: Int = 5
    /// Tracks if the user cancelled the auto-skip countdown for the CURRENT
    /// marker (Menu press): keeps the manual pill up without restarting the
    /// countdown. Reset when the active marker clears or the user seeks back.
    private var userDeclinedAutoSkip = false
    @Published var scrubTime: TimeInterval = 0

    // MARK: - Post-Video State
    @Published var postVideoState: PostVideoState = .hidden
    @Published private(set) var nextEpisode: PlexMetadata?
    /// Set once the next episode has been RESOLVED EARLY for the current episode
    /// (driven by Aether's first non-nil currentAVPlayer). Guards the fetch so
    /// it runs once per episode even though currentAVPlayer re-emits on every
    /// Aether internal AVPlayer swap. Reset on episode change in playNextEpisode().
    private var nextEpisodeResolvedEarly = false
    /// Guards the Up Next panel list load so it runs once per item off the
    /// first `.playing` transition. Reset on item change alongside
    /// `nextEpisodeResolvedEarly`.
    private var upNextEpisodesLoaded = false
    /// Current season's episodes (sorted by index) for the Up Next panel. When
    /// the current episode is a season finale, the next season's opener is
    /// appended so the panel can still show an up-next row. Populated by
    /// `loadUpNextEpisodes()`, hooked off `resolveNextEpisodeEarlyIfNeeded()`;
    /// cleared on episode swap in `playNextEpisode()`.
    @Published private(set) var upNextEpisodes: [PlexMetadata] = []
    /// Cast for the Insights rail panel. TMDB credits primary (headshots +
    /// character names for anything with a tmdb guid), Plex Role fallback
    /// for home media / unmatched items. Loaded once per item by the
    /// container's $itemGeneration sink; reset on item swap.
    @Published private(set) var insightsCast: [MediaPerson] = []
    /// Trivia for the Insights rail panel's Trivia section (P2a, read-only).
    /// `nil` = no trivia available (title uncovered / network failure) —
    /// the panel renders no Trivia section at all, same graceful-absent
    /// rule as `insightsCast`. Loaded in the same per-item flow as cast by
    /// `loadInsightsTrivia()`; reset on item swap.
    @Published private(set) var insightsTrivia: TitleTrivia?
    #if DEBUG
    /// Stands in for the Worker's trivia, which the simulator can't fetch.
    func debugSetInsightsTrivia(_ trivia: TitleTrivia?) { insightsTrivia = trivia }
    #endif
    /// Fact ids the Worker has auto-hidden after enough user reports.
    /// Fetched alongside trivia; empty on any failure (fail-open — showing
    /// a fact is acceptable, failing closed is not required for this list).
    @Published private(set) var suppressedTriviaIDs: Set<String> = []
    /// Item keys we've already asked the pipeline to generate this session — fire once.
    private var requestedInsightKeys: Set<String> = []
    /// Cancels the mid-playback trivia re-check on item swaps or player teardown.
    private var insightsRecheckTask: Task<Void, Never>?
    @Published var countdownSeconds: Int = 0
    /// The user closed Up Next on this episode: nothing autoplays, and at the
    /// end the player closes onto the show's page. Reset per episode.
    private var upNextDeclined = false
    /// Set when this episode ended with Up Next declined; the player opens
    /// the show's page once it has closed.
    private(set) var showPageAfterExit: String?
    /// What the end card offers while `postVideoState == .showingEndCard`.
    @Published private(set) var endCard: EndCardContent?
    /// A title the end card chose; the player opens its page once it has closed.
    private(set) var detailAfterExit: MediaItem?
    /// Closes the end card after `endCardSeconds` unless the person moves on it.
    private var endCardTimer: Task<Void, Never>?
    /// The end card was shown and closed for this item: not offered again at its end.
    private var endCardClosed = false
    /// The stream reached its end under Up Next or the end card: closing the
    /// card has nothing left to return to, so it closes the player.
    private var playbackFinishedUnderCard = false
    static let endCardSeconds = 15

    /// What `countdownSeconds` started at. The one resolved copy of the
    /// autoplay setting — read it, don't re-derive it from UserDefaults.
    @Published private(set) var countdownTotalSeconds: Int = 0
    @Published var isCountdownPaused: Bool = false
    private var countdownTimer: Timer?
    /// Episodes played since the remote last started one, counting that one.
    private var episodesInARow = 1
    @Published var scrubThumbnail: UIImage?
    @Published private(set) var scrubSpeed: Int = 0  // -8...8 shuttle level (0 = not shuttling); see ShuttleGrammar
    private var scrubStartTime: Date?  // When scrubbing started (for YouTube-style acceleration)
    @Published private(set) var audioTracks: [MediaTrack] = []
    @Published private(set) var subtitleTracks: [MediaTrack] = []
    @Published private(set) var currentAudioTrackId: Int?
    @Published private(set) var currentSubtitleTrackId: Int?
    /// Active skip-back subtitle window, if the user is currently
    /// inside one. Cleared (without reverting) by any user-initiated
    /// absolute seek, manual subtitle-track change, or stopPlayback.
    private var replayWindow: ReplayWindowLogic?
    private var compatibilityNoticeTimer: Timer?
    private nonisolated(unsafe) var userActivity: NSUserActivity?

    // MARK: - Player Instance

    /// AVPlayer used for all playback paths (direct, remuxed HLS, Plex HLS)
    @Published private(set) var player: AVPlayer?

    /// HLS manifest enricher — injects audio/subtitle track labels into the master playlist.
    /// Must be retained for the lifetime of the AVURLAsset.
    private var hlsManifestEnricher: HLSManifestEnricher?
    /// Set while the HLS origin's certificate fails system trust; see `prepareHLSRelay`.
    private var hlsRelay: HLSTrustRelay?

    /// KVO observers
    private var rateObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var itemStatusObservation: NSKeyValueObservation?
    private var timeObserver: Any?
    // Non-isolated reference for cleanup in deinit
    private nonisolated(unsafe) var _playerForCleanup: AVPlayer?
    private nonisolated(unsafe) var _timeObserverForCleanup: Any?

    /// The VOD player: AetherEngine, surfaced through a PlayerProtocol
    /// adapter. @Published to drive internal subscriptions that rebind the
    /// underlying AVPlayer on every Aether internal reload (audio-track
    /// switch, background reopen).
    @Published private(set) var aetherPlayer: AetherPlayer?

    /// The playing item's presentation size, mirrored from `aetherPlayer` so
    /// SwiftUI actually observes it (see the subscription in the bind block).
    /// `.zero` before the first frame and on the AVPlayer/hls route.
    @Published private(set) var videoSize: CGSize = .zero

    /// Cue store for the subtitle overlay. Fed from AetherPlayer's cue/clock
    /// publishers in bindAetherPublishers(); rendered by `CaptionOverlayView`,
    /// which PlayerContainerViewController mounts above the video surface.
    let aetherSubtitleModel = SubtitleModel()
    /// The active ASS/SSA track's script, for the caption overlay's libass layer.
    @Published private(set) var assTrack: ASSTrackSource?

    /// Local content filter (VidAngel/ClearPlay-style). Mutes language found in
    /// the title's subtitle file or on screen, and skips scenes from imported
    /// MCF/EDL lists. VOD only. Fed time + active cue text from the observers
    /// below; its `isFilterMuting` output is mirrored onto the active player.
    let contentFilter = ContentFilterManager()
    /// Why the filter can't mute language on this title right now; nil when it can.
    @Published private(set) var contentFilterNotice: String?
    /// The subtitle track the filter is reading without showing it; the user's subtitles are off.
    @Published private(set) var silentSubtitleTrackId: Int?
    /// Reads image subtitle cues (PGS, VobSub) for the content filter.
    private let subtitleImageReader = SubtitleImageReader()
    /// False until the engine's load returns: its default-subtitle pick runs last and must not be pre-empted.
    private var aetherLoadReturned = false

    // MARK: - Subtitle delay (OSD stepper, sticky per item)

    /// Persistence key for this item's sticky subtitle adjustments (delay and
    /// height). Shared by both, so a title carries one identity.
    var subtitleMediaKey: String { "plex:\(metadata.ratingKey ?? "unknown")" }

    /// This item's height adjustment in stepper units. Published so both
    /// overlays re-render on a step, and reloaded per item like the delay.
    @Published private(set) var subtitleHeightUnits: Int = 0

    /// Steps the height and persists it for this ratingKey. Applied to BOTH
    /// routes, same as the delay stepper, so it survives a mid-playback route
    /// change.
    /// `lowest` is the overlay's lowest useful value: past it captions are
    /// already on the TV-safe edge and a press would only change the number.
    func adjustSubtitleHeight(bySteps steps: Int, lowest: Int = -SubtitleAdjustments.heightUnitMax) {
        SubtitleAdjustments.setHeightUnits(max(subtitleHeightUnits + steps, lowest),
                                           forMediaKey: subtitleMediaKey)
        subtitleHeightUnits = SubtitleAdjustments.heightUnits(forMediaKey: subtitleMediaKey)
    }

    /// Whether this playback is HDR or Dolby Vision, which keeps its own
    /// subtitle brightness. A quality step re-encodes to SDR.
    var isHDRPlayback: Bool {
        guard activeStreamPlan.step == nil, let format = metadata.hdrFormatDisplay else { return false }
        return !format.isEmpty
    }

    /// Text caption brightness for this playback, in percent
    /// (`SubtitleBrightness`). Reloaded per item, since an episode or the
    /// next title may be the other range.
    @Published private(set) var subtitleBrightnessPercent: Int = SubtitleBrightness.maximum

    func adjustSubtitleBrightness(bySteps steps: Int) {
        let next = SubtitleBrightness.stepped(subtitleBrightnessPercent, by: steps)
        SubtitleBrightness.set(next, hdr: isHDRPlayback)
        subtitleBrightnessPercent = next
    }

    /// Current subtitle delay in seconds; positive = subtitles appear later.
    var subtitleDelaySeconds: Double { aetherSubtitleModel.delaySeconds }

    /// Steps the delay and persists it for this ratingKey, so the item reopens
    /// where the user left it. Applied to BOTH routes (the model drives the
    /// aether overlay, the manager the HLS overlay) so the stepper works
    /// wherever the item routed — and keeps working across a mid-playback
    /// route change.
    func adjustSubtitleDelay(bySteps steps: Int) {
        let raw = aetherSubtitleModel.delaySeconds + Double(steps) * SubtitleAdjustments.delayStep
        let value = SubtitleAdjustments.roundedDelay(raw)
        aetherSubtitleModel.delaySeconds = value
        SubtitleAdjustments.setDelay(value, forKey: subtitleMediaKey)
    }

    /// Loads this item's stored delay into both pipelines. Called on every
    /// playback setup, including next-episode swaps on this same instance.
    private func loadStoredSubtitleDelay() {
        let value = SubtitleAdjustments.delay(forKey: subtitleMediaKey)
        aetherSubtitleModel.delaySeconds = value
        subtitleHeightUnits = SubtitleAdjustments.heightUnits(forMediaKey: subtitleMediaKey)
        subtitleBrightnessPercent = SubtitleBrightness.percent(hdr: isHDRPlayback)
        // Stream preparation runs more than once per file; only a new file
        // starts detection over.
        if letterboxFileKey != letterboxDetectedFile {
            letterboxTask?.cancel()
            letterboxTask = nil
            letterboxDetectedFile = nil
            bakedLetterbox = letterboxFileKey.flatMap(LetterboxCache.value(forKey:)) ?? .none
        }
    }

    /// The playing copy's display size from Plex: coded dimensions, widened
    /// to the display aspect ratio for an anamorphic file. `.zero` if unknown.
    private var plexVideoSize: CGSize {
        guard let media = metadata.Media?.first,
              let width = media.width, let height = media.height, width > 0, height > 0 else { return .zero }
        let coded = CGSize(width: width, height: height)
        guard let ratio = media.aspectRatio, ratio > 0,
              abs(ratio - coded.width / coded.height) / ratio > 0.05 else { return coded }
        return CGSize(width: coded.height * ratio, height: coded.height)
    }

    // MARK: - Black bars baked into the picture

    /// Black bars encoded into the playing file's frames, for Below Picture.
    @Published private(set) var bakedLetterbox: BakedLetterbox = .none
    private var letterboxTask: Task<Void, Never>?
    /// The file detection last ran (or is running) for.
    private var letterboxDetectedFile: String?

    /// One entry per file: two copies of a title can be framed differently.
    private var letterboxFileKey: String? {
        guard case .plex = source, let partId = metadata.Media?.first?.Part?.first?.id else { return nil }
        return "\(subtitleMediaKey):\(partId)"
    }

    /// Samples five frames once per file, a few seconds into playback, and
    /// caches what they agree on. Aether only: the frames come from the
    /// engine's scrub reader, which yields while playback is starved.
    private func detectBakedLetterbox(using player: AetherPlayer) {
        guard let key = letterboxFileKey, key != letterboxDetectedFile else { return }
        letterboxDetectedFile = key
        if let cached = LetterboxCache.value(forKey: key) {
            bakedLetterbox = cached
            return
        }
        letterboxTask = Task { @MainActor [weak self, weak player] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, let player, !Task.isCancelled else { return }
            let total = self.duration
            guard total > 120 else { return }
            var judged: [BakedLetterbox] = []
            var read = 0
            for fraction in [0.15, 0.3, 0.45, 0.6, 0.75] {
                guard !Task.isCancelled, self.aetherPlayer === player else { return }
                guard let frame = await player.scrubFrame(atSeconds: total * fraction, maxWidth: 320) else { continue }
                read += 1
                if let bands = LetterboxDetector.bands(in: frame) { judged.append(bands) }
            }
            guard !Task.isCancelled, self.aetherPlayer === player, read >= 3 else { return }
            let result = LetterboxDetector.combine(judged)
            LetterboxCache.set(result, forKey: key)
            self.bakedLetterbox = result
        }
    }

    // MARK: - Audio sync (OSD stepper, one global value shared with Settings)

    /// The audio sync offset in ms, applied to every title — the same value
    /// Settings → Playback reads and writes (`AudioSyncAdjustments`), mirrored
    /// here so the Audio panel can show and step it live. aether route only.
    @Published private(set) var audioSyncOffsetMs: Int = 0

    /// True from right when a debounced change reaches the engine until the
    /// reload it causes actually finishes — the Audio panel shows "Applying…"
    /// in place of the value so the reload (a full source reopen on the
    /// loopback route, not a lightweight re-anchor) doesn't read as a frozen
    /// video. Cleared by `updatePlaybackState` observing the reload's own
    /// buffering come back to a settled state (see `audioSyncReloadObserved`);
    /// `audioSyncApplyingTimer` is only a fallback for a reload that never
    /// visibly buffers (already fast, e.g. on a local server).
    @Published private(set) var isApplyingAudioSync = false

    private var audioSyncDebounceTimer: Timer?
    private var audioSyncApplyingTimer: Timer?
    /// True once a `.loading`/`.buffering` state has been seen WHILE
    /// `isApplyingAudioSync` is true — i.e. this particular reload has
    /// actually started disrupting playback, not just been requested. Only
    /// then does a later settled state count as that SAME reload finishing;
    /// without this gate, a settled state already true at the moment
    /// `setAudioDelay` was called (before any buffering appears) would clear
    /// the flag immediately, before the reload it's meant to cover even began.
    private var audioSyncReloadObserved = false
    /// Time to let a burst of presses settle before telling the engine.
    private static let audioSyncDebounceDelay: TimeInterval = 1.5
    /// Fallback only: clears "Applying…" if no buffering excursion is ever
    /// observed (the reload finished too fast to show one).
    private static let audioSyncApplyingNoteDuration: TimeInterval = 2.0
    /// How long the stall tracker ignores buffering after a reload: longer
    /// than a seek's grace (`StallTracker.grace`) and past `StallTracker.
    /// longStall` — a slow-but-successful reload on a remote server must not
    /// itself read as the stall that trips Auto quality's step-down, which
    /// would stop the engine out from under its own in-flight reload (the
    /// actual cause of a later apply "failing": the reload was fine, this
    /// tracker wasn't told to expect it).
    private static let audioSyncReloadGrace: TimeInterval = 12

    /// Steps the GLOBAL offset — the same value Settings shows — and updates
    /// the DISPLAYED value immediately, so every press feels responsive. The
    /// engine call is debounced: on the loopback route (Rivulet's default for
    /// direct play) `setAudioDelay` is a full source reopen, not an in-place
    /// correction, so applying every press live let a burst of presses queue
    /// overlapping reloads and break playback. Guarded on `aetherPlayer` here
    /// too (not just in the panel that hides this stepper on the hls route):
    /// a held button's closure can't observe a mid-hold route change.
    func adjustAudioSync(bySteps steps: Int) {
        guard aetherPlayer != nil else { return }
        AudioSyncAdjustments.setGlobalDefaultMs(AudioSyncAdjustments.globalDefaultMs + steps * AudioSyncAdjustments.stepMs)
        audioSyncOffsetMs = AudioSyncAdjustments.globalDefaultMs
        scheduleDebouncedAudioSyncApply()
    }

    /// Zeroes the global offset. A no-op when it's already 0, so it can't
    /// trigger a pointless reload.
    func resetAudioSyncToZero() {
        guard aetherPlayer != nil, AudioSyncAdjustments.globalDefaultMs != 0 else { return }
        AudioSyncAdjustments.setGlobalDefaultMs(0)
        audioSyncOffsetMs = 0
        scheduleDebouncedAudioSyncApply()
    }

    /// Fit/fill, global and immediate. Published so `UniversalPlayerView`
    /// re-renders `AVPlayerLayerView` with the new gravity on the hls route;
    /// the aether route is applied directly to `AetherPlayer` below.
    @Published private(set) var videoZoomMode: VideoZoomMode = VideoZoomAdjustment.mode

    /// Cycles Fit/Fill. A plain display-layer property, not a pipeline
    /// reload like Audio Sync, so every press applies immediately with no
    /// debounce.
    func adjustVideoZoom(bySteps steps: Int) {
        let next = VideoZoomAdjustment.advanced(bySteps: steps)
        VideoZoomAdjustment.mode = next
        videoZoomMode = next
        aetherPlayer?.videoGravity = next.gravity
    }

    private func scheduleDebouncedAudioSyncApply() {
        audioSyncDebounceTimer?.invalidate()
        let timer = Timer(timeInterval: Self.audioSyncDebounceDelay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyAudioSyncNow()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        audioSyncDebounceTimer = timer
    }

    /// Fires once presses have settled: tells the engine, and shows
    /// "Applying…" until `updatePlaybackState` sees the reload actually
    /// finish (or, failing that, the fallback timer below).
    private func applyAudioSyncNow() {
        guard let ap = aetherPlayer else { return }
        isApplyingAudioSync = true
        audioSyncReloadObserved = false
        // Must be told BEFORE setAudioDelay, not after: the reload's own
        // buffering can start within the same runloop turn.
        stallTracker.noteExpectedPause(at: Date(), quietFor: Self.audioSyncReloadGrace)
        ap.setAudioDelay(Double(audioSyncOffsetMs) / 1000.0)

        audioSyncApplyingTimer?.invalidate()
        let timer = Timer(timeInterval: Self.audioSyncApplyingNoteDuration, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isApplyingAudioSync = false
                self?.audioSyncReloadObserved = false
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        audioSyncApplyingTimer = timer
    }

    /// Called from `updatePlaybackState` on every transition. Only a settled
    /// state (playing/paused) AFTER this specific reload has shown itself as
    /// buffering counts as that reload finishing — a settled state that was
    /// already true the instant `setAudioDelay` was called (before any
    /// buffering appears) must not clear the flag before the reload it's
    /// meant to cover has even begun.
    private func trackAudioSyncReloadCompletion(_ state: UniversalPlaybackState) {
        guard isApplyingAudioSync else { return }
        if state == .loading || state == .buffering {
            audioSyncReloadObserved = true
        } else if audioSyncReloadObserved, state == .playing || state == .paused {
            audioSyncApplyingTimer?.invalidate()
            audioSyncApplyingTimer = nil
            isApplyingAudioSync = false
            audioSyncReloadObserved = false
        }
    }

    /// Loads the global offset BEFORE the engine load, so
    /// `runAetherLoadWithDeadline` can start the engine with it already set
    /// (free — no reload cost) instead of correcting it with a live
    /// `setAudioDelay` call right after. Called on every playback setup,
    /// including next-episode swaps, same as `loadStoredSubtitleDelay`.
    private func loadStoredAudioSync() {
        audioSyncOffsetMs = AudioSyncAdjustments.globalDefaultMs
    }

    // MARK: - Metadata

    private(set) var metadata: PlexMetadata {
        // Subtitles stored on the Apple TV for this title are its tracks too,
        // after the server's own, whichever path replaced the item.
        // The assignment must stay here: Swift skips the observer only for an
        // assignment made in the observer's own body. Made from a method it
        // calls, it re-enters didSet and recurses until the stack overflows
        // (the crash at every play start in 9bd887eb).
        didSet {
            if let media = mediaWithLocalSubtitles() { metadata.Media = media }
        }
    }

    /// `metadata`'s versions with this title's stored subtitles listed, nil
    /// when that changes nothing.
    private func mediaWithLocalSubtitles() -> [PlexMedia]? {
        guard case .plex = source, let media = metadata.Media else { return nil }
        let injected = LocalSubtitleStore.injecting(
            into: media, server: LocalSubtitleStore.serverKey(serverURL: serverURL), ratingKey: metadata.ratingKey)
        return LocalSubtitleStore.sameStreams(injected, media) ? nil : injected
    }

    /// After a subtitle is stored: list it now.
    private func injectLocalSubtitles() {
        if let media = mediaWithLocalSubtitles() { metadata.Media = media }
    }
    /// Plex `Media.id` of the version playing, kept so a metadata refresh keeps it.
    private(set) var playingMediaID: String?
    /// That version's position in server order; Plex's transcoder picks by `mediaIndex`.
    private(set) var playingMediaServerIndex = 0
    /// True when the user picked a version; only then does Up Next hold a tier.
    private let pickedVersion: Bool
    /// This item's version rule before any quality cap: the explicit pick, or best / Up Next tier.
    private var baseVersionChoice: VersionChoice
    /// The picked file's tier, read once so Up Next can't step down episode by episode.
    private var upNextTier: Int?
    /// Bumped whenever `metadata` is swapped to a different playable item
    /// on this same view-model instance (e.g. `playNextEpisode()`), as
    /// opposed to in-place field fills like `fetchFullMetadataIfNeeded()`
    /// completing parent keys for the *same* item. UI that caches
    /// per-item state (e.g. the progress bar's filmstrip tiles) should
    /// observe this to know when to reset, since `metadata` itself isn't
    /// `@Published` and its `ratingKey` is the only reliable identity
    /// signal across a swap.
    @Published private(set) var itemGeneration = 0
    var title: String { metadata.title ?? "Unknown" }
    var subtitle: String? {
        if metadata.type == "episode" {
            let show = metadata.grandparentTitle ?? ""
            let season = metadata.parentIndex.map { "S\($0)" } ?? ""
            let episode = metadata.index.map { "E\($0)" } ?? ""
            return "\(show) \(season)\(episode)"
        }
        return metadata.year.map { String($0) }
    }

    /// The rail's lines: an episode's show large, with "S1 · E3 · Name"
    /// above it (only the name for a special); a movie's title with its year
    /// after it on the same line, and nothing above.
    var railTitleLines: (title: String, eyebrow: String?, year: Int?) {
        guard metadata.type == "episode" else { return (title, nil, metadata.year) }
        let lines = Self.episodeRailLines(show: metadata.grandparentTitle, episode: metadata.title,
                                          season: metadata.parentIndex, number: metadata.index)
        return (lines.title, lines.eyebrow, nil)
    }

    nonisolated static func episodeRailLines(show: String?, episode: String?, season: Int?, number: Int?)
        -> (title: String, eyebrow: String?) {
        let name = episode.flatMap { $0.isEmpty ? nil : $0 }
        guard let show, !show.isEmpty else { return (name ?? "Unknown", nil) }
        guard let season, season > 0, let number else { return (show, name) }
        return (show, (["S\(season)", "E\(number)"] + [name].compactMap { $0 }).joined(separator: " · "))
    }

    // MARK: - Private State

    private var cancellables = Set<AnyCancellable>()

    /// Subscriptions on the AetherPlayer, kept apart from `cancellables` so a
    /// re-bind can drop the previous set. `startWithFallback` REUSES one
    /// AetherPlayer across episodes and calls `bindAetherPublishers` again for
    /// each, so without this every swap added a second copy of all fourteen
    /// sinks: N episodes in, one engine tick ran `checkMarkers` N times.
    private var aetherCancellables = Set<AnyCancellable>()

    /// True from the moment `playNextEpisode()` commits to the next item until
    /// its playback has actually started. A terminal `.ended` that lands in
    /// this window belongs to the OUTGOING episode: nothing pauses the old
    /// stream while the swap's awaits run, and the reused player's
    /// `stateSubject` is a CurrentValueSubject, so the re-bind in
    /// `startWithFallback` replays whatever it last held. Either one would run
    /// the end-of-playback funnel against the INCOMING episode — marking it
    /// watched and opening Up Next for the episode after it, which is the
    /// double-autoplay users see. `hasTriggeredPostVideo` already holds the
    /// marker path shut across the same window; this is its `.ended` twin.
    ///
    /// It only suppresses engine events as EVIDENCE (see
    /// `currentItemHasStarted`) — the end funnel keys off that, not off this
    /// window, so a stale `.ended` delivered a turn late (Combine's
    /// `receive(on:)` re-dispatches even when already on main) is still
    /// rejected after the window closes.
    private var isSwappingItem = false

    /// Whether the item now loaded has actually begun playing. An item cannot
    /// end before it starts, so this is what makes the end-of-playback funnel
    /// safe: a terminal `.ended` is only ever acted on for an item observed
    /// playing since the last swap. Cleared with `itemGeneration`; set on the
    /// first `.playing` that isn't a stale replay from the outgoing item, and
    /// explicitly at the end of `playNextEpisode()` so the arming never
    /// depends on when the engine happens to publish that state.
    private var currentItemHasStarted = false
    private var controlsTimer: Timer?
    /// During playback the bar fades fast — a swipe or press always brings it
    /// right back, and sitting up any longer reads as sluggish chrome over a
    /// moving picture. AVKit's own 8s (`pausedControlsHideDelay`) is still
    /// right for a static paused frame, where there's no playback racing the
    /// user's ability to read it.
    private let playingControlsHideDelay: TimeInterval = 4
    /// AVKit hides its controls 8s after the last press or focus move.
    private let pausedControlsHideDelay: TimeInterval = 8
    private var scrubTimer: Timer?
    /// Holds the rail at a seek's target until the picture lands there. Fed by
    /// Aether's `seekEvents`; inert on the hls route, whose AVPlayer seek
    /// completion already means landed.
    private var seekHold = SeekHoldLogic()
    /// Target of a relative seek that has not returned yet. A second skip
    /// issued before the first lands builds on this instead of on a
    /// `currentTime` that has not moved yet, which silently dropped it (two
    /// quick Right clicks landing 10s ahead instead of 20s). Matters most on the
    /// hls route, where `currentTime` only moves on the periodic observer.
    private var inFlightRelativeSeekTarget: TimeInterval?
    /// Bumped by every seek, so only the newest relative seek clears the
    /// in-flight target (two targets can be EQUAL when both clamp to an end).
    private var seekGeneration = 0
    private var wheelScrubbingTimer: Timer?
    private let wheelScrubbingIdleDelay: TimeInterval = 0.8
    private var appBecameActiveObserver: Any?
    private var appBackgroundObserver: Any?
    private var appResignActiveObserver: Any?
    /// Token for the block-based `.AVPlayerItemDidPlayToEndTime` observer.
    /// Block observers are keyed by the returned token, not by `self`, so this
    /// has to be stored to be removable.
    private var itemDidPlayToEndObserver: Any?
    private var pausedDueToAppInactive: Bool = false
    private let scrubUpdateInterval: TimeInterval = 0.1  // 100ms updates for smooth scrubbing
    private var seekIndicatorTimer: Timer?
    private var seekIconHideTimer: Timer?
    /// True while a rail panel (Subtitles/Audio/Info/Up Next/Insights) is
    /// presented — set by `PlayerContainerViewController` around
    /// `presentRailPanel`/dismiss so the controls-hide timer can suppress
    /// itself while a panel is up.
    var isRailPanelOpen = false {
        didSet {
            guard isRailPanelOpen != oldValue else { return }
            if !isRailPanelOpen {
                // A panel suspends the controls-hide timer (see
                // `startControlsHideTimer`); closing it has to re-arm, or the
                // rail sits there forever after one Info visit.
                startControlsHideTimer()
            }
        }
    }
    private var aetherStallWatchdogTask: Task<Void, Never>?
    private let aetherStallRecoveryDelay: TimeInterval = 20
    private let aetherStallFailureDelay: TimeInterval = 20

    // MARK: - Playback Context

    let serverURL: String
    let authToken: String
    private(set) var startOffset: TimeInterval?
    /// Where the item comes from. `.plex` is the legacy path; every
    /// `.provider` branch below returns before any Plex request is built.
    private(set) var source: PlaybackSource = .plex

    // MARK: - Progress Reporting

    private let reportingInterval: TimeInterval = 10
    private var lastReportedTime: TimeInterval = 0
    /// `.provider` only: the play session's reporter. Recreated when the
    /// stream (and with it the play session) changes; nil once stopped.
    private var providerReporter: (any ProgressReporter)?
    private var providerReporterStarted = false
    /// The playhead's last position while actually playing in this provider
    /// session. A session that fails ends wherever the broken pipeline got
    /// stuck, so its `stopped` goes out here instead. nil until it plays.
    private var lastPlayedTime: TimeInterval?
    /// Provider reports run in call order: a progress must never reach the
    /// server ahead of the start it follows.
    private var providerReportTail: Task<Void, Never>?

    // MARK: - Minimum-played report gate (Plex only)
    //
    // A few seconds of a quick tap-and-back-out used to be enough to put a
    // title at the front of Continue Watching: reportFinalProgress sends
    // "stopped" at whatever `currentTime` is the moment the player goes
    // away, with no minimum-played floor, and Plex itself creates/updates an
    // On Deck entry from that alone. Applies uniformly to every session,
    // fresh start or resumed: a resumed session stopped under the floor
    // reports nothing, so the saved position and Continue Watching order are
    // left exactly as the server already had them — the accepted trade-off
    // being that such a session's own few seconds of progress are not saved,
    // and next time resumes from the old spot. This does not touch
    // WatchProgressPolicy, the resume prompt's own 10s floor, or Continue
    // Watching's own display rule — only whether PLEX REPORTING fires.

    /// 60s of ACTUAL playback (wall clock, not counting pauses) before a
    /// session may report progress to Plex at all.
    private static let minimumPlayedSecondsBeforeReporting: TimeInterval = 60

    /// Reset at every episode transition (`playNextEpisode`), so a binge's
    /// next episode earns its own 60s rather than inheriting whatever the
    /// outgoing episode had already accumulated.
    private var accumulatedPlayedSeconds: TimeInterval = 0
    private var lastPlayingSampleDate: Date?

    /// `accumulatedPlayedSeconds` plus whatever has elapsed since the last
    /// transition INTO `.playing`, so a long unbroken stretch of playback
    /// doesn't need a state change to cross the gate.
    private var liveAccumulatedPlayedSeconds: TimeInterval {
        guard let lastPlayingSampleDate else { return accumulatedPlayedSeconds }
        return accumulatedPlayedSeconds + Date().timeIntervalSince(lastPlayingSampleDate)
    }

    private var passesMinimumPlayedReportGate: Bool {
        liveAccumulatedPlayedSeconds >= Self.minimumPlayedSecondsBeforeReporting
    }

    /// Folds wall-clock played time into `accumulatedPlayedSeconds` on every
    /// transition AWAY from `.playing` (pausing stops the clock), and starts
    /// a fresh sample on every transition INTO it. Called first thing in
    /// `reportPlaybackState`, ahead of the report gate itself, so the clock
    /// keeps ticking even while reports are being suppressed.
    private func samplePlayedAccumulator(for newState: UniversalPlaybackState) {
        if newState == .playing {
            guard lastPlayingSampleDate == nil else { return }
            lastPlayingSampleDate = Date()
        } else if let last = lastPlayingSampleDate {
            accumulatedPlayedSeconds += Date().timeIntervalSince(last)
            lastPlayingSampleDate = nil
        }
    }

    // MARK: - Loading Screen Images (passed from detail view for instant display)

    let loadingArtImage: UIImage?
    let loadingThumbImage: UIImage?
    /// Season/show poster fetched for Now Playing artwork (episodes only)
    private var seasonPosterImage: UIImage?

    // MARK: - Stream URL (computed once)

    @Published private(set) var streamURL: URL?
    private(set) var streamHeaders: [String: String] = [:]
    /// Single-flight guard so concurrent starts/retries don't race URL preparation.
    private var streamPreparationTask: Task<Void, Never>?
    /// Plex transcode session ID, extracted from HLS stream URL for cleanup on stop
    private var plexSessionId: String?
    /// Playback startup/fallback plan for Rivulet direct-play-first policy.
    private(set) var playbackPlan: PlaybackPlan?
    /// The route actually serving playback right now.
    ///
    /// Starts as the plan's primary and flips in `attemptRivuletHLSFallback`
    /// when the server transcode takes over. `playbackPlan` is written once per
    /// startup and never rewritten, so reading `.primary` for this describes
    /// what was planned rather than what is playing: after an Aether startup
    /// failure it reported `aether` for a session running on HLS, which put
    /// every rescued session under the route it failed to use.
    private var activeRoute: PlaybackRoute?
    /// Optional prebuilt HLS fallback URL/headers to reduce fallback startup latency.
    private var rivuletFallbackURL: URL?
    private var rivuletFallbackHeaders: [String: String] = [:]
    /// The transcode's master playlist from the readiness check, read for the
    /// display mode before the item loads (`programTranscodeDisplayCriteria`).
    private var hlsMasterPlaylist: String?
    /// One-shot direct-play -> HLS fallback guards (prevents loops).
    private var hasAttemptedRivuletHLSFallback = false
    /// One-shot: the enriched HLS asset failed and we rebuilt on the plain URL.
    private var hasRetriedWithoutEnrichment = false
    private var isAttemptingRivuletHLSFallback = false

    // MARK: - Streaming Quality State

    /// The quality picked in the player; nil follows the Home or Away setting. Lives for this player session.
    private var sessionQuality: StreamingQuality?
    /// The quality in effect: the session pick, else the Home or Away setting.
    @Published private(set) var qualityChoice: StreamingQuality = .original
    /// What is playing: the untouched file, or a transcode at a step.
    @Published private(set) var activeStreamPlan: StreamPlan = .original
    private var isHomeLocation = true
    /// Last successful probe; Up Next and menu changes reuse it for 10 minutes.
    private var lastThroughput: (kbps: Int, at: Date)?
    private var stallTracker = StallTracker()
    private var longStallTask: Task<Void, Never>?
    /// Quality and track reloads run one at a time, in order.
    private var streamWorkTask: Task<Void, Never>?
    private var isReloadingStream = false
    private var trackReloadQueued = false
    /// The picks a Plex transcode was started with, when Rivulet PUT them; seeds the HLS track ids.
    private var transcodeTrackIDs: PlexTrackIDs?
    /// `.provider`: the version the next quality reload plays, when the cap moved off the playing one.
    private var providerTargetSourceID: String?

    /// Causal-chain diagnostics for this playback session. Carries the ORIGINAL
    /// (primary-route) failure through to whatever error finally surfaces, so a
    /// fallback failure never reports itself as the root cause. See RIVULET-19.
    private let diagnostics = PlaybackDiagnostics()

    // MARK: - Shuffled Queue

    private var shuffledQueue: [PlexMetadata] = []
    private var shuffledQueueIndex: Int = 0
    var isShufflePlay: Bool { !shuffledQueue.isEmpty }

    // MARK: - Preloaded Next Episode Data

    private var preloadedNextStreamURL: URL?
    private var preloadedNextStreamHeaders: [String: String] = [:]
    private var preloadedNextMetadata: PlexMetadata?
    /// `.provider` only: the item behind each Up Next shim, by its ratingKey,
    /// so a chosen row plays its own `MediaItem`.
    private var providerEpisodeItems: [String: MediaItem] = [:]
    /// `.provider` only: this item's Up Next fetch, shared by every caller
    /// for one `itemGeneration`. A fetch that found nothing is dropped so the
    /// next caller asks again.
    private var providerUpNextFetch: (generation: Int, task: Task<(season: [MediaItem], next: MediaItem?), Never>)?
    /// `.provider` only: the next episode's prepare, keyed by its ratingKey,
    /// shared by the countdown-start prepare and the swap.
    private var nextProviderPrepare: (key: String, task: Task<ProviderPlayback?, Never>)?
    /// Shown on the post-video page when the next episode can't be prepared.
    @Published private(set) var nextEpisodeError: String?
    /// Bumped by every `stopPlayback()`, so a swap that awaited its provider
    /// can tell the player was torn down meanwhile.
    private var stopCount = 0

    // MARK: - Initialization

    /// Pre-play subtitle choice from the item-detail picker. Distinguishes
    /// "user hasn't picked yet" from "user explicitly turned subs off"
    /// from "user picked this specific subtitle track".
    enum InitialSubtitleSelection {
        case auto              // No preselection — fall through to the stored SubtitleIntent.
        case off               // User explicitly chose Off in the pre-play picker.
        case track(id: Int)    // User picked a specific subtitle track.
    }

    init(
        metadata: PlexMetadata,
        serverURL: String,
        authToken: String,
        startOffset: TimeInterval? = nil,
        shuffledQueue: [PlexMetadata] = [],
        loadingArtImage: UIImage? = nil,
        loadingThumbImage: UIImage? = nil,
        initialAudioTrackId: Int? = nil,
        initialSubtitleSelection: InitialSubtitleSelection = .auto,
        preferredMediaID: String? = nil
    ) {
        // The chosen version goes first, so every `Media.first` read plays it.
        var metadata = metadata
        let selection = VersionRanking.select(preferredMediaID.map(VersionChoice.source) ?? .best,
                                              in: metadata.Media ?? [])
        if !selection.media.isEmpty { metadata.Media = selection.media }
        if let media = metadata.Media {
            metadata.Media = LocalSubtitleStore.injecting(
                into: media, server: LocalSubtitleStore.serverKey(serverURL: serverURL), ratingKey: metadata.ratingKey)
        }
        self.playingMediaID = selection.media.first.map { "\($0.id)" } ?? preferredMediaID
        self.playingMediaServerIndex = selection.serverIndex
        self.pickedVersion = preferredMediaID != nil
        self.baseVersionChoice = preferredMediaID.map(VersionChoice.source) ?? .best
        self.metadata = metadata
        self.serverURL = serverURL
        self.authToken = authToken
        self.startOffset = startOffset
        self.shuffledQueue = shuffledQueue
        self.loadingArtImage = loadingArtImage
        self.loadingThumbImage = loadingThumbImage
        self.initialAudioTrackId = initialAudioTrackId
        self.initialSubtitleSelection = initialSubtitleSelection
        // The server's duration until the engine reports its own, so the bar's
        // fill shows with the first times instead of a second after them.
        self.duration = Self.metadataDuration(metadata)

        let isAirPlayRoute = Self.isAirPlayOutput()
        let hasDolbyVision = metadata.hasDolbyVision

        // Get container format for logging
        let container = metadata.Media?.first?.Part?.first?.container?.lowercased() ?? ""

        let dvProfile = metadata.Media?.first?.Part?.first?.Stream?
            .first { $0.isVideo && (($0.DOVIProfile != nil) || ($0.DOVIPresent == true)) }?
            .DOVIProfile

        print("[PlayerSelect] content: DV=\(hasDolbyVision) profile=\(dvProfile ?? -1) " +
              "container=\(container) airPlay=\(isAirPlayRoute) → Aether")

        setupPlayer()

        addPlaybackSelectionBreadcrumb(reason: "init")
    }

    /// Play any `MediaProvider` item. The chrome reads a display-only
    /// `PlexMetadata` shim; stream, tracks and reporting come from the provider.
    convenience init(
        providerPlayback: ProviderPlayback,
        startOffset: TimeInterval?,
        loadingArtImage: UIImage? = nil,
        loadingThumbImage: UIImage? = nil,
        preferredMediaID: String? = nil
    ) {
        self.init(
            metadata: ProviderPlaybackMetadata.make(
                detail: providerPlayback.detail,
                source: providerPlayback.stream.source,
                extras: providerPlayback.extras
            ),
            serverURL: "",
            authToken: "",
            startOffset: startOffset,
            loadingArtImage: loadingArtImage,
            loadingThumbImage: loadingThumbImage,
            preferredMediaID: preferredMediaID
        )
        setProviderStream(providerPlayback)
    }

    /// Store the provider's current stream and a reporter for its play
    /// session. A new stream is a new play session, so the reporter follows it.
    private func setProviderStream(_ playback: ProviderPlayback) {
        source = .provider(playback)
        providerReporter = playback.provider.progressReporter(
            for: playback.item.ref,
            sourceID: playback.stream.source.id,
            playSessionID: playback.stream.playSessionID
        )
        providerReporterStarted = false
        lastPlayedTime = nil
    }

    /// The provider stream's first route. A direct-play stream goes to Aether
    /// and can fall back to a provider transcode; a transcode plays on AVPlayer
    /// with nothing behind it. nil when the provider gave no URL.
    static func initialRoutes(for stream: StreamInfo) -> (primary: PlaybackRoute, hasTranscodeFallback: Bool)? {
        guard let url = stream.source.streamURL else { return nil }
        switch stream.source.streamKind {
        case .hlsTranscode:
            return (.hls(url: url, headers: nil), false)
        case .directPlay, .progressiveTranscode:
            return (.aether(url: url, headers: nil), true)
        }
    }

    private static func metadataDuration(_ metadata: PlexMetadata) -> TimeInterval {
        metadata.duration.map { TimeInterval($0) / 1000 } ?? 0
    }

    private func setupPlayer() {
        bindPlayerState()
        observeAppLifecycle()
        observeContentFilter()
    }

    /// Mirror the content filter's mute decision onto the active player. The
    /// filter is fed active subtitle text from `applyContentFilter(at:)` on the
    /// time tick (using the on-screen cue set for whichever route is active).
    private func observeContentFilter() {
        contentFilter.$isFilterMuting
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] muting in
                self?.applyContentFilterMute(muting)
            }
            .store(in: &cancellables)

        // An image cue's words arrive after the tick that asked for them.
        subtitleImageReader.onRead = { [weak self] in
            guard let self else { return }
            self.contentFilter.activeSubtitlesDidChange(texts: self.activeSubtitleTextForFilter())
        }

        // Pausing, Settings, or a list or file arriving all change whether a track is read unseen.
        contentFilter.$isEnabled
            .combineLatest(contentFilter.$isPaused, contentFilter.$hasLanguageSource)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncSilentSubtitleRead() }
            .store(in: &cancellables)

        // A fresh player instance (e.g. the HLS fallback mid-item) starts
        // unmuted; re-assert the filter's current decision when either player
        // slot changes so a mute window survives the swap.
        $aetherPlayer.combineLatest($player)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] aether, avPlayer in
                guard let self, self.contentFilter.isFilterMuting else { return }
                aether?.setMuted(true)
                avPlayer?.isMuted = true
            }
            .store(in: &cancellables)
    }

    /// Silence (or restore) the active player's audio for the filter. Aether's
    /// `setMuted` persists across the engine's internal player swaps; the HLS
    /// route mutes the AVPlayer directly.
    private func applyContentFilterMute(_ muting: Bool) {
        aetherPlayer?.setMuted(muting)
        player?.isMuted = muting
    }

    /// Apply the content filter at the given playhead: seek past a scene-skip
    /// window when one is entered. Muting is handled reactively via the
    /// published `isFilterMuting`. Called from both time observers.
    private func applyContentFilter(at time: TimeInterval) {
        // Feed the currently on-screen dialogue so language cues mute in sync.
        // Cues resolve on the sourceTime axis, honoring the subtitle delay. The
        // HLS route has no app-side cue source, so it contributes nothing here;
        // there, language muting comes from the subtitle file the filter reads
        // itself (see `contentFilterItem()`).
        readSubtitleImages(at: time)
        contentFilter.activeSubtitlesDidChange(texts: activeSubtitleTextForFilter())
        // The delay stepper only moves what's on screen on the aether route.
        contentFilter.displayedSubtitleDidChange(
            streamKey: aetherPlayer == nil
                ? nil
                : subtitleTracks.first(where: { $0.id == currentSubtitleTrackId })?.subtitleKey,
            delay: aetherSubtitleModel.delaySeconds)
        syncSilentSubtitleRead()
        // Only the aether route gives the filter cues to read.
        let tracks = aetherPlayer == nil ? [] : subtitleTracks
        let notice = !contentFilter.isEnabled ? nil : ContentFilterSources.languageNotice(
            hasLanguageSource: contentFilter.hasLanguageSource,
            shown: tracks.first(where: { $0.id == currentSubtitleTrackId }),
            tracks: tracks)
        if notice != contentFilterNotice { contentFilterNotice = notice }

        guard let skipTarget = contentFilter.timeDidUpdate(time, allowSkip: !isScrubbing) else { return }
        // A window that runs to (or past) the end of the item would otherwise
        // seek beyond EOF; land just short so playback ends normally instead.
        let target = duration > 0 ? min(skipTarget, max(0, duration - 0.25)) : skipTarget
        Task { [weak self] in
            await self?.seek(to: target, revealsControls: false)
        }
    }

    /// Start, move or end the filter's unseen read of an embedded subtitle track.
    /// Never saves a preference: the user's subtitles stay Off.
    private func syncSilentSubtitleRead() {
        guard aetherLoadReturned || aetherPlayer == nil else { return }
        let wanted = !contentFilter.isEnabled || contentFilter.isPaused || !contentFilter.readsSubtitleText
            ? nil : ContentFilterSources.silentTrack(
                in: aetherPlayer == nil ? [] : subtitleTracks,
                shownTrackId: currentSubtitleTrackId,
                hasLanguageSource: contentFilter.hasLanguageSource)?.id
        guard wanted != silentSubtitleTrackId else { return }
        silentSubtitleTrackId = wanted
        // A track the user has on already holds the engine's one selection.
        if currentSubtitleTrackId == nil { aetherPlayer?.selectSubtitleTrack(id: wanted) }
    }

    /// Have the image cues around the playhead read (PGS, VobSub), ahead of
    /// time so a line's words are known before it is spoken.
    private func readSubtitleImages(at time: TimeInterval) {
        let trackId = currentSubtitleTrackId ?? silentSubtitleTrackId
        guard contentFilter.isEnabled, !contentFilter.isPaused, !contentFilter.hasLanguageSource,
              contentFilter.readsSubtitleText,
              let track = subtitleTracks.first(where: { $0.id == trackId }),
              ContentFilterSources.isReadable(track), !ContentFilterSources.isTextSubtitle(codec: track.codec)
        else { return subtitleImageReader.read([]) }
        let now = time - aetherSubtitleModel.delaySeconds
        subtitleImageReader.read(aetherSubtitleModel.cues.compactMap { cue in
            guard cue.endTime >= now, cue.startTime <= now + 30, case .image(let image, _) = cue.body else { return nil }
            return image
        })
    }

    /// What the content filter needs to know about the current item. The
    /// subtitle file is one of Plex's external streams, fetched with the same
    /// URL shape the engine registers them with (`aetherExternalSubtitles`).
    private func contentFilterItem() -> ContentFilterItem {
        let guids = metadata.Guid?.compactMap(\.id) ?? []
        let part = metadata.Media?.first?.Part?.first
        let transcript = contentFilterTranscript()

        return ContentFilterItem(
            ratingKey: metadata.ratingKey,
            imdbID: guids.lazy.compactMap { PlexMetadata.extractImdbId(from: $0) }.first,
            tmdbID: guids.lazy.compactMap { PlexMetadata.extractTmdbId(from: $0) }.first.map { String($0) },
            tvdbID: guids.lazy.compactMap { PlexMetadata.extractTvdbId(from: $0) }.first.map { String($0) },
            fileName: part?.file.flatMap { ContentFilterItem.baseName(ofPath: $0) },
            duration: metadata.duration.map { TimeInterval($0) / 1000 },
            transcript: transcript
        )
    }

    /// The subtitle file the content filter reads for language muting.
    var contentFilterTranscriptURL: URL? { contentFilterTranscript()?.url }

    /// A Plex stream key is server-relative and takes the token; a provider
    /// sidecar's key is its own URL (see `ProviderPlaybackMetadata`), used as is.
    private func contentFilterTranscript() -> ContentFilterItem.TranscriptSource? {
        let streams = metadata.Media?.first?.Part?.first?.Stream ?? []
        guard let stream = ContentFilterSources.transcriptStream(in: streams), let key = stream.key else { return nil }
        let url: URL?
        switch source {
        case .plex where key.hasPrefix("file:"):
            url = URL(string: key)
        case .plex:
            guard var components = URLComponents(string: "\(serverURL)\(key)") else { return nil }
            components.queryItems = (components.queryItems ?? [])
                + [URLQueryItem(name: "X-Plex-Token", value: authToken)]
            url = components.url
        case .provider:
            url = URL(string: key)
        }
        return url.map { ContentFilterItem.TranscriptSource(url: $0, format: stream.codec ?? "", streamKey: key) }
    }

    /// The subtitle lines currently on screen, as plain text, for the content
    /// filter's language matching.
    /// Cue-axis time the video shows at `hostTime`, for the libass layer's
    /// display link. nil when there is no Aether presentation timebase.
    func subtitleSourceTime(atHostTime hostTime: CFTimeInterval) -> Double? {
        aetherPlayer?.sourceTime(atHostTime: hostTime)
    }

    private func activeSubtitleTextForFilter() -> [String] {
        aetherSubtitleModel.activeCues.compactMap { cue in
            switch cue.body {
            case .text(let string): return string
            case .styledText(let runs): return runs.map(\.text).joined()
            case .image(let image, _): return subtitleImageReader.text(for: image)
            case .assEvents(let lines):
                // Words only: the Style, Name and Effect fields and the tag
                // names would otherwise reach the profanity matcher as words.
                let text = ASSEventLine.lines(in: lines)
                    .filter { !$0.isDrawing }
                    .map(\.plainText)
                    .joined(separator: "\n")
                return text.isEmpty ? nil : text
            }
        }
    }

    /// Clear any prepared stream state so the next startup recomputes route + URLs.
    private func resetPreparedStreamContext() {
        streamPreparationTask?.cancel()
        streamPreparationTask = nil
        streamURL = nil
        streamHeaders = [:]
        playbackPlan = nil
        activeRoute = nil
        rivuletFallbackURL = nil
        rivuletFallbackHeaders = [:]
    }

    /// Ensure stream URL preparation runs at most once for a startup attempt.
    private func ensureStreamURLPrepared(forceRefresh: Bool = false) async {
        if forceRefresh {
            resetPreparedStreamContext()
        }

        if streamURL != nil {
            return
        }

        if let task = streamPreparationTask {
            await task.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.prepareStreamURL()
        }
        streamPreparationTask = task
        await task.value

        if streamPreparationTask != nil {
            streamPreparationTask = nil
        }
    }

    /// Observe app lifecycle to pause playback when app goes to background
    /// Only pauses on actual background entry (not Control Center overlay)
    private func observeAppLifecycle() {
        // Only pause when actually entering background (home button, sleep, etc.)
        // This does NOT fire for Control Center overlay on tvOS
        appBackgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            // Unconditional, before the Aether early-return below: a torn-down
            // engine reports buffering forever, and the watchdog's recovery
            // kick must never be what wakes the session back up.
            //
            // Hopped onto the main actor rather than called directly. The
            // observer is already delivered on `.main`, but the closure is not
            // statically isolated, so calling an actor-isolated method from it
            // is a warning today and an error under the Swift 6 language mode.
            Task { @MainActor [weak self] in
                self?.cancelAetherStallWatchdog()
            }
            // Leaving the app pauses on both routes, and the exact position goes to the server
            // now rather than at the next 10s tick. On the Aether route the engine tears the video
            // pipeline down here and AetherPlayer rebuilds it, paused, on the way back (see
            // observeAppLifecycle there), so Play on return is immediate.
            //
            // Aether is judged by intent, not by `playbackState`: tvOS pauses the engine's AVPlayer
            // on resign-active, so the state already reads paused for a user who was watching.
            let wasPlaying = self.aetherPlayer?.intendsToPlay ?? (self.playbackState == .playing)
            Task { @MainActor in
                if wasPlaying {
                    self.pausedDueToAppInactive = true
                    print("[Player] App entering background — pausing")
                    self.pause()
                }
                // Reported as paused explicitly: the state publisher has not caught up yet.
                self.reportPlaybackState(.paused)
            }
        }

        // The tvOS screensaver is a resign-active, NOT a background transition:
        // the app keeps running with the display taken over, so none of the
        // background handling above sees it. A paused session can start
        // reporting buffering here, and the stall watchdog would have kicked it
        // back into playback under the screensaver (issue #247). A genuinely
        // playing session that stalls will re-arm the watchdog on the next
        // buffering edge once the user comes back.
        appResignActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Hopped onto the main actor for the same reason as the buffering
            // observer above: delivery is already on `.main`, but the closure
            // is not statically isolated. The capture is repeated on the Task
            // rather than reusing the enclosing closure's, which would be a
            // reference to a captured var from concurrently-executing code.
            Task { @MainActor [weak self] in
                self?.cancelAetherStallWatchdog()
            }
        }

        // When returning from background, keep paused (user must manually resume)
        appBecameActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if self.pausedDueToAppInactive {
                self.pausedDueToAppInactive = false
            }
            // The foreground reload rebuffers by design.
            Task { @MainActor [weak self] in
                self?.stallTracker.noteSeekOrLoad(at: Date())
            }
        }
    }

    func prepareStreamURL() async {
        let networkManager = PlexNetworkManager.shared

        guard metadata.ratingKey != nil else { return }

        // Sticky per-item subtitle delay (OSD stepper).
        loadStoredSubtitleDelay()
        // Global audio sync offset, shared with Settings.
        loadStoredAudioSync()

        // A provider item plays the stream its provider resolved. Returns
        // before the Plex metadata fetch and ContentRouter, both of which
        // would build Plex requests from the display shim.
        if case .provider(let playback) = source {
            prepareProviderStream(playback)
            return
        }

        // Fetch full metadata if Media array is missing (needed for info overlay display)
        // This happens when starting playback from Continue Watching or other hubs with minimal metadata
        if metadata.Media == nil || metadata.Media?.isEmpty == true {
            await fetchFullMetadataIfNeeded()
        }

        await decideStreamPlan()

        let routingContext = ContentRoutingContext(
            metadata: metadata,
            serverURL: URL(string: serverURL)!,
            authToken: authToken,
            playbackPolicy: .directPlayFirst,
            transcodeStep: activeStreamPlan.step
        )
        let plan = ContentRouter.plan(for: routingContext)
        playbackPlan = plan
        activeRoute = plan.primary
        rivuletFallbackURL = nil
        rivuletFallbackHeaders = [:]
        // Tag the chosen route for App Hang triage (RIVULET-41).
        AppHangContext.setPlaybackRoute(plan.primary.description)
        // Tag content shape on the global scope too, so an App Hang captured by
        // the watchdog is sliceable by resolution / HDR / codec — the dimensions
        // most correlated with mid-playback stalls. Coarse, low-cardinality.
        let hdrLabel: String
        switch metadata.hdrFormatDisplay {
        case "Dolby Vision": hdrLabel = "dolby_vision"
        case .some(let value) where !value.isEmpty: hdrLabel = "hdr"
        default: hdrLabel = "sdr"
        }
        AppHangContext.setContent(
            resolution: (metadata.Media?.first?.videoResolution ?? "unknown").lowercased(),
            hdr: hdrLabel,
            videoCodec: (metadata.primaryVideoStream?.codec ?? "unknown").lowercased()
        )
        // Seed the media fingerprint (codec / DV profile / audio / resume offset)
        // so EVERY playback error from here on is self-describing. Without this,
        // "playback failed" can't be told apart from "playback fails on DV P7".
        diagnostics.setMedia(
            metadata,
            route: plan.primary.description,
            startOffset: startOffset,
            isRelay: PlexRelay.isRelayURL(serverURL),
            quality: qualityChoice.rawValue,
            location: isHomeLocation ? "home" : "away"
        )
        diagnostics.step("route_selected", detail: plan.description)

        switch plan.primary {
        case .hls:
            let tracks = startingTrackSelection
            transcodeTrackIDs = tracks
            await putTrackSelection(tracks)
            if let result = buildRivuletHLSURL(offset: startOffset) {
                streamURL = result.url
                streamHeaders = result.headers
                plexSessionId = result.sessionId
            }

        case .aether(let url, let headers):
            // Aether takes the direct-play URL: the engine demuxes the
            // source itself and serves HLS-fMP4 to AVPlayer over loopback.
            streamURL = url
            streamHeaders = headers ?? rivuletDirectPlayHeaders()

            // Prepare an HLS fallback so a load failure on Aether can
            // recover via the Plex HLS transcode path.
            if plan.fallbacks.contains(where: { if case .hls = $0 { return true } else { return false } }),
               let preparedFallback = buildRivuletHLSURL(offset: startOffset) {
                rivuletFallbackURL = preparedFallback.url
                rivuletFallbackHeaders = preparedFallback.headers
                // The [Plex HLS] / hls_fallback_build lines above come from
                // THIS prebuild. No server session starts unless the URL is
                // actually fetched after "[Fallback] ... → HLS".
                print("[Player] Aether primary; HLS fallback URL prebuilt only (not playing)")
            }
        }
    }

    /// `.provider` half of `prepareStreamURL`. The provider's URL carries
    /// its own auth, so no headers. A direct-play stream gets an `.hls`
    /// fallback in the plan so `planHasHLSFallback` arms the Aether-failure
    /// fallback; its URL is a placeholder nobody reads, because the transcode
    /// is only requested from the provider when the fallback actually fires.
    private func prepareProviderStream(_ playback: ProviderPlayback) {
        rivuletFallbackURL = nil
        rivuletFallbackHeaders = [:]
        let quality = playback.quality
        qualityChoice = quality.choice
        activeStreamPlan = quality.plan
        isHomeLocation = quality.isHome
        if let throughput = quality.throughput { lastThroughput = throughput }
        stallTracker = StallTracker()
        guard let plan = Self.providerPlan(for: playback.stream),
              let url = playback.stream.source.streamURL else { return }
        playbackPlan = plan
        activeRoute = plan.primary
        streamURL = url
        streamHeaders = [:]
        AppHangContext.setPlaybackRoute(plan.primary.description)
        diagnostics.setMedia(metadata, route: plan.primary.description, startOffset: startOffset, isRelay: false,
                             quality: quality.choice.rawValue, location: quality.isHome ? "home" : "away")
        diagnostics.step("route_selected", detail: plan.description)
    }

    private static func providerPlan(for stream: StreamInfo) -> PlaybackPlan? {
        guard let routes = initialRoutes(for: stream), let url = stream.source.streamURL else { return nil }
        return PlaybackPlan(
            policy: .directPlayFirst,
            primary: routes.primary,
            fallbacks: routes.hasTranscodeFallback ? [.hls(url: url, headers: nil)] : [],
            reasoning: ["provider stream: \(stream.source.streamKind)"]
        )
    }

    /// Determines whether audio can be safely direct-streamed on the HLS path.
    /// DTS/TrueHD should be transcoded by Plex. Multichannel AAC should be
    /// transcoded when output is AirPlay stereo.
    private static func isAudioDirectStreamCapable(_ metadata: PlexMetadata) -> Bool {
        // Try stream-level codec first, fall back to media-level
        let audioCodec: String
        let channelCount: Int
        if let audioStream = metadata.Media?.first?.Part?.first?.Stream?.first(where: { $0.isAudio }),
           let streamCodec = audioStream.codec?.lowercased() {
            audioCodec = streamCodec
            channelCount = audioStream.channels ?? 2
        } else if let mediaCodec = metadata.Media?.first?.audioCodec?.lowercased() {
            audioCodec = mediaCodec
            channelCount = metadata.Media?.first?.audioChannels ?? 2
        } else {
            // Unknown codec - prefer safety and allow server to transcode
            return false
        }

        // DTS/TrueHD must always be transcoded
        guard ["aac", "ac3", "eac3"].contains(audioCodec) else {
            return false
        }

        // AC3/EAC3 (Dolby Digital) can always be direct streamed - HomePod supports these
        if audioCodec == "ac3" || audioCodec == "eac3" {
            return true
        }

        // For AAC, check if it's multichannel AND output is AirPlay (HomePod)
        // HomePod supports Dolby Digital surround but NOT multichannel AAC
        if audioCodec == "aac" && channelCount > 2 {
            if isAirPlayOutput() {
                return false
            }
        }

        return true
    }

    /// Route-aware audio direct-stream decision for each HLS URL build path.
    /// Must be evaluated at runtime (not cached) because AirPlay routes can change.
    private func allowAudioDirectStreamDecision(reason: String) -> Bool {
        let allow = Self.isAudioDirectStreamCapable(metadata)
        let audioStream = metadata.Media?.first?.Part?.first?.Stream?.first(where: { $0.isAudio })
        let codec = audioStream?.codec?.lowercased()
            ?? metadata.Media?.first?.audioCodec?.lowercased()
            ?? "unknown"
        let channels = audioStream?.channels
            ?? metadata.Media?.first?.audioChannels
            ?? 0
        let routeSnapshot = PlaybackAudioSessionConfigurator.currentRouteAudioSnapshot(
            owner: "UniversalPlayerViewModel",
            reason: "hls_audio_policy_\(reason)"
        )

        print(
            "[HLSAudioPolicy] reason=\(reason) allowAudioDirectStream=\(allow) " +
            "codec=\(codec) channels=\(channels) airPlay=\(routeSnapshot.isAirPlay) " +
            "maxOutCh=\(routeSnapshot.maximumOutputChannels)"
        )
        return allow
    }

    /// Per-category delivery mode for the INFO sheet.
    ///
    /// The branch is on the ROUTE, not on whether an `AetherPlayer` instance
    /// happens to exist right now. Issue #245: `aetherPlayer` is nil before the
    /// engine is constructed at startup and again after any teardown, so a
    /// sheet read in either window fell through to the HLS branch and described
    /// a Plex transcode that was never running. For TrueHD and DTS-HD MA that
    /// produced the exact complaint in the report, an INFO panel claiming the
    /// audio was transcoding while the server dashboard showed no session at
    /// all. The route is decided once by ContentRouter and does not flicker,
    /// which is what makes it the right input.
    ///
    /// On the aether route the server does no work in any category, so nothing
    /// here is ever Transcode. Video is Direct Play: the engine hands the
    /// original stream to the decoder, and software decode for codecs Apple TV
    /// has no hardware path for is still the original bitstream. Audio splits.
    /// Codecs the engine stream-copies stay Direct Play, but TrueHD and DTS-HD
    /// MA are re-encoded to FLAC on-device before packaging, so calling them
    /// Direct Play would be untrue in the other direction. Those are labelled
    /// Direct Stream, which is the existing case for "repackaged on the way to
    /// the decoder, no server involved" and needs no new enum case or UI string.
    ///
    /// On the HLS route the labels mirror the inputs the transcode URL was
    /// built with. Subtitles are always rendered client-side on both routes
    /// (engine cues on aether, /library/streams sidecars on hls) and are never
    /// burned in.
    var streamingModeInfo: StreamingModeInfo {
        if case .aether = activeRoute {
            let audioCodec = metadata.Media?.first?.Part?.first?
                .Stream?.first(where: { $0.isAudio })?.codec
                ?? metadata.Media?.first?.audioCodec
            return StreamingModeInfo(
                video: .directPlay,
                audio: AetherAudioDelivery.isReencoded(codec: audioCodec) ? .directStream : .directPlay,
                subtitles: .directPlay
            )
        }
        return StreamingModeInfo(
            video: ContentRouter.requiresVideoTranscode(metadata: metadata) ? .transcode : .directStream,
            audio: Self.isAudioDirectStreamCapable(metadata) ? .directStream : .transcode,
            subtitles: .directPlay
        )
    }

    /// Check if the current audio output is AirPlay.
    private static func isAirPlayOutput() -> Bool {
        guard PlaybackAudioSessionConfigurator.isAirPlayRouteActive() else {
            return false
        }

        let session = AVAudioSession.sharedInstance()
        _ = session.currentRoute.outputs.first(where: { $0.portType == .airPlay })
        return true
    }

    private func bindPlayerState() {
        // Nothing to bind at init — observers are set up in setupAVPlayerObservers()
        // when the player is created during startPlayback()
    }

    // MARK: - AVPlayer Observation (standard KVO)

    /// Set up KVO observers on the current AVPlayer + AVPlayerItem.
    private func setupAVPlayerObservers() {
        guard let player = player else { return }

        // Rate changes → play/pause state
        rateObservation = player.observe(\.rate, options: [.new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if player.rate > 0 {
                    self.updatePlaybackState(.playing)
                } else if self.playbackState == .playing {
                    let item = player.currentItem
                    let bufEmpty = item?.isPlaybackBufferEmpty ?? true
                    let keepUp = item?.isPlaybackLikelyToKeepUp ?? false
                    let time = String(format: "%.1f", item?.currentTime().seconds ?? 0)
                    let loaded = item?.loadedTimeRanges.first?.timeRangeValue
                    let loadedEnd = loaded.map { String(format: "%.1f", CMTimeGetSeconds($0.start) + CMTimeGetSeconds($0.duration)) } ?? "?"
                    print("[Player] rate→0 (was playing) at \(time)s bufEmpty=\(bufEmpty) keepUp=\(keepUp) tcs=\(player.timeControlStatus.rawValue) loadedTo=\(loadedEnd)s")
                    self.updatePlaybackState(.paused)
                }
            }
        }

        // Buffering detection
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let reason = player.reasonForWaitingToPlay?.rawValue ?? "none"
                switch player.timeControlStatus {
                case .waitingToPlayAtSpecifiedRate:
                    if self.playbackState != .buffering {
                        print("[Player] AVPlayer: waitingToPlay (reason=\(reason), rate=\(player.rate))")
                    }
                    self.updatePlaybackState(.buffering)
                case .playing:
                    print("[Player] AVPlayer: playing (rate=\(player.rate))")
                    if self.playbackState == .buffering {
                        self.updatePlaybackState(.playing)
                    }
                case .paused:
                    print("[Player] AVPlayer: paused (rate=\(player.rate))")
                    break  // Handled by rate observer
                @unknown default:
                    break
                }
            }
        }

        // Player item status → ready/failed
        if let item = player.currentItem {
            print("[Player] Setting up item status observer (current status: \(item.status.rawValue), item: \(item))")
            itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                let statusVal = item.status.rawValue
                print("[Player] AVPlayerItem KVO fired: status=\(statusVal) error=\(item.error?.localizedDescription ?? "nil")")
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch item.status {
                    case .readyToPlay:
                        print("[Player] AVPlayerItem status: readyToPlay")
                        let dur = item.duration.seconds
                        if dur.isFinite { self.duration = dur }
                        self.updateTrackLists()
                    case .failed:
                        let message = item.error?.localizedDescription ?? "Playback failed"
                        print("[Player] AVPlayerItem status: FAILED — \(message)")
                        if let error = item.error as? NSError {
                            print("[Player] Error domain=\(error.domain) code=\(error.code)")
                            if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                                print("[Player] Underlying: \(underlying.domain) code=\(underlying.code) — \(underlying.localizedDescription)")
                            }
                        }
                        // Teardown races (session ending, transcode stopped
                        // server-side) land here as NSURLError -999 on
                        // `item.error`. That is not a playback failure — don't
                        // report it and don't burn the one-shot HLS fallback on
                        // an item nobody is watching any more (RIVULET-19).
                        if let itemError = item.error, isCancellationError(itemError) {
                            print("[Player] AVPlayerItem failed with cancellation — ignoring")
                            break
                        }
                        // The AVPlayerItem error was previously only printed to
                        // the console, so a mid-playback item failure that the
                        // HLS fallback rescued left no trace in Sentry at all.
                        let itemError = item.error ?? PlayerError.loadFailed(message)
                        self.diagnostics.recordPrimaryFailure(
                            itemError,
                            kind: self.classifyDirectPlayFailure(PlayerError.loadFailed(message)),
                            route: self.activeRoute?.description.lowercased() ?? "unknown"
                        )
                        // The enriched asset is a custom scheme nothing else
                        // can load, so its failure is total. The plain URL
                        // behind it already passed preflight, so rebuild on it
                        // and keep the session instead of spending the one-shot
                        // HLS fallback (or ending playback) over track labels.
                        if self.retryWithoutEnrichment() { break }
                        if self.shouldAttemptRivuletFallbackOnItemFailure() {
                            let failureKind = self.classifyDirectPlayFailure(PlayerError.loadFailed(message))
                            let resumeTime = self.currentTime
                            self.updatePlaybackState(.loading)
                            Task { @MainActor [weak self] in
                                guard let self else { return }
                                do {
                                    try await self.attemptRivuletHLSFallback(
                                        resumeTime: resumeTime,
                                        reason: "avplayer_item_failed",
                                        failureKind: failureKind
                                    )
                                    self.player?.play()
                                } catch {
                                    let technicalMessage = error.localizedDescription
                                    if let playerError = error as? PlayerError {
                                        self.errorMessage = playerError.userFacingDescription
                                    } else {
                                        self.errorMessage = PlayerError.loadFailed(message).userFacingDescription
                                    }
                                    self.updatePlaybackState(.failed(.loadFailed(technicalMessage)))
                                }
                            }
                            break
                        }
                        self.errorMessage = PlayerError.loadFailed(message).userFacingDescription
                        self.updatePlaybackState(.failed(.loadFailed(message)))
                    case .unknown:
                        print("[Player] AVPlayerItem status: unknown")
                    @unknown default:
                        break
                    }
                }
            }

            // End of playback
            if let existing = itemDidPlayToEndObserver {
                NotificationCenter.default.removeObserver(existing)
            }
            itemDidPlayToEndObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.updatePlaybackState(.ended)
                }
            }
        }

        // Time updates (every 0.5s)
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        let observer = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.currentTime = time.seconds
                self.checkMarkers(at: time.seconds)
                self.tickReplayWindow(at: time.seconds)
                self.applyContentFilter(at: time.seconds)
            }
        }
        timeObserver = observer
        _timeObserverForCleanup = observer
    }

    /// Tear down AVPlayer observers.
    private func teardownAVPlayerObservers() {
        rateObservation?.invalidate()
        rateObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        if let itemDidPlayToEndObserver {
            NotificationCenter.default.removeObserver(itemDidPlayToEndObserver)
        }
        itemDidPlayToEndObserver = nil
    }

    /// Update playback state with side effects (controls, screensaver, post-video).
    /// When the current session last entered `.buffering`, for measuring how
    /// long a mid-playback stall lasted. nil while not buffering.
    private var bufferingStartedAt: Date?

    private func updatePlaybackState(_ state: UniversalPlaybackState) {
        recordStallTransition(from: playbackState, to: state)
        trackQualityStall(from: playbackState, to: state)
        trackAudioSyncReloadCompletion(state)
        playbackState = state
        isBuffering = state == .buffering

        if state == .playing {
            // Not while swapping: the reused player's CurrentValueSubject
            // replays the OUTGOING episode's `.playing` into the re-bind, and
            // taking that as "the new item started" would re-arm the funnel for
            // the old stream's EOF.
            if !isSwappingItem { currentItemHasStarted = true }
            startControlsHideTimer()
            UIApplication.shared.isIdleTimerDisabled = true
        } else {
            controlsTimer?.invalidate()
            if state == .paused || state == .ended || state == .idle {
                UIApplication.shared.isIdleTimerDisabled = false
            }
            if state == .paused {
                // Re-arms the same timer `pause()`'s own showControlsTemporarily()
                // call just lost: this invalidate above runs AFTER that arm, on
                // every pause path (not just the explicit pause()/togglePlayPause()
                // callers), so without this the rail would never auto-hide while
                // paused.
                startControlsHideTimer()
                // Every pause path funnels through here, so this is the one
                // place that reliably disarms the stall watchdog when the user
                // stops asking for playback (issue #247).
                cancelAetherStallWatchdog()
            }
        }

        if state == .ended, currentItemHasStarted {
            Task { await finishPlayback() }
        }
    }

    /// Measure mid-playback rebuffering. A stall that the user waits through
    /// leaves no Sentry signal today unless it escalates to a watchdog hang;
    /// this drops a breadcrumb on buffering-exit carrying how long we stalled
    /// and at what position, so the trail before a later hang/crash shows
    /// whether playback was starving. Startup buffering (position ~0) is already
    /// covered by PlaybackDiagnostics' timeline, so it's skipped here.
    private func recordStallTransition(from previous: UniversalPlaybackState, to next: UniversalPlaybackState) {
        if next == .buffering, previous != .buffering {
            bufferingStartedAt = Date()
            return
        }
        guard previous == .buffering, next != .buffering, let startedAt = bufferingStartedAt else { return }
        bufferingStartedAt = nil

        let stallSeconds = Date().timeIntervalSince(startedAt)
        // Only report mid-playback stalls worth looking at; ignore startup and
        // sub-second rebuffers that are just normal pipeline breathing.
        guard currentTime > 1, stallSeconds >= 2 else { return }

        let crumb = Breadcrumb(level: stallSeconds >= 10 ? .warning : .info, category: "playback_stall")
        crumb.message = String(format: "Rebuffered %.1fs at %.0fs", stallSeconds, currentTime)
        crumb.data = [
            "stall_seconds": stallSeconds,
            "position_seconds": currentTime,
            "resolved_to": next.appHangLabel,
            "route": activeRoute?.description.lowercased() ?? "unknown"
        ]
        SentryBridge.addBreadcrumb(crumb)
    }

    // MARK: - Computed Properties

    var isPlaying: Bool {
        if let ap = aetherPlayer {
            return ap.isPlaying
        }
        return (player?.rate ?? 0) > 0
    }

    /// Log the selection decision to Sentry for debugging DV routing.
    private func addPlaybackSelectionBreadcrumb(reason: String) {
        let videoStreams = metadata.Media?.first?.Part?.first?.Stream?.filter { $0.isVideo } ?? []
        let dvStream = videoStreams.first { ($0.DOVIProfile != nil) || ($0.DOVIPresent == true) }
        let audioStream = metadata.Media?.first?.Part?.first?.Stream?.first(where: { $0.isAudio })
        let breadcrumb = Breadcrumb(level: .info, category: "playback.selection")
        breadcrumb.message = "Playback selection (\(reason))"
        breadcrumb.data = [
            "player": "avplayer",
            "has_dv": metadata.hasDolbyVision,
            "dv_profile": dvStream?.DOVIProfile ?? -1,
            "dv_bl_compat": dvStream?.DOVIBLCompatID ?? -1,
            "video_codec_id": dvStream?.codecID ?? "unknown",
            "video_codec": dvStream?.codec ?? "unknown",
            "audio_codec": audioStream?.codec ?? "unknown",
            "container": metadata.Media?.first?.container ?? "unknown",
            "allow_audio_direct_stream": allowAudioDirectStreamDecision(reason: "selection_breadcrumb")
        ]
        SentrySDK.addBreadcrumb(breadcrumb)
    }

    // MARK: - Playback Controls

    func retryPlayback() async {
        // One retry at a time: presses while one runs would each start a
        // session (and a transcode) of their own.
        guard !isRetryingPlayback else { return }
        isRetryingPlayback = true
        defer { isRetryingPlayback = false }
        // Pick up where it stopped, not at the item's original start: a
        // failure mid-session (a rebuild after returning to the app) has a
        // real position to return to.
        if currentTime > 1 { startOffset = currentTime }
        // Reset error state and retry
        errorMessage = nil
        playbackState = .loading
        hasAttemptedRivuletHLSFallback = false
        hasRetriedWithoutEnrichment = false
        isAttemptingRivuletHLSFallback = false

        // Stop existing player before retrying
        stopPlayback()
        resetPreparedStreamContext()

        await startPlayback()
    }

    func startPlayback() async {
        hasRefetchedAfterMissingFile = false
        otherCopiesOfMissingFile = []
        Task { await resolveSubtitleSearchAccess() }
        // Fetch detailed metadata if markers or chapters are missing
        let hasMarkers = !(metadata.Marker ?? []).isEmpty
        let hasChapters = !(metadata.Chapter ?? []).isEmpty
        let hasStreamDetails = metadata.Media?.first?.Part?.first?.Stream?.isEmpty == false
        if !hasMarkers || !hasChapters || !hasStreamDetails {
            await fetchMarkersIfNeeded()
        }
        // A Plex item's chapter images arrive with the fetch above; a provider
        // item's come from its detail.
        if case .provider = source, let chapters = metadata.Chapter {
            chapterThumbnails = [:]
            await fetchChapterThumbnails(chapters: chapters)
        }

        // Arm the local content filter for this item: reload settings, restore
        // any cached filter list, then refresh it and read the subtitle file.
        // After the fetch above, because both key off the file, the external
        // ids and the subtitle streams that hub items arrive without.
        contentFilter.beginItem(contentFilterItem())

        // IntroDB backup markers (opt-in). Runs AFTER the Plex fetch above so
        // Plex stays authoritative — the backfill only adds kinds Plex didn't
        // provide. Detached so a slow/dead community DB can't delay start.
        // A provider item's markers come from its provider (in the shim).
        if case .plex = source, UserDefaults.standard.bool(forKey: "useIntroDB") {
            Task { [weak self] in
                await self?.backfillMarkersFromIntroDB()
            }
        }

        // Fetch season/show poster for Now Playing artwork (episodes)
        await fetchSeasonPosterIfNeeded()

        // Aether is the only VOD engine; ContentRouter.plan() emits the
        // .aether route (or an AVPlayer fallback route) and
        // startAVPlayerPlayback() drives both.
        await startAVPlayerPlayback()
    }

    // MARK: - AVPlayer Startup

    private func startAVPlayerPlayback() async {
        await ensureStreamURLPrepared()

        guard let url = streamURL else {
            errorMessage = "No stream URL available"
            playbackState = .failed(.invalidURL)
            return
        }
        hasAttemptedRivuletHLSFallback = false
        hasRetriedWithoutEnrichment = false
        isAttemptingRivuletHLSFallback = false

        addPlaybackSelectionBreadcrumb(reason: "startAVPlayerPlayback")

        do {
            // Aether drives AVDisplayManager.preferredDisplayCriteria
            // itself, synchronously before AVPlayer.replaceCurrentItem, so
            // Rivulet's DisplayCriteriaManager stands down here to avoid
            // two writers fighting over the panel-mode handshake.

            let plan = playbackPlan ?? ContentRouter.plan(for: ContentRoutingContext(
                metadata: metadata,
                serverURL: URL(string: serverURL)!,
                authToken: authToken,
                playbackPolicy: .directPlayFirst,
                transcodeStep: activeStreamPlan.step
            ))
            try await startWithFallback(plan: plan, startTime: startOffset)

            if let ap = aetherPlayer {
                // Aether kicks playback through its own internal AVPlayer;
                // Rivulet's `player` is nil on this path. Just call play()
                // on the adapter and let Aether's state machine drive.
                print("[Aether] play() — adapter")
                ap.play()
            } else {
                let itemStatus = player?.currentItem?.status.rawValue ?? -1
                let bufferEmpty = player?.currentItem?.isPlaybackBufferEmpty ?? true
                let bufferFull = player?.currentItem?.isPlaybackBufferFull ?? false
                let likelyKeepUp = player?.currentItem?.isPlaybackLikelyToKeepUp ?? false
                print("[Player] play() — status=\(itemStatus) bufferEmpty=\(bufferEmpty) bufferFull=\(bufferFull) likelyKeepUp=\(likelyKeepUp)")
                player?.play()
            }

            // Index for Siri Suggestions. The activity replays by Plex
            // ratingKey, so a provider item has none.
            if case .plex = source {
                let activity = NSUserActivity(activityType: "com.rivulet.playMedia")
                activity.title = metadata.title
                activity.isEligibleForSearch = true
                activity.userInfo = ["ratingKey": metadata.ratingKey ?? ""]
                activity.targetContentIdentifier = "rivulet://play?ratingKey=\(metadata.ratingKey ?? "")"
                self.userActivity = activity
                activity.becomeCurrent()
            }
            if let dur = player?.currentItem?.duration.seconds, dur.isFinite {
                self.duration = dur
            }
            updateTrackLists()
            preloadThumbnails()
            startControlsHideTimer()
        } catch {
            let technicalError = error.localizedDescription
            if let playerError = error as? PlayerError {
                errorMessage = playerError.userFacingDescription
            } else {
                errorMessage = "Something went wrong during playback. Please try again."
            }
            // The error itself, so the overlay's text, title and Try Again
            // follow what failed (a missing file offers no retry).
            playbackState = .failed((error as? PlayerError) ?? .loadFailed(technicalError))

            // Route through PlaybackDiagnostics so this carries the media
            // fingerprint, the startup timeline, and any earlier primary-route
            // failure. The old inline capture reported the media title but not
            // the codec, and knew nothing about a prior Aether failure.
            diagnostics.step("avplayer_start_failed", detail: technicalError)
            // Already a breadcrumb (`recordMissingFile`): not an app bug.
            if case .fileUnavailable = error as? PlayerError { return }
            diagnostics.capture(error, event: "avplayer_start_failed", extraTags: [
                "player_type": "avplayer"
            ])
        }
    }

    // MARK: - Rivulet Direct-Play-First Fallback

    /// Build standard direct-play headers for FFmpeg requests.
    private func rivuletDirectPlayHeaders() -> [String: String] {
        // A provider URL carries its own auth; no Plex header may reach it.
        if case .provider = source { return [:] }
        return [
            "X-Plex-Token": authToken,
            "X-Plex-Client-Identifier": PlexAPI.clientIdentifier,
            "X-Plex-Platform": PlexAPI.platform,
            "X-Plex-Device": PlexAPI.deviceName,
            "X-Plex-Product": PlexAPI.productName
        ]
    }

    /// Build an HLS URL and headers for Rivulet fallback at the requested offset.
    private func buildRivuletHLSURL(offset: TimeInterval?) -> (url: URL, headers: [String: String], sessionId: String?)? {
        // Plex transcode only. A provider's transcode is requested from the
        // provider in `attemptRivuletHLSFallback`.
        guard case .plex = source, let ratingKey = metadata.ratingKey else { return nil }
        // Source video codec has no Apple TV decoder (e.g. MPEG-2): the
        // direct-play-shaped URL would hand back the raw file and the
        // local decoder would fail. Flip on forceVideoTranscode so the
        // URL becomes a real transcode request.
        let forceVideoTranscode = ContentRouter.requiresVideoTranscode(metadata: metadata)
        guard let result = PlexNetworkManager.shared.buildHLSDirectPlayURL(
            serverURL: serverURL,
            authToken: authToken,
            ratingKey: ratingKey,
            mediaIndex: playingMediaServerIndex,
            offsetMs: Int((offset ?? 0) * 1000),
            hasHDR: metadata.hasHDR,
            useDolbyVision: metadata.hasDolbyVision,
            forceVideoTranscode: forceVideoTranscode,
            allowAudioDirectStream: allowAudioDirectStreamDecision(reason: "rivulet_hls_fallback_build"),
            step: activeStreamPlan.step
        ) else {
            return nil
        }
        let sessionId = URLComponents(url: result.url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "session" })?.value
        return (url: result.url, headers: result.headers, sessionId: sessionId)
    }

    private func classifyDirectPlayFailure(_ error: Error) -> DirectPlayFailureKind {
        if let playerError = error as? PlayerError {
            switch playerError {
            case .codecUnsupported:
                return .unsupportedCodec
            case .networkError:
                return .network
            case .loadFailed(let message):
                let lower = message.lowercased()
                if lower.contains("unsupported codec") { return .unsupportedCodec }
                if lower.contains("open input") || lower.contains("stream info") ||
                    lower.contains("no codec parameters") || lower.contains("invalid stream") {
                    return .demuxInit
                }
                if lower.contains("formatdescription") || lower.contains("samplebuffer") ||
                    lower.contains("decoder") || lower.contains("decode") {
                    return .decodeInit
                }
                return .runtimeFatal
            case .invalidURL:
                return .demuxInit
            case .unknown, .fileUnavailable:
                return .unknown
            case .engineFailure(let kind, _):
                // The engine already classified this. Everything below is the
                // guess we make when nobody did.
                return DirectPlayFailureKind(engineKind: kind)
            }
        }

        let lower = error.localizedDescription.lowercased()
        if lower.contains("network") || lower.contains("timed out") || lower.contains("connection") {
            return .network
        }
        if lower.contains("unsupported codec") {
            return .unsupportedCodec
        }
        return .unknown
    }

    func planHasHLSFallback(_ plan: PlaybackPlan?) -> Bool {
        guard let plan else { return false }
        return plan.fallbacks.contains { route in
            if case .hls = route { return true }
            return false
        }
    }

    /// Rebuild the current item on the plain URL after an enriched HLS asset
    /// failed. Returns true when it took over, so the caller stops.
    ///
    /// Fires at most once per session and only while the enricher is the active
    /// asset, so a genuine stream problem still reaches the HLS fallback and the
    /// error path below it. The cost of the retry is generic audio/subtitle
    /// track labels; the cost of not retrying is the whole session.
    private func retryWithoutEnrichment() -> Bool {
        guard let enricher = hlsManifestEnricher, !hasRetriedWithoutEnrichment else { return false }
        guard let url = streamURL else { return false }
        hasRetriedWithoutEnrichment = true

        diagnostics.step(
            "hls_enricher_retry_plain",
            detail: enricher.lastFailure ?? "item failed with enriched asset active"
        )
        do {
            try loadAVPlayer(url: url, headers: streamHeaders, allowEnrichment: false)
            player?.play()
            return true
        } catch {
            // Nothing recoverable left; fall through to the normal failure path.
            hlsManifestEnricher = nil
            return false
        }
    }

    private func shouldAttemptRivuletFallbackOnItemFailure() -> Bool {
        guard planHasHLSFallback(playbackPlan) else { return false }
        guard !hasAttemptedRivuletHLSFallback, !isAttemptingRivuletHLSFallback else { return false }
        guard let current = streamURL else { return false }
        if let fallback = rivuletFallbackURL, current == fallback {
            return false
        }
        return true
    }

    /// Wait for AVPlayerItem status to leave `.unknown` during startup.
    /// Returns true when ready, false on timeout/failed/missing item.
    private func waitForCurrentItemReady(timeout: TimeInterval) async -> Bool {
        guard let item = player?.currentItem else {
            print("[Player] waitReady: no currentItem")
            return false
        }

        // Already ready
        if item.status == .readyToPlay { return true }
        if item.status == .failed { return false }

        // Use KVO continuation — wakes immediately when status changes, no polling
        return await withCheckedContinuation { continuation in
            var observation: NSKeyValueObservation?
            var timeoutTask: Task<Void, Never>?
            var resumed = false
            let lock = NSLock()

            func resume(with value: Bool) {
                lock.lock()
                guard !resumed else { lock.unlock(); return }
                resumed = true
                lock.unlock()
                observation?.invalidate()
                timeoutTask?.cancel()
                continuation.resume(returning: value)
            }

            observation = item.observe(\.status, options: [.new]) { item, _ in
                switch item.status {
                case .readyToPlay:
                    print("[Player] waitReady: readyToPlay")
                    resume(with: true)
                case .failed:
                    print("[Player] waitReady: FAILED — \(item.error?.localizedDescription ?? "unknown")")
                    resume(with: false)
                default:
                    break
                }
            }

            timeoutTask = Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                let s = item.status.rawValue
                print("[Player] waitReady: TIMEOUT after \(Int(timeout))s — status=\(s) bufEmpty=\(item.isPlaybackBufferEmpty) keepUp=\(item.isPlaybackLikelyToKeepUp)")
                resume(with: false)
            }
        }
    }

    /// Load content using the appropriate path from the playback plan.
    ///
    /// Two paths:
    /// 1. **Aether** — the engine demuxes the direct-play URL itself
    /// 2. **Plex HLS** — AVPlayer opens the Plex transcode URL (primary
    ///    when no direct-play URL exists; fallback after an Aether failure)
    private func startWithFallback(plan: PlaybackPlan, startTime: TimeInterval?) async throws {
        stallTracker.noteSeekOrLoad(at: Date())
        defer { stallTracker.noteSeekOrLoad(at: Date()) }
        switch plan.primary {
        case .hls:
            // Up Next can move a session from the file to a transcode.
            releaseAetherPlayer()
            if streamURL == nil, let builtHLS = buildRivuletHLSURL(offset: startTime) {
                streamURL = builtHLS.url
                streamHeaders = builtHLS.headers
                plexSessionId = builtHLS.sessionId
            }
            guard let hlsURL = streamURL else {
                throw PlayerError.loadFailed("Unable to build HLS URL")
            }

            let transcodeReady = await waitForHLSTranscodeReady(url: hlsURL, headers: streamHeaders)
            if !transcodeReady {
                // A quality step is a choice, and the file is still there: a
                // server that won't convert it plays the original.
                if activeStreamPlan.step != nil, !preflightFoundServerDown, let original = originalPlan() {
                    diagnostics.step("quality_step_preflight_failed_playing_original")
                    stopOutgoingTranscode()
                    activeStreamPlan = .original
                    streamURL = nil
                    streamHeaders = [:]
                    playbackPlan = original
                    activeRoute = original.primary
                    try await startWithFallback(plan: original, startTime: startTime)
                    return
                }
                // HLS as the PRIMARY route (no direct-play URL existed), not a
                // fallback. Tagged separately from `fallback_preflight_failed`
                // so the two don't grind together in one Sentry issue: this one
                // means the server is slow, that one means Aether ALSO broke.
                let error = await preflightFailureOrMissingFile()
                diagnostics.step("hls_primary_preflight_failed")
                if case .fileUnavailable = error { throw error }
                diagnostics.capture(error, event: "primary_preflight_failed", extraTags: [
                    "player_type": "avplayer"
                ])
                throw error
            }

            // Log the HLS master manifest for debugging track labels and I-frame playlists
            await logHLSManifest(url: hlsURL, headers: streamHeaders)

            await programTranscodeDisplayCriteria()
            try loadAVPlayer(url: hlsURL, headers: streamHeaders)

            if let startTime, startTime > 0 {
                await player?.seek(to: CMTime(seconds: startTime, preferredTimescale: 600))
            }

        case .aether(let url, let headers):
            let aetherURL = streamURL ?? url
            let aetherHeaders = streamHeaders.isEmpty ? (headers ?? rivuletDirectPlayHeaders()) : streamHeaders
            // And from a transcode back to the file.
            releaseAVPlayer()
            do {
                let ap = aetherPlayer ?? AetherPlayer()
                aetherPlayer = ap
                // A load drops the engine's selection; the unseen read is chosen again from its tracks.
                aetherSubtitleModel.update(cues: [])
                silentSubtitleTrackId = nil
                aetherLoadReturned = false
                bindAetherPublishers(ap)
                // Feed title/artwork/description to Aether's internal AVPlayerItem
                // (it makes its own item, so our native-path externalMetadata never
                // reaches it). Set before load so Aether stashes + replays it.
                ap.setExternalMetadata(buildExternalMetadata())
                // Issue #245: the load is raced against a deadline rather than
                // awaited bare. Audio the engine cannot stream-copy (TrueHD,
                // DTS-HD MA) is re-encoded to FLAC during startup, which makes
                // this path throughput-sensitive and, on some titles,
                // non-terminating. A load that never returns also never throws,
                // so without a deadline the catch below never runs, the HLS
                // fallback never fires, and the UI stays in `.loading` forever.
                // The stall watchdog does not cover this either: it arms off
                // buffering edges, and a load that never completes publishes
                // none.
                try await runAetherLoadWithDeadline(
                    ap,
                    url: aetherURL,
                    headers: aetherHeaders,
                    startTime: startTime
                )
                aetherLoadReturned = true
                // An item with no subtitles publishes nothing to replace the last item's list.
                if ap.subtitleTracks.isEmpty { subtitleTracks = [] }
                // Adopts the engine's own selection, then starts the unseen read if there is none.
                updateTrackLists()
            } catch {
                // Ordinary cancellation (the user left the player or switched
                // items while the load was in flight) is not a playback
                // failure: no Sentry report, no fallback, no user-facing
                // error. Returning rather than rethrowing matters — a rethrow
                // lands in the outer catch, which sets `.failed` and fires a
                // second `avplayer_start_failed` event.
                // The deadline error must survive this guard. It is not a
                // cancellation in any of the three spellings `isCancellationError`
                // knows, and racing the load in a child task means the group's
                // cancellation of the loser never marks THIS task cancelled, so
                // `Task.isCancelled` stays false here too. Both halves have to
                // hold or the fallback is skipped and the hang is unfixed.
                if isCancellationError(error) || Task.isCancelled { return }
                // A 404 for the file: the server holds another file now, or none.
                // Its transcoder reads the same missing file, so no fallback, and
                // a file gone from a server is not an app bug: no error event.
                if isMissingFile(error) {
                    diagnostics.recordMissingFile("aether_refused")
                    try await recoverFromMissingFile(startTime: startTime, original: error)
                    return
                }
                let kind = classifyDirectPlayFailure(error)
                // Record the ORIGINAL Aether failure before doing anything else.
                // This is the root cause of RIVULET-19: previously `error` was
                // classified and then discarded, so if the HLS fallback ALSO
                // failed we reported the fallback's error and destroyed the only
                // evidence of why direct play died in the first place.
                diagnostics.recordPrimaryFailure(
                    error,
                    kind: kind,
                    route: "aether",
                    engineKind: (error as? PlayerError)?.engineKind,
                    engineUnderlying: aetherPlayer?.lastEngineErrorUnderlying
                )
                // RIVULET-19 diagnostics. Fire-and-forget, deliberately NOT
                // awaited: the user's recovery is the HLS fallback below and
                // nothing may delay it. See `probeStreamBodyForDiagnostics`.
                probeStreamBodyForDiagnostics(
                    url: aetherURL,
                    headers: aetherHeaders,
                    error: error,
                    kind: kind
                )
                guard planHasHLSFallback(plan) else { throw error }
                // A 503 for the file is the server, not the file: its transcoder
                // is no likelier to answer, and waiting on it hid the cause
                // behind "taking too long" (FLEUR-7).
                if (error as? PlayerError)?.isServiceUnavailable == true { throw error }
                // A hang and a thrown startup error get separate reason strings
                // so they do not merge into one Sentry issue. They have
                // different causes and only the hang is #245.
                let reason = error is AetherLoadTimeoutPolicy.TimedOut
                    ? AetherLoadTimeoutPolicy.fallbackReason
                    : "aether_startup_load_failed"
                try await attemptRivuletHLSFallback(
                    resumeTime: startTime ?? 0,
                    reason: reason,
                    failureKind: kind
                )
                return
            }
        }
    }

    /// Run `AetherPlayer.load` with a deadline, throwing
    /// `AetherLoadTimeoutPolicy.TimedOut` if the engine does not return in time.
    ///
    /// Structured on purpose. `withThrowingTaskGroup` owns both children, so
    /// whichever finishes first, `cancelAll` plus the implicit await on group
    /// teardown guarantees the loser is cancelled and reaped before this
    /// function returns. Nothing outlives the call, and no detached task can
    /// leak a half-started engine session.
    ///
    /// Teardown of the engine on the timeout path is deliberately NOT done
    /// here. `attemptRivuletHLSFallback` already stops the Aether player,
    /// clears `aetherPlayer`, tears down the AVPlayer observers, and pauses the
    /// old player before it builds the fallback URL. Doing it twice would be
    /// redundant, and stopping the engine here would additionally race the
    /// cancellation of the load child that is still unwinding.
    private func runAetherLoadWithDeadline(
        _ ap: AetherPlayer,
        url: URL,
        headers: [String: String],
        startTime: TimeInterval?
    ) async throws {
        let deadline = AetherLoadTimeoutPolicy.startupLoadDeadline
        let hints = aetherSubtitleLanguageHintsByStreamIndex()
        let audioLanguages = aetherPreferredAudioLanguages()
        let subtitleLanguages = aetherPreferredSubtitleLanguages()
        let externalSubtitles = aetherExternalSubtitles()
        let audioDelaySeconds = Double(audioSyncOffsetMs) / 1000.0

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                try await ap.load(
                    url: url,
                    headers: headers,
                    startTime: startTime,
                    subtitleLanguageHintsByStreamIndex: hints,
                    preferredAudioLanguages: audioLanguages,
                    preferredSubtitleLanguages: subtitleLanguages,
                    externalSubtitles: externalSubtitles,
                    audioDelaySeconds: audioDelaySeconds
                )
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
                // Reached only if the sleep ran to completion, which means the
                // load child is still in flight. `Task.sleep` throws
                // `CancellationError` when the load wins and cancels this
                // child, and that error is discarded with the group rather
                // than propagated, so it can never be mistaken for a timeout.
                print("[Player] Aether load exceeded \(Int(deadline))s deadline; falling back to HLS")
                throw AetherLoadTimeoutPolicy.TimedOut(seconds: deadline)
            }

            do {
                // Waits for the FIRST child to finish. A load that succeeds
                // returns normally here; either child throwing rethrows.
                try await group.next()
            } catch {
                group.cancelAll()
                throw error
            }
            group.cancelAll()
        }
    }

    /// Plex external (sidecar) subtitle streams, registered with the engine
    /// at load as first-class tracks. External streams are the ones with a
    /// `key` (a /library/streams path served by the Plex server) — they are
    /// NOT inside the media container, so the engine can't discover them by
    /// demuxing. Registration order == metadata stream order, which is what
    /// lets `TrackMerge` pair each sidecar with its Plex stream by ordinal.
    func aetherExternalSubtitles() -> [AetherPlayer.SidecarSubtitle] {
        // A provider's sidecars are its external tracks, in source order (the
        // order the shim's subtitle streams carry, which TrackMerge pairs on).
        // Their URLs are absolute and carry the provider's own auth.
        if case .provider(let playback) = source {
            return playback.stream.source.subtitleTracks.filter { !$0.isEmbedded }.compactMap { track in
                guard let url = track.externalURL else { return nil }
                return AetherPlayer.SidecarSubtitle(
                    url: url,
                    name: track.extendedTitle ?? track.title,
                    language: track.language,
                    isForced: track.isForced,
                    isHearingImpaired: track.isHearingImpaired,
                    isDefault: track.isDefault,
                    formatHint: track.codec
                )
            }
        }
        guard let streams = metadata.Media?.first?.Part?.first?.Stream else { return [] }
        return streams.filter { $0.isSubtitle && $0.key != nil }.compactMap { stream in
            guard let key = stream.key else { return nil }
            let url: URL
            if key.hasPrefix("file:") {
                // Stored on the Apple TV (`LocalSubtitleStore`).
                guard let file = URL(string: key) else { return nil }
                url = file
            } else {
                guard var components = URLComponents(string: "\(serverURL)\(key)") else { return nil }
                components.queryItems = (components.queryItems ?? [])
                    + [URLQueryItem(name: "X-Plex-Token", value: authToken)]
                guard let built = components.url else { return nil }
                url = built
            }
            return AetherPlayer.SidecarSubtitle(
                url: url,
                name: stream.displayTitle ?? stream.extendedDisplayTitle,
                language: stream.languageCode ?? stream.language,
                isForced: stream.forced ?? false,
                isHearingImpaired: stream.hearingImpaired ?? false,
                isDefault: stream.default ?? false,
                formatHint: stream.codec
            )
        }
    }

    private func aetherSubtitleLanguageHintsByStreamIndex() -> [Int: String] {
        guard let streams = metadata.Media?.first?.Part?.first?.Stream else { return [:] }

        var hints: [Int: String] = [:]
        for stream in streams where stream.isSubtitle {
            guard let index = stream.index else { continue }
            let language = [stream.languageTag, stream.languageCode, stream.language]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty })
            if let language {
                hints[index] = language
            }
        }
        return hints
    }

    private func aetherPreferredAudioLanguages() -> [String] {
        var languages: [String] = []

        if let id = initialAudioTrackId,
           let track = plexAudioTracksFromMetadata().first(where: { $0.id == id }) {
            languages.append(contentsOf: languageCandidates(for: track))
        }

        if let saved = titleTrackChoice?.audio { languages.append(saved.language) }
        languages.append(TrackIntentStore.effectiveAudioIntent.language)

        if let selected = plexAudioTracksFromMetadata().first(where: { $0.isDefault }) {
            languages.append(contentsOf: languageCandidates(for: selected))
        }

        return uniqueNonEmpty(languages)
    }

    private func aetherPreferredSubtitleLanguages() -> [String] {
        var languages: [String] = []

        switch initialSubtitleSelection {
        case .track(let id):
            if let track = plexSubtitleTracksFromMetadata().first(where: { $0.id == id }) {
                languages.append(contentsOf: languageCandidates(for: track))
            }
        case .off:
            return []
        case .auto:
            break
        }

        // The title's saved choice, unless a reload named its own track above.
        if languages.isEmpty {
            switch titleTrackChoice?.subtitle {
            case .off: return []
            case let .track(language, _, _, _) where !language.isEmpty: return [language]
            default: break
            }
        }

        switch TrackIntentStore.subtitleIntent {
        case let .track(language, _, _, _) where !language.isEmpty:
            languages.append(language)
        case .off:
            break
        case .track, .none:
            // No stored intent (or an intent with no usable language): fall
            // back to the file's forced/default subtitle stream.
            if let selected = plexSubtitleTracksFromMetadata()
                .first(where: { $0.isForced || $0.isDefault }) {
                languages.append(contentsOf: languageCandidates(for: selected))
            }
        }

        return uniqueNonEmpty(languages)
    }

    private func languageCandidates(for track: MediaTrack) -> [String] {
        [track.languageCode, track.language]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private func uniqueNonEmpty(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for value in values {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    /// Subscribe to Aether's player surface so the view model's
    /// universal state (playbackState, currentTime, errors) mirrors the
    /// engine. Called whenever a fresh AetherPlayer is created in
    /// startWithFallback.
    private func bindAetherPublishers(_ player: AetherPlayer) {
        // Same instance on a next-episode swap, so drop the previous bind
        // before adding this one.
        aetherCancellables.removeAll()
        player.playbackStatePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                // End-of-stream must route through `updatePlaybackState(.ended)`
                // (not direct assignment) so the EOF -> `handlePlaybackEnded`
                // chain fires for Aether: mark-watched + Plex scrobble + next-up
                // post-video. Aether surfaces this via `PlaybackState.ended`
                // (AetherEngine 4.0.0, #63); before that the engine collapsed
                // end-of-media to `.idle` and this never fired. Every other
                // state keeps the existing direct assignment so Aether's
                // loading/seeking behavior is unchanged.
                if state == .ended {
                    self.updatePlaybackState(.ended)
                } else if state == .playing, player.isBuffering {
                    self.updatePlaybackState(.buffering)
                } else {
                    self.updatePlaybackState(state)
                }
                // Load the Up Next panel list once playback starts. The aether
                // route never publishes a backing AVPlayer, so this can't hang
                // off `$currentAVPlayer` (that path serves the hls route only).
                // Driven off `.playing` — the decode-backend-independent signal.
                if state == .playing, !self.upNextEpisodesLoaded {
                    self.upNextEpisodesLoaded = true
                    Task { await self.loadUpNextEpisodes() }
                }
                if state == .playing { self.detectBakedLetterbox(using: player) }
            }
            .store(in: &aetherCancellables)

        // Ids are monotonic per engine instance, so a fresh player starts over.
        seekHold = SeekHoldLogic()
        inFlightRelativeSeekTarget = nil
        seekGeneration += 1
        player.seekEvents
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in
                guard let self else { return }
                if let time = self.seekHold.apply(event) {
                    self.currentTime = time
                }
            }
            .store(in: &aetherCancellables)

        player.timePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] time in
                guard let self else { return }
                // A tick that predates the landing reports the position the
                // picture has already left: it would snap the rail back to
                // where the seek started, and hand markers and the content
                // filter a stale playhead to act on.
                guard !self.seekHold.isHolding else { return }
                self.currentTime = time
                // Drive marker handling for Aether (skip intro/credits/ad buttons,
                // auto-skip, and the real Plex credits-marker post-video trigger).
                // Mirrors the AVPlayer periodic observer (~line 979). Aether
                // ticks at 0.1s (native host)
                // or 0.25s (software host), both finer than checkMarkers' ~0.5s
                // assumption, so no throttle change is needed.
                self.checkMarkers(at: time)
                self.tickReplayWindow(at: time)
                self.applyContentFilter(at: time)
            }
            .store(in: &aetherCancellables)

        player.durationPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] dur in
                if dur > 0 { self?.duration = dur }
            }
            .store(in: &aetherCancellables)

        player.errorPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] err in
                self?.errorMessage = err.userFacingDescription
            }
            .store(in: &aetherCancellables)

        // Subtitle overlay feed: Aether decodes cues (text and PGS/DVB
        // bitmap) and publishes them; the host renders via
        // CaptionOverlayView driven by this model. sourceTime shares
        // the engine clock tick so cue lookup can't drift from playback.
        // A reused player replays the last item's cues on subscribe.
        player.$subtitleCues
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] cues in
                self?.aetherSubtitleModel.update(cues: cues)
            }
            .store(in: &aetherCancellables)

        player.$assTrack
            .receive(on: DispatchQueue.main)
            .sink { [weak self] track in self?.assTrack = track }
            .store(in: &aetherCancellables)

        // Mirrored onto the view model because AetherPlayer is not an
        // ObservableObject: a SwiftUI view reading `aetherPlayer.videoSize`
        // directly would never re-render, since `$aetherPlayer` only fires
        // when the PLAYER changes, not its properties.
        player.$videoSize
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] size in
                guard let self else { return }
                // The engine reports AVPlayer's presentation size, which some
                // items never deliver; the file's own dimensions keep the
                // caption overlay measuring against the real picture.
                self.videoSize = size.width > 0 && size.height > 0 ? size : self.plexVideoSize
            }
            .store(in: &aetherCancellables)

        player.$sourceTime
            .receive(on: DispatchQueue.main)
            .sink { [weak self] t in
                self?.aetherSubtitleModel.sourceTime = t
            }
            .store(in: &aetherCancellables)

        // Up Next early resolve. The playhead must know the next episode
        // BEFORE the credits marker so the overlay can present without a
        // fetch stall. Guarded to run once per episode; the publisher
        // re-emits on every Aether AVPlayer swap.
        player.$currentAVPlayer
            .receive(on: DispatchQueue.main)
            .sink { [weak self] avp in
                guard let self, avp != nil else { return }  // hls route (AVPlayer-backed) only
                Task { await self.resolveNextEpisodeEarlyIfNeeded() }
            }
            .store(in: &aetherCancellables)

        // Engine track lists. Both funnel through updateTrackLists(), which
        // merges them with Plex's streams into ONE list per type (engine index
        // as the id, Plex's forced/SDH/commentary labels folded on). Either
        // side can arrive first, so the merge re-runs on each.
        // A reused player replays the outgoing item's value; the load publishes this item's.
        player.$audioTracks
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tracks in
                guard let self, !tracks.isEmpty else { return }
                self.updateTrackLists()
            }
            .store(in: &aetherCancellables)

        player.$subtitleTracks
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tracks in
                guard let self, !tracks.isEmpty else { return }
                self.updateTrackLists()
            }
            .store(in: &aetherCancellables)

        player.$activeAudioTrackId
            .receive(on: DispatchQueue.main)
            .sink { [weak self] id in
                guard let self, let id else { return }
                self.currentAudioTrackId = id
            }
            .store(in: &aetherCancellables)

        player.$activeSubtitleTrackId
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] id in
                // Ignore engine-originated nil, exactly as the audio sink above
                // does. The engine transiently clears its active subtitle index
                // to nil while it rebuilds the pipeline (e.g. on an audio-track
                // change) and then re-arms the same subtitle — but that nil
                // would otherwise flip our UI to "off" even though captions keep
                // rendering. A genuine user turn-off sets currentSubtitleTrackId
                // directly via selectSubtitleTrackWithoutSaving, not through this
                // mirror sink, so dropping nil here doesn't miss real off events.
                // A track read unseen for the content filter is not the user's pick.
                guard let self, let id, self.silentSubtitleTrackId == nil else { return }
                // Track ids ARE engine indices on this route (see TrackMerge) —
                // the engine's active index needs no translation.
                self.currentSubtitleTrackId = id
            }
            .store(in: &aetherCancellables)

        player.$isBuffering
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak player] buffering in
                guard let self, let player else { return }
                self.handleAetherBufferingChanged(buffering, player: player)
            }
            .store(in: &aetherCancellables)
    }

    // MARK: - HLS Manifest Debugging

    /// Fetch and log the HLS master manifest to inspect track labels and I-frame playlists.
    private func logHLSManifest(url: URL, headers: [String: String]) async {
        let url = avPlayerURL(url)
        var request = URLRequest(url: url)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            if let manifest = String(data: data, encoding: .utf8) {
                print("[HLS Manifest] ===== Master Playlist =====")
                for line in manifest.components(separatedBy: "\n") {
                    print("[HLS Manifest] \(line)")
                }
                print("[HLS Manifest] ===== End =====")

                // Quick summary
                let hasIFrame = manifest.contains("EXT-X-I-FRAME")
                let audioTags = manifest.components(separatedBy: "\n").filter { $0.contains("TYPE=AUDIO") }
                let subtitleTags = manifest.components(separatedBy: "\n").filter { $0.contains("TYPE=SUBTITLES") }
                print("[HLS Manifest] I-Frame playlist: \(hasIFrame ? "YES" : "NO")")
                print("[HLS Manifest] Audio tracks: \(audioTags.count)")
                print("[HLS Manifest] Subtitle tracks: \(subtitleTags.count)")

                // Also fetch and log keyframe playlist if present
                if let iframeLine = manifest.components(separatedBy: "\n")
                    .first(where: { $0.contains("EXT-X-I-FRAME-STREAM-INF") }),
                   let uriRange = iframeLine.range(of: "URI=\""),
                   let endQuote = iframeLine[uriRange.upperBound...].firstIndex(of: "\"") {
                    let keyframeRelative = String(iframeLine[uriRange.upperBound..<endQuote])
                    let keyframeURL: URL?
                    if keyframeRelative.contains("://") {
                        keyframeURL = URL(string: keyframeRelative)
                    } else {
                        keyframeURL = URL(string: keyframeRelative, relativeTo: url.deletingLastPathComponent())
                    }
                    if let kfURL = keyframeURL {
                        var kfRequest = URLRequest(url: kfURL)
                        for (key, value) in headers { kfRequest.setValue(value, forHTTPHeaderField: key) }
                        if let (kfData, _) = try? await URLSession.shared.data(for: kfRequest),
                           let kfManifest = String(data: kfData, encoding: .utf8) {
                            let kfLines = kfManifest.components(separatedBy: "\n")
                            print("[HLS Manifest] ===== Keyframe Playlist (\(kfLines.count) lines) =====")
                            for line in kfLines.prefix(20) { print("[HLS Manifest/KF] \(line)") }
                            if kfLines.count > 20 { print("[HLS Manifest/KF] ... (\(kfLines.count - 20) more lines)") }
                        }
                    }
                }
            }
        } catch {
            print("[HLS Manifest] Failed to fetch: \(error.localizedDescription)")
        }
    }

    // MARK: - AVPlayer Creation

    /// Create an AVPlayer for a URL (direct play or HLS).
    /// - Parameter allowEnrichment: false rebuilds the item on the plain URL,
    ///   skipping `HLSManifestEnricher`. The enricher exists only to inject
    ///   audio/subtitle track LABELS, but it does so by handing AVFoundation a
    ///   custom-scheme asset, and nothing but the delegate can load that scheme.
    ///   So any failure inside it costs the whole session, on the HLS route that
    ///   is itself already the fallback after an Aether startup failure. Sentry
    ///   RIVULET-62 catches exactly that: direct play 404s, the HLS preflight
    ///   proves the plain URL serves a variant with segments, and then the
    ///   enriched asset dies with "unsupported URL" (RIVULET-55) and the user
    ///   gets nothing. `retryWithoutEnrichment` calls this to trade the labels
    ///   for a session that plays.
    private func loadAVPlayer(url: URL, headers: [String: String]?, allowEnrichment: Bool = true) throws {
        let url = avPlayerURL(url)
        teardownAVPlayerObservers()
        player?.pause()
        hlsManifestEnricher = nil

        let asset: AVURLAsset

        // For HLS URLs, use the manifest enricher to inject audio/subtitle track labels.
        // The enricher intercepts ONLY the master playlist (custom scheme), patches it,
        // and rewrites all sub-URLs to absolute HTTP so AVPlayer fetches them directly.
        // Plex only: the enricher is tuned to the PMS manifest and labels
        // tracks from Plex metadata, which a provider transcode need not match.
        if allowEnrichment,
           case .plex = source,
           url.path.contains("start.m3u8") || url.pathExtension == "m3u8",
           let headers = headers {
            let enricher = HLSManifestEnricher(metadata: metadata, headers: headers, originalURL: url)
            if let enrichedURL = enricher.enrichedURL(from: url) {
                hlsManifestEnricher = enricher
                asset = AVURLAsset(url: enrichedURL)
                asset.resourceLoader.setDelegate(enricher, queue: DispatchQueue(label: "com.rivulet.hls-enricher"))
            } else {
                var options: [String: Any] = [:]
                options["AVURLAssetHTTPHeaderFieldsKey"] = headers
                asset = AVURLAsset(url: url, options: options)
            }
        } else {
            var options: [String: Any] = [:]
            if let headers = headers, !headers.isEmpty {
                options["AVURLAssetHTTPHeaderFieldsKey"] = headers
            }
            asset = AVURLAsset(url: url, options: options)
        }

        let item = AVPlayerItem(asset: asset)

        // Feed metadata to AVPlayerViewController (info panel + Now Playing)
        item.externalMetadata = buildExternalMetadata()
        if let markers = buildNavigationMarkers() {
            item.navigationMarkerGroups = markers
        }

        if let existing = player {
            existing.replaceCurrentItem(with: item)
        } else {
            let newPlayer = AVPlayer(playerItem: item)
            player = newPlayer
            _playerForCleanup = newPlayer
        }

        setupAVPlayerObservers()
        updatePlaybackState(.loading)
    }

    // MARK: - AVPlayerItem Metadata

    /// Build external metadata for AVPlayerViewController info panel and Now Playing.
    private func buildExternalMetadata() -> [AVMetadataItem] {
        var items: [AVMetadataItem] = []

        // Title
        let displayTitle: String
        if metadata.type == "episode" {
            let seasonNum = metadata.parentIndex ?? 0
            let episodeNum = metadata.index ?? 0
            let epTitle = metadata.title ?? ""
            displayTitle = "S\(seasonNum) E\(episodeNum) · \(epTitle)"
        } else {
            displayTitle = metadata.title ?? ""
        }
        items.append(makeMetadataItem(.commonIdentifierTitle, value: displayTitle))

        // Show name (for episodes)
        if metadata.type == "episode", let showName = metadata.grandparentTitle {
            items.append(makeMetadataItem(
                .iTunesMetadataTrackSubTitle,
                value: showName
            ))
        }

        // Description
        if let summary = metadata.summary {
            items.append(makeMetadataItem(.commonIdentifierDescription, value: summary))
        }

        // Genre
        if let genres = metadata.Genre, !genres.isEmpty {
            let genreString = genres.compactMap(\.tag).joined(separator: ", ")
            if !genreString.isEmpty {
                items.append(makeMetadataItem(.quickTimeMetadataGenre, value: genreString))
            }
        }

        // Content rating
        if let rating = metadata.contentRating {
            items.append(makeMetadataItem(
                .iTunesMetadataContentRating,
                value: rating
            ))
        }

        // Year. commonIdentifierCreationDate is a DATE-typed key; passing a
        // bare "2025" string makes AVKit misparse it (it rendered a wrong
        // year, e.g. 2042). Hand it a real Date (Jan 1 of the year).
        if let year = metadata.year {
            var comps = DateComponents()
            comps.year = year
            comps.month = 1
            comps.day = 1
            if let date = Calendar(identifier: .gregorian).date(from: comps) {
                items.append(makeMetadataItem(.commonIdentifierCreationDate, value: date as NSDate))
            }
        }

        // Artwork — for episodes use season/show poster, for movies use poster/backdrop
        if let image = nowPlayingArtwork(),
           let jpegData = image.jpegData(compressionQuality: 0.85) {
            items.append(makeMetadataItem(.commonIdentifierArtwork, value: jpegData))
        }

        // Audio format description — helps AVPlayerViewController label the audio track
        let audioDesc = buildAudioDescription()
        if !audioDesc.isEmpty {
            items.append(makeMetadataItem(
                .quickTimeMetadataInformation,
                value: audioDesc
            ))
        }

        return items
    }

    /// Select the best artwork image for Now Playing.
    /// Episodes: season poster → show poster → episode thumb → backdrop
    /// Movies: poster (thumb) → backdrop
    private func nowPlayingArtwork() -> UIImage? {
        if metadata.type == "episode" {
            // Prefer season/show poster over episode screenshot for Now Playing
            if let poster = seasonPosterImage { return poster }
        }
        return loadingThumbImage ?? loadingArtImage
    }

    /// Fetch the season or show poster for episode Now Playing artwork.
    /// Called before building external metadata so the image is ready.
    private func fetchSeasonPosterIfNeeded() async {
        guard metadata.type == "episode" else { return }

        // Try season poster first, then show poster
        let posterURL = artworkURL(
            plex: { plexImageURL(metadata.parentThumb ?? metadata.grandparentThumb) },
            provider: { $0.item.parentArtwork?.poster ?? $0.item.grandparentArtwork?.poster }
        )
        guard let url = posterURL else { return }

        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            if let image = UIImage(data: data) {
                seasonPosterImage = image
            }
        } catch {
            // Fall through to episode thumb/backdrop
        }
    }

    /// Build a human-readable audio description from metadata.
    private func buildAudioDescription() -> String {
        let codec = metadata.Media?.first?.audioCodec?.uppercased() ?? ""
        let channels = metadata.Media?.first?.audioChannels ?? 0

        guard !codec.isEmpty else { return "" }

        let codecName: String
        switch codec {
        case "EAC3", "EC-3": codecName = "Dolby Digital+"
        case "AC3": codecName = "Dolby Digital"
        case "AAC": codecName = "AAC"
        case "DTS": codecName = "DTS"
        case "DTS-HD", "DTSHD": codecName = "DTS-HD MA"
        case "TRUEHD", "MLP": codecName = "Dolby TrueHD"
        case "FLAC": codecName = "FLAC"
        default: codecName = codec
        }

        let channelDesc: String
        switch channels {
        case 8: channelDesc = "7.1"
        case 6: channelDesc = "5.1"
        case 2: channelDesc = "Stereo"
        case 1: channelDesc = "Mono"
        default: channelDesc = channels > 0 ? "\(channels)ch" : ""
        }

        if channelDesc.isEmpty {
            return codecName
        }
        return "\(codecName) \(channelDesc)"
    }

    /// Fetch chapter thumbnail images from Plex with limited concurrency.
    /// Uses a concurrency limit to avoid N+1 API call patterns flagged by Sentry.
    private func fetchChapterThumbnails(chapters: [PlexChapter]) async {
        let thumbChapters: [(index: Int, url: URL)] = chapters.compactMap { chapter in
            guard let index = chapter.index, let url = chapterThumbnailURL(chapter) else { return nil }
            return (index, url)
        }
        let thumbCount = thumbChapters.count
        guard thumbCount > 0 else { return }
        print("[Chapters] Fetching \(thumbCount) chapter thumbnails (max 3 concurrent)...")

        // Use a limited concurrency approach to avoid N+1 API call detection
        let maxConcurrency = 3

        await withTaskGroup(of: (Int, Data?).self) { group in
            var iterator = thumbChapters.makeIterator()
            var inFlight = 0

            // Seed initial batch
            while inFlight < maxConcurrency, let (index, url) = iterator.next() {
                group.addTask {
                    do {
                        let (data, _) = try await URLSession.shared.data(from: url)
                        return (index, data)
                    } catch {
                        return (index, nil)
                    }
                }
                inFlight += 1
            }

            // As each completes, start the next
            for await (index, data) in group {
                if let data {
                    chapterThumbnails[index] = data
                }
                inFlight -= 1

                // Start next fetch if available
                if let (nextIndex, url) = iterator.next() {
                    group.addTask {
                        do {
                            let (data, _) = try await URLSession.shared.data(from: url)
                            return (nextIndex, data)
                        } catch {
                            return (nextIndex, nil)
                        }
                    }
                    inFlight += 1
                }
            }
        }

        print("[Chapters] Fetched \(chapterThumbnails.count)/\(thumbCount) chapter thumbnails")
    }

    /// A Plex chapter's own thumb path; a provider chapter's image from its
    /// detail (the shim numbers chapters from 1 in detail order).
    func chapterThumbnailURL(_ chapter: PlexChapter) -> URL? {
        artworkURL(
            plex: { plexImageURL(chapter.thumb) },
            provider: { playback in
                guard let index = chapter.index, playback.detail.chapters.indices.contains(index - 1) else { return nil }
                return playback.detail.chapters[index - 1].thumbnailURL
            }
        )
    }

    /// Build navigation markers from Plex chapters (preferred) or intro/credits markers (fallback).
    private func buildNavigationMarkers() -> [AVNavigationMarkersGroup]? {
        // Prefer real chapters from the media file (Plex returns these at metadata level, not Part level)
        let chapters = metadata.Chapter ?? []
        if !chapters.isEmpty {
            let timedGroups: [AVTimedMetadataGroup] = chapters.compactMap { chapter in
                guard let startMs = chapter.startTimeOffset,
                      let endMs = chapter.endTimeOffset else { return nil }

                let start = CMTime(value: CMTimeValue(startMs), timescale: 1000)
                let end = CMTime(value: CMTimeValue(endMs), timescale: 1000)
                let range = CMTimeRange(start: start, end: end)

                let title = chapter.tag ?? "Chapter \(chapter.index ?? 0)"
                var items = [makeMetadataItem(.commonIdentifierTitle, value: title)]

                if let index = chapter.index, let imageData = chapterThumbnails[index] {
                    items.append(makeMetadataItem(.commonIdentifierArtwork, value: imageData))
                }

                return AVTimedMetadataGroup(items: items, timeRange: range)
            }
            if !timedGroups.isEmpty {
                return [AVNavigationMarkersGroup(title: nil, timedNavigationMarkers: timedGroups)]
            }
        }

        // Fall back to Plex markers (intro, credits)
        guard let markers = metadata.Marker, !markers.isEmpty else { return nil }

        let timedGroups: [AVTimedMetadataGroup] = markers.compactMap { marker in
            guard let startMs = marker.startTimeOffset,
                  let endMs = marker.endTimeOffset else { return nil }

            let start = CMTime(value: CMTimeValue(startMs), timescale: 1000)
            let end = CMTime(value: CMTimeValue(endMs), timescale: 1000)
            let range = CMTimeRange(start: start, end: end)

            let titleItem = makeMetadataItem(.commonIdentifierTitle, value: marker.type?.capitalized ?? "Marker")
            return AVTimedMetadataGroup(items: [titleItem], timeRange: range)
        }

        guard !timedGroups.isEmpty else { return nil }
        return [AVNavigationMarkersGroup(title: nil, timedNavigationMarkers: timedGroups)]
    }

    /// Helper to create an AVMutableMetadataItem.
    private func makeMetadataItem(_ identifier: AVMetadataIdentifier, value: Any) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value as? NSCopying & NSObjectProtocol
        item.extendedLanguageTag = "und"
        return item.copy() as! AVMetadataItem
    }

    /// One-shot fallback path to Plex HLS.
    private func attemptRivuletHLSFallback(
        resumeTime: TimeInterval,
        reason: String,
        failureKind: DirectPlayFailureKind
    ) async throws {
        guard !isAttemptingRivuletHLSFallback else {
            throw PlayerError.loadFailed("HLS fallback already in progress")
        }
        guard !hasAttemptedRivuletHLSFallback else {
            throw PlayerError.loadFailed("Already attempted HLS fallback")
        }

        isAttemptingRivuletHLSFallback = true
        hasAttemptedRivuletHLSFallback = true
        defer { isAttemptingRivuletHLSFallback = false }

        print("[Fallback] Failed (\(failureKind.rawValue), reason=\(reason)) → HLS")

        let fallback: (url: URL, headers: [String: String], sessionId: String?)?
        if case .provider = source {
            fallback = try await switchToProviderTranscode(resumeTime: resumeTime).map { ($0, [:], nil) }
        } else if resumeTime <= 0.5, let prebuiltURL = rivuletFallbackURL, !rivuletFallbackHeaders.isEmpty {
            let sessionId = URLComponents(url: prebuiltURL, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "session" })?.value
            fallback = (prebuiltURL, rivuletFallbackHeaders, sessionId)
        } else {
            fallback = buildRivuletHLSURL(offset: resumeTime)
        }

        guard let fallback else {
            throw PlayerError.loadFailed("Unable to build HLS fallback URL")
        }

        // The Aether session is torn down here, so this is the point the
        // session stops being the planned route. Tagged before the preflight:
        // a fallback that dies in preflight still died on HLS.
        transcodeTrackIDs = nil
        beginHLSSwitch(to: fallback)

        diagnostics.step("hls_fallback_preflight", detail: "reason=\(reason) kind=\(failureKind.rawValue)")
        let transcodeReady = await waitForHLSTranscodeReady(url: fallback.url, headers: fallback.headers)
        if !transcodeReady {
            // RIVULET-19. Capture with the full causal chain: the Aether failure
            // that sent us here, plus what the server said on all 8 preflight
            // polls. Reported as `fallback_preflight_failed` — the user got
            // NOTHING, both routes died.
            let error = await preflightFailureOrMissingFile()
            diagnostics.step("hls_fallback_preflight_failed")
            // A file gone from the server: its transcoder reads the same
            // missing file. A breadcrumb (`recordMissingFile`), not an app bug.
            if case .fileUnavailable = error { throw error }
            diagnostics.capture(error, event: "fallback_preflight_failed", extraTags: [
                "fallback_reason": reason,
                "player_type": "avplayer"
            ])
            throw error
        }
        diagnostics.step("hls_fallback_preflight_ready")

        try await finishHLSSwitch(to: fallback, resumeTime: resumeTime)
    }

    /// First half of moving onto an HLS URL: stops the outgoing Plex transcode and any
    /// Aether session, and points the session at the new URL. The caller preflights.
    private func beginHLSSwitch(to hls: (url: URL, headers: [String: String], sessionId: String?)) {
        stopOutgoingTranscode()
        cancelAetherStallWatchdog()
        // Left running, Aether keeps its audio under the AVPlayer and holds the
        // render surface (UniversalPlayerView switches surfaces on aetherPlayer == nil).
        releaseAetherPlayer()
        teardownAVPlayerObservers()
        player?.pause()
        streamURL = hls.url
        streamHeaders = hls.headers
        plexSessionId = hls.sessionId
        activeRoute = .hls(url: hls.url, headers: hls.headers)
        AppHangContext.setPlaybackRoute(activeRoute?.description)
        stallTracker.noteSeekOrLoad(at: Date())
    }

    /// Second half: load the preflighted URL and seek to where playback was.
    private func finishHLSSwitch(to hls: (url: URL, headers: [String: String], sessionId: String?),
                                 resumeTime: TimeInterval) async throws {
        try loadAVPlayer(url: hls.url, headers: hls.headers)
        if resumeTime > 0 {
            await player?.seek(to: CMTime(seconds: resumeTime, preferredTimescale: 600))
        }
        stallTracker.noteSeekOrLoad(at: Date())
    }

    /// Callers move to HLS, whose track ids are Plex stream ids, so the engine-indexed lists go too.
    private func releaseAetherPlayer() {
        guard let ap = aetherPlayer else { return }
        ap.stop()
        aetherPlayer = nil
        aetherSubtitleModel.update(cues: [])
        assTrack = nil
        audioTracks = []
        subtitleTracks = []
    }

    private func releaseAVPlayer() {
        guard player != nil else { return }
        teardownAVPlayerObservers()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        _playerForCleanup = nil
        hlsManifestEnricher = nil
        hlsRelay = nil
    }

    /// Frees the server transcode this session was playing, if any.
    private func stopOutgoingTranscode() {
        guard case .plex = source, let sessionId = plexSessionId else { return }
        plexSessionId = nil
        stopTranscode(sessionId: sessionId)
    }

    private func stopTranscode(sessionId: String) {
        let serverURL = serverURL
        let authToken = authToken
        Task {
            await PlexNetworkManager.shared.stopTranscodeSession(
                serverURL: serverURL,
                authToken: authToken,
                sessionId: sessionId
            )
        }
    }

    /// The provider's server transcode, from where playback stopped. A new
    /// play session: the old one is stopped, and the stored stream and its
    /// reporter follow the new one. Returns the URL to play, with no headers.
    /// `maxBitrate` (bps) caps it; nil leaves the bitrate to the server.
    func switchToProviderTranscode(resumeTime: TimeInterval, maxBitrate: Int? = nil,
                                   tracks: PlexTrackIDs = PlexTrackIDs()) async throws -> URL? {
        guard case .provider(var playback) = source else { return nil }
        playback.stream = try await playback.provider.transcodeStream(
            for: playback.item.ref,
            sourceID: providerTargetSourceID ?? playback.stream.source.id,
            startTime: resumeTime,
            maxBitrate: maxBitrate,
            // A shim stream id is the provider's index; Plex's 0 (off) is -1 there.
            audioStreamIndex: tracks.audio,
            subtitleStreamIndex: tracks.subtitle.map { $0 == 0 ? -1 : $0 }
        )
        try Task.checkCancellation()
        providerTargetSourceID = nil
        playback.quality.choice = qualityChoice
        playback.quality.plan = activeStreamPlan
        await stopProviderReporter(at: resumeTime)
        setProviderStream(playback)
        return playback.stream.source.streamURL
    }

    /// The playing version's uncapped stream as a new play session, or nil when the
    /// server would only transcode it (nothing changes then).
    private func resolveProviderOriginal(at time: TimeInterval) async throws -> PlaybackPlan? {
        guard case .provider(var playback) = source else { return nil }
        let stream = try await playback.provider.resolveStream(for: playback.item.ref,
                                                               sourceID: providerTargetSourceID ?? playback.stream.source.id)
        try Task.checkCancellation()
        guard stream.source.streamKind != .hlsTranscode, let plan = Self.providerPlan(for: stream) else { return nil }
        providerTargetSourceID = nil
        playback.stream = stream
        playback.quality.choice = qualityChoice
        playback.quality.plan = .original
        await stopProviderReporter(at: time)
        setProviderStream(playback)
        return plan
    }

    // MARK: - Streaming Quality

    /// The in-player Quality menu. Holds for the rest of this player session, Up Next included.
    func selectQuality(_ quality: StreamingQuality) {
        sessionQuality = quality
        enqueueStreamWork { vm in
            let before = vm.planSnapshot
            let tracks = vm.currentPlexTrackIDs()
            let picks = vm.currentTrackPicks
            await vm.decideStreamPlan()
            let sameVersion = vm.versionID == before.version
            guard vm.activeStreamPlan != before.plan || !sameVersion else { return }
            // Another version's stream ids mean nothing on this one, so the picks carry over by language.
            await vm.reloadStream(toOriginal: vm.activeStreamPlan == .original, reason: "quality_menu",
                                  tracks: sameVersion ? tracks : vm.plexTrackIDs(carrying: picks), restoring: before)
        }
    }

    /// Picks this item's version and plan. Probes only when Auto has no fresh measurement.
    private func decideStreamPlan() async {
        if case .provider(let playback) = source {
            await decideProviderPlan(probing: playback.quality.probeURL)
            return
        }
        let isRelay = PlexRelay.isRelayURL(serverURL)
        isHomeLocation = StreamingQuality.isHome(serverURL: serverURL)
        let setting = sessionQuality ?? StreamingQuality.setting(home: isHomeLocation)
        qualityChoice = setting
        stallTracker = StallTracker()
        let measured = QualityDecision.needsProbe(setting: setting, isRelay: isRelay) ? await throughputKbps() : nil
        let cap = QualityDecision.capKbps(setting: setting, measuredKbps: measured, isRelay: isRelay)
        applyVersion(baseVersionChoice, to: serverOrderedMedia, capKbps: cap)
        activeStreamPlan = metadata.isDolbyVisionOnly ? .original : QualityDecision.decide(
            setting: setting, sourceKbps: metadata.Media?.first?.sourceKbps, measuredKbps: measured, isRelay: isRelay)
        diagnostics.step("quality_decided", detail: "setting=\(setting.rawValue) plan=\(activeStreamPlan.step?.kbps ?? 0)")
    }

    /// `.provider`: a new plan, re-picking the version under the cap the way `applyVersion` does for Plex.
    private func decideProviderPlan(probing url: URL?) async {
        guard case .provider(let playback) = source else { return }
        let setting = sessionQuality ?? StreamingQuality.setting(home: isHomeLocation)
        qualityChoice = setting
        stallTracker = StallTracker()
        var measured: Int?
        if QualityDecision.needsProbe(setting: setting, isRelay: false) {
            let throughput = await ProviderPlayback.measure(url, reusing: lastThroughput)
            if let throughput { lastThroughput = throughput }
            measured = throughput?.kbps
        }
        let cap = QualityDecision.capKbps(setting: setting, measuredKbps: measured, isRelay: false)
        let playing = playback.stream.source
        var target = VersionRanking.choose(baseVersionChoice, from: playback.detail.mediaSources, capKbps: cap) ?? playing
        if target.id == playing.id { target = playing }
        if target.id != versionID {
            metadata = ProviderPlaybackMetadata.make(detail: playback.detail, source: target, extras: playback.extras)
        }
        providerTargetSourceID = target.id == playing.id ? nil : target.id
        // The detail's entry is the file itself, never a transcode's numbers.
        let file = playback.detail.mediaSources.first { $0.id == target.id } ?? target
        activeStreamPlan = QualityDecision.decide(setting: setting, sourceKbps: file.sourceKbps,
                                                  measuredKbps: measured, isRelay: false)
        diagnostics.step("quality_decided", detail: "setting=\(setting.rawValue) plan=\(activeStreamPlan.step?.kbps ?? 0)")
    }

    private var serverOrderedMedia: [PlexMedia] {
        Self.serverOrder(metadata.Media ?? [], playingIndex: playingMediaServerIndex)
    }

    /// Undoes `VersionRanking.select`, which moved the playing version first from `playingIndex`.
    nonisolated static func serverOrder(_ media: [PlexMedia], playingIndex: Int) -> [PlexMedia] {
        var media = media
        guard media.indices.contains(playingIndex) else { return media }
        media.insert(media.removeFirst(), at: playingIndex)
        return media
    }

    /// Link speed from a ranged read of the best version's file; nil when the probe fails.
    private func throughputKbps() async -> Int? {
        if let last = lastThroughput, Date().timeIntervalSince(last.at) < 600 { return last.kbps }
        var probe = metadata
        probe.Media = VersionRanking.select(baseVersionChoice, in: serverOrderedMedia).media
        guard let server = URL(string: serverURL),
              let direct = ContentRouter.buildDirectPlayURL(context: ContentRoutingContext(
                metadata: probe, serverURL: server, authToken: authToken)) else { return nil }
        let kbps = await ThroughputProbe.measure(url: direct.url, headers: rivuletDirectPlayHeaders())
        if let kbps { lastThroughput = (kbps, Date()) }
        diagnostics.step("throughput_probe", detail: kbps.map { "\($0) kbps" } ?? "failed")
        return kbps
    }

    /// Up Next may reuse a prewarmed direct URL only when nothing could turn the next item into a transcode.
    private var nextEpisodePlaysOriginal: Bool {
        guard !PlexRelay.isRelayURL(serverURL) else { return false }
        return (sessionQuality ?? StreamingQuality.setting(home: StreamingQuality.isHome(serverURL: serverURL))) == .original
    }

    /// Auto's step-down: two stalls within a minute, or one lasting 10 s. Seeks and loads never count.
    private func trackQualityStall(from previous: UniversalPlaybackState, to next: UniversalPlaybackState) {
        guard next == .buffering else {
            if previous == .buffering {
                longStallTask?.cancel()
                longStallTask = nil
            }
            return
        }
        guard previous != .buffering, qualityChoice == .auto, !isReloadingStream, !isSwappingItem else { return }
        switch stallTracker.bufferingStarted(at: Date()) {
        case .ignored:
            break
        case .stepDown:
            stepDownQuality(reason: "repeated_stalls")
        case .counted:
            longStallTask?.cancel()
            longStallTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(StallTracker.longStall))
                guard let self, !Task.isCancelled, self.playbackState == .buffering else { return }
                self.stepDownQuality(reason: "long_stall")
            }
        }
    }

    /// One ladder step below what plays, reloaded at the playhead. Never steps up.
    private func stepDownQuality(reason: String) {
        longStallTask?.cancel()
        longStallTask = nil
        stallTracker.noteStepDown()
        // The watchdog's seek-and-kick would race the reload.
        cancelAetherStallWatchdog()
        enqueueStreamWork { vm in
            guard !vm.metadata.isDolbyVisionOnly,
                  let step = QualityDecision.stepDown(from: vm.activeStreamPlan,
                                                      sourceKbps: vm.metadata.Media?.first?.sourceKbps) else { return }
            let before = vm.planSnapshot
            vm.activeStreamPlan = .transcode(step)
            let crumb = Breadcrumb(level: .info, category: "playback.quality")
            crumb.message = "Auto stepped down (\(reason))"
            crumb.data = ["step_kbps": step.kbps]
            SentryBridge.addBreadcrumb(crumb)
            await vm.reloadStream(toOriginal: false, reason: "quality_step_down", tracks: vm.currentPlexTrackIDs(),
                                  restoring: before)
        }
    }

    /// A transcode carries the server's selected audio and subtitle, so a new pick restarts it at the playhead.
    private func reloadTranscodeForTrackChange() {
        guard case .hls = activeRoute, player != nil, !trackReloadQueued else { return }
        trackReloadQueued = true
        enqueueStreamWork { vm in
            vm.trackReloadQueued = false
            guard vm.aetherPlayer == nil, case .hls = vm.activeRoute else { return }
            await vm.reloadStream(toOriginal: false, reason: "track_change", tracks: vm.currentPlexTrackIDs(),
                                  restoring: vm.planSnapshot)
        }
    }

    /// Cancelling the newest task cancels the whole chain. Work queued for an item that was swapped out never runs.
    private func enqueueStreamWork(_ work: @escaping @MainActor (UniversalPlayerViewModel) async -> Void) {
        let previous = streamWorkTask
        let stops = stopCount
        let generation = itemGeneration
        streamWorkTask = Task { @MainActor [weak self] in
            await withTaskCancellationHandler {
                await previous?.value
            } onCancel: {
                previous?.cancel()
            }
            guard let self, stops == self.stopCount, generation == self.itemGeneration,
                  !Task.isCancelled else { return }
            self.isReloadingStream = true
            defer { self.isReloadingStream = false }
            await work(self)
        }
    }

    /// Reloads at the playhead on the file or on a transcode at `activeStreamPlan`'s step,
    /// keeping the paused state and the audio and subtitle picks.
    /// A provider that will not transcode leaves the old stream playing and the plan as `snapshot` had it.
    private func reloadStream(toOriginal: Bool, reason: String, tracks: PlexTrackIDs,
                              restoring snapshot: PlanSnapshot) async {
        let resumeTime = playheadForReload
        let resume = playbackState != .paused
        diagnostics.step("quality_reload", detail: "reason=\(reason) step=\(activeStreamPlan.step?.kbps ?? 0)")
        do {
            if toOriginal {
                try await reloadOriginal(at: resumeTime, tracks: tracks)
            } else {
                try await reloadTranscode(at: resumeTime, tracks: tracks)
            }
            guard !Task.isCancelled else { return }
            if resume {
                activePlayer_play()
            } else {
                activePlayer_pause()
                updatePlaybackState(.paused)
            }
        } catch MediaProviderError.transcodeRequired {
            activeStreamPlan = snapshot.plan
            metadata = snapshot.metadata
            providerTargetSourceID = snapshot.providerTargetSourceID
            diagnostics.step("quality_reload_unsupported", detail: "reason=\(reason)")
        } catch {
            if isCancellationError(error) || Task.isCancelled { return }
            // Auto stepped down to help, and the server would not convert:
            // back on the file at the playhead rather than ending the session.
            if reason == "quality_step_down", !preflightFoundServerDown, snapshot.plan == .original, originalPlan() != nil {
                diagnostics.step("quality_step_down_failed_back_to_original")
                activeStreamPlan = .original
                await reloadStream(toOriginal: true, reason: "quality_step_down_failed", tracks: tracks, restoring: snapshot)
                return
            }
            errorMessage = (error as? PlayerError)?.userFacingDescription
                ?? PlayerError.loadFailed(error.localizedDescription).userFacingDescription
            updatePlaybackState(.failed((error as? PlayerError) ?? .loadFailed(error.localizedDescription)))
            if case .fileUnavailable = error as? PlayerError { return }
            diagnostics.capture(error, event: "quality_reload_failed", extraTags: [
                "quality_reload_reason": reason,
                "player_type": toOriginal ? "aether" : "avplayer"
            ])
        }
    }

    /// The AVPlayer item's own clock; the periodic observer behind `currentTime` lags a fresh seek.
    private var playheadForReload: TimeInterval {
        if aetherPlayer == nil, let seconds = player?.currentTime().seconds, seconds.isFinite, seconds > 0 {
            return seconds
        }
        return currentTime
    }

    private func reloadTranscode(at time: TimeInterval, tracks: PlexTrackIDs) async throws {
        let hls: (url: URL, headers: [String: String], sessionId: String?)
        if case .provider = source {
            guard let url = try await switchToProviderTranscode(
                resumeTime: time, maxBitrate: activeStreamPlan.step.map { $0.kbps * 1000 }, tracks: tracks) else {
                throw PlayerError.loadFailed("Unable to start the provider transcode")
            }
            transcodeTrackIDs = tracks
            hls = (url, [:], nil)
        } else {
            transcodeTrackIDs = tracks
            await putTrackSelection(tracks)
            guard let built = buildRivuletHLSURL(offset: time) else {
                throw PlayerError.loadFailed("Unable to build HLS URL")
            }
            hls = built
        }
        try Task.checkCancellation()
        beginHLSSwitch(to: hls)
        guard await waitForHLSTranscodeReady(url: hls.url, headers: hls.headers) else {
            throw await preflightFailureOrMissingFile()
        }
        try Task.checkCancellation()
        try await finishHLSSwitch(to: hls, resumeTime: time)
        playbackPlan = PlaybackPlan(policy: .directPlayFirst, primary: .hls(url: hls.url, headers: hls.headers),
                                    fallbacks: [], reasoning: ["quality_reload"])
        // Reseeds in Plex stream ids from `transcodeTrackIDs`.
        audioTracks = []
        subtitleTracks = []
        updateTrackLists()
    }

    /// Back to the untouched file at `time`, through the same start a fresh play uses.
    private func reloadOriginal(at time: TimeInterval, tracks: PlexTrackIDs) async throws {
        let plan: PlaybackPlan?
        if case .provider = source {
            plan = try await resolveProviderOriginal(at: time)
        } else {
            plan = ContentRouter.plan(for: ContentRoutingContext(
                metadata: metadata, serverURL: URL(string: serverURL)!, authToken: authToken,
                playbackPolicy: .directPlayFirst))
        }
        try Task.checkCancellation()
        guard let plan, case .aether(let url, let headers) = plan.primary else {
            // A provider that won't direct play this file serves its uncapped transcode instead.
            if case .provider = source { return try await reloadTranscode(at: time, tracks: tracks) }
            throw PlayerError.loadFailed("No direct-play URL")
        }
        stopOutgoingTranscode()
        releaseAVPlayer()
        playbackPlan = plan
        activeRoute = plan.primary
        AppHangContext.setPlaybackRoute(plan.primary.description)
        streamURL = url
        streamHeaders = headers ?? rivuletDirectPlayHeaders()
        rivuletFallbackURL = nil
        rivuletFallbackHeaders = [:]
        hasAttemptedRivuletHLSFallback = false
        // Engine ids differ from Plex ids, so the picks re-apply once the engine lists its tracks.
        initialAudioTrackId = tracks.audio
        initialSubtitleSelection = tracks.subtitle.map { $0 == 0 ? .off : .track(id: $0) } ?? .auto
        hasAppliedAudioPreference = false
        hasAppliedSubtitlePreference = false
        audioTracks = []
        subtitleTracks = []
        aetherPlayer?.prepareForItemReplacement()
        try await startWithFallback(plan: plan, startTime: time)
    }

    /// Audio and subtitle picks as Plex stream ids, which survive a route change.
    /// `subtitle` 0 is off; nil leaves the server's choice alone.
    struct PlexTrackIDs {
        var audio: Int?
        var subtitle: Int?
    }

    private func currentPlexTrackIDs() -> PlexTrackIDs {
        guard aetherPlayer != nil else {
            return PlexTrackIDs(audio: currentAudioTrackId, subtitle: currentSubtitleTrackId ?? 0)
        }
        let audio = currentAudioTrackId
            .flatMap { id in audioTracks.first { $0.id == id }?.streamIndex }
            .flatMap { index in plexAudioTracksFromMetadata().first { $0.streamIndex == index }?.id }
        guard let subtitleId = currentSubtitleTrackId else { return PlexTrackIDs(audio: audio, subtitle: 0) }
        guard let track = subtitleTracks.first(where: { $0.id == subtitleId }) else {
            return PlexTrackIDs(audio: audio, subtitle: nil)
        }
        let plexSubs = plexSubtitleTracksFromMetadata()
        let subtitle: Int?
        if track.isExternal {
            // Sidecars pair by registration order, as in `subtitleTrackMatchingPlexStreamId`.
            let ordinal = subtitleTracks.filter(\.isExternal).firstIndex { $0.id == subtitleId } ?? -1
            subtitle = plexSubs.filter { $0.subtitleKey != nil }[safe: ordinal]?.id
        } else {
            subtitle = track.streamIndex.flatMap { index in plexSubs.first { $0.streamIndex == index }?.id }
        }
        return PlexTrackIDs(audio: audio, subtitle: subtitle)
    }

    /// What `applyAudioPreference` and `applySubtitlePreference` will pick on the Plex list, so a
    /// transcode starts on those tracks instead of restarting once they load. nil leaves the server's choice.
    private var startingTrackSelection: PlexTrackIDs {
        let streams = metadata.Media?.first?.Part?.first?.Stream ?? []
        let audio = plexAudioTracksFromMetadata()
        let subs = plexSubtitleTracksFromMetadata()
        var ids = PlexTrackIDs()
        let selectedAudio = streams.first { $0.isAudio && $0.selected == true }?.id
        let defaultAudio = streams.first { $0.isAudio && $0.default == true }?.id
        let choice = titleTrackChoice
        if let id = initialAudioTrackId, audio.contains(where: { $0.id == id }) {
            ids.audio = id
        } else if let intent = choice?.audio,
                  let match = TitleTrackMatch.audio(intent, title: choice?.audioTitle, in: audio) {
            ids.audio = match.id
        } else if let selectedAudio, let defaultAudio, selectedAudio != defaultAudio,
                  audio.contains(where: { $0.id == selectedAudio }) {
            ids.audio = selectedAudio
        } else {
            ids.audio = TrackIntentResolver.resolveAudio(intent: TrackIntentStore.effectiveAudioIntent, in: audio)?.id
        }
        switch initialSubtitleSelection {
        case .off:
            ids.subtitle = 0
            return ids
        case .track(let id) where subs.contains(where: { $0.id == id }):
            ids.subtitle = id
            return ids
        default:
            break
        }
        if let saved = choice?.subtitle {
            if saved == .off {
                ids.subtitle = 0
                return ids
            }
            if let match = TitleTrackMatch.subtitle(saved, title: choice?.subtitleTitle, in: subs) {
                ids.subtitle = match.id
                return ids
            }
        }
        let intent = TrackIntentStore.subtitleIntent
        if let selected = streams.first(where: { $0.isSubtitle && $0.selected == true })?.id,
           let track = subs.first(where: { $0.id == selected }), !track.isDefault, !track.isForced,
           TrackIntentResolver.plexSelectedSubtitleMayOverride(track, intent: intent) {
            ids.subtitle = selected
        } else if let intent {
            ids.subtitle = TrackIntentResolver.resolveSubtitle(intent: intent, in: subs)?.id ?? 0
        }
        return ids
    }

    /// The playing audio and subtitle tracks; a nil subtitle is off.
    private var currentTrackPicks: (audio: MediaTrack?, subtitle: MediaTrack?) {
        (audioTracks.first { $0.id == currentAudioTrackId },
         currentSubtitleTrackId.flatMap { id in subtitleTracks.first { $0.id == id } })
    }

    /// `picks` matched by language and kind onto the version `metadata` now carries.
    private func plexTrackIDs(carrying picks: (audio: MediaTrack?, subtitle: MediaTrack?)) -> PlexTrackIDs {
        let audio = picks.audio.flatMap {
            TrackIntentResolver.resolveAudio(intent: AudioIntent(from: $0), in: plexAudioTracksFromMetadata())?.id
        }
        let subtitle = picks.subtitle.map {
            TrackIntentResolver.resolveSubtitle(intent: SubtitleIntent(from: $0), in: plexSubtitleTracksFromMetadata())?.id ?? 0
        } ?? 0
        return PlexTrackIDs(audio: audio, subtitle: subtitle)
    }

    /// What a quality reload restores when a provider will not serve the new plan.
    struct PlanSnapshot {
        let plan: StreamPlan
        let metadata: PlexMetadata
        let providerTargetSourceID: String?
        let version: String?
    }

    private var planSnapshot: PlanSnapshot {
        PlanSnapshot(plan: activeStreamPlan, metadata: metadata,
                     providerTargetSourceID: providerTargetSourceID, version: versionID)
    }

    /// The version the next reload plays: the provider's source id, else the Plex media id.
    private var versionID: String? {
        if case .provider(let playback) = source { return providerTargetSourceID ?? playback.stream.source.id }
        return playingMediaID
    }

    /// Plex reads the part's selected streams when a transcode session starts.
    private func putTrackSelection(_ tracks: PlexTrackIDs) async {
        guard case .plex = source, let partId = metadata.Media?.first?.Part?.first?.id else { return }
        let network = PlexNetworkManager.shared
        if let audio = tracks.audio {
            await network.setSelectedAudioStream(serverURL: serverURL, authToken: authToken,
                                                 partId: partId, audioStreamID: audio)
        }
        // A subtitle stored on the Apple TV is nothing the server knows.
        if let subtitle = tracks.subtitle, !LocalSubtitleStore.isLocal(streamID: subtitle) {
            await network.setSelectedSubtitleStream(serverURL: serverURL, authToken: authToken,
                                                    partId: partId, subtitleStreamID: subtitle)
        }
    }

    // MARK: - RIVULET-19 Failure Probe

    /// After an aether startup failure, fetch a small prefix of the stream URL
    /// and record WHAT the server actually returned.
    ///
    /// Why this exists
    /// ---------------
    /// RIVULET-19 is `HLSVideoEngine: open failed (openFailed(code:
    /// -1094995529))`, the project's largest unresolved error. That code is
    /// FFmpeg's AVERROR_INVALIDDATA, raised when the demuxer opened a byte
    /// stream and could not parse it as media. It fires on the aether route at
    /// startup across every codec, resolution and dynamic range we ship, which
    /// rules out a codec or container cause and points at the bytes simply not
    /// being the media file. The engine identifies containers purely by probing
    /// the first bytes, so any non-media body (an HTML error page, a JSON error,
    /// a login redirect) fails exactly this way. What we cannot tell from the
    /// current telemetry is WHICH non-media body dominates. One release of this
    /// classification answers that.
    ///
    /// Why there is no preflight on the success path
    /// ---------------------------------------------
    /// This runs ONLY from the aether failure catch. Nobody should later
    /// "improve" it into a check that runs before every direct play. A preflight
    /// on the hot path would add a network round trip to every single playback
    /// start to serve a case that, by the numbers, is rare and already
    /// self-rescuing: roughly 95 percent of these failures are silently
    /// recovered by the HLS fallback. That is the definition of a "just in case"
    /// feature the project's design philosophy rejects, and it would cost every
    /// user latency to diagnose a minority. Diagnostics belong on the path that
    /// is already broken.
    ///
    /// Why it does not block the fallback
    /// ----------------------------------
    /// The call site does not await this. The user is already staring at a
    /// stalled player, and the HLS fallback is their recovery, so inserting even
    /// a few seconds of probe in front of it would trade a real user-visible
    /// delay for a diagnostic. Running it concurrently costs the fallback
    /// nothing measurable: it is a single ranged GET of one kilobyte against a
    /// server the fallback is not using (the fallback targets the Plex transcode
    /// endpoint, this targets the direct-play origin that just failed).
    ///
    /// Why it cannot make a failure worse
    /// ----------------------------------
    /// Everything inside is best-effort. The request has its own short timeout,
    /// every error is swallowed, and no result of this function is ever read by
    /// playback logic. If it throws, hangs or returns nothing, the fallback
    /// proceeds exactly as it did before this existed.
    ///
    /// - Parameters:
    ///   - url: The direct-play URL the engine failed to open. Used ONLY to
    ///     build the request. It is never logged, never attached to an event,
    ///     and never included in any string this function produces.
    ///   - headers: The same headers the failed load used, so the probe sees
    ///     what the engine saw rather than an unauthenticated response.
    ///   - error: The originating aether failure, reported as the event's error
    ///     so the probe lands on the same issue lineage.
    ///   - kind: The classified failure, carried as a tag for filtering.
    private func probeStreamBodyForDiagnostics(
        url: URL,
        headers: [String: String],
        error: Error,
        kind: DirectPlayFailureKind
    ) {
        // A deadline expiry is a hang, not a bad body. The engine never got far
        // enough to reject the bytes, so there is no body question to answer and
        // probing would only add noise to #245's separate investigation. Skipped
        // deliberately rather than by omission.
        if error is AetherLoadTimeoutPolicy.TimedOut { return }

        Task { @MainActor [weak self] in
            guard let self else { return }

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            // Short on purpose. This races nothing, but a probe that outlives
            // the player session it describes is useless, and the failure it
            // investigates is a parse failure rather than a slow server.
            request.timeoutInterval = 5
            request.setValue(StreamBodyClassifier.probeRangeHeader, forHTTPHeaderField: "Range")
            for (key, value) in headers {
                request.addValue(value, forHTTPHeaderField: key)
            }

            // Fully defensive: any throw here is discarded and playback recovery
            // is unaffected.
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse else {
                return
            }

            let classification = StreamBodyClassifier.classify(data)
            let summary = StreamBodyClassifier.describe(
                status: http.statusCode,
                contentType: http.value(forHTTPHeaderField: "Content-Type"),
                classification: classification,
                byteCount: data.count
            )

            self.diagnostics.recordFailureBodyProbe(
                summary: summary,
                classification: classification.rawValue,
                status: http.statusCode,
                error: error,
                kind: kind
            )
        }
    }

    // MARK: - HLS Trust Relay

    /// AVPlayer and the preflight use system trust, so an origin the Plex API
    /// session accepts on its own rule is reached through a loopback relay (#337).
    private func prepareHLSRelay(for url: URL) async {
        if hlsRelay?.localURL(for: url) != nil { return }
        hlsRelay = nil
        guard await HLSTrustRelay.systemTrustRefuses(url) else { return }
        hlsRelay = await HLSTrustRelay.start(for: url)
        diagnostics.step("hls_trust_relay", detail: hlsRelay == nil ? "failed to start" : "started")
    }

    private func avPlayerURL(_ url: URL) -> URL {
        hlsRelay?.localURL(for: url) ?? url
    }

    // MARK: - HLS Transcode Preflight

    /// Program the panel for the transcode before its item loads, and wait out
    /// the switch so the first frames do not land mid-handshake.
    ///
    /// The engine does this on the aether route; here nothing else does. A bare
    /// AVPlayer in an AVPlayerLayer never writes `preferredDisplayCriteria`
    /// (only AVPlayerViewController applies an item's criteria), so before this
    /// a transcode played at whatever rate and range the home screen was in.
    ///
    /// Rate and range come from the master playlist, which states what the
    /// server is sending. It names no codec, so Dolby Vision is inferred: the
    /// source is DV, the variant is PQ, and no quality step asked for a
    /// re-encode, which is when Plex passes the video through on the DV profile
    /// the URL requests. A wrong guess leaves the panel in DV with an HDR10
    /// picture, which tvOS presents.
    private func programTranscodeDisplayCriteria() async {
        let manager = DisplayCriteriaManager.shared
        guard manager.isDisplayCriteriaMatchingEnabled else { return }
        let info = hlsMasterPlaylist.flatMap(HLSVariantDisplayInfo.parse(master:))
        let media = metadata.Media?.first(where: { "\($0.id)" == playingMediaID }) ?? metadata.Media?.first
        let sourceVideo = media?.Part?.first?.Stream?.first(where: { $0.isVideo })
        guard let frameRate = info?.frameRate ?? sourceVideo?.frameRate else { return }
        let range = info?.range ?? .sdr
        let isDolbyVision = range == .pq && metadata.hasDolbyVision && activeStreamPlan.step == nil
        manager.configureWithFormatDescription(
            frameRate: Float(frameRate),
            width: Int32(info?.width ?? sourceVideo?.width ?? 1920),
            height: Int32(info?.height ?? sourceVideo?.height ?? 1080),
            isDolbyVision: isDolbyVision,
            isHDR10: range == .pq && !isDolbyVision,
            isHLG: range == .hlg
        )
        playerDebugLog("🖥️ DisplayCriteria: transcode \(range) @ \(frameRate)fps dv=\(isDolbyVision)")
        diagnostics.step("transcode_display_criteria",
                         detail: "rate=\(frameRate) range=\(range) dv=\(isDolbyVision)")
        await manager.waitForDisplaySwitchIfNeeded()
    }

    // MARK: - A file the server no longer has

    private var isRetryingPlayback = false
    /// Set once per play: the item was re-read after a 404, so a second 404
    /// means the file is gone rather than renamed.
    private var hasRefetchedAfterMissingFile = false
    /// Other servers' (or other libraries') copies of a title whose file is
    /// gone here, best first, for the error's Ways to Watch button.
    @Published private(set) var otherCopiesOfMissingFile: [OtherServersAvailabilityChecker.ServerCopy] = []

    /// The engine was refused the file with a 404 (sourceRefused carries the
    /// HTTP status). Plex items only: a provider's stream has no item to re-read.
    private func isMissingFile(_ error: Error) -> Bool {
        guard case .plex = source,
              (error as? PlayerError)?.engineKind == EngineFailureKind.sourceRefused else { return false }
        return aetherPlayer?.lastEngineErrorUnderlying?.code == 404
    }

    /// The file this item pointed at is gone: replaced by an upgrade, moved,
    /// or deleted, while the app still held the old address (a Continue
    /// Watching card, a loaded page). Re-read the item once; a different file
    /// plays from the same position, and the same file or no item at all is
    /// `fileUnavailable`. Lists holding the old address refresh either way.
    private func recoverFromMissingFile(startTime: TimeInterval?, original: Error) async throws {
        defer { NotificationCenter.default.post(name: .plexDataNeedsRefresh, object: nil) }
        if let guid = metadata.guid { await OtherServersAvailabilityChecker.shared.forget(plexGuid: guid) }
        guard !hasRefetchedAfterMissingFile, let ratingKey = metadata.ratingKey else {
            diagnostics.recordMissingFile("still_missing")
            throw await fileUnavailableError()
        }
        hasRefetchedAfterMissingFile = true
        let failedPart = metadata.Media?.first?.Part?.first?.key
        let fresh: PlexMetadata
        do {
            fresh = try await PlexNetworkManager.shared.getFullMetadata(
                serverURL: serverURL, authToken: authToken, ratingKey: ratingKey)
        } catch {
            if Self.isNotFound(error) {
                diagnostics.recordMissingFile("item_gone")
                throw await fileUnavailableError()
            }
            // The server did not say: report what the engine saw.
            throw original
        }
        applyVersion(currentVersionChoice, to: fresh.Media)
        guard let part = metadata.Media?.first?.Part?.first?.key, part != failedPart else {
            diagnostics.recordMissingFile("same_file")
            throw await fileUnavailableError()
        }
        diagnostics.recordMissingFile("new_file")
        if let markers = fresh.Marker, !markers.isEmpty { metadata.Marker = markers }
        resetPreparedStreamContext()
        await prepareStreamURL()
        guard let plan = playbackPlan else { throw await fileUnavailableError() }
        try await startWithFallback(plan: plan, startTime: startTime)
    }

    private static func isNotFound(_ error: Error) -> Bool {
        switch error as? PlexAPIError {
        case .notFound: return true
        case .httpError(let status, _): return status == 404
        default: return false
        }
    }

    /// Names this server and finds the title's other copies for the error.
    private func fileUnavailableError() async -> PlayerError {
        let checker = OtherServersAvailabilityChecker.shared
        let servers = await checker.enabledServers()
        let here = servers.first { $0.serverURL == serverURL }
        if let guid = metadata.guid {
            let ratingKey = metadata.ratingKey
            otherCopiesOfMissingFile = await checker.copies(plexGuid: guid).filter { copy in
                !(copy.serverURL == serverURL && copy.ratingKey == ratingKey)
            }
        }
        return .fileUnavailable(serverName: here?.name)
    }

    /// Ways to Watch from the error: the player closes and the title's page
    /// opens on the first other copy, where every copy is listed.
    func openOtherCopyOfMissingFile() {
        guard let copy = otherCopiesOfMissingFile.first else { return }
        Task { @MainActor in
            guard let meta = try? await PlexNetworkManager.shared.getFullMetadata(
                serverURL: copy.serverURL, authToken: copy.token, ratingKey: copy.ratingKey) else { return }
            let main = MediaProviderRegistry.shared.plexProvider
            let providerID = copy.serverURL == PlexAuthManager.shared.selectedServerURL
                ? (main?.id ?? "plex:\(copy.machineId)") : "plex:\(copy.machineId)"
            let item = PlexMediaMapper.item(meta, providerID: providerID,
                                            serverURL: copy.serverURL, authToken: copy.token)
            DetailCopySelection.pinnedToOwnCopy.insert(item.ref)
            openAfterExit(item)
        }
    }

    /// Wait for the HLS transcode session to be ready before loading playback.
    /// Plex needs time to start the transcoder and generate the initial manifest and segments.
    /// This method verifies both the manifest and at least one segment are accessible
    /// - Parameters:
    ///   - url: The HLS manifest URL
    ///   - headers: HTTP headers including auth token
    /// - Returns: true if the transcode is ready, false if it failed to start
    private func waitForHLSTranscodeReady(url: URL, headers: [String: String]) async -> Bool {
        hlsMasterPlaylist = nil
        preflightFoundServerDown = false
        if MainServerHealth.shared.isOffline, MainServerHealth.shared.isMainServer(url) {
            preflightFoundServerDown = true
            return false
        }
        var connectionFailures = 0
        var serverErrors = 0
        await prepareHLSRelay(for: url)
        let url = avPlayerURL(url)
        await PlexNetworkManager.shared.startTranscodeDecision(hlsURL: url, headers: headers)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10

        // Add auth headers
        for (key, value) in headers {
            request.addValue(value, forHTTPHeaderField: key)
        }

        // Try up to 8 times with delays to give Plex time to start the transcode
        for attempt in 1...8 {
            do {

                let (data, response) = try await URLSession.shared.data(for: request)

                if let httpResponse = response as? HTTPURLResponse {

                    if httpResponse.statusCode == 200 && data.count > 0 {
                        if let content = String(data: data, encoding: .utf8) {
                            // Check for valid HLS manifest with actual content
                            let hasHeader = content.contains("#EXTM3U")
                            let hasVariants = content.contains(".m3u8")
                            let hasSegments = content.contains("#EXTINF")

                            if hasHeader && hasVariants {
                                hlsMasterPlaylist = content
                                // This is a master playlist - follow a variant to check for segments
                                if let variantReady = await checkVariantPlaylist(masterContent: content, baseURL: url, headers: headers), variantReady {
                                    diagnostics.recordPreflightAttempt(attempt, outcome: "ready (variant has segments)")
                                    return true
                                } else {
                                    // Master resolved but the variant has no #EXTINF yet:
                                    // the transcoder started but is not producing segments.
                                    // Distinct from a 404, and the likeliest RIVULET-19 shape.
                                    diagnostics.recordPreflightAttempt(attempt, outcome: "200 master, variant has NO segments (transcoder starving)")
                                }
                            } else if hasHeader && hasSegments {
                                // This is already a media playlist with segments
                                diagnostics.recordPreflightAttempt(attempt, outcome: "ready (media playlist has segments)")
                                return true
                            } else if hasHeader {
                                // Has header but no content yet
                                diagnostics.recordPreflightAttempt(attempt, outcome: "200 manifest header only, no variants/segments")
                            } else {
                                print("🎬 [HLSPreflight] Invalid manifest content")
                                // A 200 that is not a manifest is usually a Plex HTML
                                // error page. Record a prefix so we can tell.
                                let prefix = content.prefix(120).replacingOccurrences(of: "\n", with: " ")
                                diagnostics.recordPreflightAttempt(attempt, outcome: "200 but NOT a manifest: \(prefix)")
                            }
                        } else {
                            diagnostics.recordPreflightAttempt(attempt, outcome: "200 but body is not UTF-8 (\(data.count) bytes)")
                        }
                    } else if httpResponse.statusCode == 404 || httpResponse.statusCode == 503 {
                        // Transcode not started yet
                        if httpResponse.statusCode == 503 { serverErrors += 1 }
                        diagnostics.recordPreflightAttempt(attempt, outcome: "HTTP \(httpResponse.statusCode) (transcode not started)")
                    } else {
                        let body = String(data: data.prefix(500), encoding: .utf8) ?? "<\(data.count) non-UTF8 bytes>"
                        print("🎬 [HLSPreflight] Unexpected status \(httpResponse.statusCode): \(body)")
                        diagnostics.recordPreflightAttempt(
                            attempt, outcome: "HTTP \(httpResponse.statusCode) (unexpected): \(body)")
                    }
                }
            } catch {
                print("🎬 [HLSPreflight] Error: \(error.localizedDescription)")
                let nsError = error as NSError
                diagnostics.recordPreflightAttempt(
                    attempt,
                    outcome: "transport error \(nsError.domain) code=\(nsError.code): \(error.localizedDescription)"
                )
                // Up to 90 s of polls against a server that is not there, which
                // the viewer sat through to read "taking too long".
                if MainServerHealth.isConnectionFailure(error) {
                    connectionFailures += 1
                    if connectionFailures >= 2 {
                        preflightFoundServerDown = true
                        return false
                    }
                }
            }

            // Wait before retrying (increasing delay: 0.5s, 1s, 1.5s, 2s, 2.5s, 3s, 3.5s, 4s)
            if attempt < 8 {
                let delay = Double(attempt) * 0.5
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }

        print("🎬 [HLSPreflight] Transcode failed to start after 8 attempts")
        preflightFoundServerDown = serverErrors == 8
        return false
    }

    /// The last preflight's server: gone, or answering 503 to every poll.
    private var preflightFoundServerDown = false

    private var preflightFailure: PlayerError {
        .loadFailed(preflightFoundServerDown ? PlayerError.serverUnavailableMessage
                                             : "HLS transcode session failed to start")
    }

    /// The preflight's failure, unless the file itself is gone from the
    /// server (it answers 404 for the part): then `fileUnavailable`, with a
    /// breadcrumb in place of an error event. The engine may not have said
    /// 404 itself; a probe that fails over to its native path ends in some
    /// other error, and only the transcoder's refusal reaches here.
    private func preflightFailureOrMissingFile() async -> PlayerError {
        guard !preflightFoundServerDown, case .plex = source,
              let part = metadata.Media?.first?.Part?.first?.key,
              await PlexNetworkManager.shared.partIsMissing(serverURL: serverURL, authToken: authToken, partKey: part)
        else { return preflightFailure }
        diagnostics.recordMissingFile("transcode_refused")
        NotificationCenter.default.post(name: .plexDataNeedsRefresh, object: nil)
        return await fileUnavailableError()
    }

    /// This item's plan with no quality step, when it has a file to play.
    private func originalPlan() -> PlaybackPlan? {
        guard case .plex = source, let server = URL(string: serverURL) else { return nil }
        let plan = ContentRouter.plan(for: ContentRoutingContext(
            metadata: metadata, serverURL: server, authToken: authToken, playbackPolicy: .directPlayFirst))
        if case .aether = plan.primary { return plan }
        return nil
    }

    /// The first variant playlist a master names, resolved against `baseURL`.
    /// Matched on the path: a provider's variant line carries a query
    /// ("main.m3u8?ApiKey=..."); PMS's has none, so it is unaffected.
    static func firstVariantURL(inMaster masterContent: String, baseURL: URL) -> URL? {
        for line in masterContent.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // An empty line would resolve to the master itself.
            if !trimmed.isEmpty, !trimmed.hasPrefix("#"),
               let url = URL(string: trimmed, relativeTo: baseURL),
               url.path.hasSuffix(".m3u8") {
                return url.absoluteURL
            }
        }
        return nil
    }

    /// Check if a variant playlist has actual segments ready
    private func checkVariantPlaylist(masterContent: String, baseURL: URL, headers: [String: String]) async -> Bool? {
        guard let variant = Self.firstVariantURL(inMaster: masterContent, baseURL: baseURL) else {
            print("🎬 [HLSPreflight] No variant playlist URL found in master")
            return nil
        }

        var request = URLRequest(url: variant)
        request.httpMethod = "GET"
        request.timeoutInterval = 5

        for (key, value) in headers {
            request.addValue(value, forHTTPHeaderField: key)
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)

            if let httpResponse = response as? HTTPURLResponse,
               httpResponse.statusCode == 200,
               let content = String(data: data, encoding: .utf8) {

                // Check if variant playlist has actual segments
                let hasSegments = content.contains("#EXTINF")
                let hasMediaContent = content.contains(".mp4") || content.contains(".ts") || content.contains(".m4s")

                if hasSegments && hasMediaContent {
                    return true
                } else {
                    return false
                }
            } else {
                return false
            }
        } catch {
            print("🎬 [HLSPreflight] Failed to fetch variant: \(error.localizedDescription)")
            return false
        }
    }

    func stopPlayback() {
        stopCount += 1
        streamPreparationTask?.cancel()
        streamPreparationTask = nil
        streamWorkTask?.cancel()
        longStallTask?.cancel()
        longStallTask = nil
        cancelAetherStallWatchdog()
        clearReplayWindow()
        contentFilter.reset()
        subtitleImageReader.read([])
        releaseThumbnailCache()
        cancelEngineThumbnail()

        // Clear the active playback route and content from the App Hang scope
        // (RIVULET-41) so a later hang off the player isn't tagged with a stale
        // route or content shape.
        AppHangContext.setPlaybackRoute(nil)
        AppHangContext.clearContent()
        bufferingStartedAt = nil

        // Stop AetherPlayer if active
        aetherPlayer?.stop()
        aetherPlayer = nil
        aetherSubtitleModel.update(cues: [])
        assTrack = nil

        teardownAVPlayerObservers()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        _playerForCleanup = nil
        hlsManifestEnricher = nil
        hlsRelay = nil

        // Stop the Plex transcode session so the server frees resources immediately.
        // Without this, switching between DV files can timeout waiting for the init segment
        // because the server is still busy with the previous transcode.
        // A provider's reporter stops its own encoding on `stopped`.
        stopOutgoingTranscode()

        controlsTimer?.invalidate()
        wheelScrubbingTimer?.invalidate()
        wheelScrubbingTimer = nil
        wheelScrubbing = false
        hideCompatibilityNotice()

        // Reset display criteria to default (allows TV to return to normal mode)
        DisplayCriteriaManager.shared.reset()

        // Re-enable screensaver
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func togglePlayPause() {
        if isPlaying {
            activePlayer_pause()
        } else {
            activePlayer_play()
        }
        showControlsTemporarily()
    }

    /// Resume playback (used by remote commands)
    func resume() {
        pausedDueToAppInactive = false
        activePlayer_play()
        showControlsTemporarily()
    }

    /// Pause playback (used by remote commands)
    func pause() {
        activePlayer_pause()
        showControlsTemporarily()
    }

    // MARK: - Active Player Helpers

    private func activePlayer_play() {
        if let ap = aetherPlayer {
            ap.play()
            return
        }
        player?.play()
    }

    private func activePlayer_pause() {
        if let ap = aetherPlayer {
            ap.pause()
            return
        }
        player?.pause()
    }

    private func handleAetherBufferingChanged(_ buffering: Bool, player: AetherPlayer) {
        guard aetherPlayer === player else { return }

        if buffering {
            updatePlaybackState(.buffering)
            startAetherStallWatchdog(for: player)
        } else {
            cancelAetherStallWatchdog()
            if playbackState == .buffering {
                updatePlaybackState(player.isPlaying ? .playing : .paused)
            }
        }
    }

    private func cancelAetherStallWatchdog() {
        aetherStallWatchdogTask?.cancel()
        aetherStallWatchdogTask = nil
    }

    private func startAetherStallWatchdog(for player: AetherPlayer) {
        cancelAetherStallWatchdog()

        // A paused session isn't stalled, it's parked, so there is nothing to
        // recover and a recovery kick would be a restart the user never asked
        // for (issue #247).
        guard StallWatchdogPolicy.shouldArm(
            userIntendsToPlay: player.intendsToPlay,
            playbackState: playbackState
        ) else { return }

        let baselineTime = currentTime
        aetherStallWatchdogTask = Task { @MainActor [weak self, weak player] in
            guard let self, let player else { return }

            try? await Task.sleep(nanoseconds: UInt64(self.aetherStallRecoveryDelay * 1_000_000_000))
            guard !Task.isCancelled,
                  self.aetherPlayer === player,
                  player.isBuffering else { return }

            // Re-checked here, not just at arm time: the delay is 20s, and the
            // user can pause or the screensaver can take the display in that
            // window. `play()` below may rebuild the whole Aether session (it
            // runs any pending foreground reload), so this is the guard that
            // keeps a dimmed, paused Apple TV from bursting back into playback.
            guard StallWatchdogPolicy.shouldKick(
                userIntendsToPlay: player.intendsToPlay,
                playbackState: self.playbackState,
                applicationState: UIApplication.shared.applicationState
            ) else { return }

            let recoveryTime = self.currentTime
            guard recoveryTime <= baselineTime + 0.5 else { return }

            let kickTarget = min(max(0, recoveryTime + 0.1), max(player.duration, recoveryTime))
            await player.seek(to: kickTarget)
            player.play()

            try? await Task.sleep(nanoseconds: UInt64(self.aetherStallFailureDelay * 1_000_000_000))
            guard !Task.isCancelled,
                  self.aetherPlayer === player,
                  player.isBuffering,
                  self.currentTime <= recoveryTime + 0.5 else { return }

            let error = PlayerError.networkError("Aether playback stalled while waiting for buffered media")
            self.errorMessage = error.userFacingDescription
            self.updatePlaybackState(.failed(error))
        }
    }

    /// - Parameter revealsControls: whether the seek should surface the
    ///   transport chrome (the normal reveal-the-scrubber affordance). A marker
    ///   skip taken while the chrome is hidden passes `false` so the jump
    ///   doesn't pop the rail open.
    func seek(to time: TimeInterval, revealsControls: Bool = true) async {
        // An absolute seek (scrub commit, marker skip) supersedes any relative
        // one still in flight; the next skip starts from where this lands.
        seekGeneration += 1
        inFlightRelativeSeekTarget = nil
        stallTracker.noteSeekOrLoad(at: Date())
        if let ap = aetherPlayer {
            await ap.seek(to: time)
        } else {
            await player?.seek(to: CMTime(seconds: time, preferredTimescale: 600))
        }
        stallTracker.noteSeekOrLoad(at: Date())
        if revealsControls { showControlsTemporarily() }
    }

    func seekRelative(by seconds: TimeInterval) async {
        // The skip glyph shows on the press, not after the seek lands.
        let intSeconds = Int(abs(seconds))
        showSeekIndicator(seconds >= 0 ? .forward(intSeconds) : .backward(intSeconds))
        let base = inFlightRelativeSeekTarget ?? currentTime
        let targetTime = max(0, min(base + seconds, duration))
        // tvOS Show on Skip Back covers skips back of up to 30s in total.
        if seconds < 0, (replayWindow?.invokedAt ?? base) - targetTime <= 30,
           Self.systemShowsSubtitlesOnSkipBack() {
            openCaptionWindow(until: base)
        }
        inFlightRelativeSeekTarget = targetTime
        seekGeneration += 1
        let generation = seekGeneration
        stallTracker.noteSeekOrLoad(at: Date())
        if let ap = aetherPlayer {
            await ap.seek(to: targetTime)
        } else {
            await player?.seek(to: CMTime(seconds: targetTime, preferredTimescale: 600))
        }
        stallTracker.noteSeekOrLoad(at: Date())
        // Only the newest seek clears it; an older one returning late must not
        // drop the base a newer one is still building on.
        if seekGeneration == generation { inFlightRelativeSeekTarget = nil }
        // REFRESH the auto-hide timer when the chrome is already up; never
        // SUMMON it. A skip is a skip, not a request for chrome. The seek
        // indicator above is the feedback for a hidden-chrome skip.
        //
        // This is the SECOND caller on this path — `UniversalPlayerView`'s
        // `.seekRelative` case has the same call — and gating only that one left
        // the behaviour unchanged, because this one still ran. Sibling
        // `seek(to:revealsControls:)` above already takes the decision as a
        // parameter for the same reason.
        if showControls { showControlsTemporarily() }
    }

    /// tvOS Settings > Video and Audio > Automatic Subtitles > Show on Skip Back (default on).
    /// No public API: AVKit reads it through this libAccessibility function. Off if absent.
    private static let systemShowsSubtitlesOnSkipBack: () -> Bool = {
        guard let lib = dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY),
              let sym = dlsym(lib, "_AXSAutomaticSubtitlesShowOnSkipBack") else { return { false } }
        let read = unsafeBitCast(sym, to: (@convention(c) () -> Int32).self)
        return { read() != 0 }
    }()

    /// Turns subtitles on until playback passes `point` (#329: also opened by
    /// a skip back when the system's Show on Skip Back is on). Extends an open window.
    private func openCaptionWindow(until point: TimeInterval) {
        if let window = replayWindow {
            replayWindow = window.extended(to: point)
        } else {
            replayWindow = ReplayWindowLogic(invokedAt: point, priorSubtitleTrackId: currentSubtitleTrackId)
            if currentSubtitleTrackId == nil, let track = preferredReplaySubtitleTrack() {
                selectSubtitleTrackWithoutSaving(id: track.id, reloadsTranscode: false)
            }
        }
    }

    /// A full (non-forced) track in the spoken language, else any non-forced
    /// track, else the first (better to show something than nothing).
    private func preferredReplaySubtitleTrack() -> MediaTrack? {
        let full = subtitleTracks.filter { !$0.isForced }
        if let audio = audioTracks.first(where: { $0.id == currentAudioTrackId }) {
            let spoken = Set(languageCandidates(for: audio).map { $0.lowercased() })
            if let match = full.first(where: { track in
                languageCandidates(for: track).contains { spoken.contains($0.lowercased()) }
            }) { return match }
        }
        return full.first ?? subtitleTracks.first
    }

    /// Called from both the AVPlayer and Aether periodic time-observer
    /// sites alongside `checkMarkers(at:)`. Reverts the active replay
    /// window once playback passes its invocation point.
    private func tickReplayWindow(at time: TimeInterval) {
        guard let existing = replayWindow else { return }
        // Arm first: the window's backward seek happens asynchronously in a
        // Task, so a stale tick can land at/after invokedAt before the seek
        // actually takes effect. Only a tick observed below invokedAt proves
        // the seek landed; only then can a later pass back over invokedAt
        // count as a real revert trigger.
        let window = existing.observing(currentTime: time)
        replayWindow = window
        guard window.shouldRevert(currentTime: time) else { return }
        replayWindow = nil
        if window.priorSubtitleTrackId == nil {
            selectSubtitleTrackWithoutSaving(id: nil, reloadsTranscode: false)
        }
    }

    /// Clears any active replay window without reverting subtitles — used
    /// wherever the user (or the system) moves playback or subtitle state
    /// out from under the window: manual scrubs, absolute seeks, manual
    /// subtitle picks, and stopPlayback. The in-progress choice wins.
    /// Internal (not private): the `.seekAbsolute` input-action handler in
    /// `UniversalPlayerView` calls this directly for user-initiated absolute
    /// seeks (remote-scrub, Now Playing widget) that bypass `commitScrub()`.
    func clearReplayWindow() {
        replayWindow = nil
    }

    /// Shows the centered skip icon for 1s and keeps `seekIndicator` itself
    /// (which also flashes the progress bar, see `applyChromeVisibility`)
    /// non-nil for 2s.
    private func showSeekIndicator(_ indicator: SeekIndicator) {
        seekIndicatorTimer?.invalidate()
        seekIconHideTimer?.invalidate()
        withAnimation(.easeOut(duration: 0.15)) {
            seekIndicator = indicator
            seekIconVisible = true
        }
        seekIconHideTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                withAnimation(.easeOut(duration: 0.25)) {
                    self?.seekIconVisible = false
                }
            }
        }
        seekIndicatorTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                withAnimation(.easeOut(duration: 0.25)) {
                    self?.seekIndicator = nil
                }
            }
        }
    }

    // MARK: - Scrubbing

    /// Start or advance scrub speed in given direction via ShuttleGrammar:
    /// click-and-hold enters at level 1, same-direction clicks bump up to the
    /// level 8 cap, opposite-direction clicks step down then cancel. The bar
    /// shows the level as AVKit's scan glyph; rates run 8x to 1536x.
    /// - Parameter forward: true for forward, false for backward
    func scrubInDirection(forward: Bool) {
        let speedBefore = scrubSpeed
        let newSpeed = ShuttleGrammar.step(current: isScrubbing ? scrubSpeed : 0, clickForward: forward)
        if newSpeed == 0 {
            cancelScrub()
            return
        }

        if !isScrubbing {
            // Start scrubbing
            isScrubbing = true
            scrubTime = currentTime
            controlsTimer?.invalidate()
            loadThumbnail(for: scrubTime)
        }
        // Restart the shuttle timer on any 0 -> nonzero transition, not just
        // fresh-entry. A wheel tick mid-shuttle can zero scrubSpeed and stop
        // the timer while leaving isScrubbing true; without this, a later
        // hold re-enters shuttle with a live badge but a frozen playhead.
        // startScrubTimer() invalidates before rescheduling, so calling it
        // when already running is safe.
        if speedBefore == 0 && newSpeed != 0 {
            startScrubTimer()
        }
        scrubSpeed = newSpeed

        // Immediate jump on each press
        let jumpAmount: TimeInterval = forward ? 10 : -10
        scrubTime = max(0, min(duration, scrubTime + jumpAmount))
        loadThumbnail(for: scrubTime)
    }

    func startScrubbing() {
        isScrubbing = true
        scrubTime = currentTime
        scrubSpeed = 0
        controlsTimer?.invalidate()
        loadThumbnail(for: scrubTime)
    }

    /// Start swipe-based scrubbing (proportional, no speed acceleration)
    func startSwipeScrubbing() {
        isScrubbing = true
        scrubTime = currentTime
        scrubSpeed = 0  // No direction-based speed for swipe scrubbing
        scrubStartTime = nil  // No time-based acceleration for swipe
        controlsTimer?.invalidate()
        loadThumbnail(for: scrubTime)
    }

    /// Update scrub position by a relative amount (for swipe gestures)
    /// - Parameter seconds: Amount to seek (positive = forward, negative = backward)
    func updateSwipeScrubPosition(by seconds: TimeInterval) {
        if !isScrubbing {
            startSwipeScrubbing()
        }
        scrubTime = max(0, min(duration, scrubTime + seconds))
        loadThumbnail(for: scrubTime)
    }

    /// Clickpad-ring rotation scrub; `seekDelta` is already converted from the rotation.
    func handleWheelScrub(by seekDelta: TimeInterval) {
        if !isScrubbing {
            isScrubbing = true
            scrubTime = currentTime
            scrubSpeed = 0
            scrubStartTime = nil  // No time-based acceleration for wheel
            controlsTimer?.invalidate()
        } else if scrubSpeed != 0 {
            // A wheel tick arrived mid-shuttle. Cancel the timer-driven shuttle
            // and hand control to the wheel delta alone, same as
            // startSwipeScrubbing neutralizes speed for passive scrub.
            stopScrubTimer()
            scrubSpeed = 0
            scrubStartTime = nil
        }

        scrubTime = max(0, min(duration, scrubTime + seekDelta))
        loadThumbnail(for: scrubTime)

        wheelScrubbing = true
        startWheelScrubbingIdleTimer()
    }

    /// Resets the 0.8s idle timer that clears `wheelScrubbing` after
    /// rotation ticks stop arriving. A single Timer is reused (reset on
    /// each call) rather than accumulating one per rotation event.
    private func startWheelScrubbingIdleTimer() {
        wheelScrubbingTimer?.invalidate()
        wheelScrubbingTimer = Timer.scheduledTimer(withTimeInterval: wheelScrubbingIdleDelay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                // A finger resting on the ring keeps it up, as AVKit's does.
                if RemoteInputHandler.isRingJogging { self?.startWheelScrubbingIdleTimer(); return }
                self?.wheelScrubbing = false
            }
        }
    }

    private func stopWheelScrubbingTimer() {
        wheelScrubbingTimer?.invalidate()
        wheelScrubbingTimer = nil
        wheelScrubbing = false
    }

    func updateScrubPosition(_ time: TimeInterval) {
        scrubTime = max(0, min(duration, time))
        loadThumbnail(for: scrubTime)
    }

    func scrubRelative(by seconds: TimeInterval) {
        if !isScrubbing {
            startScrubbing()
        }
        scrubTime = max(0, min(duration, scrubTime + seconds))
        loadThumbnail(for: scrubTime)
    }

    func commitScrub() async {
        stopScrubTimer()
        stopWheelScrubbingTimer()
        if isScrubbing {
            clearReplayWindow()
            await seek(to: scrubTime)
            isScrubbing = false
            scrubSpeed = 0
            scrubStartTime = nil
            scrubThumbnail = nil
            cancelEngineThumbnail()
        }
    }

    func cancelScrub() {
        stopScrubTimer()
        stopWheelScrubbingTimer()
        isScrubbing = false
        scrubSpeed = 0
        scrubStartTime = nil
        scrubTime = currentTime
        scrubThumbnail = nil
        cancelEngineThumbnail()
        startControlsHideTimer()
    }

    private func startScrubTimer() {
        scrubTimer?.invalidate()
        scrubTimer = Timer.scheduledTimer(withTimeInterval: scrubUpdateInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                self?.updateScrubFromTimer()
            }
        }
    }

    private func stopScrubTimer() {
        scrubTimer?.invalidate()
        scrubTimer = nil
    }

    private func updateScrubFromTimer() {
        guard isScrubbing, scrubSpeed != 0 else { return }

        let direction: TimeInterval = scrubSpeed > 0 ? 1 : -1
        // ShuttleGrammar.rate(forLevel:) is content-seconds per REAL-second;
        // scale by the timer's actual firing interval to get the per-tick advance.
        let secondsPerSecond = ShuttleGrammar.rate(forLevel: scrubSpeed)
        let secondsPerTick = secondsPerSecond * scrubUpdateInterval

        let newTime = scrubTime + (secondsPerTick * direction)
        scrubTime = max(0, min(duration, newTime))

        // Stop at boundaries
        if scrubTime <= 0 || scrubTime >= duration {
            scrubSpeed = 0
            scrubStartTime = nil
            stopScrubTimer()
        }

        loadThumbnail(for: scrubTime)
    }

    static func scrubThumbnailSource(hasServerThumbnails: Bool) -> ScrubThumbnailSource {
        hasServerThumbnails ? .server : .engine
    }

    /// A Plex part keeps its BIF unless the server answered that it has none;
    /// then the engine takes over for the rest of the item. A provider item
    /// never asks PlexThumbnailService (its Part is a placeholder).
    var currentScrubThumbnailSource: ScrubThumbnailSource {
        guard case .plex = source, let partId = metadata.Media?.first?.Part?.first?.id else { return .engine }
        return Self.scrubThumbnailSource(
            hasServerThumbnails: !PlexThumbnailService.shared.isUnavailable(partId: partId))
    }

    private func loadThumbnail(for time: TimeInterval) {
        guard currentScrubThumbnailSource == .server else {
            loadEngineThumbnail(for: time)
            return
        }
        guard let partId = metadata.Media?.first?.Part?.first?.id else {
            print("⚠️ No part ID available for thumbnails")
            return
        }

        Task {
            let thumbnail = await PlexThumbnailService.shared.getThumbnail(
                partId: partId,
                time: time,
                serverURL: serverURL,
                authToken: authToken
            )
            // The BIF index just 404'd: this scrub, and every later one, decodes.
            if thumbnail == nil, self.currentScrubThumbnailSource == .engine {
                self.loadEngineThumbnail(for: time)
                return
            }
            self.scrubThumbnail = thumbnail
        }
    }

    /// Latest wins: while a decode runs, only the newest scrub time is kept,
    /// and the frame that comes back shows even if the scrub has moved on,
    /// since it is the nearest still there is.
    private func loadEngineThumbnail(for time: TimeInterval) {
        pendingEngineThumbnailTime = time
        guard engineThumbnailTask == nil, let player = aetherPlayer else { return }
        engineThumbnailTask = Task { [weak self] in
            while !Task.isCancelled, let self, self.isScrubbing,
                  let wanted = self.pendingEngineThumbnailTime {
                self.pendingEngineThumbnailTime = nil
                let frame = await player.scrubFrame(atSeconds: wanted)
                if !Task.isCancelled, self.isScrubbing, let frame {
                    self.scrubThumbnail = UIImage(cgImage: frame)
                }
            }
            // A cancelled loop was already replaced by cancelEngineThumbnail.
            if !Task.isCancelled { self?.engineThumbnailTask = nil }
        }
    }

    private func cancelEngineThumbnail() {
        engineThumbnailTask?.cancel()
        engineThumbnailTask = nil
        pendingEngineThumbnailTime = nil
    }

    /// Chapter start times in seconds, derived from Plex chapter metadata.
    var chapterStartTimes: [TimeInterval] {
        (metadata.Chapter ?? []).compactMap { chapter in
            chapter.startTimeOffset.map { TimeInterval($0) / 1000.0 }
        }
    }

    /// Snap the scrub position to the next chapter boundary in the
    /// direction of travel (shuttle direction; forward when idle).
    func chapterSnap() {
        guard isScrubbing else { return }
        let forward = scrubSpeed >= 0
        guard let target = ChapterNavigator.snapTarget(
            from: scrubTime, chapterStarts: chapterStartTimes, forward: forward) else { return }
        scrubTime = min(max(0, target), duration)
        loadThumbnail(for: scrubTime)
    }

    /// Preload thumbnails when playback starts
    func preloadThumbnails() {
        // The engine caches its own decodes; prefetching would only pull bytes
        // over the playback link.
        guard currentScrubThumbnailSource == .server else { return }
        // Debug: Log metadata structure
        if let media = metadata.Media {
            //print("🖼️ [THUMB] Media count: \(media.count)")
            if let firstMedia = media.first {
                //print("🖼️ [THUMB] First media id: \(firstMedia.id)")
                if let parts = firstMedia.Part {
                    //print("🖼️ [THUMB] Part count: \(parts.count)")
                    if let firstPart = parts.first {
                        //print("🖼️ [THUMB] First part id: \(firstPart.id)")
                    }
                } else {
                    print("⚠️ [THUMB] No Part array in media")
                }
            }
        } else {
            print("⚠️ [THUMB] No Media array in metadata")
        }

        guard let partId = metadata.Media?.first?.Part?.first?.id else {
            print("⚠️ No part ID available for thumbnail preload")
            return
        }
        // print("🖼️ Preloading BIF thumbnails for part \(partId)")
        preloadedThumbnailPartId = partId
        PlexThumbnailService.shared.preloadBIF(
            partId: partId,
            serverURL: serverURL,
            authToken: authToken
        )
    }

    /// Drop the outgoing item's BIF. Safe to call when nothing is cached; a
    /// later scrub re-fetches on demand.
    private func releaseThumbnailCache() {
        guard let partId = preloadedThumbnailPartId else { return }
        preloadedThumbnailPartId = nil
        PlexThumbnailService.shared.clearCache(partId: partId)
    }

    // MARK: - Track Selection

    func selectAudioTrack(id: Int) {
        // Delegate the actual pipeline switch to the auto-selection helper,
        // then persist the user's explicit choice as the saved preference so
        // future playback sessions restore it.
        selectAudioTrackWithoutSaving(id: id)

        if let track = audioTracks.first(where: { $0.id == id }) {
            TrackIntentStore.audioIntent = AudioIntent(from: track)
            if let key = playerTrackChoiceKey {
                TitleTrackChoices.setAudio(AudioIntent(from: track), title: track.extendedDisplayTitle, for: key)
            }
        }
    }

    /// Select audio track without saving preference (for auto-selection)
    private func selectAudioTrackWithoutSaving(id: Int) {
        if let ap = aetherPlayer {
            ap.selectAudioTrack(id: id)
            currentAudioTrackId = id
            return
        }
        let changed = id != currentAudioTrackId
        currentAudioTrackId = id
        if changed { reloadTranscodeForTrackChange() }
    }

    func selectSubtitleTrack(id: Int?) {
        // User picked a track manually: their choice wins over any active
        // replay window (no later revert-to-prior-track).
        clearReplayWindow()

        // Delegate the actual pipeline switch to the auto-selection helper,
        // then persist the user's explicit choice as the saved preference so
        // future playback sessions restore it.
        selectSubtitleTrackWithoutSaving(id: id)

        let track = id.flatMap { id in subtitleTracks.first { $0.id == id } }
        let intent = track.map(SubtitleIntent.init(from:)) ?? .off
        TrackIntentStore.subtitleIntent = intent
        if let key = playerTrackChoiceKey {
            TitleTrackChoices.setSubtitle(intent, title: track?.extendedDisplayTitle, for: key)
        }
    }

    // MARK: - Subtitle Search

    /// Plex's own search on a server this account administers, and
    /// OpenSubtitles and SubSource anywhere their keys are set (`SubtitleSearch`).
    private(set) var canSearchSubtitles = false

    private func resolveSubtitleSearchAccess() async {
        guard case .plex = source, metadata.ratingKey != nil else { return }
        canSearchSubtitles = SubtitleSearch.hasOtherSources
        let isAdmin = await SubtitleSearch.canSearch(serverURL: serverURL, token: authToken)
        canSearchSubtitles = isAdmin || SubtitleSearch.hasOtherSources
    }

    /// The last search's context: what a pick from its results installs against.
    private var subtitleSearchContext: SubtitleSearchContext?

    func searchSubtitles() async throws -> SubtitleSearchResults {
        guard let ratingKey = metadata.ratingKey else { return SubtitleSearchResults() }
        let context = try await SubtitleSearch.context(serverURL: serverURL, token: authToken, ratingKey: ratingKey,
                                                       mediaID: playingMediaID)
        subtitleSearchContext = context
        return await SubtitleSearch.search(context)
    }

    /// Fetches `result`, then reloads at the playhead with it on. A Plex pick
    /// is waited for on the server; another source's is stored on the Apple TV
    /// and listed after the server's own sidecars. A reload re-registers every
    /// sidecar in that order, which `TrackMerge` pairs on; adding one to the
    /// live engine would not.
    /// Returns why it failed, nil otherwise (installed, or no longer wanted).
    @discardableResult
    func installSubtitle(_ result: SubtitleCandidate) async -> String? {
        guard let context = subtitleSearchContext else { return nil }
        let generation = itemGeneration
        let known = Set(plexSubtitleTracksFromMetadata().map(\.id))
        var tracks = currentPlexTrackIDs()
        showCompatibilityNotice("Downloading Subtitles…", sticky: true)
        let outcome = await SubtitleSearch.install(
            result, context: context, known: known,
            media: { [playingMediaID] in VersionRanking.select(playingMediaID.map(VersionChoice.source) ?? .best,
                                                               in: $0).media },
            stillWanted: { [weak self] in generation == self?.itemGeneration })
        guard generation == itemGeneration, let outcome else {
            hideCompatibilityNotice()
            return nil
        }
        let added: PlexStream
        switch outcome {
        case .failed(let message):
            // The results page shows it, on the row that failed.
            print("[SubtitleSearch] install failed: \(message)")
            hideCompatibilityNotice()
            return message
        case .plex(let stream, let media):
            metadata.Media = media
            added = stream
        case .local(let stored):
            injectLocalSubtitles()
            added = LocalSubtitleStore.stream(for: stored)
        }
        let intent = SubtitleIntent(from: MediaTrack(from: added))
        TrackIntentStore.subtitleIntent = intent
        if let key = playerTrackChoiceKey {
            TitleTrackChoices.setSubtitle(intent, title: added.extendedDisplayTitle, for: key)
        }
        tracks.subtitle = added.id
        // Only the engine can draw a file stored on the Apple TV; the `hls`
        // route's subtitles come from the server.
        if LocalSubtitleStore.isLocal(streamID: added.id), aetherPlayer == nil {
            showCompatibilityNotice("Saved. These Subtitles Show When the File Plays Directly")
            return nil
        }
        hideCompatibilityNotice()
        enqueueStreamWork { vm in
            await vm.reloadStream(toOriginal: vm.aetherPlayer != nil, reason: "subtitle_download",
                                  tracks: tracks, restoring: vm.planSnapshot)
        }
        return nil
    }

    /// Native (AVKit) subtitle picker bridge. Track ids ARE engine indices on
    /// the aether route, so a pick from the native picker is the same value our
    /// own picker produces — just forward it.
    func selectAetherSubtitleTrackFromNativePicker(aetherTrackId: Int?) {
        guard aetherPlayer != nil else { return }
        selectSubtitleTrack(id: aetherTrackId)
    }

    /// Whether we've already applied track preferences for this playback session
    private var hasAppliedSubtitlePreference = false
    private var hasAppliedAudioPreference = false

    /// Pre-play track selections passed in from the item-detail picker.
    /// Override the saved-preference auto-apply on first track population
    /// — explicit user choice wins over remembered language preferences.
    /// Cleared after consumption so subsequent re-applications fall back
    /// to the preference managers.
    private var initialAudioTrackId: Int?
    private var initialSubtitleSelection: InitialSubtitleSelection = .auto

    /// Rebuild `audioTracks` / `subtitleTracks`.
    ///
    /// ON THE AETHER ROUTE there is ONE list per stream type, produced by
    /// `TrackMerge`: engine tracks (authoritative stream index = `id`, but no
    /// forced bit and no long title) folded together with Plex's streams (which
    /// have both). Track ids are therefore engine indices, directly selectable,
    /// and no Plex->engine id translation exists anywhere downstream.
    ///
    /// ON THE HLS ROUTE there is no engine, so the tracks are Plex's as-is and
    /// the ids are Plex stream ids. Selection there goes through AVPlayer's own
    /// media selection, which is keyed off the same Plex list.
    ///
    /// Called from `updateTrackLists()`'s original sites AND from the engine's
    /// track publishers, since either side can arrive first.
    private func updateTrackLists() {
        let previousSubtitleCount = subtitleTracks.count
        let previousAudioCount = audioTracks.count

        let plexStreams = metadata.Media?.first?.Part?.first?.Stream ?? []
        let plexAudio = plexStreams.filter { $0.isAudio }.map { MediaTrack(from: $0) }
        let plexSubs = plexStreams.filter { $0.isSubtitle }.map { MediaTrack(from: $0) }

        if let ap = aetherPlayer {
            // Engine list drives membership; Plex supplies the labels. Until the
            // engine reports (empty list), leave the current tracks alone rather
            // than publishing a Plex list whose ids the engine can't accept.
            if !ap.audioTracks.isEmpty {
                audioTracks = TrackMerge.mergeAudio(engine: ap.audioTracks, plex: plexAudio)
            }
            if !ap.subtitleTracks.isEmpty {
                subtitleTracks = TrackMerge.mergeSubtitles(engine: ap.subtitleTracks, plex: plexSubs)
            }
            // The engine's active indices ARE our ids now — no translation.
            //
            // Both are re-read on EVERY call, not latched to first population.
            // The engine re-publishes its track lists mid-session (the native
            // side-demuxer swap on an audio switch rebuilds them from a fresh
            // format context), and the ids are renumbered when it does. Latching
            // would strand `currentAudioTrackId` in the old numbering, so the
            // picker's checkmark and the rail's label would point at the wrong
            // row. The engine's active index is authoritative and always in the
            // current numbering.
            if silentSubtitleTrackId == nil, let active = ap.activeSubtitleTrackId {
                currentSubtitleTrackId = active
            }
            if let active = ap.activeAudioTrackId {
                currentAudioTrackId = active
            }
        } else {
            audioTracks = plexAudio
            subtitleTracks = plexSubs

            // Plex route: seed the current ids from what the transcode was started
            // with, else from the server's stream flags.
            if previousAudioCount == 0 {
                currentAudioTrackId = transcodeTrackIDs?.audio
                    ?? plexStreams.first(where: { $0.isAudio && $0.selected == true })?.id
                    ?? plexAudio.first(where: { $0.isDefault })?.id
                    ?? plexAudio.first?.id
            }
            if previousSubtitleCount == 0 {
                if let subtitle = transcodeTrackIDs?.subtitle {
                    currentSubtitleTrackId = subtitle == 0 ? nil : subtitle
                } else {
                    currentSubtitleTrackId = plexStreams.first(where: { $0.isSubtitle && $0.selected == true })?.id
                        ?? plexSubs.first(where: { $0.isForced })?.id
                        ?? plexSubs.first(where: { $0.isDefault })?.id
                }
            }
        }

        // Apply remembered intent once, when each list first has content.
        if !hasAppliedAudioPreference, !audioTracks.isEmpty, previousAudioCount == 0 {
            hasAppliedAudioPreference = true
            applyAudioPreference()
        }
        if !hasAppliedSubtitlePreference, !subtitleTracks.isEmpty, previousSubtitleCount == 0 {
            hasAppliedSubtitlePreference = true
            applySubtitlePreference()
        }
        syncSilentSubtitleRead()
    }

    /// Apply saved audio preference. Selection priority is:
    ///  1. `initialAudioTrackId` from the pre-play picker (this session),
    ///     then the title's saved choice from the detail page's Audio picker
    ///     (`TitleTrackChoices`).
    ///  2. Plex's per-item explicit selection (a `selected: true` stream
    ///     that isn't also the file's `default: true` track — meaning the
    ///     user picked something deliberately, in Plex Web / mobile / our
    ///     own picker — that choice persists server-side and should win
    ///     over a global language default).
    ///  3. The global `AudioIntent` (which defaults to English even when
    ///     nothing has been stored — drives the typical "auto-pick the
    ///     highest-quality English stream" behavior for items the user has
    ///     never deliberately picked for). Commentary / audio-description
    ///     tracks are excluded from this automatic tier.
    ///  4. Plex's default-flagged stream as a final fallback.
    /// In every tier we issue `selectAudioTrackWithoutSaving` explicitly,
    /// even when `currentAudioTrackId` already matches the desired id.
    /// Reason: DirectPlay loaded the file's default-flagged audio track
    /// and won't switch on its own, and Plex's HLS session is built from
    /// server-state-at-session-start which doesn't always reflect the
    /// persisted per-part selection — so an explicit switch is the only
    /// reliable way to honor the user's actual choice. The cost is a
    /// possibly-redundant HLS session rebuild at startup; correctness wins.
    private func applyAudioPreference() {
        // 1. Pre-play picker (this session). The pre-play picker lists Plex
        //    streams (it runs before any engine exists), so its id is a Plex
        //    stream id — the one place a translation is still needed. Resolve it
        //    positionally against the merged list.
        if let id = initialAudioTrackId {
            initialAudioTrackId = nil
            if let track = audioTrackMatchingPlexStreamId(id) {
                selectAudioTrackWithoutSaving(id: track.id)
                return
            }
        }

        // 1b. The title's saved choice (detail page or player picker; its own
        //     or its show's, whichever was made last), matched by shape and
        //     then title on whichever copy plays.
        if let choice = titleTrackChoice, let intent = choice.audio,
           let match = TitleTrackMatch.audio(intent, title: choice.audioTitle, in: audioTracks) {
            selectAudioTrackWithoutSaving(id: match.id)
            return
        }

        // 2. Plex per-item explicit selection: a `selected: true` stream that
        //    isn't also the file's default means the user deliberately picked it
        //    (here, or in Plex Web / mobile), and that persists server-side.
        let plexAudioStreams = (metadata.Media?.first?.Part?.first?.Stream ?? []).filter { $0.isAudio }
        if let selectedId = plexAudioStreams.first(where: { $0.selected == true })?.id,
           let defaultId = plexAudioStreams.first(where: { $0.default == true })?.id,
           selectedId != defaultId,
           let track = audioTrackMatchingPlexStreamId(selectedId) {
            selectAudioTrackWithoutSaving(id: track.id)
            return
        }

        // 3. Global audio intent (defaults to English when nothing stored).
        //    Excludes commentary / audio-description tracks from every
        //    automatic tier — see TrackIntentResolver.resolveAudio.
        if let match = TrackIntentResolver.resolveAudio(
            intent: TrackIntentStore.effectiveAudioIntent,
            in: audioTracks
        ) {
            selectAudioTrackWithoutSaving(id: match.id)
            return
        }

        // 4. Plex default fallback.
        if let id = currentAudioTrackId,
           audioTracks.contains(where: { $0.id == id }) {
            selectAudioTrackWithoutSaving(id: id)
        }
    }

    /// The saved choice for this item: its own or its show's, per track type,
    /// whichever was made last (detail page pickers and the player's own).
    private var titleTrackChoice: TitleTrackChoice? {
        TitleTrackChoices.choice(guid: metadata.guid, showGuid: metadata.grandparentGuid)
    }

    /// Where a pick made in the player is kept: a movie's own, an episode's
    /// show, so the next episode plays with it as well.
    private var playerTrackChoiceKey: String? {
        TitleTrackChoices.key(guid: metadata.grandparentGuid ?? metadata.guid)
    }

    /// Apply saved subtitle preference
    private func applySubtitlePreference() {
        // 1. Pre-play picker selection (this session). Off and a specific
        //    track id are both explicit; auto means "no selection was
        //    made, fall through". Consume and clear in either explicit
        //    branch.
        switch initialSubtitleSelection {
        case .off:
            initialSubtitleSelection = .auto
            selectSubtitleTrackWithoutSaving(id: nil)
            return
        case .track(let id):
            // Pre-play picker id is a PLEX stream id (it runs before any engine
            // exists) — resolve it positionally onto the merged list.
            initialSubtitleSelection = .auto
            if let track = subtitleTrackMatchingPlexStreamId(id) {
                selectSubtitleTrackWithoutSaving(id: track.id)
                return
            }
        case .auto:
            break
        }

        // 1b. The title's saved choice (detail page or player picker; its own
        //     or its show's, whichever was made last): Off, or its track by
        //     shape and title. A saved track this copy lacks falls through to
        //     the defaults below.
        if let choice = titleTrackChoice, let intent = choice.subtitle {
            if intent == .off {
                selectSubtitleTrackWithoutSaving(id: nil)
                return
            }
            if let match = TitleTrackMatch.subtitle(intent, title: choice.subtitleTitle, in: subtitleTracks) {
                selectSubtitleTrackWithoutSaving(id: match.id)
                return
            }
        }

        // 2. Plex's per-item explicit selection. A `selected: true` stream
        //    that's neither the default nor the forced one is a deliberate
        //    user pick (here, or in Plex Web / mobile) — honor it over the
        //    global intent.
        let plexSubStreams = (metadata.Media?.first?.Part?.first?.Stream ?? []).filter { $0.isSubtitle }
        if let selectedId = plexSubStreams.first(where: { $0.selected == true })?.id,
           let track = subtitleTrackMatchingPlexStreamId(selectedId),
           !track.isDefault, !track.isForced,
           TrackIntentResolver.plexSelectedSubtitleMayOverride(
               track, intent: TrackIntentStore.subtitleIntent
           ) {
            selectSubtitleTrackWithoutSaving(id: track.id)
            return
        }

        // 3. Settings → Playback → Default Subtitles. English: English text
        //    subtitles, else English image ones, else off. Last Used keeps the
        //    global memory below.
        switch DefaultSubtitles.current {
        case .english:
            selectSubtitleTrackWithoutSaving(id: EnglishSubtitleDefault.pick(subtitleTracks)?.id)
            return
        case .off:
            selectSubtitleTrackWithoutSaving(id: nil)
            return
        case .lastUsed:
            break
        }

        // 4. No explicit user intent yet: honor selected/default stream behavior.
        guard let intent = TrackIntentStore.subtitleIntent else {
            if currentSubtitleTrackId == nil,
               let forcedTrack = subtitleTracks.first(where: { $0.isForced }) {
                selectSubtitleTrackWithoutSaving(id: forcedTrack.id)
            } else if let activeSubtitleTrackId = currentSubtitleTrackId {
                selectSubtitleTrackWithoutSaving(id: activeSubtitleTrackId)
            }
            return
        }

        // 5. Global subtitle intent. Resolution is a PURE READ: when no track
        //    on this title matches the intent (e.g. stored "ENG forced" but
        //    this title only ships a regular English track), subtitles come up
        //    off for this title and the stored intent is left ALONE, so it
        //    re-engages on the next title that does have a forced English
        //    track. Only an explicit user pick writes intent.
        if let match = TrackIntentResolver.resolveSubtitle(intent: intent, in: subtitleTracks) {
            selectSubtitleTrackWithoutSaving(id: match.id)
        } else {
            selectSubtitleTrackWithoutSaving(id: nil)
        }
    }

    /// Select a subtitle track without persisting intent (auto-selection).
    ///
    /// No id translation: on the aether route `subtitleTracks` ids ARE engine
    /// stream indices (see `TrackMerge`), so the id dispatches straight through.
    /// `reloadsTranscode` false keeps a transient change (the replay window) from restarting a transcode.
    private func selectSubtitleTrackWithoutSaving(id: Int?, reloadsTranscode: Bool = true) {
        aetherPlayer?.selectSubtitleTrack(id: id)
        let changed = id != currentSubtitleTrackId
        currentSubtitleTrackId = id
        syncSilentSubtitleRead()
        if changed, reloadsTranscode, aetherPlayer == nil { reloadTranscodeForTrackChange() }
    }

    private func plexAudioTracksFromMetadata() -> [MediaTrack] {
        metadata.Media?.first?.Part?.first?.Stream?
            .filter { $0.isAudio }
            .map { MediaTrack(from: $0) } ?? []
    }

    private func plexSubtitleTracksFromMetadata() -> [MediaTrack] {
        metadata.Media?.first?.Part?.first?.Stream?
            .filter { $0.isSubtitle }
            .map { MediaTrack(from: $0) } ?? []
    }

    // MARK: - Plex stream id -> merged track
    //
    // Two inputs still speak PLEX stream ids rather than our (engine-indexed)
    // track ids: the pre-play picker, which runs before any engine exists, and
    // Plex's server-side `selected` flag. These are the only Plex-id boundaries
    // left; everything downstream of the merge is one id space.
    //
    // On the HLS route the merged list IS the Plex list, so the id matches
    // directly. On the aether route we join on the container stream index —
    // the same key `TrackMerge` used to build the list (sidecars excepted:
    // they have no stream index, so they pair by registration order).

    private func audioTrackMatchingPlexStreamId(_ id: Int) -> MediaTrack? {
        // HLS route: the merged list IS the Plex list, so the id matches directly.
        guard aetherPlayer != nil else {
            return audioTracks.first { $0.id == id }
        }
        // Aether route: join on the container stream index, the key both sides
        // carry (see TrackMerge).
        guard let streamIndex = plexAudioTracksFromMetadata()
            .first(where: { $0.id == id })?.streamIndex else { return nil }
        return audioTracks.first { $0.streamIndex == streamIndex }
    }

    private func subtitleTrackMatchingPlexStreamId(_ id: Int) -> MediaTrack? {
        guard aetherPlayer != nil else {
            return subtitleTracks.first { $0.id == id }
        }
        let plex = plexSubtitleTracksFromMetadata()
        guard let plexIndex = plex.firstIndex(where: { $0.id == id }) else { return nil }
        let plexTrack = plex[plexIndex]

        // Sidecars have no stream index — they pair by registration order.
        if plexTrack.subtitleKey != nil {
            let ordinal = plex[..<plexIndex].count(where: { $0.subtitleKey != nil })
            return subtitleTracks.filter(\.isExternal)[safe: ordinal]
        }
        guard let streamIndex = plexTrack.streamIndex else { return nil }
        return subtitleTracks.first { $0.streamIndex == streamIndex }
    }

    // MARK: - Controls Visibility

    func showControlsTemporarily() {
        showControls = true
        startControlsHideTimer()
    }

    /// Enter transport-control focus mode: the SwiftUI content layer
    /// stops being focusable, the focus engine lands on the transport
    /// bar's buttons, and Menu exits back to playback.
    ///
    /// Called from the container's `didUpdateFocus` on EVERY landing inside
    /// the rail, including moves between two rail buttons, so it doubles as
    /// the "user is still interacting" signal that restarts the auto-hide
    /// timer.
    func enterControlsFocus() {
        guard showControls, !isScrubbing, postVideoState == .hidden else { return }
        controlsFocusActive = true
        startControlsHideTimer()
    }

    /// Leave transport-control focus mode; controls stay visible and
    /// the auto-hide timer restarts.
    func exitControlsFocus() {
        guard controlsFocusActive else { return }
        controlsFocusActive = false
        startControlsHideTimer()
    }

    private func startControlsHideTimer() {
        // An OPEN rail panel is the only thing that suspends auto-hide: it is a
        // reading surface (Info, track lists, Insights), and the rail sliding
        // away behind it looks broken.
        //
        // `controlsFocusActive` must NOT be a suspend condition, even though it
        // reads like one. It means "the rail owns focus", and since it became
        // DERIVED from focus location the rail owns focus for as long as it is
        // on screen — so gating on it meant the timer was never armed at all and
        // the chrome sat there until the user pressed Menu (issue #277). Hiding
        // out from under a focused rail button is fine and is what every tvOS
        // player does: `showControls`'s didSet clears the flag, and the
        // container's `$controlsFocusActive` sink re-resolves focus onto the
        // content layer (the same path Menu already takes).
        guard !isRailPanelOpen else { return }
        controlsTimer?.invalidate()
        // Read fresh at arm time: every transition into `.playing` or
        // `.paused` re-arms this timer (see `updatePlaybackState`), so the
        // delay picked here already matches the state the chrome is
        // actually sitting in, not a stale one from whenever the timer
        // object was first created.
        let delay = playbackState == .paused ? pausedControlsHideDelay : playingControlsHideDelay
        controlsTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self else { return }
            // Paused used to hand off to the ambient-pause presentation
            // instead of hiding; now it just fades the chrome and leaves the
            // live frame up, on its own (longer) delay.
            let shouldHide = self.playbackState == .playing || self.playbackState == .paused
            Task { @MainActor [weak self] in
                guard let self, shouldHide else { return }
                // Re-check at FIRE time: a panel can open after the timer was
                // already armed. The arm-time guard alone leaves that timer running.
                guard !self.isRailPanelOpen else { return }
                withAnimation(.easeOut(duration: 0.3)) {
                    self.showControls = false
                }
            }
        }
    }

    // MARK: - Compatibility Notice

    /// `sticky` stays up until replaced or hidden (a download's wait).
    private func showCompatibilityNotice(_ message: String, sticky: Bool = false) {
        compatibilityNotice = message
        compatibilityNoticeTimer?.invalidate()
        compatibilityNoticeTimer = nil
        guard !sticky else { return }
        compatibilityNoticeTimer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: false) { [weak self] _ in
            self?.compatibilityNotice = nil
        }
    }

    private func hideCompatibilityNotice() {
        compatibilityNoticeTimer?.invalidate()
        compatibilityNoticeTimer = nil
        compatibilityNotice = nil
    }

    // MARK: - Marker Detection & Skipping

    /// How many seconds before a marker to show the skip button
    private let markerPreviewTime: TimeInterval = 5.0

    /// Check if current time is within a marker range (or approaching one)
    /// Also triggers post-video summary at credits marker or 45s before end
    private func checkMarkers(at time: TimeInterval) {
        // Don't check while scrubbing or if post-video already showing
        guard !isScrubbing, postVideoState == .hidden else { return }

        // Check recap markers first — a recap precedes the intro in an
        // episode. These exist only via the IntroDB backup (Plex never emits
        // recap), so this loop is a no-op unless the backfill added one.
        for recap in metadata.recapMarkers {
            guard let recapId = recap.id else { continue }
            guard recap.endTimeSeconds > recap.startTimeSeconds else { continue }

            let previewStart = max(0, recap.startTimeSeconds - markerPreviewTime)

            // Reset skip flag if the user rewound before the marker (same
            // starts-at-0 special case as the intro marker below).
            if skippedRecapIds.contains(recapId) {
                if time < previewStart {
                    skippedRecapIds.remove(recapId)
                } else if previewStart == 0 && time < recap.startTimeSeconds + 1.0 && activeMarker == nil {
                    skippedRecapIds.remove(recapId)
                }
            }

            if time >= previewStart && time < recap.endTimeSeconds {
                handleRecapMarkerActive(recap, currentTime: time)
                return
            }
        }

        // Check intro marker (show 5 seconds early)
        if let intro = metadata.introMarker {
            // Skip malformed markers where end time is not after start time
            guard intro.endTimeSeconds > intro.startTimeSeconds else {
                // Invalid marker data - skip this check
                return
            }

            let previewStart = max(0, intro.startTimeSeconds - markerPreviewTime)

            // Reset skip flag if user rewound before the marker preview window.
            // Special case: when intro starts at 0 (previewStart is also 0), we reset if:
            // 1. User is at the very beginning (within 1 second of start), AND
            // 2. We've already left the marker region (activeMarker is nil)
            // This allows re-triggering after seeking back without causing repeated skips
            // during initial playback.
            if hasSkippedIntro || userDeclinedAutoSkip {
                if time < previewStart {
                    hasSkippedIntro = false
                    userDeclinedAutoSkip = false
                    // Cancel any running countdown
                    cancelSkipCountdownTimer()
                } else if previewStart == 0 && time < intro.startTimeSeconds + 1.0 && activeMarker == nil {
                    hasSkippedIntro = false
                    userDeclinedAutoSkip = false
                    cancelSkipCountdownTimer()
                }
            }

            if time >= previewStart && time < intro.endTimeSeconds {
                handleMarkerActive(intro, isIntro: true, currentTime: time)
                return
            }
        }

        // Check credits markers - can have multiple (e.g., mid-credits and post-credits)
        // Trigger post-video when FIRST credits marker starts
        for credits in metadata.creditsMarkers {
            guard let creditsId = credits.id else { continue }

            // Skip malformed markers
            guard credits.endTimeSeconds > credits.startTimeSeconds else { continue }

            let previewStart = max(0, credits.startTimeSeconds - markerPreviewTime)
            let creditsStartPercent = duration > 0 ? credits.startTimeSeconds / duration : 1.0
            let remainingAfterCredits = duration - credits.startTimeSeconds

            // Sanity check: credits should be in the last half of the video OR < 5 min of content remains
            let creditsAreValid = creditsStartPercent >= 0.5 || remainingAfterCredits < 300

            // Reset skip flag if user rewound before the marker
            if skippedCreditsIds.contains(creditsId) {
                if time < previewStart {
                    skippedCreditsIds.remove(creditsId)
                } else if previewStart == 0 && time < credits.startTimeSeconds + 1.0 && activeMarker == nil {
                    skippedCreditsIds.remove(creditsId)
                }
            }

            // Reset post-video trigger if rewound before first credits marker
            if let firstCredits = metadata.firstCreditsMarker,
               time < max(0, firstCredits.startTimeSeconds - markerPreviewTime) {
                if hasTriggeredPostVideo { hasTriggeredPostVideo = false }
            }

            // Show skip button from the exact credits marker start (no 5s
            // preview lead-in) through the end of the credits — consistent with
            // the native Up Next card, which presents at the marker start. Only
            // show if the credits marker is in a valid position.
            if creditsAreValid && time >= credits.startTimeSeconds && time < credits.endTimeSeconds {
                handleCreditsMarkerActive(credits, currentTime: time)

                // Trigger post-video summary when FIRST credits marker actually starts
                // (skip button will be hidden by UI when postVideoState != .hidden)
                if let firstCredits = metadata.firstCreditsMarker,
                   credits.id == firstCredits.id,
                   time >= credits.startTimeSeconds && !hasTriggeredPostVideo {
                    hasTriggeredPostVideo = true
                    triggerPostVideoTransition()
                }
                return
            }
        }

        // Check commercial markers
        for commercial in metadata.commercialMarkers {
            guard let commercialId = commercial.id else { continue }

            // Skip malformed markers
            guard commercial.endTimeSeconds > commercial.startTimeSeconds else { continue }

            let previewStart = max(0, commercial.startTimeSeconds - markerPreviewTime)

            // Reset skip flag if user rewound before the marker
            // Same special case handling for commercials starting at 0 as intro markers
            if skippedCommercialIds.contains(commercialId) {
                if time < previewStart {
                    skippedCommercialIds.remove(commercialId)
                } else if previewStart == 0 && time < commercial.startTimeSeconds + 1.0 && activeMarker == nil {
                    skippedCommercialIds.remove(commercialId)
                }
            }

            if time >= previewStart && time < commercial.endTimeSeconds {
                handleCommercialMarkerActive(commercial, currentTime: time)
                return
            }
        }

        // No credits markers - trigger post-video 45 seconds before end
        // BUT require at least 85% completion to avoid triggering too early on short videos
        if metadata.creditsMarkers.isEmpty && duration > 60 {
            let triggerTime = duration - 45
            let minCompletionTime = duration * 0.85  // At least 85% watched

            // Reset flag if user rewound before trigger point
            if time < triggerTime - 10 && hasTriggeredPostVideo {
                hasTriggeredPostVideo = false
            }

            // Only trigger if we're both near the end AND have watched most of the content
            if time >= triggerTime && time >= minCompletionTime && !hasTriggeredPostVideo {
                hasTriggeredPostVideo = true
                triggerPostVideoTransition()
                return
            }
        }

        // No active marker: clear the pill and reset the per-marker auto-skip
        // decline/countdown so the next marker starts fresh.
        if activeMarker != nil {
            activeMarker = nil
            showSkipButton = false
            userDeclinedAutoSkip = false
            cancelSkipCountdownTimer()
        }
    }

    /// Handle when playback enters an intro marker range (or preview window)
    /// Auto-skip only triggers when actually inside the marker (at or past startTimeSeconds),
    /// not during the 5-second preview window before the marker starts.
    /// When auto-skip is enabled, shows a countdown to give user a chance to cancel.
    private func handleMarkerActive(_ marker: PlexMarker, isIntro: Bool, currentTime: TimeInterval) {
        let autoSkipIntro = UserDefaults.standard.bool(forKey: "autoSkipIntro")

        // Only auto-skip when actually inside the marker (not during preview window)
        // This ensures we use Plex's exact marker timing and don't cut off content
        let insideMarker = currentTime >= marker.startTimeSeconds

        // Auto-skip with a visible countdown when the setting is on. Show the
        // pill first so the countdown has something to render "· N" onto.
        if isIntro && autoSkipIntro && !hasSkippedIntro && insideMarker && !userDeclinedAutoSkip {
            if activeMarker == nil {
                activeMarker = marker
                showSkipButton = true
            }
            if skipCountdownTimer == nil && skipCountdownSeconds == 0 {
                startSkipCountdown(for: marker)
            }
            return
        }

        // Show skip button if not already skipped
        if !hasSkippedIntro && activeMarker == nil {
            activeMarker = marker
            showSkipButton = true
        }
    }

    /// Start the auto-skip countdown for `marker`. Shared by intro/credits/ads;
    /// at 0 it funnels through `skipMarker` (which marks the right skipped set
    /// per type). The pill shows a live "· N" suffix while this runs.
    private func startSkipCountdown(for marker: PlexMarker) {
        skipCountdownSeconds = skipCountdownDelaySeconds

        skipCountdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self = self else {
                    timer.invalidate()
                    return
                }

                self.skipCountdownSeconds -= 1

                if self.skipCountdownSeconds <= 0 {
                    timer.invalidate()
                    self.skipCountdownTimer = nil
                    self.skipCountdownSeconds = 0
                    await self.skipMarker(marker)
                }
            }
        }
    }

    /// Tear down the countdown timer without marking the marker declined —
    /// used by seek-back resets and when the active marker clears.
    private func cancelSkipCountdownTimer() {
        skipCountdownTimer?.invalidate()
        skipCountdownTimer = nil
        skipCountdownSeconds = 0
    }

    /// Cancel the auto-skip countdown (user pressed Menu during the countdown).
    /// Leaves the manual pill up but declines auto-skip for the current marker.
    func cancelSkipCountdown() {
        guard skipCountdownTimer != nil || skipCountdownSeconds > 0 else { return }

        cancelSkipCountdownTimer()
        userDeclinedAutoSkip = true  // Don't restart the countdown for this marker
    }

    /// Handle when playback enters a credits marker range (or preview window)
    /// Auto-skip only triggers when actually inside the marker (at or past startTimeSeconds).
    private func handleCreditsMarkerActive(_ marker: PlexMarker, currentTime: TimeInterval) {
        guard let creditsId = marker.id else { return }

        let autoSkipCredits = UserDefaults.standard.bool(forKey: "autoSkipCredits")

        // Only auto-skip when actually inside the marker (not during preview window)
        let insideMarker = currentTime >= marker.startTimeSeconds

        // Auto-skip with a visible countdown when the setting is on.
        if autoSkipCredits && !skippedCreditsIds.contains(creditsId) && insideMarker && !userDeclinedAutoSkip {
            if activeMarker == nil {
                activeMarker = marker
                showSkipButton = true
            }
            if skipCountdownTimer == nil && skipCountdownSeconds == 0 {
                startSkipCountdown(for: marker)
            }
            return
        }

        // Show skip button if not already skipped
        if !skippedCreditsIds.contains(creditsId) && activeMarker == nil {
            activeMarker = marker
            showSkipButton = true
        }
    }

    /// Handle when playback enters a recap marker range (or preview window).
    /// Recap markers come from the IntroDB backup; same behaviour as the
    /// other marker kinds.
    private func handleRecapMarkerActive(_ marker: PlexMarker, currentTime: TimeInterval) {
        guard let recapId = marker.id else { return }

        let autoSkipRecap = UserDefaults.standard.bool(forKey: "autoSkipRecap")

        // Only auto-skip when actually inside the marker (not during preview window)
        let insideMarker = currentTime >= marker.startTimeSeconds

        // Auto-skip with a visible countdown when the setting is on.
        if autoSkipRecap && !skippedRecapIds.contains(recapId) && insideMarker && !userDeclinedAutoSkip {
            if activeMarker == nil {
                activeMarker = marker
                showSkipButton = true
            }
            if skipCountdownTimer == nil && skipCountdownSeconds == 0 {
                startSkipCountdown(for: marker)
            }
            return
        }

        // Show skip button if not already skipped
        if !skippedRecapIds.contains(recapId) && activeMarker == nil {
            activeMarker = marker
            showSkipButton = true
        }
    }

    /// Handle when playback enters a commercial marker range (or preview window)
    /// Auto-skip only triggers when actually inside the marker (at or past startTimeSeconds).
    private func handleCommercialMarkerActive(_ marker: PlexMarker, currentTime: TimeInterval) {
        guard let commercialId = marker.id else { return }

        let autoSkipAds = UserDefaults.standard.bool(forKey: "autoSkipAds")

        // Only auto-skip when actually inside the marker (not during preview window)
        let insideMarker = currentTime >= marker.startTimeSeconds

        // Auto-skip with a visible countdown when the setting is on.
        if autoSkipAds && !skippedCommercialIds.contains(commercialId) && insideMarker && !userDeclinedAutoSkip {
            if activeMarker == nil {
                activeMarker = marker
                showSkipButton = true
            }
            if skipCountdownTimer == nil && skipCountdownSeconds == 0 {
                startSkipCountdown(for: marker)
            }
            return
        }

        // Show skip button if not already skipped
        if !skippedCommercialIds.contains(commercialId) && activeMarker == nil {
            activeMarker = marker
            showSkipButton = true
        }
    }

    /// Skip to end of current marker (called from UI skip button)
    func skipActiveMarker() async {
        guard let marker = activeMarker else { return }
        await skipMarker(marker)
    }

    /// Skip to end of a specific marker
    private func skipMarker(_ marker: PlexMarker) async {
        // Stop any running auto-skip countdown — this funnels both the manual
        // skip (user clicked the pill) and the countdown reaching 0.
        cancelSkipCountdownTimer()
        // Mark as skipped to prevent re-showing button if user seeks back
        if marker.isIntro {
            hasSkippedIntro = true
        } else if marker.isCredits, let creditsId = marker.id {
            skippedCreditsIds.insert(creditsId)
        } else if marker.isCommercial, let commercialId = marker.id {
            skippedCommercialIds.insert(commercialId)
        } else if marker.isRecap, let recapId = marker.id {
            skippedRecapIds.insert(recapId)
        }

        // Marker skip (manual or auto) is a user-initiated seek that bypasses
        // commitScrub/.seekAbsolute: clear any active replay window so a
        // stale invocation point can't spuriously revert subtitles later,
        // disconnected from where playback actually landed post-skip.
        clearReplayWindow()

        switch MarkerSkipPolicy.outcome(
            isCredits: marker.isCredits,
            markerEnd: marker.endTimeSeconds,
            duration: duration
        ) {
        case .finish:
            // Credits that run to the file end: there is nothing left to play,
            // so this skip FINISHES playback instead of seeking. Seeking would
            // park the player on the last frame forever — the landing spot sits
            // inside AetherEngine's end-of-media epsilon, and the engine
            // deliberately turns a seek that lands there into `.paused` while
            // withholding the terminal `.ended` it reserves for organic
            // completion. Without `.ended` the end-of-playback handling never
            // runs, and the duration-45 post-video fallback can't cover for it
            // either: that fallback is gated on there being no credits marker,
            // and a credits marker is exactly what put this pill on screen.
            // Calling the normal funnel directly keeps mark-watched / scrobble /
            // Up Next semantics identical on both the aether and hls routes.
            activeMarker = nil
            showSkipButton = false
            await finishPlayback()

        case .seek(let target):
            // Intro / recap / ad, or a credits marker that ends mid-stream:
            // ordinary seek, clamped just inside the media.
            // Preserve the chrome state across the skip: if the controls were
            // hidden (the pill owned focus), the jump must NOT pop the rail open;
            // if they were already up, keep them up.
            await seek(to: target, revealsControls: showControls)

            // Hide button
            activeMarker = nil
            showSkipButton = false
        }
    }

    /// Label for current skip button
    var skipButtonLabel: String {
        guard let marker = activeMarker else { return "Skip" }
        if marker.isIntro {
            return "Skip Intro"
        } else if marker.isCredits {
            return "Skip Credits"
        } else if marker.isCommercial {
            return "Skip Ad"
        } else if marker.isRecap {
            return "Skip Recap"
        }
        return "Skip"
    }

    /// Pill title. The auto-skip countdown is shown as a left-to-right fill
    /// sweep on the pill (SkipPillButton.beginFill, driven by
    /// PlayerContainerViewController from `skipCountdownSeconds`), not as a
    /// "· N" text suffix — so this is always just the base label.
    var skipButtonDisplayLabel: String {
        skipButtonLabel
    }

    /// True when the skip pill is the lone on-screen affordance — chrome
    /// hidden, not scrubbing, no post-video — and should own focus so a
    /// single Select jumps forward. Mirrors `controlsFocusActive`: while
    /// true the SwiftUI content layer releases focus and
    /// `PlayerContainerViewController` routes it to the pill.
    var skipPillOwnsFocus: Bool {
        showSkipButton
            && !showControls
            && !isScrubbing
            && postVideoState == .hidden
    }

    /// Puts the chosen version of a server-ordered `Media` array first and records it.
    private func applyVersion(_ choice: VersionChoice, to media: [PlexMedia]?, capKbps: Int? = nil) {
        guard let media, !media.isEmpty else { return }
        let selection = VersionRanking.select(choice, in: media, capKbps: capKbps)
        metadata.Media = selection.media
        playingMediaID = selection.media.first.map { "\($0.id)" }
        playingMediaServerIndex = selection.serverIndex
    }

    private var currentVersionChoice: VersionChoice {
        playingMediaID.map(VersionChoice.source) ?? upNextTier.map(VersionChoice.matchingTier) ?? .best
    }

    /// Up Next plays each episode's best file unless the user picked one; then it keeps that tier.
    func upNextVersionChoice() -> VersionChoice {
        guard pickedVersion else { return .best }
        if upNextTier == nil { upNextTier = playingTier }
        return upNextTier.map(VersionChoice.matchingTier) ?? .best
    }

    /// Resolution tier of the version playing, for Up Next.
    private var playingTier: Int {
        if case .provider(let playback) = source { return VersionRanking.key(playback.stream.source).tier }
        return metadata.Media?.first.map { VersionRanking.key($0).tier } ?? 0
    }

    /// Fetch detailed metadata with markers if not already present
    private func fetchMarkersIfNeeded() async {
        // A provider item's shim already carries markers, chapters and streams.
        guard case .plex = source, let ratingKey = metadata.ratingKey else {
            return
        }

        do {
            let networkManager = PlexNetworkManager.shared
            let detailedMetadata = try await networkManager.getFullMetadata(
                serverURL: serverURL,
                authToken: authToken,
                ratingKey: ratingKey
            )

            // Update metadata with markers from detailed fetch
            if let markers = detailedMetadata.Marker, !markers.isEmpty {
                metadata.Marker = markers
            }

            // Update chapters (Plex returns these at metadata level, not inside Part)
            if let chapters = detailedMetadata.Chapter, !chapters.isEmpty {
                metadata.Chapter = chapters
                await fetchChapterThumbnails(chapters: chapters)
            }

            // Update Media (includes Part with stream details)
            // Hub items often lack Part/Stream data
            if let media = detailedMetadata.Media, !media.isEmpty {
                applyVersion(currentVersionChoice, to: media)
            }

            // Fill in missing display info (summary, genres, etc.)
            if metadata.summary == nil { metadata.summary = detailedMetadata.summary }
            if metadata.Genre == nil { metadata.Genre = detailedMetadata.Genre }
            if metadata.contentRating == nil { metadata.contentRating = detailedMetadata.contentRating }
            // External ids (imdb://, tmdb://): the content filter can key its
            // list lookup on them, and hub items arrive without them.
            if metadata.Guid == nil { metadata.Guid = detailedMetadata.Guid }
        } catch {
            print("⏭️ [Skip] Failed to fetch detailed metadata: \(error)")
        }
    }

    /// Adds IntroDB backup markers for kinds Plex didn't provide. Episodes
    /// only (the lookup keys on the show's IMDB id + season/episode). Plex is
    /// authoritative: a kind Plex already emitted is never replaced. Gated by
    /// the "useIntroDB" opt-in at the call site.
    private func backfillMarkersFromIntroDB() async {
        guard metadata.type == "episode",
              let season = metadata.parentIndex,
              let episode = metadata.index else { return }

        let presentKinds = Set((metadata.Marker ?? []).compactMap(\.type))
        let missingKinds = ["intro", "recap", "credits"].filter { !presentKinds.contains($0) }
        guard !missingKinds.isEmpty else { return }

        guard let imdbID = await showIMDBID() else { return }

        let generation = itemGeneration
        let backup = await IntroDBClient().markers(imdbID: imdbID, season: season, episode: episode)
        guard generation == itemGeneration else { return }  // item swapped mid-fetch

        let extras = backup.filter { marker in
            guard let type = marker.type else { return false }
            return missingKinds.contains(type)
        }
        guard !extras.isEmpty else { return }
        metadata.Marker = (metadata.Marker ?? []) + extras
    }

    /// The show's IMDB id (e.g. "tt0903747"), resolved from the show-level
    /// metadata's external guids.
    private func showIMDBID() async -> String? {
        guard let showKey = metadata.grandparentRatingKey else { return nil }
        guard let show = try? await PlexNetworkManager.shared.getMetadata(
            serverURL: serverURL,
            authToken: authToken,
            ratingKey: showKey,
            includeGuids: true
        ) else { return nil }
        return show.Guid?
            .compactMap(\.id)
            .first { $0.hasPrefix("imdb://") }?
            .replacingOccurrences(of: "imdb://", with: "")
    }

    // MARK: - Post-Video Handling

    /// Handle video end - transition to post-video summary
    /// Reads the user's "Show Up Next Panel" preference. A missing key
    /// reads as `true` so the chooser still appears for existing users.
    private var showPostVideoUpNext: Bool {
        UserDefaults.standard.object(forKey: "showPostVideoUpNext") as? Bool ?? true
    }

    /// Settings → Playback → Show Recommendations at End: the end card after a
    /// show's latest episode, independent of the Up Next panel.
    private var showEndRecommendations: Bool {
        UserDefaults.standard.object(forKey: "showEndRecommendations") as? Bool ?? true
    }

    /// Resolve the next episode EARLY (as soon as Aether's AVPlayer is
    /// available) so it's ready by the time handlePlaybackEnded() presents the
    /// EpisodeSummaryOverlay, rather than fetching only at end-of-episode. Runs
    /// once per episode; later currentAVPlayer re-emissions are no-ops.
    private func resolveNextEpisodeEarlyIfNeeded() async {
        guard metadata.type == "episode" else { return }
        guard !nextEpisodeResolvedEarly else { return }
        nextEpisodeResolvedEarly = true

        if metadata.parentRatingKey == nil || metadata.index == nil {
            await fetchFullMetadataIfNeeded()
        }
        let next = await fetchNextEpisode()
        guard let next else { return }
        nextEpisode = await withTMDBSummaries([next]).first ?? next
        Task { await preloadNextEpisode() }
        Task { await loadUpNextEpisodes() }
    }

    /// Called by `processMarkers` at the first-credits boundary (or at the
    /// 45-seconds-from-end heuristic for content without markers). Decides
    /// whether to enter the panel flow now or let playback continue to true
    /// EOF based on the user's preference. When the panel is suppressed for
    /// episodes, we still mark the item as watched at credits start so a
    /// manual mid-credits dismissal doesn't leave it in a "not yet finished"
    /// state.
    private func triggerPostVideoTransition() {
        let isEpisode = metadata.type == "episode"

        if showPostVideoUpNext || showEndRecommendations || !isEpisode {
            Task { await handlePlaybackEnded() }
        } else {
            Task { await markCurrentAsWatched() }
        }
    }

    /// Playback is over for good: the stream reached its end, or a credits skip
    /// consumed everything left. Runs the end-of-playback funnel, then exits the
    /// player when nothing followed it.
    ///
    /// `handlePlaybackEnded()` bows out leaving `postVideoState == .hidden` for
    /// movies and extras, for episodes with the Up Next panel switched off, and
    /// for the last episode of a show. Nothing else dismisses in any of those,
    /// so the player sat on the final frame (#264).
    ///
    /// Do NOT fold this into `handlePlaybackEnded()`. Its other caller is
    /// `triggerPostVideoTransition()`, which fires at the credits boundary (or
    /// 45s from the end) with the rest of the media still to play, and must not
    /// exit.
    private func finishPlayback() async {
        await handlePlaybackEnded()
        if postVideoState == .hidden {
            // The show's page is opened by ratingKey on the selected server,
            // so only for a Plex episode from that server.
            if upNextDeclined, case .plex = source, metadata.type == "episode",
               serverURL == PlexAuthManager.shared.selectedServerURL {
                showPageAfterExit = metadata.grandparentRatingKey
            }
            shouldDismiss = true
        } else {
            // Up Next or the end card is up: closing it closes the player.
            playbackFinishedUnderCard = true
        }
    }

    func handlePlaybackEnded() async {
        let isEpisode = metadata.type == "episode"
        // This funnel ends ONE item, and it awaits twice before it commits any
        // state. A swap landing in either gap would otherwise write the
        // outgoing episode's ending onto the incoming one — mark it watched at
        // ~0s and open Up Next for the episode after it.
        let generation = itemGeneration

        // Don't re-enter if already showing post-video
        guard postVideoState == .hidden else { return }

        // Mark as watched immediately when playback ends/reaches credits.
        // This runs exactly once whether the custom overlay or the native
        // card drives Up Next.
        await markCurrentAsWatched()
        guard generation == itemGeneration else { return }

        // Up Next or the end card was closed on this item: no second offer at the end.
        guard !upNextDeclined, !endCardClosed else { return }

        // A movie gets no panel: its credits play and the player closes.
        // Episodes have two opt-outs, one per panel: Up Next and the end card
        // (after the latest episode). With both off, credits play uninterrupted.
        guard isEpisode, showPostVideoUpNext || showEndRecommendations else { return }

        // Loading is Up Next's state; without it the episode after is still
        // looked up, only to know whether the show is caught up.
        if showPostVideoUpNext { postVideoState = .loading }

        // TV Show: Only show PostVideo if there's a next episode

        // If parent metadata is missing (e.g., from Continue Watching), fetch full metadata first
        if metadata.parentRatingKey == nil || metadata.index == nil {
            await fetchFullMetadataIfNeeded()
        }

        // Fetch next episode
        let resolvedNext = await withTMDBSummaries(fetchNextEpisode().map { [$0] } ?? []).first
        guard generation == itemGeneration else { return }

        // No next episode: the latest one available has been watched.
        guard resolvedNext != nil else {
            if showEndRecommendations {
                await presentEndCard(generation: generation)
            } else {
                postVideoState = .hidden
            }
            return
        }
        guard showPostVideoUpNext else { return }
        nextEpisode = resolvedNext

        postVideoState = .showingEpisodeSummary

        // Start countdown and preload
        startAutoplayCountdown()
        // Preload next episode in background for instant playback. A provider
        // episode is prepared now, so a failure shows before the countdown fires.
        Task {
            if case .provider = source, let next = nextEpisode {
                await preparedNextProviderPlayback(for: next)
            } else {
                await preloadNextEpisode()
            }
        }
    }

    // MARK: - End card

    /// Shows the end card, or closes the panel when there is nothing to put on it.
    private func presentEndCard(generation: Int) async {
        let content = await loadEndCard()
        guard generation == itemGeneration else { return }
        guard let content else {
            postVideoState = .hidden
            if playbackFinishedUnderCard { shouldDismiss = true }
            return
        }
        endCard = content
        postVideoState = .showingEndCard
        endCardTimer?.cancel()
        endCardTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.endCardSeconds))
            guard !Task.isCancelled else { return }
            self?.closeEndCard()
        }
    }

    /// The related titles: the server's own for the show, else TMDB's
    /// recommendations. The card stands without them.
    private func loadEndCard() async -> EndCardContent? {
        guard let (provider, ref) = endCardTarget() else { return nil }
        async let related = try? provider.related(for: ref, kind: .show)
        let detail = try? await provider.fullDetail(for: ref)
        var items = await related.map { $0.items.isEmpty ? $0.collection?.members ?? [] : $0.items } ?? []
        if items.isEmpty, let tmdbId = detail?.externalIDs["tmdb"].flatMap(Int.init) {
            let tmdbRef = MediaItemRef(providerID: TMDBMediaMapper.providerID,
                                       itemID: TMDBMediaMapper.encodeItemID(tmdbId: tmdbId, type: .tv))
            items = (try? await TMDBMetadataSource().recommendations(for: tmdbRef)) ?? []
        }
        items = Array(items.prefix(Self.endCardRelatedLimit))
        let showTitle = metadata.grandparentTitle ?? detail?.item.title ?? ""
        return EndCardContent(title: showTitle.isEmpty ? "You're All Caught Up" : "You're all caught up on \(showTitle)",
                              related: items, show: detail?.item)
    }

    /// The panel's poster row.
    static let endCardRelatedLimit = 5

    /// The provider and show the end card reads, on the server that is playing it.
    private func endCardTarget() -> (any MediaProvider, MediaItemRef)? {
        switch source {
        case .provider(let playback):
            guard let ref = playback.item.grandparentRef else { return nil }
            return (playback.provider, ref)
        case .plex:
            guard let provider = MediaProviderRegistry.shared.plexProvider(serverURL: serverURL),
                  let key = metadata.grandparentRatingKey else { return nil }
            return (provider, MediaItemRef(providerID: provider.id, itemID: key))
        }
    }

    /// Back, Dismiss or the timer: the card goes, the credits keep playing,
    /// and the player closes if the stream has already ended.
    func closeEndCard() {
        endCardTimer?.cancel()
        endCardTimer = nil
        endCardClosed = true
        endCard = nil
        postVideoState = .hidden
        if playbackFinishedUnderCard { shouldDismiss = true }
    }

    /// A move on the card: the person is choosing, so it stays until they leave it.
    func holdEndCard() {
        endCardTimer?.cancel()
        endCardTimer = nil
    }

    /// A title or Back to Show on the end card: the player closes, then its page opens.
    func openAfterExit(_ item: MediaItem) {
        endCardTimer?.cancel()
        endCardTimer = nil
        detailAfterExit = item
        shouldDismiss = true
    }

    /// Fetch full metadata if parent keys or Media info are missing (e.g., from Continue Watching)
    private func fetchFullMetadataIfNeeded() async {
        // Plex metadata endpoint; a provider item's ratingKey is not a Plex key.
        guard case .plex = source, let ratingKey = metadata.ratingKey else {
            return
        }

        let networkManager = PlexNetworkManager.shared

        do {
            let fullMetadata = try await networkManager.getMetadata(
                serverURL: serverURL,
                authToken: authToken,
                ratingKey: ratingKey,
                includeGuids: true  // populate external-id guids so Insights can resolve a TMDB id
            )

            // Update our metadata with the parent keys
            if metadata.parentRatingKey == nil {
                metadata.parentRatingKey = fullMetadata.parentRatingKey
            }
            if metadata.grandparentRatingKey == nil {
                metadata.grandparentRatingKey = fullMetadata.grandparentRatingKey
            }
            if metadata.parentIndex == nil {
                metadata.parentIndex = fullMetadata.parentIndex
            }
            if metadata.grandparentTitle == nil {
                metadata.grandparentTitle = fullMetadata.grandparentTitle
            }
            if metadata.index == nil {
                metadata.index = fullMetadata.index
            }

            // Update Media array if missing (needed for info overlay display)
            if metadata.Media == nil || metadata.Media?.isEmpty == true {
                applyVersion(currentVersionChoice, to: fullMetadata.Media)
            }

            // Carry over external-id guids (fetched via includeGuids=1) so
            // Insights can resolve a show TMDB id. The lightweight metadata the
            // player starts with (e.g. from a hub) usually lacks these.
            if metadata.grandparentGuid == nil {
                metadata.grandparentGuid = fullMetadata.grandparentGuid
            }
            if metadata.parentGuid == nil {
                metadata.parentGuid = fullMetadata.parentGuid
            }
            if metadata.guid == nil {
                metadata.guid = fullMetadata.guid
            }
            if metadata.Guid == nil || metadata.Guid?.isEmpty == true {
                metadata.Guid = fullMetadata.Guid
            }

        } catch {
            print("🎬 [Metadata] Failed to fetch full metadata: \(error)")
        }
    }

    /// Episodes with no description on this server take TMDB's (Plex only:
    /// a provider's episodes come with their own).
    private func withTMDBSummaries(_ episodes: [PlexMetadata]) async -> [PlexMetadata] {
        guard case .plex = source else { return episodes }
        return await EpisodeSummaryFill.shared.fill(episodes, serverURL: serverURL, authToken: authToken)
    }

    /// Load the current season's episode list for the Up Next panel, sorted
    /// by index. When the current episode is the season finale, appends the
    /// next season's opener (via `fetchNextEpisode()`) so the panel still has
    /// an up-next row to show. No-ops (clears to []) for non-episode content
    /// or on any fetch failure.
    func loadUpNextEpisodes() async {
        let generation = itemGeneration
        guard metadata.type == "episode" else {
            upNextEpisodes = []
            return
        }
        if case .provider(let playback) = source {
            let upNext = await providerUpNext(playback)
            guard generation == itemGeneration else { return }
            var episodes = upNext.season
            // Season finale: the next season's opener is the up-next row.
            if let next = upNext.next, next.parentRef != playback.detail.item.parentRef {
                episodes.append(next)
            }
            upNextEpisodes = episodes.map(ProviderPlaybackMetadata.listing(item:))
            return
        }
        if metadata.parentRatingKey == nil || metadata.index == nil {
            await fetchFullMetadataIfNeeded()
        }
        guard let seasonKey = metadata.parentRatingKey else {
            upNextEpisodes = []
            return
        }
        do {
            var episodes = try await PlexNetworkManager.shared.getChildren(
                serverURL: serverURL, authToken: authToken, ratingKey: seasonKey)
                .filter { $0.index != nil }
                .sorted { ($0.index ?? 0) < ($1.index ?? 0) }
            // Season finale: surface the next season's opener as the up-next row.
            // Skipped during shuffle play — fetchNextEpisode() advances the shuffle
            // queue index as a side effect, and the panel shows season order anyway.
            if !isShufflePlay,
               episodes.last?.ratingKey == metadata.ratingKey,
               let next = await fetchNextEpisode(),
               next.parentRatingKey != metadata.parentRatingKey {
                episodes.append(next)
            }
            episodes = await withTMDBSummaries(episodes)
            guard generation == itemGeneration else { return }
            upNextEpisodes = episodes
        } catch {
            guard generation == itemGeneration else { return }
            upNextEpisodes = []
        }
    }

    /// Load cast for the Insights rail panel. TMDB credits are primary
    /// (headshots + character names) when the item resolves to a TMDB id;
    /// falls back to Plex `Role` data (own metadata, then the show's, for
    /// episodes) when TMDB has nothing. No-ops to [] if neither source
    /// has cast.
    func loadInsightsCast() async {
        let generation = itemGeneration
        let isMovie = metadata.type == "movie"
        // Episodes: use the SHOW's tmdb id, never the episode's own guid. Some
        // Plex agents put a per-episode tmdb:// id in the episode's Guid array,
        // which would resolve to the wrong id and silently drop TMDB cast.
        var tmdbId = metadata.type == "episode"
            ? (metadata.parentShowTmdbId ?? metadata.showTmdbId)
            : metadata.tmdbId
        if let providerEpisode {
            tmdbId = await providerShowTmdbID(providerEpisode)
            guard generation == itemGeneration else { return }
        }

        var people: [MediaPerson] = []

        if let tmdbId {
            if metadata.type == "episode",
               let season = metadata.parentIndex, let episode = metadata.index,
               let episodeCast = await TMDBClient.shared.episodeCastCredits(
                   showTmdbId: tmdbId, season: season, episode: episode) {
                people = InsightsCastMapper.mediaPeople(fromTMDB: episodeCast, titleTmdbId: tmdbId, titleIsMovie: false)
            } else {
                let credits = await TMDBClient.shared.castCredits(tmdbId: tmdbId, type: isMovie ? .movie : .tv)
                people = InsightsCastMapper.mediaPeople(fromTMDB: credits, titleTmdbId: tmdbId, titleIsMovie: isMovie)
            }
        }

        // Plex Role fallback: item's own roles, then (episodes) the show's roles.
        if people.isEmpty, case .plex = source {
            var roles = metadata.Role ?? []
            if roles.isEmpty, let key = metadata.ratingKey,
               let full = try? await PlexNetworkManager.shared.getFullMetadata(
                   serverURL: serverURL, authToken: authToken, ratingKey: key) {
                roles = full.Role ?? []
            }
            if roles.isEmpty, metadata.type == "episode", let showKey = metadata.grandparentRatingKey,
               let show = try? await PlexNetworkManager.shared.getFullMetadata(
                   serverURL: serverURL, authToken: authToken, ratingKey: showKey) {
                roles = show.Role ?? []
            }
            people = InsightsCastMapper.mediaPeople(
                fromPlexRoles: roles, serverURL: serverURL, authToken: authToken,
                titleTmdbId: tmdbId, titleIsMovie: isMovie)
        }

        guard generation == itemGeneration else { return }
        insightsCast = people
    }

    /// Load trivia for the Insights panel's Trivia section. Mirrors
    /// `loadInsightsCast()`'s tmdb-id resolution exactly (episodes use the
    /// SHOW's tmdb id, never the episode's own guid) so both sections agree
    /// on which title they're describing. All failures are soft — the
    /// client already returns nil/empty on 404/network/decode failure, so
    /// there is no error branch here, only "no trivia" (`insightsTrivia`
    /// stays nil and the panel shows no Trivia section).
    func loadInsightsTrivia() async {
        let generation = itemGeneration
        var tmdbId = metadata.type == "episode"
            ? (metadata.parentShowTmdbId ?? metadata.showTmdbId)
            : metadata.tmdbId

        // For episodes, Plex often gives a plex:// or tvdb:// grandparent guid
        // (not tmdb://), so the direct extraction above is nil. Resolve the
        // show TMDB id from the show's external ids (tvdb/imdb -> tmdb via the
        // proxy find route) so Insights can fetch/request generation instead of
        // silently bailing. Cached per show, so this is one lookup, not per
        // episode.
        if let providerEpisode {
            tmdbId = await providerShowTmdbID(providerEpisode)
            guard generation == itemGeneration else { return }
        } else if tmdbId == nil, metadata.type == "episode" {
            let externalIDs = await resolveShowExternalIDs()
            guard generation == itemGeneration else { return }
            tmdbId = await InsightsShowIDResolver.shared.resolve(externalIDs)
            guard generation == itemGeneration else { return }
        }

        guard let tmdbId else {
            guard generation == itemGeneration else { return }
            insightsTrivia = nil
            suppressedTriviaIDs = []
            return
        }

        let season = metadata.type == "episode" ? metadata.parentIndex : nil
        let episode = metadata.type == "episode" ? metadata.index : nil
        let requestType = (metadata.type == "episode" || metadata.type == "show" || metadata.type == "season")
            ? "tv" : "movie"

        // Resolve the primary result using the 404-vs-error-aware API so we can
        // tell "genuinely uncovered" (safe to trigger generation) apart from a
        // transient network hiccup (never trigger; just retry naturally later).
        var primary: TriviaFetchResult = .unavailable
        switch metadata.type {
        case "episode":
            if let season, let episode {
                primary = await InsightsTriviaClient.shared.episodeTriviaResult(
                    showTmdbId: tmdbId, season: season, episode: episode)
            }
        case "show", "season":
            primary = await InsightsTriviaClient.shared.showTriviaResult(showTmdbId: tmdbId)
        default:
            primary = await InsightsTriviaClient.shared.movieTriviaResult(tmdbId: tmdbId)
        }

        var trivia: TitleTrivia?
        if case .found(let t) = primary, !t.isTombstone {
            trivia = t
        } else {
            // Uncovered (tombstone) or genuinely missing. For episodes, fall
            // back to the show's overall trivia — production/casting facts
            // are still relevant to the viewer even without episode-specific
            // coverage yet.
            if metadata.type == "episode",
               case .found(let showTrivia) = await InsightsTriviaClient.shared.showTriviaResult(showTmdbId: tmdbId),
               !showTrivia.isTombstone {
                trivia = showTrivia
            }
            // Only a genuine 404 warrants asking the pipeline to generate —
            // a tombstone is a definitive "nothing to share" (never
            // re-request it) and a network failure should retry naturally
            // later, never fire a request (Global Constraints).
            if case .notFound = primary {
                triggerGenerationIfNeeded(type: requestType, tmdbId: tmdbId, season: season, episode: episode)
                scheduleInsightsRecheck(type: requestType, tmdbId: tmdbId, season: season, episode: episode)
            }
        }
        let suppressed = await InsightsTriviaClient.shared.suppressedFactIDs()

        guard generation == itemGeneration else { return }
        insightsTrivia = trivia
        suppressedTriviaIDs = suppressed
    }

    /// `.provider` episodes only: the playback, since an episode's own ids are
    /// the episode's and its show's come from the series.
    private var providerEpisode: ProviderPlayback? {
        guard case .provider(let playback) = source, metadata.type == "episode" else { return nil }
        return playback
    }

    /// `.provider` only: the series detail's ids, fetched once per show.
    private var providerShowIDs: (show: MediaItemRef, task: Task<[String: String], Never>)?

    /// A provider episode's show TMDB id: the series' own, else resolved from
    /// its tvdb or imdb id. nil when the episode has no show.
    func providerShowTmdbID(_ playback: ProviderPlayback) async -> Int? {
        guard let show = playback.item.grandparentRef else { return nil }
        let task: Task<[String: String], Never>
        if let cached = providerShowIDs, cached.show == show {
            task = cached.task
        } else {
            let provider = playback.provider
            task = Task { (try? await provider.fullDetail(for: show))?.externalIDs ?? [:] }
            providerShowIDs = (show, task)
        }
        let ids = await task.value
        return await InsightsShowIDResolver.shared.resolve(ShowExternalIDs(
            tmdb: ids["tmdb"].flatMap { Int($0) },
            tvdb: ids["tvdb"].flatMap { Int($0) },
            imdb: ids["imdb"]
        ))
    }

    /// Gather the show's external ids for an episode. Uses guids already on the
    /// current metadata if present; otherwise fetches the show's metadata (by
    /// grandparentRatingKey, with includeGuids) so a lightweight episode payload
    /// (e.g. from a hub, which carries no guids) still resolves. Best-effort:
    /// returns whatever ids it can find, possibly empty.
    private func resolveShowExternalIDs() async -> ShowExternalIDs {
        let inHand = metadata.showExternalIDs
        if inHand.tmdb != nil || inHand.tvdb != nil || inHand.imdb != nil {
            return inHand
        }
        guard let showKey = metadata.grandparentRatingKey else { return inHand }
        guard let showMeta = try? await PlexNetworkManager.shared.getMetadata(
            serverURL: serverURL, authToken: authToken, ratingKey: showKey, includeGuids: true
        ) else { return inHand }
        // The show payload's own guid/Guid array carries the show's external ids.
        var tmdb = showMeta.guid.flatMap(PlexMetadata.extractTmdbId)
        var tvdb = showMeta.guid.flatMap(PlexMetadata.extractTvdbId)
        var imdb = showMeta.guid.flatMap(PlexMetadata.extractImdbId)
        for g in (showMeta.Guid?.compactMap { $0.id } ?? []) {
            if tmdb == nil { tmdb = PlexMetadata.extractTmdbId(from: g) }
            if tvdb == nil { tvdb = PlexMetadata.extractTvdbId(from: g) }
            if imdb == nil { imdb = PlexMetadata.extractImdbId(from: g) }
        }
        return ShowExternalIDs(tmdb: tmdb, tvdb: tvdb, imdb: imdb)
    }

    /// Fire a one-shot generation request to the pipeline for a title/episode
    /// that returned a genuine 404. Deduped per item-key for the life of this
    /// view model (session) — never re-fires for the same key even across
    /// multiple `loadInsightsTrivia()` calls (e.g. re-entering the panel).
    private func triggerGenerationIfNeeded(type: String, tmdbId: Int, season: Int?, episode: Int?) {
        let key = season != nil && episode != nil
            ? "tv:\(tmdbId):S\(season!)E\(episode!)"
            : "\(type == "movie" ? "movie" : "tv"):\(tmdbId)"
        guard !requestedInsightKeys.contains(key) else { return }
        requestedInsightKeys.insert(key)
        // For an episode the generation title must be the SHOW title, not the
        // episode name (the pipeline searches Wikipedia/Fandom by show). Use
        // grandparentTitle for episodes; fall back to the item title otherwise.
        let requestTitle = (metadata.type == "episode"
            ? (metadata.grandparentTitle ?? metadata.title)
            : metadata.title) ?? ""
        let req = InsightsGenerationRequest(
            type: type == "movie" ? "movie" : "tv", tmdbId: tmdbId,
            season: season, episode: episode,
            title: requestTitle, year: metadata.year)
        Task { await InsightsTriviaClient.shared.requestGeneration(req) }
    }

    /// Re-poll a few times so freshly-generated trivia populates the open
    /// panel before the episode ends. Stops on success or tombstone; cancelled
    /// on item swap / teardown. No visible "loading" state — the panel stays
    /// calm whether or not this ever finds something.
    /// Back-off for the mid-playback trivia re-check: a quick first probe (in
    /// case the title was already generated), then a steady ~2-min cadence out
    /// to ~20 min. Generation is on-demand and can wait behind an in-flight
    /// scheduled title on the box, so a cold title can take 10-15 min to land;
    /// the wide window lets the panel populate during THIS playback instead of
    /// only on the next play. Stops early the instant trivia (or a tombstone)
    /// arrives, and is cancelled on item swap / teardown.
    private static let insightsRecheckDelays: [Int] = [20] + Array(repeating: 120, count: 10)

    private func scheduleInsightsRecheck(type: String, tmdbId: Int, season: Int?, episode: Int?) {
        insightsRecheckTask?.cancel()
        let generation = itemGeneration
        insightsRecheckTask = Task { [weak self] in
            for delay in Self.insightsRecheckDelays {
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled, self.itemGeneration == generation else { return }
                let result: TriviaFetchResult
                if let season, let episode {
                    result = await InsightsTriviaClient.shared.episodeTriviaResult(
                        showTmdbId: tmdbId, season: season, episode: episode)
                } else if type == "tv" {
                    result = await InsightsTriviaClient.shared.showTriviaResult(showTmdbId: tmdbId)
                } else {
                    result = await InsightsTriviaClient.shared.movieTriviaResult(tmdbId: tmdbId)
                }
                if case .found(let t) = result {
                    await MainActor.run {
                        guard self.itemGeneration == generation else { return }
                        if !t.isTombstone { self.insightsTrivia = t }
                    }
                    return // covered or tombstone: done either way
                }
            }
        }
    }

    /// The episode after `current`: the next by number in its season, else
    /// the first of the next season. Episodes without a number are skipped.
    static func nextEpisode(after current: MediaItem, in seasonEpisodes: [MediaItem],
                            nextSeasonEpisodes: [MediaItem]?) -> MediaItem? {
        guard let number = current.episodeNumber else { return nil }
        return byEpisodeNumber(seasonEpisodes).first { ($0.episodeNumber ?? 0) > number }
            ?? byEpisodeNumber(nextSeasonEpisodes ?? []).first
    }

    private static func byEpisodeNumber(_ episodes: [MediaItem]) -> [MediaItem] {
        episodes.filter { $0.episodeNumber != nil }
            .sorted { ($0.episodeNumber ?? 0) < ($1.episodeNumber ?? 0) }
    }

    /// `.provider` half of the next-episode lookup: the current season's
    /// episodes in order, and the episode after the current one. Every item
    /// returned is registered so its shim maps back to it.
    private func providerUpNext(_ playback: ProviderPlayback) async -> (season: [MediaItem], next: MediaItem?) {
        let generation = itemGeneration
        let task: Task<(season: [MediaItem], next: MediaItem?), Never>
        if let fetch = providerUpNextFetch, fetch.generation == generation {
            task = fetch.task
        } else {
            task = Task { await Self.fetchProviderUpNext(playback) }
            providerUpNextFetch = (generation, task)
        }
        let result = await task.value
        if result.season.isEmpty, providerUpNextFetch?.generation == generation {
            providerUpNextFetch = nil
        }
        for item in result.season + [result.next].compactMap({ $0 }) {
            providerEpisodeItems[item.ref.itemID] = item
        }
        return result
    }

    /// Specials a server lists inside a season carry their own season number
    /// and are left out, so they never become the next episode.
    private static func fetchProviderUpNext(_ playback: ProviderPlayback) async -> (season: [MediaItem], next: MediaItem?) {
        let current = playback.detail.item
        let provider = playback.provider
        guard current.kind == .episode, let seasonRef = current.parentRef,
              let children = try? await provider.children(of: seasonRef) else { return ([], nil) }
        let season = byEpisodeNumber(children.filter { $0.seasonNumber == current.seasonNumber })
        var nextSeasonEpisodes: [MediaItem]?
        if let number = current.episodeNumber, let seasonNumber = current.seasonNumber,
           !season.contains(where: { ($0.episodeNumber ?? 0) > number }),
           let showRef = current.grandparentRef,
           let seasons = try? await provider.children(of: showRef),
           let nextSeason = seasons
               .filter({ ($0.seasonNumber ?? Int.min) > seasonNumber })
               .min(by: { ($0.seasonNumber ?? 0) < ($1.seasonNumber ?? 0) }) {
            nextSeasonEpisodes = try? await provider.children(of: nextSeason.ref)
                .filter { $0.seasonNumber == nextSeason.seasonNumber }
        }
        return (season, nextEpisode(after: current, in: season, nextSeasonEpisodes: nextSeasonEpisodes))
    }

    /// Up Next thumbnail for a provider episode's shim, from its own artwork.
    /// nil on the Plex path, where the views build the Plex URL.
    func providerThumbnailURL(for episode: PlexMetadata) -> URL? {
        guard case .provider = source, let key = episode.ratingKey,
              let item = providerEpisodeItems[key] else { return nil }
        return item.artwork.thumbnail ?? item.artwork.backdrop
    }

    /// Fetch the next episode for TV shows
    func fetchNextEpisode() async -> PlexMetadata? {
        if case .provider(let playback) = source {
            return await providerUpNext(playback).next.map(ProviderPlaybackMetadata.listing(item:))
        }

        // Shuffled queue: return next shuffled episode instead of sequential
        if !shuffledQueue.isEmpty {
            shuffledQueueIndex += 1
            guard shuffledQueueIndex < shuffledQueue.count else { return nil }
            return shuffledQueue[shuffledQueueIndex]
        }

        // Check if next episode was prefetched
        if let ratingKey = metadata.ratingKey,
           let cached = await PlexDataStore.shared.getCachedNextEpisode(for: ratingKey) {
            return cached
        }

        guard let seasonKey = metadata.parentRatingKey,
              let currentIndex = metadata.index else {
            print("🎬 [PostVideo] FAILED: No season key or episode index")
            return nil
        }

        let networkManager = PlexNetworkManager.shared

        do {
            // Get all episodes in current season
            let episodes = try await networkManager.getChildren(
                serverURL: serverURL,
                authToken: authToken,
                ratingKey: seasonKey
            )

            // Sort episodes by index and find the next one after current
            let sortedEpisodes = episodes
                .filter { $0.index != nil }
                .sorted { ($0.index ?? 0) < ($1.index ?? 0) }

            // Find episodes with index greater than current, take the first one
            if let nextEp = sortedEpisodes.first(where: { ($0.index ?? 0) > currentIndex }) {
                return nextEp
            }

            // Debug: show what episodes and indexes we have
            let episodeInfo = sortedEpisodes.map { "E\($0.index ?? -1): \($0.title ?? "?")" }

            // End of season - try next season
            guard let showKey = metadata.grandparentRatingKey,
                  let seasonIndex = metadata.parentIndex else {
                return nil
            }

            let seasons = try await networkManager.getChildren(
                serverURL: serverURL,
                authToken: authToken,
                ratingKey: showKey
            )

            // Sort seasons by index and find the next one after current
            let sortedSeasons = seasons
                .filter { $0.index != nil }
                .sorted { ($0.index ?? 0) < ($1.index ?? 0) }

            guard let nextSeason = sortedSeasons.first(where: { ($0.index ?? 0) > seasonIndex }),
                  let nextSeasonKey = nextSeason.ratingKey else {
                let seasonIndexes = sortedSeasons.compactMap { $0.index }
                return nil
            }

            let nextSeasonEpisodes = try await networkManager.getChildren(
                serverURL: serverURL,
                authToken: authToken,
                ratingKey: nextSeasonKey
            )

            // Get first episode of next season (sorted by index)
            let sortedNextSeasonEps = nextSeasonEpisodes
                .filter { $0.index != nil }
                .sorted { ($0.index ?? 0) < ($1.index ?? 0) }

            if let firstEp = sortedNextSeasonEps.first {
                return firstEp
            }

            return nil
        } catch {
            print("🎬 [PostVideo] Failed to fetch next episode: \(error)")
            return nil
        }
    }

    /// Start autoplay countdown timer
    func startAutoplayCountdown() {
        // The default until the user picks one (key doesn't exist).
        // 0 explicitly means disabled
        let countdownSetting: Int
        if UserDefaults.standard.object(forKey: "autoplayCountdown") == nil {
            countdownSetting = AutoplayCountdown.defaultValue.rawValue
        } else {
            countdownSetting = UserDefaults.standard.integer(forKey: "autoplayCountdown")
        }

        // 0 means disabled
        guard countdownSetting > 0 else {
            return
        }
        // Autoplay Limit: past it, Up Next waits for the remote.
        guard AutoplayLimit.current.allowsAutoplay(afterEpisodesInARow: episodesInARow) else { return }

        countdownSeconds = countdownSetting
        // The ring draws remaining/total, so it needs the RESOLVED setting.
        // Re-reading the raw default at the ring is what broke it:
        // `integer(forKey:)` answers 0 for a key nobody has written, and
        // nothing writes this one until the user visits the picker — so on a
        // default install the arc trimmed to zero and never moved.
        countdownTotalSeconds = countdownSetting
        isCountdownPaused = false

        countdownTimer?.invalidate()
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                guard !self.isCountdownPaused else { return }

                self.countdownSeconds -= 1

                if self.countdownSeconds <= 0 {
                    self.countdownTimer?.invalidate()
                    await self.playNextEpisode(autoplayed: true)
                }
            }
        }
    }

    /// Preload the next episode's stream URL and metadata for instant playback
    private func preloadNextEpisode() async {
        // Plex only: a provider episode is prepared from its provider at the
        // swap (`playNextEpisode`), never from a Plex URL built here.
        // ponytail: no provider preload; add one if the swap's start is slow.
        guard case .plex = source else { return }
        guard let next = nextEpisode, let ratingKey = next.ratingKey else { return }

        let networkManager = PlexNetworkManager.shared

        // Fetch full metadata with markers
        do {
            let fullMetadata = try await networkManager.getFullMetadata(
                serverURL: serverURL,
                authToken: authToken,
                ratingKey: ratingKey
            )
            preloadedNextMetadata = fullMetadata
        } catch {
            print("🎬 [Preload] Failed to fetch metadata: \(error)")
            preloadedNextMetadata = next
        }

        // A transcode would never read the warmed bytes.
        guard nextEpisodePlaysOriginal else { return }

        // Build stream URL for next episode, from the same choice the swap makes,
        // so the warmed URL is the file that plays.
        let metadata = preloadedNextMetadata ?? next
        let nextMedia = VersionRanking.select(upNextVersionChoice(), in: metadata.Media ?? []).media.first
        if let partKey = nextMedia?.Part?.first?.key {
            preloadedNextStreamURL = networkManager.buildPlaybackDirectPlayURL(
                serverURL: serverURL,
                authToken: authToken,
                partKey: partKey
            )
            // Must be the SAME builder the load uses: these headers are the
            // prewarm adoption key below, and a hand-copied duplicate that
            // drifts from `rivuletDirectPlayHeaders()` warms bytes the load
            // then refuses to take, silently and with no symptom but a slow
            // start.
            preloadedNextStreamHeaders = rivuletDirectPlayHeaders()
            if let preloadedURL = preloadedNextStreamURL {
                let headers = preloadedNextStreamHeaders
                Task(priority: .utility) {
                    // Warms the BYTES, not just the connection: the engine
                    // holds the opening range in memory and the next `load()`
                    // of this exact URL serves its parse reads out of RAM
                    // instead of paying two to three sequential round trips.
                    // The swap path hands these very values to that load
                    // (`streamURL` / `streamHeaders`), so the key matches.
                    // Superseded the HEAD-only connection warm this replaced,
                    // which fetched no bytes for the load to adopt.
                    await AetherPlayer.prewarm(url: preloadedURL, headers: headers)
                }
            }
        }
    }

    /// Clear preloaded data
    private func clearPreloadedData() {
        preloadedNextStreamURL = nil
        preloadedNextStreamHeaders = [:]
        preloadedNextMetadata = nil
        nextProviderPrepare = nil
        nextEpisodeError = nil
    }

    /// `.provider` only: the next episode's playback. One prepare per target,
    /// shared by the countdown start and the swap; a failure is shown and
    /// forgotten, so Play Now asks again.
    @discardableResult
    private func preparedNextProviderPlayback(for next: PlexMetadata) async -> ProviderPlayback? {
        guard case .provider(let playback) = source else { return nil }
        let generation = itemGeneration
        let key = next.ratingKey ?? ""
        let task: Task<ProviderPlayback?, Never>
        if let pending = nextProviderPrepare, pending.key == key {
            task = pending.task
        } else if let item = providerEpisodeItems[key] {
            let provider = playback.provider
            let version = upNextVersionChoice()
            let quality = sessionQuality
            let throughput = lastThroughput
            task = Task {
                do {
                    return try await ProviderPlayback.prepare(item: item, provider: provider, version: version,
                                                              quality: quality, throughput: throughput)
                } catch {
                    print("🎬 [PostVideo] Next provider episode failed to prepare: \(error)")
                    return nil
                }
            }
            nextProviderPrepare = (key, task)
        } else {
            showNextEpisodeError()
            return nil
        }
        let prepared = await task.value
        guard generation == itemGeneration else { return nil }
        if prepared == nil {
            if nextProviderPrepare?.key == key { nextProviderPrepare = nil }
            showNextEpisodeError()
        }
        return prepared
    }

    /// Stops the countdown and says why. The post-video page shows it; with
    /// no page up (a pick from the Up Next panel) it shows as a notice.
    private func showNextEpisodeError() {
        let message = "Couldn't load the next episode."
        nextEpisodeError = message
        cancelCountdown()
        if postVideoState == .hidden { showCompatibilityNotice(message) }
    }

    /// Cancel countdown but stay on summary
    func cancelCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        isCountdownPaused = true
    }

    /// Play a specific episode from the Up Next panel. Reuses the full
    /// playNextEpisode() reset path (filmstrip/replay/marker/generation reset)
    /// by substituting the target as the resolved next episode. Note this
    /// still marks the CURRENT episode watched — same semantics as advancing
    /// normally, even when jumping ahead or back within the season.
    func playEpisode(_ episode: PlexMetadata) async {
        guard episode.ratingKey != metadata.ratingKey else { return }
        // Any in-flight preload was for the previously-resolved `nextEpisode`,
        // not this target — discard it so playNextEpisode() doesn't splice in
        // the wrong episode's metadata/stream URL.
        preloadedNextMetadata = nil
        preloadedNextStreamURL = nil
        preloadedNextStreamHeaders = [:]
        nextEpisode = episode
        await playNextEpisode()
    }

    /// Play the next episode. `autoplayed` is the countdown running out; any
    /// other start comes from the remote and begins a new run.
    func playNextEpisode(autoplayed: Bool = false) async {
        guard let next = nextEpisode else { return }
        // A provider swap awaits its provider first, so a second call (the
        // countdown and a Play Now press) must not start another one.
        if case .provider = source, isSwappingItem { return }

        // Everything below runs while the OUTGOING episode is still playing.
        // See `isSwappingItem`.
        isSwappingItem = true
        defer { isSwappingItem = false }

        // A provider episode's stream comes before anything is torn down: if
        // the provider can't serve it, the current episode plays on.
        var nextProviderPlayback: ProviderPlayback?
        if case .provider = source {
            nextEpisodeError = nil
            let stops = stopCount
            guard let prepared = await preparedNextProviderPlayback(for: next) else { return }
            // The player was closed while the provider answered.
            guard stops == stopCount else { return }
            nextProviderPlayback = prepared
        }

        // A step-down or track reload for the outgoing episode must not land on the next one.
        streamWorkTask?.cancel()
        longStallTask?.cancel()
        longStallTask = nil

        // Mark current episode as watched BEFORE switching to next
        await markCurrentAsWatched()
        // The outgoing item's play session ends here.
        if case .provider = source {
            await stopProviderReporter(at: currentTime)
        }

        // Stop countdown and reset all countdown state
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdownSeconds = 0
        isCountdownPaused = false
        episodesInARow = autoplayed ? episodesInARow + 1 : 1

        postVideoState = .hidden

        if let nextProviderPlayback {
            // Source, display shim and reporter move together; the outgoing
            // reporter was stopped above.
            metadata = ProviderPlaybackMetadata.make(
                detail: nextProviderPlayback.detail,
                source: nextProviderPlayback.stream.source,
                extras: nextProviderPlayback.extras
            )
            setProviderStream(nextProviderPlayback)
        } else {
            // Preloaded metadata has markers. Choose before the swap: the choice may read the outgoing file.
            let version = upNextVersionChoice()
            metadata = preloadedNextMetadata ?? next
            playingMediaID = nil
            playingMediaServerIndex = 0
            baseVersionChoice = version
            applyVersion(version, to: metadata.Media)
        }
        duration = Self.metadataDuration(metadata)
        // metadata isn't @Published (its ratingKey is the only identity
        // signal), so bump this explicitly for anything that caches
        // per-item state and needs to reset across the swap.
        itemGeneration += 1
        providerTargetSourceID = nil
        // Work queued for the outgoing item never runs, so nothing else clears this.
        trackReloadQueued = false
        // Nothing has played on the new item yet, so nothing can have ended.
        currentItemHasStarted = false
        // Clear stale Up Next rows from the outgoing episode's season; the
        // resolve-early hook repopulates them for the new episode.
        upNextEpisodes = []
        // Clear the outgoing item's cast; the container's $itemGeneration
        // sink reloads it for the new episode.
        insightsCast = []
        // Same for trivia — the container's $itemGeneration sink reloads
        // it for the new episode via loadInsightsTrivia().
        insightsTrivia = nil
        suppressedTriviaIDs = []
        // Cancel any in-flight re-check for the outgoing item; loadInsightsTrivia()
        // schedules a fresh one for the new item if needed.
        insightsRecheckTask?.cancel()
        insightsRecheckTask = nil
        // Release the outgoing episode's BIF; preloadThumbnails() loads the new
        // one. Without this a binge retains every episode's trickplay frames.
        releaseThumbnailCache()

        // Reset start offset so next episode starts from beginning (not resume position)
        startOffset = nil
        // The new episode earns its own 60s report gate rather than
        // inheriting whatever the outgoing episode had already played.
        accumulatedPlayedSeconds = 0
        lastPlayingSampleDate = nil

        // Reset skip tracking for new episode — but keep hasTriggeredPostVideo = true
        // until after startPlayback() completes. The old time observer can emit stale
        // time values (from the previous episode's position) during the async transition.
        // If hasTriggeredPostVideo were false, checkMarkers could immediately re-trigger
        // post-video using the stale time against the new episode's credits markers.
        hasSkippedIntro = false
        skippedCreditsIds.removeAll()
        skippedCommercialIds.removeAll()
        skippedRecapIds.removeAll()

        // Clear any replay window left open from the previous episode — its
        // invokedAt is a timestamp on episode N's timeline, meaningless (and
        // dangerously coincidental) on episode N+1's, and would otherwise
        // silently revert subtitles mid-scene with no relationship to any
        // action the user took in the new episode.
        clearReplayWindow()

        // Reset auto-skip countdown state
        cancelSkipCountdownTimer()
        userDeclinedAutoSkip = false
        nextEpisode = nil

        // New episode: allow the early next-episode resolve to run again.
        nextEpisodeResolvedEarly = false
        upNextEpisodesLoaded = false

        // Ensure next episode has required metadata for subsequent next-up detection
        if metadata.parentRatingKey == nil || metadata.index == nil {
            await fetchFullMetadataIfNeeded()
        }

        // New metadata requires a fresh route/URL plan unless a preloaded URL is provided.
        resetPreparedStreamContext()
        // Stopped only once the new item has replaced it, so the old item never fails mid-swap.
        let outgoingTranscode = plexSessionId
        plexSessionId = nil

        // Use preloaded stream URL if available, otherwise prepare fresh
        if let preloadedURL = preloadedNextStreamURL, nextEpisodePlaysOriginal {
            streamURL = preloadedURL
            streamHeaders = preloadedNextStreamHeaders
            qualityChoice = .original
            activeStreamPlan = .original
            stallTracker = StallTracker()
        } else {
            await ensureStreamURLPrepared()
        }

        // Clear preloaded data
        clearPreloadedData()

        // The swap reuses this AetherPlayer, so the engine replaces the item on
        // a layer that is already on screen. Without this the outgoing item is
        // detached before the incoming one is ready and the viewer sees a black
        // frame between episodes. The request is consumed by the load inside
        // startPlayback().
        aetherPlayer?.prepareForItemReplacement()

        // The new episode's tracks get the saved choice again, as a fresh play
        // does; without this they keep whatever the engine picked by language.
        initialAudioTrackId = nil
        initialSubtitleSelection = .auto
        hasAppliedAudioPreference = false
        hasAppliedSubtitlePreference = false
        audioTracks = []
        subtitleTracks = []

        // Start playback — new time observer starts with time ≈ 0 after this returns
        await startPlayback()
        if let outgoingTranscode { stopTranscode(sessionId: outgoingTranscode) }

        // Safe to allow post-video detection now: the old time observer has been
        // replaced and time values reflect the new episode's actual position.
        hasTriggeredPostVideo = false
        upNextDeclined = false
        endCardClosed = false
        playbackFinishedUnderCard = false
        // We started this item, so arm the end funnel here rather than waiting
        // for a `.playing` to arrive. Every stale event from the outgoing
        // episode (the replayed terminal state, its own EOF) has already been
        // delivered and dropped by this point. Waiting would leave the funnel
        // disarmed for the whole episode if a `.playing` ever landed inside the
        // swap window, and the symptom of that is silent: end of episode
        // reached, no Up Next, no exit.
        currentItemHasStarted = true
    }

    /// Dismiss post-video overlay and return to fullscreen video
    /// Note: Does NOT reset hasTriggeredPostVideo - that prevents re-triggering while still in the credits.
    /// The flag is only reset when seeking backwards past the trigger point or starting new content.
    /// The user closed Up Next (Back or Dismiss): playback continues, nothing
    /// autoplays, and the episode plays to its end.
    func declineUpNext() {
        if postVideoState == .showingEndCard {
            closeEndCard()
            return
        }
        upNextDeclined = true
        dismissPostVideo()
    }

    func dismissPostVideo() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        postVideoState = .hidden
        nextEpisode = nil
        countdownSeconds = 0
        isCountdownPaused = false
        // Don't reset hasTriggeredPostVideo here - prevents immediate re-trigger
        clearPreloadedData()
    }

    // MARK: - Navigation

    /// Navigate to the current episode's season
    func navigateToSeason() {
        guard let seasonKey = metadata.parentRatingKey else { return }
        stopPlayback()
        dismissPostVideo()
        NotificationCenter.default.post(
            name: .navigateToContent,
            object: nil,
            userInfo: ["ratingKey": seasonKey, "type": "season"]
        )
    }

    /// Navigate to the current episode's show
    func navigateToShow() {
        guard let showKey = metadata.grandparentRatingKey else { return }
        stopPlayback()
        dismissPostVideo()
        NotificationCenter.default.post(
            name: .navigateToContent,
            object: nil,
            userInfo: ["ratingKey": showKey, "type": "show"]
        )
    }

    // MARK: - Progress Tracking

    /// Periodic progress, throttled to `reportingInterval` unless `force`.
    func reportPlaybackProgress(time: TimeInterval, force: Bool) {
        // Report every 10 seconds
        guard force || abs(time - lastReportedTime) >= reportingInterval else { return }
        lastReportedTime = time

        if case .provider = source {
            guard providerReporterStarted, let reporter = providerReporter else { return }
            enqueueProviderReport { await reporter.progress(position: time) }
            return
        }

        guard passesMinimumPlayedReportGate else { return }

        Task {
            await PlexProgressReporter.shared.reportProgress(
                ratingKey: self.metadata.ratingKey ?? "",
                time: time,
                duration: self.duration,
                state: self.isPlaying ? "playing" : "paused",
                server: self.reportServer
            )
        }
    }

    /// Report a playback state change immediately.
    func reportPlaybackState(_ newState: UniversalPlaybackState) {
        // Ahead of the report gate below so the played-time clock keeps
        // ticking even while a from-the-start session's reports are
        // suppressed — otherwise it would never earn its way past the floor.
        samplePlayedAccumulator(for: newState)

        if case .provider = source {
            reportProviderState(newState)
            return
        }

        // Only report significant state changes
        let plexState: String?
        switch newState {
        case .playing:
            plexState = "playing"
        case .paused:
            plexState = "paused"
        case .ended:
            plexState = "stopped"
        default:
            plexState = nil
        }

        guard let state = plexState else { return }
        guard passesMinimumPlayedReportGate else { return }

        Task {
            await PlexProgressReporter.shared.reportProgress(
                ratingKey: self.metadata.ratingKey ?? "",
                time: self.currentTime,
                duration: self.duration,
                state: state,
                forceReport: true,
                server: self.reportServer
            )
        }
    }

    /// Final report when the player goes away: stopped, watched past 90%,
    /// then a refresh so the surfaces repaint.
    func reportFinalProgress() async {
        await reportFinalProgress(time: currentTime, duration: duration)
    }

    func reportFinalProgress(time: TimeInterval, duration: TimeInterval) async {
        // A session that ended in .failed has nothing truthful at `time`: it
        // is wherever a broken pipeline got stuck, often far short of where
        // the user actually was (a reload storm can freeze it seconds into a
        // session that resumed much later in the title). Reporting there would
        // overwrite, or fall below the resume floor and erase, the server's
        // real position.
        let failed = playbackState.isFailed

        if case .provider(let playback) = source {
            // A provider session still gets its `stopped`, or the server keeps
            // the session and its encoding open until it times them out.
            let position = Self.finalProviderPosition(
                time: time, failed: failed, lastPlayed: lastPlayedTime, startOffset: startOffset)
            await stopProviderReporter(at: position)
            if !failed, duration > 0 && time / duration > 0.9 {
                try? await playback.provider.markPlayed(playback.item.ref)
            }
            NotificationCenter.default.post(name: .plexDataNeedsRefresh, object: nil)
            return
        }

        guard !failed else { return }

        // 1. Report stopped state to Plex — gated under the played-time
        // floor regardless of whether this session started fresh or
        // resumed, so quitting within the first ~60s of real play never
        // moves a title's Continue Watching position (fresh or resumed
        // alike). Marking watched below is a different, stronger signal
        // (the title was actually finished) and stays unconditional.
        if passesMinimumPlayedReportGate {
            await PlexProgressReporter.shared.reportProgress(
                ratingKey: metadata.ratingKey ?? "",
                time: time,
                duration: duration,
                state: "stopped",
                forceReport: true,
                server: reportServer
            )
        }

        // 2. Mark as watched if > 90% complete
        let finished = duration > 0 && time / duration > 0.9
        if finished {
            await PlexProgressReporter.shared.markAsWatched(
                ratingKey: metadata.ratingKey ?? "", server: reportServer
            )
        }
        if finished || passesMinimumPlayedReportGate {
            await syncSiblingCopies(time: time, watched: finished)
        }

        // 3. Wait for Plex server to process (2 seconds)
        try? await Task.sleep(nanoseconds: 2_000_000_000)

        // 4. Trigger refresh after progress is confirmed
        NotificationCenter.default.post(name: .plexDataNeedsRefresh, object: nil)
    }

    /// Where a provider session's final `stopped` lands: the playhead, or for
    /// a failed session the last position that actually played, else where it
    /// started, so the server's resume point never moves to a stuck one.
    static func finalProviderPosition(time: TimeInterval, failed: Bool,
                                      lastPlayed: TimeInterval?, startOffset: TimeInterval?) -> TimeInterval {
        failed ? lastPlayed ?? startOffset ?? 0 : time
    }

    private func reportProviderState(_ newState: UniversalPlaybackState) {
        guard let reporter = providerReporter else { return }
        let position = currentTime
        switch newState {
        case .playing:
            if providerReporterStarted {
                enqueueProviderReport { await reporter.progress(position: position) }
            } else {
                providerReporterStarted = true
                enqueueProviderReport { await reporter.start(position: position) }
            }
        case .paused:
            guard providerReporterStarted else { return }
            enqueueProviderReport { await reporter.paused(at: position) }
        case .ended:
            Task { await self.stopProviderReporter(at: position) }
        default:
            break
        }
    }

    /// Send `stopped` once for the current play session, even if it never
    /// started: the provider ends its encoding on it.
    private func stopProviderReporter(at position: TimeInterval) async {
        guard let reporter = providerReporter else {
            await providerReportTail?.value
            return
        }
        providerReporter = nil
        providerReporterStarted = false
        await enqueueProviderReport { await reporter.stopped(at: position) }.value
    }

    @discardableResult
    private func enqueueProviderReport(_ report: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let previous = providerReportTail
        let task = Task {
            await previous?.value
            await report()
        }
        providerReportTail = task
        return task
    }

    /// Mark current content as watched (for use before transitioning to next episode)
    func markCurrentAsWatched() async {
        // A provider session stays open: this runs at the credits while the
        // video keeps playing, and `stopped` would end the server session
        // (and a transcode) under it. `.ended`, exit and the swap stop it.
        if case .provider(let playback) = source {
            try? await playback.provider.markPlayed(playback.item.ref)
            NotificationCenter.default.post(name: .plexDataNeedsRefresh, object: nil)
            return
        }
        guard let ratingKey = metadata.ratingKey, !ratingKey.isEmpty else { return }

        // Report stopped state
        await PlexProgressReporter.shared.reportProgress(
            ratingKey: ratingKey,
            time: currentTime,
            duration: duration,
            state: "stopped",
            server: reportServer
        )

        // Mark as watched (episode reached post-video, so it's effectively complete)
        await PlexProgressReporter.shared.markAsWatched(ratingKey: ratingKey, server: reportServer)
        await syncSiblingCopies(time: currentTime, watched: true)
    }

    /// The same title's other copies on this server (a 4K library beside a
    /// 1080p one) take this copy's progress, so their Continue Watching cards
    /// stay in step. Copies on other servers keep their own progress.
    private func syncSiblingCopies(time: TimeInterval, watched: Bool) async {
        guard case .plex = source, let guid = metadata.guid, guid.hasPrefix("plex://"),
              let own = metadata.ratingKey else { return }
        let copies = await OtherServersAvailabilityChecker.shared.copies(plexGuid: guid)
        for copy in copies where copy.serverURL == serverURL && copy.ratingKey != own {
            if watched {
                await PlexProgressReporter.shared.markAsWatched(ratingKey: copy.ratingKey, server: reportServer)
            } else {
                await PlexProgressReporter.shared.reportProgress(
                    ratingKey: copy.ratingKey, time: time, duration: duration,
                    state: "stopped", forceReport: true, server: reportServer)
            }
        }
    }

    /// The server this item plays from: progress and watched state go back to
    /// it, under its own ratingKey (another server's copy included).
    private var reportServer: (address: String, token: String) { (serverURL, authToken) }

    // MARK: - Cleanup

    deinit {
        // Clean up AVPlayer time observer (must happen synchronously in deinit)
        if let timeObserver = _timeObserverForCleanup, let player = _playerForCleanup {
            player.removeTimeObserver(timeObserver)
        }

        controlsTimer?.invalidate()
        scrubTimer?.invalidate()
        wheelScrubbingTimer?.invalidate()
        countdownTimer?.invalidate()
        seekIndicatorTimer?.invalidate()
        seekIconHideTimer?.invalidate()
        audioSyncDebounceTimer?.invalidate()
        audioSyncApplyingTimer?.invalidate()
        skipCountdownTimer?.invalidate()
        aetherStallWatchdogTask?.cancel()
        insightsRecheckTask?.cancel()
        if let observer = appBackgroundObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = appBecameActiveObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = appResignActiveObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = itemDidPlayToEndObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        // Clean up Siri user activity
        userActivity?.resignCurrent()
        userActivity?.invalidate()

        // Ensure screensaver is re-enabled when player is deallocated
        Task { @MainActor in
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }
}

// MARK: - Navigation Notifications

extension Notification.Name {
    /// Posted when player requests navigation to a specific content item
    /// userInfo contains: "ratingKey" (String), "type" (String: "show", "season", "movie")
    static let navigateToContent = Notification.Name("navigateToContent")

    /// Posted when Plex data needs to be refreshed (e.g., after playback ends)
    /// Views showing Plex content should refresh their data when receiving this
    static let plexDataNeedsRefresh = Notification.Name("plexDataNeedsRefresh")

    /// Posted when a specific item's watched state changes via the detail-page
    /// Mark Watched / Unwatched button. Carries `ratingKey` (String) and
    /// `watched` (Bool) in userInfo. Parent detail surfaces (e.g. a show
    /// detail page hosting an episode carousel) listen for this so their
    /// in-memory episode arrays reflect the change without a full reload.
    static let episodeWatchedStatusChanged = Notification.Name("episodeWatchedStatusChanged")

    /// Posted when video playback starts (pauses hub polling)
    static let plexPlaybackStarted = Notification.Name("plexPlaybackStarted")

    /// Posted when video playback stops (resumes hub polling)
    static let plexPlaybackStopped = Notification.Name("plexPlaybackStopped")
}

